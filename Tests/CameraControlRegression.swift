import Foundation
import ImageIO

actor ControlTestCamera: CameraService {
    private var iso = 80
    private var shots = 0
    private var failShot = false
    private var frameReads = 0
    private var omitFullFrame = false

    func shotCount() -> Int { shots }
    func rejectCapture() { failShot = true }
    func frameCount() -> Int { frameReads }
    func rejectFullFrames() { omitFullFrame = true }
    func shutdown() async {}
    func execute(_ action: String, value: Int?, output: URL?) async throws -> CameraReply {
        if action == "iso", let value = value { iso = value }
        if action == "frame", let output = output {
            frameReads += 1
            if value == 1 && omitFullFrame { return CameraReply() }
            let width = value == 1 ? 720 : 360
            let height = 240
            let header = Data("P6\n\(width) \(height)\n255\n".utf8)
            try (header + Data(repeating: 100, count: width * height * 3)).write(to: output)
            return CameraReply(file: output.path)
        }
        if action == "take" {
            shots += 1
            if failShot { return CameraReply(captureFailed: true, captureError: "Transport lost", shotRequested: true) }
        }
        let state = CameraState(mode: 2, modeName: "P", flash: 0, zoom: 0, focus: 400, aflock: 0,
            settings: ["iso": iso], controls: ["iso": [80, 100]], record: true, battery: 3800)
        return CameraReply(state: state, modes: ["2": "P"], live: true, displaySupported: false)
    }
}

@main struct CameraControlRegression {
    @MainActor static func main() async throws {
        let directory = "/tmp/cameractl-test-" + UUID().uuidString
        let suite = "cameractl-test-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        preferences.set(false, forKey: "liveEnabled")
        preferences.set(false, forKey: "previewDetailed")
        preferences.set(5, forKey: "previewFPS")
        let camera = ControlTestCamera()
        let model = CameraModel(service: camera, preferences: preferences)
        let server = CameraControlServer(model: model)
        let listener = try CameraControlListener(directory: directory, handle: server.handle)
        defer {
            withExtendedLifetime(listener) {}
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(atPath: directory)
        }

        func request(_ args: String...) async throws -> [String: Any] {
            let data = try await Task.detached {
                try CameraControlWire.exchange(.init(arguments: args), directory: directory)
            }.value
            guard let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ControlError("test", "Missing JSON response.")
            }
            return reply
        }
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw ControlError("test", message) }
        }

        let initial = try await request("status", "--json")
        try require(initial["ok"] as? Bool == true && (initial["result"] as? [String: Any])?["camera"] == nil,
                    "Offline status connected the camera.")
        let connected = try await request("connect")
        try require(connected["ok"] as? Bool == true, "Connect failed.")

        let previewURL = URL(fileURLWithPath: directory).appendingPathComponent("film preview.jpg")
        let unavailable = try await request("preview", "--output", previewURL.path)
        try require((unavailable["error"] as? [String: String])?["code"] == "preview_unavailable" &&
                    !FileManager.default.fileExists(atPath: previewURL.path), "Inactive Live View returned a frame.")
        model.setLiveEnabled(true)
        let deadline = Date().addingTimeInterval(5)
        while model.lastFrameAt == nil && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        try require(model.lastFrameAt != nil, "Live preview did not start.")
        let initialReads = await camera.frameCount()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        for (quality, width, height) in [("full", 720, 540), ("light", 360, 270)] {
            let requestedAt = Date().addingTimeInterval(-0.001)
            let reply = try await request("preview", "--output", previewURL.path, "--quality", quality)
            let preview = reply["result"] as? [String: Any]
            let timestamp = (preview?["receivedAt"] as? String).flatMap(formatter.date(from:))
            let source = CGImageSourceCreateWithURL(previewURL as CFURL, nil)
            let image = source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            try require(reply["ok"] as? Bool == true && preview?["path"] as? String == previewURL.path &&
                        preview?["width"] as? Int == width && preview?["height"] as? Int == height &&
                        image?.width == width && image?.height == height && timestamp.map { $0 >= requestedAt && $0 <= Date() } == true,
                        "Preview result, JPEG dimensions or receive time were invalid for \(quality).")
        }
        let previewReadCount = await camera.frameCount()
        let previewsShotCount = await camera.shotCount()
        try require(previewReadCount >= initialReads + 2 && previewsShotCount == 0 && model.live &&
                    !model.previewDetailed && model.previewFPS == 5, "Preview reused a frame or changed camera or app settings.")
        let badOutput = try await request("preview", "--output", directory + "/missing/frame.jpg")
        try require((badOutput["error"] as? [String: String])?["code"] == "preview_output_failed" && model.live,
                    "Output failure interfered with Live View.")
        let previous = try Data(contentsOf: previewURL)
        await camera.rejectFullFrames()
        let noFrame = try await request("preview", "--output", previewURL.path)
        let remaining = try Data(contentsOf: previewURL)
        try require((noFrame["error"] as? [String: String])?["code"] == "preview_unavailable" && remaining == previous,
                    "No-frame request did not return an error or it replaced a previous output.")
        model.setLiveEnabled(false)

        model.setSaveDestination(1)
        model.saveProfile(name: "Плёнка")
        let list = try await request("profile", "list")
        let profiles = (list["result"] as? [String: Any])?["profiles"] as? [[String: String]]
        try require(profiles?.first?["name"] == "Плёнка", "Profile listing lost Unicode.")
        let changed = try await request("set", "iso", "100")
        try require(changed["ok"] as? Bool == true && model.currentShooting?.values["iso"] == 100, "ISO was not set.")
        let apply = try await request("profile", "apply", "Плёнка")
        try require(apply["ok"] as? Bool == true && model.currentShooting?.values["iso"] == 80, "Profile restore failed.")
        let capture = try await request("capture")
        let result = capture["result"] as? [String: Any]
        let shotCount = await camera.shotCount()
        try require(shotCount == 1 && result?["files"] as? [String] == [] && result?["cardFormats"] as? [String] == ["jpeg"],
                    "Capture did not return a single camera-only outcome.")
        await camera.rejectCapture()
        let failure = try await request("capture")
        let callsAfterFailure = await camera.shotCount()
        try require((failure["error"] as? [String: String])?["code"] == "capture_uncertain" && callsAfterFailure == 2,
                    "Uncertain shot did not return the correct error or was repeated.")
        let disconnected = try await request("disconnect")
        try require(disconnected["ok"] as? Bool == true && model.state == nil, "Disconnect failed.")
        let pending = try await request("profile", "apply", "Плёнка")
        try require((pending["result"] as? [String: Any])?["pendingCamera"] as? Bool == true, "Offline profile was not queued.")
        await model.shutdown()
        print("PASS: Unix socket status, profiles, controls, fresh preview JPEGs, capture results, uncertainty, and disconnect")
    }
}
