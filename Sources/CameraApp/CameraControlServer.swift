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
        default: break
        }
        guard !modifying, !model.busy, !model.cameraMenuActive else {
            return CameraControlWire.response(error: ControlError("busy", "Finish the current camera operation or close the camera menu."))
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
            "saveDestination": ["camera_and_mac", "camera", "mac"].indices.contains(model.saving.destination)
                ? ["camera_and_mac", "camera", "mac"][model.saving.destination] : "unknown",
            "macFormats": model.saving.destination == 1 ? [] : model.saving.macFormats,
            "cardFormats": model.saving.cardFormats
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
                "supportsLiveView": model.liveSupported, "supportsBacklightControl": model.displaySupported,
                "sensorFormats": ["raw", "dng"]
            ]
            if let percent = state.batteryPercent { camera["batteryPercent"] = percent }
            result["camera"] = camera
        }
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
            guard let profile = model.profiles.profiles.first(where: {
                $0.id.uuidString.caseInsensitiveCompare(identifier) == .orderedSame || $0.name == identifier
            }) else { throw ControlError("profile_not_found", "No saved profile matches that name or ID.") }
            await model.applyProfile(profile.id)?.value
            if model.profiles.pending == nil, let notice = model.profileNotice {
                throw ControlError("profile_incomplete", notice)
            }
            return ["profile": ["id": profile.id.uuidString, "name": profile.name],
                    "pendingCamera": model.profiles.pending != nil]
        case .setting(let key, let input):
            guard model.state != nil else { throw ControlError("camera_not_connected", "Connect the camera first.") }
            let value = try settingValue(key, input)
            await model.perform(key, value: value)?.value
            let actual = key == "mode" ? model.state?.mode : model.currentShooting?.values[key]
            guard actual == value else {
                throw ControlError("setting_not_confirmed", model.error ?? "The camera did not report the requested value.")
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
        case .status, .profiles: return [:]
        }
    }

    private func settingValue(_ key: String, _ input: String) throws -> Int {
        if key == "mode" {
            if let mode = model.availableModes.first(where: { String($0.id) == input || $0.name.caseInsensitiveCompare(input) == .orderedSame }) {
                return mode.id
            }
        } else if let value = Int(input) {
            if key == "focus", model.options(key).contains(1), (100...10000).contains(value) { return value }
            if key != "focus", model.options(key).contains(value) { return value }
        }
        throw ControlError("invalid_setting", "That setting or value is unavailable in the current mode. See cameractl status.")
    }
}
