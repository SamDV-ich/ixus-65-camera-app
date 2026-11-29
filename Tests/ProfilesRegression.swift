import Foundation

actor ProfileCamera: CameraService {
    var mode = 2
    var iso = 80
    var wb = 1
    var rejectWB = false
    var requests: [String] = []

    func setISO(_ value: Int) { iso = value }
    func setRejectWB(_ value: Bool) { rejectWB = value }
    func recordedRequests() -> [String] { requests }
    func shutdown() async {}

    func execute(_ action: String, value: Int?, output: URL?) async throws -> CameraReply {
        requests.append(action)
        switch action {
        case "mode": mode = value!; iso = 0
        case "iso": iso = value!
        case "wb":
            if rejectWB { throw CameraFailure(message: "White balance rejected") }
            wb = value!
        default: break
        }
        let controls = mode == 2
            ? ["iso": [0, 80, 100], "wb": [0, 1, 2]]
            : ["iso": [0, 1], "zoom": [0], "flash": [0], "focusrange": [0]]
        let state = CameraState(mode: mode, modeName: mode == 2 ? "P" : "AUTO",
            flash: 0, zoom: 0, focus: 200, aflock: 0, settings: ["iso": iso, "wb": wb],
            controls: controls, focusRange: 0, record: true, battery: 3800)
        return CameraReply(state: state, modes: ["1": "AUTO", "2": "P"], live: false, displaySupported: false)
    }
}

@main struct ProfilesRegression {
    @MainActor static func waitFor(_ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(6)
        while !condition() {
            try check(Date() < end, "Timed out waiting for camera")
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw CameraFailure(message: message) }
    }
    @MainActor static func main() async {
        let suite = "ixus-profiles-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        do {
            let camera = ProfileCamera()
            let model = CameraModel(service: camera, preferences: preferences)
            model.start()
            try await waitFor { model.state != nil && !model.busy }
            model.setPreviewFPS(15)
            model.setSaveDestination(2)
            model.setSensorKind("dng")
            model.saveProfile(name: "ISO 80")
            let profile = model.profiles.profiles.first!
            model.applyProfile(profile.id)
            try await waitFor { !model.busy }
            model.saving.counter += 1
            try check(model.matchingProfile?.id == profile.id, "Counter changed profile match")
            await camera.setISO(100)
            try await waitFor { model.state?.settings?["iso"] == 100 }
            try check(model.matchingProfile == nil, "Changed ISO still matched")
            model.saveProfile(name: "ISO 100")
            try check(model.matchingProfile?.name == "ISO 100", "Exact match did not appear")
            model.setUseLastProfile(true)
            model.setRestoreLatest(true)
            await model.shutdown()

            await camera.setISO(0)
            let restarted = CameraModel(service: camera, preferences: preferences)
            try check(restarted.previewFPS == 15 && restarted.saving.sensorKind == "dng", "Local settings not loaded")
            try check(restarted.profiles.profiles.first?.settings.shooting?.values["iso"] == 80, "Profile was overwritten")
            restarted.start()
            try await waitFor { restarted.state != nil && !restarted.busy }
            try check(restarted.state?.settings?["iso"] == 100 && restarted.matchingProfile?.name == "ISO 100",
                      "Last settings lost to profile or connection readback")
            restarted.disconnect()
            try await waitFor { restarted.state == nil && !restarted.busy }
            await camera.setISO(0)
            restarted.perform("status")
            try await waitFor { restarted.state != nil && !restarted.busy }
            try check(restarted.state?.settings?["iso"] == 100, "Reconnect did not restore last settings")
            print("PASS: matching, startup priority, persisted profiles and reconnect")

            _ = try await camera.execute("wb", value: 2, output: nil)
            await camera.setRejectWB(true)
            restarted.applyProfile(profile.id)
            try await waitFor { !restarted.busy }
            try check(restarted.state?.settings?["iso"] == 80 && restarted.state?.settings?["wb"] == 2
                      && restarted.matchingProfile == nil && restarted.profileNotice?.contains("Баланс белого") == true,
                      "Partial restore hid a rejected setting")
            print("PASS: rejected adjustment leaves confirmed camera values visible")

            restarted.disconnect()
            try await waitFor { restarted.state == nil && !restarted.busy }
            restarted.resetSettings()
            try check(restarted.profiles.latest == nil && !restarted.profiles.restoreLatest
                      && !restarted.profiles.useLastProfile && restarted.previewFPS == 10
                      && restarted.saving.destination == 0 && restarted.profiles.profiles.count == 2,
                      "Reset changed profiles or did not restore defaults")
            await restarted.shutdown()

            let reset = CameraModel(service: camera, preferences: preferences)
            reset.start()
            try await waitFor { reset.state != nil && !reset.busy }
            try check(reset.state?.modeName == "AUTO" && reset.state?.settings?["iso"] == 0 && reset.profiles.latest == nil,
                      "Deferred reset was lost or retained the previous settings")
            await camera.setRejectWB(false)
            reset.applyProfile(profile.id)
            try await waitFor { !reset.busy }
            try check(reset.matchingProfile?.id == profile.id, "Profile unavailable after reset")
            reset.deleteProfile(profile.id)
            try check(reset.matchingProfile == nil && reset.state?.settings?["iso"] == 80,
                      "Deleting a profile changed camera settings")
            await reset.shutdown()
            print("PASS: reset survives restart, preserves profiles, and deletion leaves applied values")
        } catch {
            print("FAIL: " + error.localizedDescription)
            exit(1)
        }
    }
}
