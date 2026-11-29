import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class CameraModel: ObservableObject {
    @Published var state: CameraState?
    @Published var connection = "Поиск камеры…"
    @Published var connectionKind = "searching"
    @Published var busy = false
    @Published private(set) var liveEnabled: Bool
    @Published private(set) var backlightOffEnabled: Bool
    @Published private(set) var previewDetailed: Bool
    @Published private(set) var previewFPS: Int
    @Published private(set) var previewNativeSize: Bool
    private let preferences: UserDefaults
    @Published var live = false
    @Published var liveSupported = false
    @Published var liveFrames = 0
    @Published var lastFrameAt: Date?
    @Published var previewLabel = "Нет изображения"
    @Published var cameraMenuActive = false
    @Published private(set) var previewIsLive = false
    @Published var preview: NSImage?
    @Published var lastPhoto: URL?
    @Published var message = "Ищу камеру с CHDK по USB…"
    @Published var error: String?
    @Published var saving: SaveSettings {
        didSet {
            if let data = try? JSONEncoder().encode(saving) { preferences.set(data, forKey: "saveSettings") }
            rememberSettings()
        }
    }
    @Published var folder: URL {
        didSet {
            preferences.set(folder.path, forKey: "photoFolder")
            rememberSettings()
        }
    }
    @Published private(set) var profiles = SettingsProfiles() {
        didSet {
            if let data = try? JSONEncoder().encode(profiles) { preferences.set(data, forKey: "settingsProfiles") }
        }
    }
    @Published private(set) var profileNotice: String?
    private var startupShooting: ShootingSettings?
    private var restoringSettings = false
    private var lastObservedShooting: ShootingSettings?
    private var manualFocus: Int?
    private var manualFocusReadback: Int?
    @Published var flash = 0
    @Published var availableModes: [CaptureMode] = []
    @Published var mode = 1
    @Published var zoom = 0
    @Published var focusProblem: String?
    @Published var focusRange: Int?
    @Published var focusText = "1000"
    @Published var displaySupported = false
    @Published var keepBacklightOff = false
    var focusEditing = false
    private var focusDraftChanged = false
    func editFocus(_ text: String) { focusText = text; focusDraftChanged = true }
    func finishFocusEditing() {
        focusEditing = false
        if focusDraftChanged { focusDraftChanged = false; applyFocus() }
    }
    @Published var events: [String] = []
    private let service: any CameraService
    private var liveTask: Task<Void, Never>?
    private var generation = 0
    private var monitor: Task<Void, Never>?
    private var started = false
    private let reconnectInterval: TimeInterval
    private var nextSearchAt = Date.distantPast
    private var operationRevision = 0
    private var ending = false
    private var manuallyDisconnected = false
    // Poll without toggling busy or restarting Live View. Discard responses
    // overtaken by a user operation, so old state cannot overwrite its result.
    private func pollState() async {
        guard !ending, !busy, state != nil else { return }
        let revision = operationRevision
        do {
            let reply = try await service.execute("poll", value: nil, output: nil)
            guard !ending, !busy, revision == operationRevision else { return }
            update(reply)
        } catch {
            guard !ending, !busy, revision == operationRevision else { return }
            let hadLive = live
            stopLive()
            if hadLive { previewLabel = "Связь прервана • последний кадр" }
            connectionFailed(error, quietly: true)
        }
    }
    func start() {
        guard !started else { return }; started = true
        perform("status", quietly: true)
        monitor = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, !ending else { return }
                if state != nil { await pollState() }
                else if !manuallyDisconnected && !busy && Date() >= nextSearchAt {
                    perform("status", quietly: true)
                }
            }
        }
    }
    func connectionFailed(_ error: Error, quietly: Bool = false) {
        let text = error.localizedDescription
        nextSearchAt = Date().addingTimeInterval(reconnectInterval)
        manualFocus = nil; manualFocusReadback = nil
        state = nil; focusProblem = nil; focusRange = nil; availableModes = []; liveSupported = false; displaySupported = false; keepBacklightOff = false
        connectionKind = text.contains("IXUS_BUSY:") ? "occupied" : (text.contains("IXUS_ABSENT:") ? "absent" : "unavailable")
        connection = connectionKind == "occupied" ? "Камера занята" : (connectionKind == "absent" ? "Камера не найдена" : "Камера недоступна")
        let clean = text.replacingOccurrences(of: "IXUS_BUSY: ", with: "").replacingOccurrences(of: "IXUS_ABSENT: ", with: "").replacingOccurrences(of: "IXUS_CLAIM_DENIED: ", with: "")
        if !quietly { self.error = clean }
        if message != clean { note(clean) }
    }
    func select(_ action: String, value: Int) { perform(action, value: value) }
    func applyFocus() {
        guard let value = Int(focusText), (100...10000).contains(value) else { error = "Введите дистанцию от 100 до 10000 мм."; return }
        perform("focus", value: value)
    }

    @discardableResult
    func setLiveEnabled(_ enabled: Bool) -> Task<Void, Never>? {
        guard !busy, !ending else { return nil }
        liveEnabled = enabled
        preferences.set(enabled, forKey: "liveEnabled")
        rememberSettings()
        if cameraMenuActive { return nil }
        if enabled { return startLive() }
        stopLive()
        return nil
    }
    func setPreviewDetailed(_ enabled: Bool) {
        previewDetailed = enabled
        preferences.set(enabled, forKey: "previewDetailed")
        rememberSettings()
    }
    func setPreviewFPS(_ value: Int) {
        guard [0, 5, 10, 15].contains(value) else { return }
        previewFPS = value
        preferences.set(value, forKey: "previewFPS")
        rememberSettings()
    }
    func setPreviewNativeSize(_ enabled: Bool) {
        previewNativeSize = enabled
        preferences.set(enabled, forKey: "previewNativeSize")
        rememberSettings()
    }
    static func previewWait(fps: Int, elapsed: TimeInterval) -> UInt64 {
        guard fps > 0 else { return 0 }
        return UInt64(max(0, 1 / Double(fps) - elapsed) * 1_000_000_000)
    }
    @discardableResult
    func setBacklightOffEnabled(_ enabled: Bool) -> Task<Void, Never>? {
        guard !busy, !ending else { return nil }
        backlightOffEnabled = enabled
        preferences.set(enabled, forKey: "backlightOffEnabled")
        rememberSettings()
        if state != nil && displaySupported { return perform("display", value: enabled ? 0 : 1) }
        return nil
    }
    init(service: (any CameraService)? = nil, preferences: UserDefaults = .standard, reconnectInterval: TimeInterval = 3) {
        self.preferences = preferences
        self.reconnectInterval = max(0, reconnectInterval)
        liveEnabled = preferences.object(forKey: "liveEnabled") as? Bool ?? true
        backlightOffEnabled = preferences.object(forKey: "backlightOffEnabled") as? Bool ?? true
        previewDetailed = preferences.bool(forKey: "previewDetailed")
        let savedFPS = preferences.object(forKey: "previewFPS") as? Int ?? 10
        previewFPS = [0, 5, 10, 15].contains(savedFPS) ? savedFPS : 10
        previewNativeSize = preferences.bool(forKey: "previewNativeSize")
        self.service = service ?? CHDKCameraService(resources: Bundle.main.resourceURL!)
        saving = preferences.data(forKey: "saveSettings").flatMap { try? JSONDecoder().decode(SaveSettings.self, from: $0) } ?? SaveSettings()
        let saved = preferences.string(forKey: "photoFolder")
        folder = saved.map { URL(fileURLWithPath: $0) } ?? LocalCameraSettings.pictures
        if let data = preferences.data(forKey: "settingsProfiles"),
           let stored = try? JSONDecoder().decode(SettingsProfiles.self, from: data) {
            profiles = stored
        }
        if let startup = profiles.startup {
            startupShooting = startup.shooting
            applyLocalSettings(startup.local)
        }
    }
    func note(_ text: String) {
        message = text
        events.insert(Date().formatted(date: .omitted, time: .standard) + "  " + text, at: 0)
        events = Array(events.prefix(30))
    }
    @discardableResult
    func setCameraMenu(_ visible: Bool) -> Task<Void, Never>? {
        guard cameraMenuActive != visible else { return nil }
        cameraMenuActive = visible
        return Task {
            while busy && !ending { try? await Task.sleep(nanoseconds: 20_000_000) }
            guard !ending, state != nil, cameraMenuActive == visible else { return }
            await perform("screen", value: visible ? 1 : 0)?.value
        }
    }
    func options(_ control: String) -> [Int] { state?.controls?[control] ?? [] }
    @discardableResult
    func focusNow(lock: Bool? = nil, onReply: ((CameraReply) -> Void)? = nil) -> Task<Void, Never>? {
        let shouldLock = (lock ?? (state?.aflock == 1)) && options("focuslock").contains(1)
        focusDraftChanged = false
        focusEditing = false
        if let state = state { focusText = String(state.focus) }
        return perform("focusnow", value: shouldLock ? 1 : 0, onReply: onReply)
    }
    @discardableResult
    func setFocusLocked(_ locked: Bool) -> Task<Void, Never>? {
        if !locked { return perform("autofocus") }
        if state?.focusState == 1 { return perform("focuslock", value: 1) }
        return focusNow(lock: true)
    }
    var selectedMode: CaptureMode {
        availableModes.first { $0.id == mode } ?? CaptureMode(id: mode, name: state?.modeName ?? "AUTO")
    }
    func update(_ reply: CameraReply) {
        if let focused = reply.focusSucceeded {
            focusProblem = focused ? nil : (reply.warning ?? "Не удалось навести резкость.")
        }
        if let modes = reply.modes {
            availableModes = modes.compactMap { key, name in
                guard let id = Int(key), id > 0 else { return nil }
                let item = CaptureMode(id: id, name: name)
                return item.isPhoto ? item : nil
            }.sorted { $0.id < $1.id }
        }
        if let s = reply.state { connectionKind = "connected"; connection = "Камера под управлением приложения"; state = s; flash = s.flash; mode = s.mode; zoom = s.zoom; focusRange = s.focusRange
            if !focusEditing && !focusDraftChanged { focusText = String(s.focus) }
        }
        if let supported = reply.live { liveSupported = supported }
        if let supported = reply.displaySupported { displaySupported = supported }
        if let keepOff = reply.keepBacklightOff { keepBacklightOff = keepOff }
        if let current = reply.state {
            if current.record && (current.aflock != 1 || current.focus != manualFocusReadback) {
                manualFocus = nil
                manualFocusReadback = nil
            }
            if let settings = currentShooting, !restoringSettings, lastObservedShooting != settings {
                lastObservedShooting = settings
                rememberSettings()
            }
        }
    }
    @discardableResult
    func perform(_ action: String, value: Int? = nil, quietly: Bool = false,
                 onReply: ((CameraReply) -> Void)? = nil) -> Task<Void, Never>? {
        guard !ending, !busy else { return nil }
        if action == "status" { manuallyDisconnected = false }
        operationRevision += 1
        var resumeLive = live
        let wasConnected = state != nil
        stopLive(); busy = true
        let resumeGeneration = generation
        return Task {
            var succeeded = false
            defer { busy = false; if succeeded && resumeLive && generation == resumeGeneration { beginLive() } }
            do {
                let connecting = !wasConnected && action == "status"
                let requested = connecting ? (profiles.pending ?? startupShooting ?? (profiles.restoreLatest ? profiles.latest?.shooting : nil)) : nil
                let isReset = requested != nil && profiles.pendingReset == true
                if requested != nil { restoringSettings = true }
                defer { if requested != nil { restoringSettings = false } }
                let reply = try await service.execute(action, value: value, output: nil)
                recordManualFocus(action, value: value, reply: reply)
                update(reply)
                if connecting {
                    if let requested = requested {
                        try await restoreShooting(requested, resetting: isReset)
                    }
                    error = nil
                    // Enter record mode before applying the backlight preference:
                    // Canon may wake the lamp when Live View changes modes.
                    if liveEnabled && liveSupported {
                        update(try await service.execute("live", value: nil, output: nil))
                        resumeLive = true
                    }
                    if cameraMenuActive && liveSupported {
                        update(try await service.execute("screen", value: 1, output: nil))
                        resumeLive = true
                    }
                    if displaySupported && (backlightOffEnabled || requested != nil) {
                        update(try await service.execute("display", value: backlightOffEnabled ? 0 : 1, output: nil))
                    }
                }
                if action == "screen" { resumeLive = value == 1 || liveEnabled }
                succeeded = true
                onReply?(reply)
                if requested != nil {
                    profiles.pending = nil
                    profiles.pendingReset = nil
                    startupShooting = nil
                    restoringSettings = false
                    lastObservedShooting = currentShooting
                    if !isReset { rememberSettings() }
                }
                if quietly && !wasConnected { note("Камера подключена. Готова к работе.") }
                if action == "display" {
                    note(keepBacklightOff ? "Подсветка будет оставаться выключенной; приложение повторяет команду автоматически." : "Удержание подсветки выключенной отключено; команда включения отправлена.")
                } else if action == "key" {
                    note(reply.warning ?? "Команда отправлена камере.")
                } else if action == "focusnow", let problem = focusProblem {
                    note(problem)
                } else if action == "focusnow" {
                    note(state?.aflock == 1 ? "Резкость наведена и зафиксирована." : "Резкость наведена. При съёмке камера сфокусируется снова.")
                } else if action == "focuslock" || action == "focus" {
                    focusProblem = nil
                    note(state?.aflock == 1 ? "Фокус зафиксирован." : "Фиксация фокуса снята.")
                } else if !quietly { note(action == "status" ? "Камера подключена. CHDK \(reply.build?.build_number ?? "") / \(reply.build?.platsub ?? "")." : "Настройка применена; состояние прочитано с камеры.") }
            } catch { connectionFailed(error, quietly: quietly) }
        }
    }

    var localSettings: LocalCameraSettings {
        LocalCameraSettings(saving: saving, folder: folder.path, live: liveEnabled,
                            backlightOff: backlightOffEnabled, detailed: previewDetailed,
                            fps: previewFPS, nativeSize: previewNativeSize)
    }
    var currentShooting: ShootingSettings? {
        ShootingSettings(state: state, manualFocus: manualFocus)
    }
    private func rememberSettings() {
        guard !restoringSettings else { return }
        let snapshot = CameraSettingsSnapshot(local: localSettings,
            shooting: profiles.pending ?? startupShooting ?? currentShooting ?? profiles.latest?.shooting)
        if snapshot != profiles.latest { profiles.latest = snapshot }
    }
    private func applyLocalSettings(_ settings: LocalCameraSettings) {
        let wasRestoring = restoringSettings
        restoringSettings = true
        defer { restoringSettings = wasRestoring }
        var output = settings.saving
        output.counter = saving.counter
        saving = output
        folder = URL(fileURLWithPath: settings.folder, isDirectory: true)
        liveEnabled = settings.live
        backlightOffEnabled = settings.backlightOff
        setPreviewDetailed(settings.detailed)
        setPreviewFPS(settings.fps)
        setPreviewNativeSize(settings.nativeSize)
        preferences.set(liveEnabled, forKey: "liveEnabled")
        preferences.set(backlightOffEnabled, forKey: "backlightOffEnabled")
    }

    var canSaveProfile: Bool { !busy && currentShooting != nil }
    var matchingProfile: CameraSettingsProfile? {
        guard let shooting = currentShooting, !restoringSettings, profiles.pending == nil else { return nil }
        let snapshot = CameraSettingsSnapshot(local: localSettings, shooting: shooting)
        let matches = profiles.profiles.filter { $0.settings == snapshot }
        return matches.first { $0.id == profiles.lastUsed } ?? matches.first
    }
    func setUseLastProfile(_ enabled: Bool) { profiles.useLastProfile = enabled }
    func setRestoreLatest(_ enabled: Bool) {
        profiles.restoreLatest = enabled
        if enabled, currentShooting != nil { rememberSettings() }
    }
    @discardableResult
    func saveProfile(name: String, replacing id: UUID? = nil) -> CameraSettingsProfile? {
        guard canSaveProfile, let shooting = currentShooting else { return nil }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        guard !profiles.profiles.contains(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
            profileNotice = "Профиль с таким именем уже есть."
            return nil
        }
        let snapshot = CameraSettingsSnapshot(local: localSettings, shooting: shooting)
        do { try snapshot.local.saving.validate() }
        catch { profileNotice = error.localizedDescription; return nil }
        let saved: CameraSettingsProfile
        if let id = id {
            guard let index = profiles.profiles.firstIndex(where: { $0.id == id }) else { return nil }
            profiles.profiles[index].settings = snapshot
            profiles.profiles[index].name = name
            saved = profiles.profiles[index]
        } else {
            saved = CameraSettingsProfile(name: name, settings: snapshot)
            profiles.profiles.append(saved)
        }
        profileNotice = nil
        return saved
    }
    func deleteProfile(_ id: UUID) {
        profiles.profiles.removeAll { $0.id == id }
        if profiles.lastUsed == id { profiles.lastUsed = nil }
    }
    @discardableResult
    func applyProfile(_ id: UUID) -> Task<Void, Never>? {
        guard !busy, !ending, let profile = profiles.profiles.first(where: { $0.id == id }),
              let shooting = profile.settings.shooting else { return nil }
        profiles.lastUsed = id
        applyLocalSettings(profile.settings.local)
        return queueShooting(shooting, resetting: false)
    }
    @discardableResult
    func resetSettings() -> Task<Void, Never>? {
        guard !busy, !ending else { return nil }
        profiles.useLastProfile = false
        profiles.restoreLatest = false
        profiles.latest = nil
        applyLocalSettings(.defaults)
        return queueShooting(.defaults, resetting: true)
    }

    @discardableResult
    private func queueShooting(_ requested: ShootingSettings, resetting: Bool) -> Task<Void, Never>? {
        startupShooting = nil
        profiles.pending = requested
        profiles.pendingReset = resetting
        profileNotice = nil
        if !resetting { rememberSettings() }
        guard state != nil else {
            profileNotice = "Параметры съёмки будут применены при подключении камеры."
            return nil
        }
        operationRevision += 1
        stopLive()
        restoringSettings = true
        busy = true
        return Task {
            var resumeLive = false
            defer {
                restoringSettings = false
                busy = false
                if resumeLive { beginLive() }
            }
            do {
                try await restoreShooting(requested, resetting: resetting)
                if displaySupported {
                    update(try await service.execute("display", value: backlightOffEnabled ? 0 : 1, output: nil))
                }
                profiles.pending = nil
                profiles.pendingReset = nil
                restoringSettings = false
                lastObservedShooting = currentShooting
                if !resetting { rememberSettings() }
                resumeLive = liveEnabled && liveSupported
            } catch {
                profileNotice = "Параметры съёмки ожидают подключения камеры."
                connectionFailed(error)
            }
        }
    }

    private func recordManualFocus(_ action: String, value: Int?, reply: CameraReply) {
        guard let state = reply.state else { return }
        if action == "focus", state.aflock == 1, state.focus > 0 {
            manualFocus = value
            manualFocusReadback = state.focus
        } else if action == "focusnow" || action == "autofocus" {
            manualFocus = nil
            manualFocusReadback = nil
        }
    }

    private func restoreShooting(_ requested: ShootingSettings, resetting: Bool) async throws {
        profileNotice = nil
        if state?.record != true { update(try await service.execute("record", value: nil, output: nil)) }
        var failed: [String] = []
        if resetting, state?.aflock == 1 {
            if !(try await restoreControl("autofocus", value: nil)) { failed.append("focuslock") }
        }
        if state?.modeName != requested.mode,
           let mode = availableModes.first(where: { $0.name == requested.mode }) {
            _ = try await restoreControl("mode", value: mode.id)
        }
        if state?.modeName != requested.mode {
            profileNotice = "Не удалось применить: режим съёмки. Остальные параметры не изменены."
            return
        }
        for action in ShootingSettings.controls {
            guard let value = requested.values[action] else { continue }
            let replaceManualLock = action == "focuslock" && value == 1
                && requested.values["focus"] == nil && manualFocus != nil
            guard currentShooting?.values[action] != value || replaceManualLock else { continue }
            let allowed = action == "focus" ? options(action).contains(1) && (100...10000).contains(value)
                                            : options(action).contains(value)
            guard allowed else { continue }
            if action == "focuslock", requested.values["focus"] != nil { continue }
            let command = action == "focuslock" && value == 1 ? "focusnow" : action
            _ = try await restoreControl(command, value: value)
            if state?.modeName != requested.mode { break }
        }
        if requested.values["focus"] == nil, manualFocus != nil { failed.append("focus") }
        for action in ShootingSettings.controls where requested.values[action] != nil {
            if currentShooting?.values[action] != requested.values[action], !failed.contains(action) {
                failed.append(action)
            }
        }
        if state?.modeName != requested.mode { failed.insert("mode", at: 0) }
        if !failed.isEmpty {
            profileNotice = "Не удалось применить: " + failed.map(ShootingSettings.title).joined(separator: ", ") + "."
        }
    }
    private func restoreControl(_ action: String, value: Int?) async throws -> Bool {
        do {
            let reply = try await service.execute(action, value: value, output: nil)
            recordManualFocus(action, value: value, reply: reply)
            update(reply)
            return reply.state != nil
        } catch {
            // A rejected command can close the Lua USB session. Refresh once before
            // using another control so the interface reports confirmed camera values.
            let reply = try await service.execute("status", value: nil, output: nil)
            guard reply.state != nil else { throw error }
            update(reply)
            return false
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.prompt = "Сохранять сюда"
        if panel.runModal() == .OK, let url = panel.url {
            folder = url
        }
    }
    func setSaveDestination(_ value: Int) {
        saving.destination = value
        if value != 2 && saving.cardPolicy == "none" { saving.cameraRetention = "all" }
    }
    func setSensorKind(_ kind: String) {
        let old = saving.sensorKind
        let outputs = saving.macFormats
        let selectedCard = saving.selectedCameraFormats
        saving.sensorMode = kind
        saving.selectedMacFormats = outputs.filter { !["raw", "dng"].contains($0) } + (kind != "none" ? [kind] : [])
        if let card = selectedCard {
            saving.selectedCameraFormats = card.filter { !["raw", "dng"].contains($0) } + (kind != "none" && card.contains(old) ? [kind] : [])
        }
    }
    func setMacFormat(_ format: String, enabled: Bool) {
        var outputs = saving.macFormats.filter { $0 != format }
        if enabled { outputs.append(format) }
        saving.selectedMacFormats = outputs
    }
    func setCardFormat(_ format: String, enabled: Bool) {
        var outputs = saving.cardFormats.filter { $0 != format }
        if enabled { outputs.append(format) }
        saving.selectedCameraFormats = outputs
    }
    var saveExample: String {
        if saving.destination == 1 { return "На камере: " + saving.cardFormats.map { $0.uppercased() }.joined(separator: ", ") }
        do {
            try saving.validate()
            let date = Date()
            let name = try saving.basename(original: "IMG_6202.JPG", date: date)
            return saving.macFormats.map { format in
                saving.directory(folder: folder, date: date).appendingPathComponent(name + "." + (format == "jpeg" ? "jpg" : format)).path
            }.joined(separator: "\n")
        } catch { return error.localizedDescription }
    }
    func openSaveFolder() { NSWorkspace.shared.open(folder) }
    func capture(completion: ((Result<CameraCaptureOutcome, ControlError>) -> Void)? = nil) {
        guard !ending, !busy, state != nil, selectedMode.isPhoto else {
            completion?(.failure(ControlError("not_ready", "The camera is not ready to take a photo.")))
            return
        }
        let settings = saving
        do { try settings.validate() } catch {
            self.error = error.localizedDescription
            completion?(.failure(ControlError("invalid_settings", error.localizedDescription)))
            return
        }
        self.error = nil
        let selectedFolder = folder
        let date = Date()
        operationRevision += 1
        let resumeLive = live
        stopLive(); busy = true
        let resumeGeneration = generation
        Task {
            var canResume = true
            var staging: URL?
            var shotRequested = false
            defer {
                busy = false
                if canResume && resumeLive && generation == resumeGeneration { beginLive() }
            }
            do {
                if settings.destination != 1 {
                    let directory = settings.directory(folder: selectedFolder, date: date)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let path = directory.appendingPathComponent(".ixus-" + UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
                    staging = path
                }
                note("Снимаю…")
                shotRequested = true
                let reply: CameraReply
                do { reply = try await service.execute("take", value: settings.captureCode, output: staging) }
                catch { canResume = false; connectionFailed(error); throw error }
                if reply.captureFailed == true {
                    shotRequested = reply.shotRequested ?? true
                    throw CameraFailure(message: reply.captureError ?? "Не удалось сохранить снимок")
                }
                update(reply)
                saving.counter += 1
                var savedPaths: [URL] = []
                if settings.destination == 1 {
                    lastPhoto = nil
                } else {
                    guard let staging = staging, let files = reply.capturedFiles, !files.isEmpty else { throw CameraFailure(message: "Нет списка скачанных файлов") }
                    let saved = try await Task.detached {
                        try CaptureFiles.save(staging: staging, files: files, settings: settings, folder: selectedFolder, date: date)
                    }.value
                    savedPaths = saved.files
                    lastPhoto = saved.files.first
                    if let url = saved.preview, let image = NSImage(contentsOf: url) {
                        previewIsLive = false; preview = image; previewLabel = "Последний снимок"
                    }
                }
                if settings.needsCameraCleanup {
                    do {
                        let result = try await service.execute("finishcapture", value: nil, output: nil)
                        if result.deleted != true { self.error = result.warning ?? "Сохранение выполнено, но удаление лишних файлов с камеры не подтверждено." }
                    } catch {
                        canResume = false; connectionFailed(error)
                        self.error = "Сохранение выполнено. Удаление лишних файлов с камеры не подтверждено: " + error.localizedDescription
                    }
                }
                if let staging = staging { try? FileManager.default.removeItem(at: staging) }
                let local = savedPaths.isEmpty ? "" : "На Mac: " + savedPaths.map { $0.path }.joined(separator: ", ") + ". "
                let card = settings.cardFormats.isEmpty ? "На карте файлы снимка не оставляются." : "На карте: " + settings.cardFormats.map { $0.uppercased() }.joined(separator: ", ")
                note(local + (self.error == nil ? card : self.error!))
                completion?(.success(CameraCaptureOutcome(files: savedPaths.map(\.path),
                    cardFormats: settings.cardFormats, warning: self.error)))
            } catch {
                let recovery = staging.map { " Загруженные файлы, если они есть: " + $0.path } ?? ""
                let warning = shotRequested ? " Снимок мог быть сделан; перед повтором проверьте карту. Оригиналы автоматически не удалялись." : " Съёмка не запускалась."
                self.error = error.localizedDescription + warning + recovery
                note(self.error!)
                completion?(.failure(ControlError(shotRequested ? "capture_uncertain" : "capture_failed", self.error!)))
            }
        }
    }
    func stopLive() {
        generation += 1; live = false; liveTask?.cancel(); liveTask = nil
        if lastFrameAt != nil { previewLabel = "Live View остановлен • последний кадр" }
    }
    @discardableResult
    func startLive() -> Task<Void, Never>? {
        guard !ending, !busy, state != nil, liveSupported else { return nil }
        operationRevision += 1
        stopLive(); busy = true
        let startGeneration = generation
        return Task {
            do {
                let reply = try await service.execute("live", value: nil, output: nil)
                busy = false
                guard generation == startGeneration else { return }
                update(reply); liveFrames = 0; lastFrameAt = nil
                note("Live View включён. Настройки доступны; кадры и команды выполняются по очереди.")
                beginLive()
            } catch {
                busy = false; connectionFailed(error)
                note("Не удалось включить Live View: " + error.localizedDescription)
            }
        }
    }
    func exportLiveFrame(to output: URL, quality: CameraCommand.PreviewQuality) async throws -> [String: Any] {
        guard !ending, !busy else {
            throw ControlError("busy", "Finish the current camera operation.")
        }
        guard live, state?.record == true else {
            throw ControlError("preview_unavailable", "Connect the camera and start Live View in the app.")
        }
        let frameFile = FileManager.default.temporaryDirectory.appendingPathComponent("camera-preview-\(UUID().uuidString).ppm")
        let overlayFile = frameFile.appendingPathExtension("rgba")
        let includeMenu = cameraMenuActive
        let current = generation
        operationRevision += 1
        busy = true
        defer {
            busy = false
            try? FileManager.default.removeItem(at: frameFile)
            try? FileManager.default.removeItem(at: overlayFile)
        }

        let reply: CameraReply
        do {
            reply = try await service.execute("frame", value: quality.viewportDecoding, output: frameFile)
        } catch {
            if current == generation {
                stopLive()
                connectionFailed(error, quietly: true)
            }
            throw ControlError("preview_unavailable", "Could not read a fresh Live View frame. \(error.localizedDescription)")
        }
        let receivedAt = Date()
        guard current == generation, live, state?.record == true, includeMenu == cameraMenuActive, reply.file == frameFile.path,
              let data = try? Data(contentsOf: frameFile), let image = try? Self.decodePPMImage(data) else {
            throw ControlError("preview_unavailable", "The camera did not provide a valid fresh Live View frame.")
        }

        // Match the app's 4:3 display aspect while preserving every decoded column.
        let height = (image.width * 3 + 2) / 4
        guard let context = CGContext(data: nil, width: image.width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ControlError("preview_output_failed", "Could not allocate the square-pixel Live View image.")
        }
        context.interpolationQuality = .high
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: height)
        context.draw(image, in: bounds)
        if includeMenu {
            guard reply.overlay == overlayFile.path, let data = try? Data(contentsOf: overlayFile),
                  let overlay = try? Self.decodeOverlayImage(data) else {
                throw ControlError("preview_unavailable", "The camera did not provide a fresh Canon screen overlay.")
            }
            context.draw(overlay, in: bounds)
        }
        guard let exportImage = context.makeImage() else {
            throw ControlError("preview_output_failed", "Could not scale the Live View image to 4:3.")
        }

        let jpeg = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ControlError("preview_output_failed", "Could not create a JPEG encoder.")
        }
        CGImageDestinationAddImage(encoder, exportImage, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(encoder) else {
            throw ControlError("preview_output_failed", "Could not encode the Live View frame as JPEG.")
        }
        do {
            try (jpeg as Data).write(to: output, options: .atomic)
        } catch {
            throw ControlError("preview_output_failed", error.localizedDescription)
        }
        let timestamp = ISO8601DateFormatter()
        timestamp.formatOptions.insert(.withFractionalSeconds)
        return ["path": output.path, "width": exportImage.width, "height": exportImage.height,
                "receivedAt": timestamp.string(from: receivedAt), "cameraMenuIncluded": includeMenu]
    }

    private func beginLive() {
        guard !ending, !busy, state != nil else { return }
        stopLive(); live = true; previewLabel = "Live View • ожидание кадра"
        let current = generation
        liveTask = Task {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("ixus-live-" + UUID().uuidString + ".ppm")
            defer {
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + ".rgba"))
            }
            while !Task.isCancelled && current == generation {
                do {
                    let frameStarted = ProcessInfo.processInfo.systemUptime
                    let reply = try await service.execute("frame", value: previewDetailed ? 1 : 0, output: url)
                    var image = try Self.decodePPM(Data(contentsOf: url))
                    if cameraMenuActive, let overlayPath = reply.overlay {
                        let overlay = try Self.decodeOverlay(Data(contentsOf: URL(fileURLWithPath: overlayPath)))
                        let composite = NSImage(size: image.size)
                        composite.lockFocus()
                        image.draw(in: NSRect(origin: .zero, size: image.size))
                        overlay.draw(in: NSRect(origin: .zero, size: image.size), from: .zero, operation: .sourceOver, fraction: 1)
                        composite.unlockFocus()
                        image = composite
                    }
                    // Full decoding retains more horizontal samples with non-square pixels.
                    // Keep the camera's 4:3 display proportions in either quality mode.
                    image.size = NSSize(width: image.size.height * 4 / 3, height: image.size.height)
                    guard !Task.isCancelled, current == generation else { return }
                    previewIsLive = true; preview = image; liveFrames += 1; lastFrameAt = Date()
                    previewLabel = "Live View"
                    let delay = Self.previewWait(fps: previewFPS, elapsed: ProcessInfo.processInfo.systemUptime - frameStarted)
                    if delay > 0 { try await Task.sleep(nanoseconds: delay) }
                    else { await Task.yield() }
                } catch is CancellationError { return }
                catch {
                    guard current == generation else { return }
                    live = false; previewLabel = "Связь прервана • последний кадр"
                    connectionFailed(error, quietly: true)
                    note("Live View остановлен. Показан последний кадр. " + error.localizedDescription)
                    return
                }
            }
        }
    }
    @discardableResult
    func disconnect() -> Task<Void, Never>? {
        guard !busy, !ending else { return nil }
        manuallyDisconnected = true
        operationRevision += 1
        stopLive()
        busy = true
        return Task {
            defer { busy = false }
            do {
                _ = try await service.execute("disconnect", value: nil, output: nil)
                manualFocus = nil; manualFocusReadback = nil
                state = nil; availableModes = []; focusProblem = nil; focusRange = nil
                liveSupported = false; displaySupported = false; keepBacklightOff = false
                cameraMenuActive = false
                connectionKind = "disconnected"; connection = "Камера отключена"
                error = nil
                note("Камера отключена. Для подключения нажмите «Подключить».")
            } catch { connectionFailed(error) }
        }
    }
    func shutdown() async { ending = true; operationRevision += 1; monitor?.cancel(); monitor = nil; stopLive(); await service.shutdown() }
    static func decodeOverlay(_ data: Data) throws -> NSImage {
        let image = try decodeOverlayImage(data)
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
    private static func decodeOverlayImage(_ data: Data) throws -> CGImage {
        guard let first = data.firstIndex(of: 10), let second = data[data.index(after: first)...].firstIndex(of: 10),
              String(data: data[..<first], encoding: .ascii) == "RGBA",
              let dimensions = String(data: data[data.index(after: first)..<second], encoding: .ascii) else { throw CameraFailure(message: "Некорректный экран камеры") }
        let numbers = dimensions.split(separator: " ").compactMap { Int($0) }
        let payload = Data(data[data.index(after: second)...])
        guard numbers.count == 2, numbers[0] > 0, numbers[1] > 0, numbers[0] <= 4096, numbers[1] <= 4096,
              payload.count == numbers[0] * numbers[1] * 4,
              let provider = CGDataProvider(data: payload as CFData),
              let cg = CGImage(width: numbers[0], height: numbers[1], bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: numbers[0] * 4,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw CameraFailure(message: "Некорректный экран камеры") }
        return cg
    }
    // CHDKPTP produces a P6 RGB image. Display it at the camera LCD's 4:3 aspect.
    static func decodePPM(_ data: Data) throws -> NSImage {
        let cg = try decodePPMImage(data)
        return NSImage(cgImage: cg, size: NSSize(width: cg.height * 4 / 3, height: cg.height))
    }

    private static func decodePPMImage(_ data: Data) throws -> CGImage {
        let bytes = [UInt8](data); var index = 0
        func token() -> String {
            while index < bytes.count && [9,10,13,32].contains(bytes[index]) { index += 1 }
            let start = index
            while index < bytes.count && ![9,10,13,32].contains(bytes[index]) { index += 1 }
            return String(bytes: bytes[start..<index], encoding: .ascii) ?? ""
        }
        guard token() == "P6", let width = Int(token()), let height = Int(token()), token() == "255", width > 0, height > 0, width <= 4096, height <= 4096, index < bytes.count else { throw CameraFailure(message: "Некорректный кадр Live View") }
        index += 1
        guard bytes.count - index == width * height * 3,
            let provider = CGDataProvider(data: Data(bytes[index...]) as CFData),
            let cg = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: width * 3, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { throw CameraFailure(message: "Не удалось декодировать Live View") }
        return cg
    }
}
