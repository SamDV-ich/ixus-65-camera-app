import Foundation

actor ControlTestCamera: CameraService {
    private var iso = 80
    private var shots = 0
    private var failShot = false

    func shotCount() -> Int { shots }
    func rejectCapture() { failShot = true }
    func shutdown() async {}
    func execute(_ action: String, value: Int?, output: URL?) async throws -> CameraReply {
        if action == "iso", let value = value { iso = value }
        if action == "take" {
            shots += 1
            if failShot { return CameraReply(captureFailed: true, captureError: "Transport lost", shotRequested: true) }
        }
        let state = CameraState(mode: 2, modeName: "P", flash: 0, zoom: 0, focus: 400, aflock: 0,
            settings: ["iso": iso], controls: ["iso": [80, 100]], record: true, battery: 3800)
        return CameraReply(state: state, modes: ["2": "P"], live: false, displaySupported: false)
    }
}

@main struct CameraControlRegression {
    @MainActor static func main() async throws {
        let directory = "/tmp/cameractl-test-" + UUID().uuidString
        let suite = "cameractl-test-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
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
        print("PASS: Unix socket status, profiles, controls, capture results, uncertainty, and disconnect")
    }
}
