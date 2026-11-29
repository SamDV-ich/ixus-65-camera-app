import Darwin
import Foundation

final class CameraControlListener {
    private let source: DispatchSourceRead

    init(directory: String = CameraControlWire.directory,
         handle: @escaping @MainActor (CameraCommand) async -> Data) throws {
        try CameraControlWire.validateDirectory(directory, create: true)
        let lock = open(directory + "/server.lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw CameraControlWire.systemError("open control lock") }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            throw ControlError("already_running", "Another camera application already owns cameractl.")
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            let error = CameraControlWire.systemError("create listener")
            close(lock)
            throw error
        }
        let path = directory + "/control.sock"
        do {
            CameraControlWire.configure(fd, readTimeout: 5)
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            _ = unlink(path)
            let bound = try CameraControlWire.withAddress(path) { bind(fd, $0, $1) }
            guard bound == 0, listen(fd, 8) == 0 else { throw CameraControlWire.systemError("start control listener") }
        } catch {
            close(fd)
            _ = unlink(path)
            close(lock)
            throw error
        }

        let queue = DispatchQueue(label: "local.camera.control")
        let clients = DispatchSemaphore(value: 8)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setCancelHandler {
            close(fd)
            _ = unlink(path)
            close(lock)
        }
        source.setEventHandler {
            let peer = accept(fd, nil, nil)
            guard peer >= 0 else { return }
            guard clients.wait(timeout: .now()) == .success else {
                close(peer)
                return
            }
            // Accepted sockets can inherit nonblocking mode from the listener.
            _ = fcntl(peer, F_SETFL, 0)
            CameraControlWire.configure(peer, readTimeout: 5)
            DispatchQueue.global(qos: .userInitiated).async {
                @Sendable func reply(_ data: Data) {
                    defer { close(peer); clients.signal() }
                    try? CameraControlWire.write(data, to: peer)
                }
                do {
                    try CameraControlWire.verifyPeer(peer)
                    let data = try CameraControlWire.read(from: peer)
                    let request = try JSONDecoder().decode(CameraControlWire.Request.self, from: data)
                    guard request.protocolVersion == CameraControlWire.version else {
                        throw ControlError("protocol", "Unsupported camera control protocol version.")
                    }
                    let command = try CameraCommand(arguments: request.arguments)
                    Task { @MainActor in
                        let result = await handle(command)
                        DispatchQueue.global(qos: .userInitiated).async { reply(result) }
                    }
                } catch {
                    let failure = (error as? ControlError) ?? ControlError("invalid_request", "Invalid camera control request.")
                    reply(CameraControlWire.response(error: failure))
                }
            }
        }
        source.resume()
    }

    deinit { source.cancel() }
}

@MainActor final class CameraControlServer {
    private let model: CameraModel
    private var modifying = false

    init(model: CameraModel) { self.model = model }

    func handle(_ command: CameraCommand) async -> Data {
        switch command {
        case .status: return CameraControlWire.response(result: status)
        case .profiles:
            let profiles = model.profiles.profiles.map { ["id": $0.id.uuidString, "name": $0.name] }
            return CameraControlWire.response(result: ["profiles": profiles])
        case .preferences: return CameraControlWire.response(result: ["settings": preferences])
        case .profileShow(let identifier):
            do { return CameraControlWire.response(result: profileDetails(try findProfile(identifier))) }
            catch let error as ControlError { return CameraControlWire.response(error: error) }
            catch { return CameraControlWire.response(error: ControlError("operation_failed", error.localizedDescription)) }
        default: break
        }
        guard !modifying, !model.busy else {
            return CameraControlWire.response(error: ControlError("busy", "Finish the current camera operation."))
        }
        if model.cameraMenuActive {
            switch command {
            case .menu, .key, .preview, .disconnect: break
            default: return CameraControlWire.response(error: ControlError("menu_open", "Close the Canon controls with cameractl menu close first."))
            }
        }
        modifying = true
        defer { modifying = false }
        do {
            let result = try await modify(command)
            return CameraControlWire.response(result: result)
        } catch let error as ControlError {
            return CameraControlWire.response(error: error)
        } catch {
            return CameraControlWire.response(error: ControlError("operation_failed", error.localizedDescription))
        }
    }

