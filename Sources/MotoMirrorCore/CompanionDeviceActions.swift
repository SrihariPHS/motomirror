import Foundation

/// `DeviceActing` over the companion protocol. Every method maps to one
/// `motomirror-companion/1` message; methods with no companion equivalent
/// throw `MotoMirrorError.invalidInput` naming the limitation.
///
/// The companion app cannot run shell commands, read logcat, move files, or
/// install/uninstall APKs — those need adb. `stop_app` is also unsupported
/// by the protocol (v1). Everything else is a real round-trip to the phone.
public actor CompanionDeviceActions: DeviceActing {
    private let client: CompanionClient

    /// The phone's screen, for coordinate scaling. Set from the latest
    /// `device_info` when known; defaults to 1080x2400 when unknown.
    private var screen: ScreenInfo?

    public init(client: CompanionClient) {
        self.client = client
    }

    public func setScreen(_ screen: ScreenInfo?) {
        self.screen = screen
    }

    // MARK: - Apps

    public func packages(serial: String, includeSystem: Bool) async throws -> [InstalledApp] {
        let session = try await client.session(forSerial: serial)
        let id = UUID().uuidString
        let result = try await session.request(
            CompanionAppsListRequest(id: id, includeSystem: includeSystem),
            id: id,
            as: CompanionAppsListResult.self
        )
        return try result.requireOK()
    }

    public func foregroundApp(serial: String) async throws -> ForegroundApp? {
        let session = try await client.session(forSerial: serial)
        let id = UUID().uuidString
        let result = try await session.request(
            CompanionIDRequest(type: "apps_current", id: id),
            id: id,
            as: CompanionAppsCurrentResult.self
        )
        return try result.requireOK()
    }

    public func launchApp(serial: String, package: String) async throws -> String {
        let session = try await client.session(forSerial: serial)
        let id = UUID().uuidString
        let result = try await session.request(
            CompanionLaunchAppRequest(id: id, package: package),
            id: id,
            as: CompanionLaunchAppResult.self
        )
        let component = try result.requireOK()
        return component.isEmpty ? package : component
    }

    public func stopApp(serial: String, package: String) async throws {
        throw CompanionError(
            code: .unsupported,
            message: "Companion mode cannot force-stop \(package). "
                + "The companion protocol has no stop_app support (v1); use adb instead."
        ).asMotoMirrorError
    }

    public func install(serial: String, apk: String) async throws -> String {
        throw CompanionError(
            code: .unsupported,
            message: "Companion mode cannot install APKs. Installing needs adb."
        ).asMotoMirrorError
    }

    public func uninstall(serial: String, package: String) async throws -> String {
        throw CompanionError(
            code: .unsupported,
            message: "Companion mode cannot uninstall \(package). Uninstalling needs adb."
        ).asMotoMirrorError
    }

    public func openURL(serial: String, url: String) async throws {
        // The companion protocol has no open-url message in v1; launching
        // the browser with a URL is the closest equivalent, but it would
        // be a silent behaviour change. Fail clearly instead.
        throw CompanionError(
            code: .unsupported,
            message: "Companion mode cannot open URLs. Opening a URL needs adb."
        ).asMotoMirrorError
    }

    // MARK: - UI

    public func hierarchy(serial: String) async throws -> UIHierarchy {
        let session = try await client.session(forSerial: serial)
        let id = UUID().uuidString
        let result = try await session.request(
            CompanionIDRequest(type: "ui_dump", id: id),
            id: id,
            as: CompanionUIDumpResult.self
        )
        return try result.requireOK()
    }

    public func tap(serial: String, x: Int, y: Int) async throws {
        let id = UUID().uuidString
        try await input(serial: serial, request: CompanionInputTapRequest(id: id, x: x, y: y), id: id)
    }

    public func swipe(
        serial: String, x1: Int, y1: Int, x2: Int, y2: Int, durationMS: Int
    ) async throws {
        let id = UUID().uuidString
        try await input(serial: serial, request: CompanionInputSwipeRequest(
            id: id, x1: x1, y1: y1, x2: x2, y2: y2, durationMs: durationMS
        ), id: id)
    }

    public func inputText(serial: String, text: String) async throws {
        guard !text.isEmpty, text.count <= 2_000,
              !text.contains(where: { $0.isNewline || $0.asciiValue == 0 })
        else {
            throw MotoMirrorError.invalidInput("Text is empty, too long, or contains a newline.")
        }
        let id = UUID().uuidString
        try await input(serial: serial, request: CompanionInputTextRequest(id: id, text: text), id: id)
    }

    public func key(serial: String, key: String) async throws {
        // `CompanionClient.sendKey` maps the adb key name to the
        // companion's six-key set and throws a clear error otherwise.
        try await client.sendKey(key, to: serial)
    }

    // MARK: - Files and shell (no companion equivalent)

    public func push(serial: String, local: String, remote: String) async throws -> String {
        throw CompanionError(
            code: .unsupported,
            message: "Companion mode cannot push files to the phone. File transfer needs adb."
        ).asMotoMirrorError
    }

    public func pull(serial: String, remote: String, local: String) async throws -> String {
        throw CompanionError(
            code: .unsupported,
            message: "Companion mode cannot pull files from the phone. File transfer needs adb."
        ).asMotoMirrorError
    }

    public func listFiles(serial: String, remote: String) async throws -> [String] {
        throw CompanionError(
            code: .unsupported,
            message: "Companion mode cannot list files on the phone. File listing needs adb."
        ).asMotoMirrorError
    }

    public func shell(
        serial: String, command: String, timeout: TimeInterval = 30
    ) async throws -> ProcessOutput {
        throw CompanionError(
            code: .unsupported,
            message: "Companion mode cannot run shell commands. Shell access needs adb."
        ).asMotoMirrorError
    }

    // MARK: - Device state

    public func wake(serial: String) async throws {
        try await setScreen(serial: serial, off: false)
    }

    public func sleep(serial: String) async throws {
        try await setScreen(serial: serial, off: true)
    }

    public func rotate(serial: String, rotation: Int) async throws {
        guard (0...3).contains(rotation) else {
            throw MotoMirrorError.invalidInput("Rotation must be 0, 1, 2, or 3.")
        }
        // Rotation rides on the `screen` message (the phone applies it
        // after waking). It only works when the companion app holds the
        // WRITE_SETTINGS grant; otherwise the phone replies `unsupported`
        // and the error surfaces as-is.
        let session = try await client.session(forSerial: serial)
        let id = UUID().uuidString
        let request = CompanionScreenRequest(id: id, action: "wake", rotation: rotation)
        try await session.requestOK(request, id: id)
    }

    public func volume(serial: String) async throws -> VolumeInfo {
        let session = try await client.session(forSerial: serial)
        let id = UUID().uuidString
        let result = try await session.request(
            CompanionVolumeRequest(id: id, action: "get"),
            id: id,
            as: CompanionVolumeResult.self
        )
        try result.requireOK()
        guard let level = result.level, let max = result.max else {
            throw MotoMirrorError.parseFailure("The phone returned no volume info.")
        }
        return VolumeInfo(level: level, max: max)
    }

    public func setVolume(serial: String, level: Int) async throws {
        let session = try await client.session(forSerial: serial)
        let id = UUID().uuidString
        let request = CompanionVolumeRequest(id: id, action: "set", level: level)
        try await session.requestOK(request, id: id)
    }

    public func logcat(serial: String, lines: Int) async throws -> String {
        throw CompanionError(
            code: .unsupported,
            message: "Companion mode cannot read logcat. Logcat needs adb."
        ).asMotoMirrorError
    }

    public func waitForApp(serial: String, package: String, timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(max(1, timeout))
        while Date() < deadline {
            if let current = try? await foregroundApp(serial: serial),
               current.package == package {
                return
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        throw MotoMirrorError.timeout(executable: "wait-for app \(package)")
    }

    // MARK: - Helpers

    private func input<T: Encodable>(serial: String, request: T, id: String) async throws {
        let session = try await client.session(forSerial: serial)
        try await session.requestOK(request, id: id)
    }

    private func setScreen(serial: String, off: Bool) async throws {
        let session = try await client.session(forSerial: serial)
        let id = UUID().uuidString
        let request = CompanionScreenRequest(id: id, action: off ? "sleep" : "wake")
        try await session.requestOK(request, id: id)
    }
}
