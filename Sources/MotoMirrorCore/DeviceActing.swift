import Foundation

/// Everything the app and the agent can do to a phone *beyond* listing it
/// and mirroring it. Extracted from `DeviceActions` so the companion
/// transport can implement the same surface over the WebSocket instead of
/// adb. The adb implementation is `DeviceActions` itself; the companion
/// implementation is `CompanionDeviceActions`.
///
/// Methods with no companion equivalent (shell, logcat, file push/pull,
/// install, uninstall, rotate) throw `MotoMirrorError.invalidInput` with a
/// message naming the limitation — they never hang and never fake success.
public protocol DeviceActing: Sendable {
    func packages(serial: String, includeSystem: Bool) async throws -> [InstalledApp]
    func foregroundApp(serial: String) async throws -> ForegroundApp?
    func launchApp(serial: String, package: String) async throws -> String
    func stopApp(serial: String, package: String) async throws
    func install(serial: String, apk: String) async throws -> String
    func uninstall(serial: String, package: String) async throws -> String
    func openURL(serial: String, url: String) async throws
    func hierarchy(serial: String) async throws -> UIHierarchy
    func tap(serial: String, x: Int, y: Int) async throws
    func swipe(serial: String, x1: Int, y1: Int, x2: Int, y2: Int, durationMS: Int) async throws
    func inputText(serial: String, text: String) async throws
    func key(serial: String, key: String) async throws
    func push(serial: String, local: String, remote: String) async throws -> String
    func pull(serial: String, remote: String, local: String) async throws -> String
    func listFiles(serial: String, remote: String) async throws -> [String]
    func shell(serial: String, command: String, timeout: TimeInterval) async throws -> ProcessOutput
    func wake(serial: String) async throws
    func sleep(serial: String) async throws
    func rotate(serial: String, rotation: Int) async throws
    func volume(serial: String) async throws -> VolumeInfo
    func setVolume(serial: String, level: Int) async throws
    func logcat(serial: String, lines: Int) async throws -> String
    func waitForApp(serial: String, package: String, timeout: TimeInterval) async throws
}

extension DeviceActions: DeviceActing {}
