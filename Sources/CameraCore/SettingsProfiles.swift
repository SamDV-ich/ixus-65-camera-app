import Foundation

struct ShootingSettings: Codable, Equatable {
    static let controls = ["zoom", "flash", "iso", "wb", "ev", "metering", "focusrange", "focuslock", "focus"]
    static let defaults = Self(mode: "AUTO", values: ["zoom": 0, "flash": 0, "iso": 0, "focusrange": 0])

    var mode: String
    var values: [String: Int]

    init(mode: String, values: [String: Int]) {
        self.mode = mode
        self.values = values
    }

    init?(state: CameraState?, manualFocus: Int?) {
        guard let state = state, state.record, state.mode > 0 else { return nil }
        var values: [String: Int] = [:]
        for action in Self.controls where !(state.controls?[action] ?? []).isEmpty {
            let value: Int?
            switch action {
            case "flash": value = state.flash
            case "zoom": value = state.zoom
            case "focusrange": value = state.focusRange
            case "focuslock": value = state.aflock
            case "focus": value = state.aflock == 1 ? manualFocus : nil
            default: value = state.settings?[action]
            }
            values[action] = value
        }
        self.init(mode: state.modeName, values: values)
    }

    static func title(_ action: String) -> String {
        switch action {
        case "zoom": return "Зум"
        case "flash": return "Вспышка"
        case "iso": return "ISO"
        case "wb": return "Баланс белого"
        case "ev": return "Экспокоррекция"
        case "metering": return "Замер"
        case "focusrange": return "Диапазон фокуса"
        case "focuslock": return "Фиксация фокуса"
        case "focus": return "Ручная дистанция"
        default: return "Режим съёмки"
        }
    }
}

struct LocalCameraSettings: Codable, Equatable {
    var saving: SaveSettings
    var folder: String
    var live: Bool
    var backlightOff: Bool
    var detailed: Bool
    var fps: Int
    var nativeSize: Bool

    static var defaults: Self {
        Self(saving: SaveSettings(), folder: pictures.path, live: true, backlightOff: true,
             detailed: false, fps: 10, nativeSize: false)
    }

    static var pictures: URL {
        FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures")
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        let a = lhs.saving
        let b = rhs.saving
        return lhs.folder == rhs.folder && lhs.live == rhs.live && lhs.backlightOff == rhs.backlightOff
            && lhs.detailed == rhs.detailed && lhs.fps == rhs.fps && lhs.nativeSize == rhs.nativeSize
            && a.destination == b.destination && a.sensorKind == b.sensorKind
            && a.macFormats.sorted() == b.macFormats.sorted() && a.cardPolicy == b.cardPolicy
            && a.cardFormats.sorted() == b.cardFormats.sorted() && a.quality == b.quality
            && a.resolution == b.resolution && a.naming == b.naming && a.template == b.template
            && a.grouping == b.grouping
    }
}

struct CameraSettingsSnapshot: Codable, Equatable {
    var local: LocalCameraSettings
    var shooting: ShootingSettings?
}

struct CameraSettingsProfile: Codable, Identifiable {
    var id = UUID()
    var name: String
    var settings: CameraSettingsSnapshot
}

struct SettingsProfiles: Codable {
    var profiles: [CameraSettingsProfile] = []
    var latest: CameraSettingsSnapshot?
    var lastUsed: UUID?
    var useLastProfile = false
    var restoreLatest = false
    var pending: ShootingSettings?
    var pendingReset: Bool?

    var startup: CameraSettingsSnapshot? {
        if restoreLatest, let latest = latest { return latest }
        if useLastProfile { return profiles.first { $0.id == lastUsed }?.settings }
        return nil
    }
}
