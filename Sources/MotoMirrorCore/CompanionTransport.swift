import Foundation

/// Which transport the Mac uses to reach the phone.
///
/// - `auto`: try adb/scrcpy first, fall back to the companion app when a
///   companion device is known (and vice versa — both device lists merge).
/// - `adb`: the original behaviour — adb + scrcpy only.
/// - `companion`: the companion app only — no adb, no scrcpy, no wireless
///   debugging toggle on the phone.
///
/// Persisted as `MMDefaults.transport` (`"MotoMirror.transport"`); the CLI
/// reads the same values from `--transport` / `MOTOMIRROR_TRANSPORT`.
public enum CompanionTransportMode: String, Codable, Sendable, CaseIterable {
    case auto
    case adb
    case companion

    public init(rawValueLoose value: String?) {
        switch value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "adb": self = .adb
        case "companion": self = .companion
        default: self = .auto
        }
    }

    /// Whether the adb/scrcpy toolchain is used in this mode.
    public var usesADB: Bool {
        switch self {
        case .auto, .adb: return true
        case .companion: return false
        }
    }

    /// Whether companion devices are listed in this mode.
    public var usesCompanion: Bool {
        switch self {
        case .auto, .companion: return true
        case .adb: return false
        }
    }

    public var label: String {
        switch self {
        case .auto: return "Auto"
        case .adb: return "ADB + scrcpy"
        case .companion: return "Companion app"
        }
    }
}
