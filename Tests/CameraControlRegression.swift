import Foundation
import ImageIO

actor ControlTestCamera: CameraService {
    private var iso = 80
    private var shots = 0
    private var failShot = false
    private var frameReads = 0
    private var omitFullFrame = false
    private var recording = false
    private var menuOpen = false
    private var lastButton: Int?
    private var lock = 0
    private var distance = 400
    private var backlightOff = false
    private var sharp = false

    func shotCount() -> Int { shots }
    func rejectCapture() { failShot = true }
    func frameCount() -> Int { frameReads }
    func rejectFullFrames() { omitFullFrame = true }
    func button() -> Int? { lastButton }
    func shutdown() async {}
    func execute(_ action: String, value: Int?, output: URL?) async throws -> CameraReply {
        if action == "iso", let value = value { iso = value }
        if action == "record" || action == "live" { recording = true }
        if action == "screen" {
            menuOpen = value == 1
            if menuOpen { recording = true }
        }
        if action == "key" {
            guard menuOpen else { throw ControlError("test", "Canon screen is closed.") }
            lastButton = value
        }
        if action == "focusnow" { lock = value ?? 0; sharp = true }
        if action == "autofocus" { lock = 0; sharp = false }
        if action == "focuslock" { lock = value ?? 0 }
        if action == "focus", let value = value { distance = value; lock = 1 }
        if action == "display" { backlightOff = value == 0 }
        if action == "frame", let output = output {
            frameReads += 1
            if value == 1 && omitFullFrame { return CameraReply() }
            let width = value == 1 ? 720 : 360
            let height = 240
            let header = Data("P6\n\(width) \(height)\n255\n".utf8)
            try (header + Data(repeating: 100, count: width * height * 3)).write(to: output)
            if menuOpen {
                let overlay = output.appendingPathExtension("rgba")
                try (Data("RGBA\n1 1\n".utf8) + Data([240, 20, 20, 255])).write(to: overlay)
                return CameraReply(overlay: overlay.path, file: output.path)
            }
            return CameraReply(file: output.path)
        }
        if action == "take" {
            shots += 1
            if failShot { return CameraReply(captureFailed: true, captureError: "Transport lost", shotRequested: true) }
        }
        let state = CameraState(mode: 2, modeName: "P", flash: 0, zoom: 0, focus: distance, aflock: lock,
            settings: ["iso": iso, "quality": 0, "resolution": 0],
            controls: ["iso": [80, 100], "focus": [1], "focuslock": [0, 1]], focusState: sharp ? 1 : 0,
            record: recording, battery: 3800)
        return CameraReply(state: state, modes: ["2": "P"], live: true,
                           focusSucceeded: action == "focusnow" ? true : nil,
                           displaySupported: true, keepBacklightOff: backlightOff)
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

        func exchange(_ args: [String]) async throws -> [String: Any] {
            let data = try await Task.detached {
                try CameraControlWire.exchange(.init(arguments: args), directory: directory)
            }.value
            guard let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ControlError("test", "Missing JSON response.")
            }
            return reply
        }
        func request(_ args: String...) async throws -> [String: Any] { try await exchange(args) }
        @discardableResult
        func success(_ args: String...) async throws -> [String: Any] {
            let reply = try await exchange(args)
            guard reply["ok"] as? Bool == true, let result = reply["result"] as? [String: Any] else {
                throw ControlError("test", "Command \(args) failed: \(reply)")
            }
            return result
        }
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw ControlError("test", message) }
        }

        let initial = try await request("status", "--json")
        try require(initial["ok"] as? Bool == true && (initial["result"] as? [String: Any])?["camera"] == nil,
                    "Offline status connected the camera.")
        let connected = try await request("connect")
        try require(connected["ok"] as? Bool == true, "Connect failed.")
        try require(model.state?.record == false, "Connection started shooting with Live View disabled.")
        let recorded = try await success("record")
        try require(recorded["record"] as? Bool == true && model.state?.record == true, "Record command failed.")
        let focused = try await success("autofocus")
        try require(focused["focused"] as? Bool == true && focused["distanceMm"] as? Int == 400,
                    "Autofocus did not report the confirmed distance.")
        try await success("set", "focuslock", "on")
        try require(model.state?.aflock == 1, "Lock command did not lock confirmed focus.")
        try await success("set", "focus", "550")
        try require(model.state?.focus == 550, "Manual focus was not applied.")
        try await success("set", "focuslock", "off")
        try require(model.state?.aflock == 0, "Unlock command did not release focus.")

        let previewURL = URL(fileURLWithPath: directory).appendingPathComponent("film preview.jpg")
        let unavailable = try await request("preview", "--output", previewURL.path)
        try require((unavailable["error"] as? [String: String])?["code"] == "preview_unavailable" &&
                    !FileManager.default.fileExists(atPath: previewURL.path), "Inactive Live View returned a frame.")
        try await success("settings", "set", "live-view", "on")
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
        try await success("menu", "open")
        try await success("menu", "key", "func")
        try await success("menu", "key", "left", "--half")
        let canonButton = await camera.button()
        try require(canonButton == 104, "Canon half-press was not routed to the shared button action.")
        let blocked = try await request("set", "iso", "100")
        try require((blocked["error"] as? [String: String])?["code"] == "menu_open", "Setting did not respect native menu ownership.")
        let screen = try await success("preview", "--output", previewURL.path, "--quality", "light")
        let menuImage = try Data(contentsOf: previewURL)
        try require(screen["cameraMenuIncluded"] as? Bool == true && menuImage != previous, "Canon screen overlay was not exported.")
        try await success("menu", "close")
        try require(!model.cameraMenuActive && model.live, "Closing the Canon screen did not restore Live View.")
        await camera.rejectFullFrames()
        let noFrame = try await request("preview", "--output", previewURL.path)
        let remaining = try Data(contentsOf: previewURL)
        try require((noFrame["error"] as? [String: String])?["code"] == "preview_unavailable" && remaining == menuImage,
                    "No-frame request did not return an error or it replaced a previous output.")
        try await success("settings", "set", "live-view", "off")

        let folder = directory + "/Saved Photos"
        for (key, value) in [("preview-quality", "full"), ("preview-fps", "15"), ("preview-size", "native"),
                             ("backlight-off", "off"), ("destination", "mac"), ("folder", folder), ("sensor", "dng"),
                             ("mac-formats", "dng,tiff"), ("card-formats", "dng"), ("card-retention", "selected"),
                             ("jpeg-quality", "superfine"), ("jpeg-size", "w"), ("template", "Film_{counter}"),
                             ("naming", "custom"), ("counter", "21"), ("grouping", "month"),
                             ("use-last-profile", "on"), ("restore-latest", "on")] {
            try await success("settings", "set", key, value)
        }
        let settingsResult = try await success("settings", "show")
        let settings = settingsResult["settings"] as? [String: Any]
        try require(settings?["folder"] as? String == folder && settings?["live-view"] as? Bool == false &&
                    settings?["backlight-off"] as? Bool == false && !model.keepBacklightOff &&
                    settings?["preview-quality"] as? String == "full" && settings?["preview-size"] as? String == "native" &&
                    settings?["preview-fps"] as? Int == 15 && settings?["destination"] as? String == "mac" &&
                    settings?["sensor"] as? String == "dng" && settings?["mac-formats"] as? [String] == ["dng", "tiff"] &&
                    settings?["card-formats"] as? [String] == ["dng"] && settings?["card-retention"] as? String == "selected" &&
                    settings?["jpeg-quality"] as? String == "superfine" && settings?["jpeg-size"] as? String == "w" &&
                    settings?["template"] as? String == "Film_{counter}" && settings?["naming"] as? String == "custom" &&
                    settings?["counter"] as? Int == 21 && settings?["grouping"] as? String == "month" &&
                    settings?["use-last-profile"] as? Bool == true && settings?["restore-latest"] as? Bool == true,
                    "App preferences did not round-trip through cameractl.")
        let invalidFormat = try await request("settings", "set", "mac-formats", "raw")
        try require((invalidFormat["error"] as? [String: String])?["code"] == "invalid_setting", "Mismatched sensor format was accepted.")
        try await success("settings", "set", "sensor", "raw")
        try await success("settings", "set", "destination", "camera")
        try require(model.saving.cardFormats == ["raw"], "Changing sensor while saving to Mac lost the card selection.")
        try await success("settings", "set", "card-retention", "all")
        try await success("settings", "set", "sensor", "none")

        let saved = try await success("profile", "save", "Плёнка")
        guard let profileID = saved["id"] as? String else { throw ControlError("test", "Missing saved profile ID.") }
        let list = try await request("profile", "list")
        let profiles = (list["result"] as? [String: Any])?["profiles"] as? [[String: String]]
        try require(profiles?.first?["name"] == "Плёнка", "Profile listing lost Unicode.")
        let changed = try await request("set", "iso", "100")
        try require(changed["ok"] as? Bool == true && model.currentShooting?.values["iso"] == 100, "ISO was not set.")
        try await success("profile", "update", profileID)
        let shown = try await success("profile", "show", profileID)
        let shooting = shown["shooting"] as? [String: Any]
        try require((shooting?["settings"] as? [String: Int])?["iso"] == 100, "Profile update did not store current shooting settings.")
        try await success("set", "iso", "80")
        let apply = try await request("profile", "apply", "Плёнка")
        try require(apply["ok"] as? Bool == true && model.currentShooting?.values["iso"] == 100, "Profile restore failed.")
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
        let reset = try await success("settings", "reset")
        try require(reset["pendingCamera"] as? Bool == true && model.saving.destination == 0 &&
                    model.profiles.profiles.count == 1 && !model.profiles.restoreLatest, "Reset did not preserve profiles or queue camera defaults.")
        try await success("profile", "delete", profileID)
        try require(model.profiles.profiles.isEmpty, "Profile deletion did not remove the saved profile.")
        await model.shutdown()
        print("PASS: CLI camera and focus controls, Live View and Canon JPEGs, app settings, profile lifecycle, capture and disconnect")
    }
}