    private var status: [String: Any] {
        var result: [String: Any] = [
            "connection": model.connectionKind, "busy": model.busy || modifying,
            "cameraMenuOpen": model.cameraMenuActive, "liveView": model.live,
            "profilePending": model.profiles.pending != nil,
            "saveDestination": destinationName(model.saving.destination),
            "macFormats": model.saving.destination == 1 ? [] : model.saving.macFormats,
            "cardFormats": model.saving.cardFormats, "settings": preferences
        ]
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            result["appVersion"] = version
        }
        if let profile = model.matchingProfile {
            result["profile"] = ["id": profile.id.uuidString, "name": profile.name]
        }
        if let state = model.state {
            var camera: [String: Any] = [
                "model": "Canon IXUS 65 / PowerShot SD630", "mode": state.modeName,
                "record": state.record, "batteryMillivolts": state.battery,
                "modeOptions": model.availableModes.map { mode -> [String: Any] in ["id": mode.id, "name": mode.name] },
                "controlOptions": state.controls ?? [:],
                "settings": model.currentShooting?.values ?? [:],
                "focusMillimeters": state.focus,
                "focusLocked": state.aflock == 1,
                "backlightOffEnforced": model.keepBacklightOff,
                "supportsLiveView": model.liveSupported, "supportsBacklightControl": model.displaySupported,
                "sensorFormats": ["raw", "dng"]
            ]
            if let percent = state.batteryPercent { camera["batteryPercent"] = percent }
            if let focus = state.focusState { camera["focusState"] = focus }
            if let quality = state.settings?["quality"] { camera["jpegQuality"] = quality }
            if let size = state.settings?["resolution"] { camera["jpegSize"] = size }
            result["camera"] = camera
        }
        if let problem = model.focusProblem { result["focusProblem"] = problem }
        if let error = model.error { result["appError"] = error }
        if let notice = model.profileNotice { result["profileNotice"] = notice }
        return result
    }

    private func modify(_ command: CameraCommand) async throws -> [String: Any] {
        switch command {
        case .connect:
            if model.state == nil { await model.perform("status")?.value }
            guard model.state != nil else { throw ControlError("connect_failed", model.error ?? model.connection) }
            return ["connection": model.connectionKind]
        case .disconnect:
            await model.disconnect()?.value
            guard model.connectionKind == "disconnected" else {
                throw ControlError("disconnect_failed", model.error ?? model.connection)
            }
            return ["connection": model.connectionKind]
        case .profile(let identifier):
            let profile = try findProfile(identifier)
            guard profile.settings.shooting != nil else {
                throw ControlError("profile_incomplete", "This profile has no saved shooting settings.")
            }
            await model.applyProfile(profile.id)?.value
            if model.profiles.pending == nil, let notice = model.profileNotice {
                throw ControlError("profile_incomplete", notice)
            }
            return ["profile": ["id": profile.id.uuidString, "name": profile.name],
                    "pendingCamera": model.profiles.pending != nil]
        case .profileSave(let name):
            return try saveProfile(name: name)
        case .profileUpdate(let identifier):
            let profile = try findProfile(identifier)
            return try saveProfile(name: profile.name, replacing: profile.id)
        case .profileDelete(let identifier):
            let profile = try findProfile(identifier)
            model.deleteProfile(profile.id)
            return ["id": profile.id.uuidString, "name": profile.name, "deleted": true]
        case .reset:
            await model.resetSettings()?.value
            if model.profiles.pending == nil, let notice = model.profileNotice {
                throw ControlError("profile_incomplete", notice)
            }
            return ["settings": preferences, "pendingCamera": model.profiles.pending != nil]
        case .preference(let key, let input):
            try await setPreference(key, input)
            return ["settings": preferences, "liveView": model.live]
        case .record:
            let state = try connectedCamera()
            if !state.record { await model.perform("record")?.value }
            guard model.state?.record == true else {
                throw ControlError("setting_not_confirmed", model.error ?? "The camera did not enter shooting mode.")
            }
            return ["record": true]
        case .autofocus:
            _ = try connectedCamera()
            var reply: CameraReply?
            await model.focusNow { reply = $0 }?.value
            guard reply?.focusSucceeded == true, let state = model.state else {
                throw ControlError("focus_not_confirmed", reply?.warning ?? model.error ?? "The camera did not confirm focus.")
            }
            return ["focused": true, "locked": state.aflock == 1, "distanceMm": state.focus]
        case .menu(let open):
            if open {
                _ = try connectedCamera()
                guard model.liveSupported else {
                    throw ControlError("menu_unavailable", "This camera does not expose the Canon controls through Live View.")
                }
            }
            let hadCamera = model.state != nil
            await model.setCameraMenu(open)?.value
            if (open && !model.live) || (hadCamera && model.state == nil) {
                await model.setCameraMenu(false)?.value
                throw ControlError("menu_unavailable", model.error ?? "The camera did not confirm the Canon screen change.")
            }
            return ["cameraMenuOpen": model.cameraMenuActive, "liveView": model.live]
        case .key(let key, let half):
            _ = try connectedCamera()
            guard model.cameraMenuActive else {
                throw ControlError("menu_closed", "Open the Canon controls with cameractl menu open first.")
            }
            var reply: CameraReply?
            await model.perform("key", value: key.buttonCode(half: half)) { reply = $0 }?.value
            guard reply?.state != nil, reply?.warning == nil else {
                throw ControlError("menu_key_not_confirmed", reply?.warning ?? model.error ?? "The camera did not confirm the button.")
            }
            return ["button": key.rawValue, "half": half]
        case .setting(let key, let input):
            _ = try connectedCamera()
            let value = try settingValue(key, input)
            if key == "focuslock" { await model.setFocusLocked(value == 1)?.value }
            else { await model.perform(key, value: value)?.value }
            let actual = key == "mode" ? model.state?.mode : model.currentShooting?.values[key]
            guard actual == value else {
                let reason = key == "focuslock" && value == 1 ? model.focusProblem : nil
                throw ControlError("setting_not_confirmed", reason ?? model.error ?? "The camera did not report the requested value.")
            }
            return ["setting": key, "value": value]
        case .preview(let output, let quality):
            return try await model.exportLiveFrame(to: URL(fileURLWithPath: output), quality: quality)
        case .capture:
            guard model.state != nil else { throw ControlError("camera_not_connected", "Connect the camera first.") }
            let outcome: Result<CameraCaptureOutcome, ControlError> = await withCheckedContinuation { continuation in
                model.capture { continuation.resume(returning: $0) }
            }
            let saved = try outcome.get()
            var result: [String: Any] = ["files": saved.files]
            if let warning = saved.warning {
                result["warning"] = warning
                result["cardRetentionConfirmed"] = false
            } else {
                result["cardFormats"] = saved.cardFormats
                result["cardRetentionConfirmed"] = true
            }
            return result
        case .status, .profiles, .preferences, .profileShow: return [:]
        }
    }

    private func connectedCamera() throws -> CameraState {
        guard let state = model.state else {
            throw ControlError("camera_not_connected", "Connect the camera first.")
        }
        return state
    }

    private func findProfile(_ identifier: String) throws -> CameraSettingsProfile {
        if let id = UUID(uuidString: identifier), let profile = model.profiles.profiles.first(where: { $0.id == id }) {
            return profile
        }
        guard let profile = model.profiles.profiles.first(where: { $0.name == identifier }) else {
            throw ControlError("profile_not_found", "No saved profile matches that name or ID.")
        }
        return profile
    }

    private func saveProfile(name: String, replacing id: UUID? = nil) throws -> [String: Any] {
        guard model.canSaveProfile else {
            throw ControlError("not_ready", "Connect the camera in shooting mode before saving a profile.")
        }
        guard let saved = model.saveProfile(name: name, replacing: id) else {
            throw ControlError("profile_save_failed", model.profileNotice ?? "Could not save the profile.")
        }
        return ["id": saved.id.uuidString, "name": saved.name]
    }

    private func profileDetails(_ profile: CameraSettingsProfile) -> [String: Any] {
        let snapshot = profile.settings
        var result: [String: Any] = ["id": profile.id.uuidString, "name": profile.name,
                                    "settings": localPreferences(snapshot.local)]
        if let shooting = snapshot.shooting {
            result["shooting"] = ["mode": shooting.mode, "settings": shooting.values] as [String: Any]
        }
        return result
    }

    private static let destinations = ["camera_and_mac", "camera", "mac"]
    private static let jpegQualities = ["camera": -1, "superfine": 0, "fine": 1, "normal": 2]
    private static let jpegSizes = ["camera": -1, "l": 0, "m1": 1, "m2": 2, "s": 4, "w": 8]

    private func destinationName(_ destination: Int) -> String {
        Self.destinations.indices.contains(destination) ? Self.destinations[destination] : "unknown"
    }

    private var preferences: [String: Any] {
        var result = localPreferences(model.localSettings)
        result["use-last-profile"] = model.profiles.useLastProfile
        result["restore-latest"] = model.profiles.restoreLatest
        return result
    }

    private func localPreferences(_ local: LocalCameraSettings) -> [String: Any] {
        let saving = local.saving
        return [
            "live-view": local.live, "backlight-off": local.backlightOff,
            "preview-quality": local.detailed ? "full" : "light",
            "preview-fps": local.fps, "preview-size": local.nativeSize ? "native" : "fit",
            "destination": destinationName(saving.destination), "folder": local.folder, "sensor": saving.sensorKind,
            "mac-formats": saving.macFormats, "card-retention": saving.cameraRetention ?? "all",
            "card-formats": saving.selectedCameraFormats ?? saving.createdKinds,
            "jpeg-quality": Self.jpegQualities.first { $0.value == saving.quality }?.key ?? "unknown",
            "jpeg-size": Self.jpegSizes.first { $0.value == saving.resolution }?.key ?? "unknown",
            "naming": saving.naming, "template": saving.template, "counter": saving.counter, "grouping": saving.grouping
        ]
    }

    private func setPreference(_ key: CameraCommand.Preference, _ input: String) async throws {
        let value = input.lowercased()
        let invalid = ControlError("invalid_setting", "Invalid value for \(key.rawValue). See cameractl -h.")
        switch key {
        case .liveView, .backlightOff, .useLastProfile, .restoreLatest:
            guard let enabled = ["on": true, "off": false][value] else { throw invalid }
            switch key {
            case .liveView:
                let canStart = model.state != nil && model.liveSupported
                await model.setLiveEnabled(enabled)?.value
                if enabled && canStart && !model.live {
                    throw ControlError("setting_not_confirmed", model.error ?? "Live View did not start.")
                }
            case .backlightOff:
                let canControl = model.state != nil && model.displaySupported
                await model.setBacklightOffEnabled(enabled)?.value
                if canControl && (model.state == nil || model.keepBacklightOff != enabled) {
                    throw ControlError("setting_not_confirmed", model.error ?? "The camera did not confirm the backlight policy.")
                }
            case .useLastProfile: model.setUseLastProfile(enabled)
            case .restoreLatest: model.setRestoreLatest(enabled)
            default: break
            }
        case .previewQuality:
            guard let quality = CameraCommand.PreviewQuality(rawValue: value) else { throw invalid }
            model.setPreviewDetailed(quality == .full)
        case .previewFPS:
            guard let fps = Int(value), [0, 5, 10, 15].contains(fps) else { throw invalid }
            model.setPreviewFPS(fps)
        case .previewSize:
            guard ["fit", "native"].contains(value) else { throw invalid }
            model.setPreviewNativeSize(value == "native")
        case .destination:
            guard let destination = Self.destinations.firstIndex(of: value) else { throw invalid }
            model.setSaveDestination(destination)
        case .folder:
            guard input.hasPrefix("/"), !input.utf8.contains(0) else { throw invalid }
            model.folder = URL(fileURLWithPath: input, isDirectory: true).standardizedFileURL
        case .sensor:
            guard ["none", "raw", "dng"].contains(value) else { throw invalid }
            model.setSensorKind(value)
        case .macFormats, .cardFormats:
            let formats = value.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let allowed: Set<String> = Set(model.saving.createdKinds + (key == .macFormats ? ["png", "tiff"] : []))
            guard !formats.isEmpty, Set(formats).count == formats.count, allowed.isSuperset(of: formats) else {
                throw ControlError("invalid_setting", "Choose unique formats from: \(allowed.sorted().joined(separator: ", ")). Set sensor before selecting RAW or DNG.")
            }
            if key == .macFormats { model.saving.selectedMacFormats = formats }
            else { model.saving.selectedCameraFormats = formats }
        case .cardRetention:
            guard ["all", "selected"].contains(value) else { throw invalid }
            model.saving.cameraRetention = value
        case .jpegQuality, .jpegSize:
            let options = key == .jpegQuality ? Self.jpegQualities : Self.jpegSizes
            guard let number = options[value] ?? Int(value), options.values.contains(number) else { throw invalid }
            if key == .jpegQuality { model.saving.quality = number }
            else { model.saving.resolution = number }
        case .naming:
            guard ["datetime", "original", "custom"].contains(value) else { throw invalid }
            if value == "custom" { try validateTemplate(model.saving.template) }
            model.saving.naming = value
        case .template:
            try validateTemplate(input)
            model.saving.template = input
        case .counter:
            guard let counter = Int(value), (1..<1_000_000_000).contains(counter) else { throw invalid }
            model.saving.counter = counter
        case .grouping:
            guard ["none", "day", "month"].contains(value) else { throw invalid }
            model.saving.grouping = value
        }
    }

    private func validateTemplate(_ input: String) throws {
        var saving = model.saving
        saving.naming = "custom"
        saving.template = input
        do { _ = try saving.basename(original: "IMG_0001.JPG", date: Date()) }
        catch { throw ControlError("invalid_setting", error.localizedDescription) }
    }

    private func settingValue(_ key: String, _ input: String) throws -> Int {
        if key == "mode" {
            if let mode = model.availableModes.first(where: { String($0.id) == input || $0.name.caseInsensitiveCompare(input) == .orderedSame }) {
                return mode.id
            }
        } else if let value = key == "focuslock" ? (["off": 0, "on": 1][input] ?? Int(input)) : Int(input) {
            if key == "focus", model.options(key).contains(1), (100...10000).contains(value) { return value }
            if key != "focus", model.options(key).contains(value) { return value }
        }
        throw ControlError("invalid_setting", "That setting or value is unavailable in the current mode. See cameractl status.")
    }
}
