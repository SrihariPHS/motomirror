import Foundation

/// Wire protocol `motomirror-companion/1`.
///
/// Frozen contract — see `docs/COMPANION-PROTOCOL.md`. One WebSocket per
/// session, `ws://<host>:17431/mirror`. Text frames are one JSON control
/// message; binary frames are a 1-byte kind + payload. This file is pure
/// Foundation (no AppKit, no Network, no VideoToolbox) so the framing and
/// message codecs are unit-testable on any platform.
public enum CompanionProtocol {
    public static let version = 1
    public static let defaultPort = 17431
    public static let serviceType = "_motomirror._tcp"
    public static let mirrorPath = "/mirror"
    public static let clientIdentifier = "motomirror-mac/1.0"
    public static let maxTextFrameBytes = 64 * 1024
    public static let maxBinaryFrameBytes = 4 * 1024 * 1024
    public static let serialPrefix = "companion:"
    public static let heartbeatIntervalSeconds: TimeInterval = 15
    public static let idleTimeoutSeconds: TimeInterval = 120

    public static func serial(forDeviceID deviceID: String) -> String {
        "\(serialPrefix)\(deviceID)"
    }

    public static func deviceID(fromSerial serial: String) -> String? {
        guard serial.hasPrefix(serialPrefix) else { return nil }
        let id = String(serial.dropFirst(serialPrefix.count))
        return id.isEmpty ? nil : id
    }

    public static func isCompanionSerial(_ serial: String) -> Bool {
        serial.hasPrefix(serialPrefix)
    }
}

/// Short machine error codes from `docs/COMPANION-PROTOCOL.md` §2.
public enum CompanionErrorCode: String, Codable, Equatable, Sendable {
    case notPaired = "not_paired"
    case notAuthorized = "not_authorized"
    case captureDenied = "capture_denied"
    case badInput = "bad_input"
    case unsupported
    case busy
    case unknown

    public init(raw: String?) {
        guard let raw else { self = .unknown; return }
        self = CompanionErrorCode(rawValue: raw) ?? .unknown
    }
}

/// An error reply from the phone, or a local protocol failure.
public struct CompanionError: Error, LocalizedError, Equatable, Sendable {
    public let code: CompanionErrorCode
    public let message: String

    public init(code: CompanionErrorCode, message: String) {
        self.code = code
        self.message = message
    }

    public init(code: String?, message: String?) {
        self.code = CompanionErrorCode(raw: code)
        self.message = (message?.isEmpty == false) ? message! : "The phone reported an error."
    }

    public var errorDescription: String? { message }

    /// Surfaces a protocol error as a `MotoMirrorError` so companion
    /// failures read the same as adb failures in the app and CLI.
    public var asMotoMirrorError: MotoMirrorError {
        .invalidInput(message)
    }
}

// MARK: - Device info

public struct CompanionScreenInfo: Codable, Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var density: Int?

    public init(width: Int, height: Int, density: Int? = nil) {
        self.width = width
        self.height = height
        self.density = density
    }
}

public struct CompanionBatteryInfo: Codable, Equatable, Sendable {
    public var level: Int?
    public var status: String?
    public var temperatureCelsius: Double?

    public init(level: Int? = nil, status: String? = nil, temperatureCelsius: Double? = nil) {
        self.level = level
        self.status = status
        self.temperatureCelsius = temperatureCelsius
    }
}

public struct CompanionStorageInfo: Codable, Equatable, Sendable {
    public var totalBytes: Int64
    public var availableBytes: Int64

    public init(totalBytes: Int64, availableBytes: Int64) {
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
    }
}

/// The `device` object in `hello_result`. Same fields as `DeviceDetails`
/// (`Models.swift`) so `CompanionClient.details(for:)` is a direct mapping.
public struct CompanionDeviceInfo: Codable, Equatable, Sendable {
    public var id: String
    public var model: String?
    public var manufacturer: String?
    public var androidVersion: String?
    public var sdk: String?
    public var abi: String?
    public var screen: CompanionScreenInfo?
    public var battery: CompanionBatteryInfo?
    public var storage: CompanionStorageInfo?

    public init(
        id: String,
        model: String? = nil,
        manufacturer: String? = nil,
        androidVersion: String? = nil,
        sdk: String? = nil,
        abi: String? = nil,
        screen: CompanionScreenInfo? = nil,
        battery: CompanionBatteryInfo? = nil,
        storage: CompanionStorageInfo? = nil
    ) {
        self.id = id
        self.model = model
        self.manufacturer = manufacturer
        self.androidVersion = androidVersion
        self.sdk = sdk
        self.abi = abi
        self.screen = screen
        self.battery = battery
        self.storage = storage
    }

    public func deviceDetails(serial: String) -> DeviceDetails {
        DeviceDetails(
            serial: serial,
            manufacturer: manufacturer,
            model: model,
            androidVersion: androidVersion,
            sdk: sdk,
            abi: abi,
            battery: battery.map {
                BatteryInfo(
                    level: $0.level,
                    status: $0.status,
                    temperatureCelsius: $0.temperatureCelsius
                )
            },
            storage: storage.map {
                StorageInfo(totalBytes: $0.totalBytes, availableBytes: $0.availableBytes)
            },
            screen: screen.map {
                ScreenInfo(width: $0.width, height: $0.height, density: $0.density)
            }
        )
    }

    public func androidDevice(state: AndroidDevice.State = .device) -> AndroidDevice {
        AndroidDevice(
            serial: CompanionProtocol.serial(forDeviceID: id),
            state: state,
            model: model,
            product: model,
            device: id,
            transport: .companion
        )
    }
}

/// Mirror quality. Mirrors `ScrcpyOptions` / `MirrorPreset` fields 1:1.
public struct CompanionQuality: Codable, Equatable, Sendable {
    public var maxSize: Int
    public var bitrateMbps: Int
    public var maxFps: Int
    public var audio: Bool
    public var screenOff: Bool
    public var stayAwake: Bool

    public init(
        maxSize: Int,
        bitrateMbps: Int,
        maxFps: Int,
        audio: Bool,
        screenOff: Bool,
        stayAwake: Bool
    ) {
        self.maxSize = maxSize
        self.bitrateMbps = bitrateMbps
        self.maxFps = maxFps
        self.audio = audio
        self.screenOff = screenOff
        self.stayAwake = stayAwake
    }

    public init(options: ScrcpyOptions) {
        // Explicit sizes only: 720 / 1080 / 1440 / 1920. A maxSize of 0
        // (native) hits a Moto encoder error, so clamp to the closest preset
        // size instead of passing 0 through.
        let size: Int
        switch options.maxSize {
        case 0: size = 1440
        case ...720: size = 720
        case ...1080: size = 1080
        case ...1440: size = 1440
        default: size = 1920
        }
        self.init(
            maxSize: size,
            bitrateMbps: max(1, options.videoBitRateMbps),
            maxFps: max(1, options.maxFPS),
            audio: options.audioEnabled,
            screenOff: options.turnScreenOff,
            stayAwake: options.stayAwake
        )
    }
}

// MARK: - Requests (Mac -> phone)

/// A request with only a `type` and an `id`.
public struct CompanionIDRequest: Codable, Equatable, Sendable {
    public var type: String
    public var id: String?

    public init(type: String, id: String? = nil) {
        self.type = type
        self.id = id
    }
}

public struct CompanionHelloRequest: Codable, Equatable, Sendable {
    public var type: String = "hello"
    public var client: String = CompanionProtocol.clientIdentifier
    public var token: String?
    public var want: [String]?

    public init(token: String? = nil, want: [String]? = ["video"]) {
        self.token = token
        self.want = want
    }
}

public struct CompanionPairRequest: Codable, Equatable, Sendable {
    public var type: String = "pair"
    public var id: String?
    public var code: String

    public init(id: String? = nil, code: String) {
        self.id = id
        self.code = code
    }
}

public struct CompanionPingRequest: Codable, Equatable, Sendable {
    public var type: String = "ping"
    public var id: String?
    public var t: Int

    public init(id: String? = nil, t: Int) {
        self.id = id
        self.t = t
    }
}

public struct CompanionStartMirrorRequest: Codable, Equatable, Sendable {
    public var type: String = "start_mirror"
    public var id: String?
    public var quality: CompanionQuality
    public var record: Bool

    public init(id: String? = nil, quality: CompanionQuality, record: Bool = false) {
        self.id = id
        self.quality = quality
        self.record = record
    }
}

public struct CompanionInputTapRequest: Codable, Equatable, Sendable {
    public var type: String = "input_tap"
    public var id: String?
    public var x: Int
    public var y: Int

    public init(id: String? = nil, x: Int, y: Int) {
        self.id = id
        self.x = x
        self.y = y
    }
}

public struct CompanionInputSwipeRequest: Codable, Equatable, Sendable {
    public var type: String = "input_swipe"
    public var id: String?
    public var x1: Int
    public var y1: Int
    public var x2: Int
    public var y2: Int
    public var durationMs: Int

    public init(id: String? = nil, x1: Int, y1: Int, x2: Int, y2: Int, durationMs: Int) {
        self.id = id
        self.x1 = x1
        self.y1 = y1
        self.x2 = x2
        self.y2 = y2
        self.durationMs = durationMs
    }
}

public struct CompanionInputTextRequest: Codable, Equatable, Sendable {
    public var type: String = "input_text"
    public var id: String?
    public var text: String

    public init(id: String? = nil, text: String) {
        self.id = id
        self.text = text
    }
}

public struct CompanionInputKeyRequest: Codable, Equatable, Sendable {
    /// The mapped key set. Arbitrary `KEYCODE_*` values are not supported
    /// without adb/root; the phone replies `unsupported` for anything else.
    public static let supportedKeys: Set<String> = [
        "BACK", "HOME", "RECENTS", "POWER", "VOLUME_UP", "VOLUME_DOWN"
    ]

    public var type: String = "input_key"
    public var id: String?
    public var key: String

    public init(id: String? = nil, key: String) {
        self.id = id
        self.key = key
    }
}

public struct CompanionScreenRequest: Codable, Equatable, Sendable {
    public var type: String = "screen"
    public var id: String?
    public var action: String
    public var rotation: Int?

    public init(id: String? = nil, action: String, rotation: Int? = nil) {
        self.id = id
        self.action = action
        self.rotation = rotation
    }
}

public struct CompanionVolumeRequest: Codable, Equatable, Sendable {
    public var type: String = "volume"
    public var id: String?
    public var action: String
    public var level: Int?

    public init(id: String? = nil, action: String, level: Int? = nil) {
        self.id = id
        self.action = action
        self.level = level
    }
}

public struct CompanionAppsListRequest: Codable, Equatable, Sendable {
    public var type: String = "apps_list"
    public var id: String?
    public var includeSystem: Bool

    public init(id: String? = nil, includeSystem: Bool = false) {
        self.id = id
        self.includeSystem = includeSystem
    }
}

public struct CompanionLaunchAppRequest: Codable, Equatable, Sendable {
    public var type: String = "launch_app"
    public var id: String?
    public var package: String

    public init(id: String? = nil, package: String) {
        self.id = id
        self.package = package
    }
}

public struct CompanionStopAppRequest: Codable, Equatable, Sendable {
    public var type: String = "stop_app"
    public var id: String?
    public var package: String

    public init(id: String? = nil, package: String) {
        self.id = id
        self.package = package
    }
}

public struct CompanionByeRequest: Codable, Equatable, Sendable {
    public var type: String = "bye"
    public var reason: String?

    public init(reason: String? = nil) {
        self.reason = reason
    }
}

// MARK: - Results (phone -> Mac)

/// The common `{type, id, ok, error, message}` envelope on every reply.
public struct CompanionResultEnvelope: Decodable, Equatable, Sendable {
    public var type: String
    public var id: String?
    public var ok: Bool
    public var error: String?
    public var message: String?

    public func requireOK() throws {
        guard ok else {
            throw CompanionError(code: error, message: message)
        }
    }
}

public struct CompanionHelloResult: Decodable, Equatable, Sendable {
    public var type: String
    public var id: String?
    public var ok: Bool
    public var error: String?
    public var message: String?
    public var device: CompanionDeviceInfo?
    public var locked: Bool?
    /// The phone's FCM registration token, present only when FCM is
    /// configured on the phone (protocol §2.1/§2.7). Absent otherwise.
    public var fcmToken: String?

    enum CodingKeys: String, CodingKey {
        case type, id, ok, error, message, device, locked
        case fcmToken = "fcm_token"
    }

    public func requireOK() throws {
        guard ok else {
            throw CompanionError(code: error, message: message)
        }
    }
}

public struct CompanionPairResult: Decodable, Equatable, Sendable {
    public var type: String
    public var id: String?
    public var ok: Bool
    public var error: String?
    public var message: String?
    public var token: String?
    /// The phone's FCM registration token, present only when FCM is
    /// configured on the phone (protocol §2.1/§2.7). Absent otherwise.
    public var fcmToken: String?

    enum CodingKeys: String, CodingKey {
        case type, id, ok, error, message, token
        case fcmToken = "fcm_token"
    }

    public func requireOK() throws -> String {
        guard ok else {
            throw CompanionError(code: error, message: message)
        }
        guard let token, !token.isEmpty else {
            throw CompanionError(
                code: .badInput,
                message: "The phone paired but returned no token."
            )
        }
        return token
    }
}

public struct CompanionPong: Decodable, Equatable, Sendable {
    public var type: String
    public var id: String?
    public var t: Int
}

public struct CompanionStartMirrorResult: Decodable, Equatable, Sendable {
    public var type: String
    public var id: String?
    public var ok: Bool
    public var error: String?
    public var message: String?
    public var width: Int?
    public var height: Int?

    public func requireOK() throws {
        guard ok else {
            throw CompanionError(code: error, message: message)
        }
    }
}

public struct CompanionVolumeResult: Decodable, Equatable, Sendable {
    public var type: String
    public var id: String?
    public var ok: Bool
    public var error: String?
    public var message: String?
    public var level: Int?
    public var max: Int?

    public func requireOK() throws {
        guard ok else {
            throw CompanionError(code: error, message: message)
        }
    }
}

public struct CompanionScreenshotResult: Decodable, Equatable, Sendable {
    public var type: String
    public var id: String?
    public var ok: Bool
    public var error: String?
    public var message: String?
    public var width: Int?
    public var height: Int?

    public func requireOK() throws {
        guard ok else {
            throw CompanionError(code: error, message: message)
        }
    }
}

public struct CompanionAppsListResult: Decodable, Equatable, Sendable {
    public var type: String
    public var id: String?
    public var ok: Bool
    public var error: String?
    public var message: String?
    public var apps: [InstalledApp]?

    public func requireOK() throws -> [InstalledApp] {
        guard ok else {
            throw CompanionError(code: error, message: message)
        }
        return apps ?? []
    }
}

public struct CompanionAppsCurrentResult: Decodable, Equatable, Sendable {
    public var type: String
    public var id: String?
    public var ok: Bool
    public var error: String?
    public var message: String?
    public var package: String?
    public var activity: String?

    public func requireOK() throws -> ForegroundApp? {
        guard ok else {
            throw CompanionError(code: error, message: message)
        }
        guard let package else { return nil }
        return ForegroundApp(package: package, activity: activity)
    }
}

public struct CompanionLaunchAppResult: Decodable, Equatable, Sendable {
    public var type: String
    public var id: String?
    public var ok: Bool
    public var error: String?
    public var message: String?
    public var component: String?

    public func requireOK() throws -> String {
        guard ok else {
            throw CompanionError(code: error, message: message)
        }
        return component ?? ""
    }
}

public struct CompanionUIElement: Codable, Equatable, Sendable {
    public var text: String?
    public var resourceId: String?
    public var contentDescription: String?
    public var className: String?
    public var bounds: UIBounds
    public var clickable: Bool
    public var enabled: Bool

    public init(
        text: String? = nil,
        resourceId: String? = nil,
        contentDescription: String? = nil,
        className: String? = nil,
        bounds: UIBounds,
        clickable: Bool = false,
        enabled: Bool = true
    ) {
        self.text = text
        self.resourceId = resourceId
        self.contentDescription = contentDescription
        self.className = className
        self.bounds = bounds
        self.clickable = clickable
        self.enabled = enabled
    }

    public func uiElement() -> UIElement {
        UIElement(
            text: text,
            resourceID: resourceId,
            contentDescription: contentDescription,
            className: className,
            bounds: bounds,
            clickable: clickable,
            enabled: enabled
        )
    }
}

public struct CompanionUIDumpResult: Decodable, Equatable, Sendable {
    public var type: String
    public var id: String?
    public var ok: Bool
    public var error: String?
    public var message: String?
    public var elements: [CompanionUIElement]?

    public func requireOK() throws -> UIHierarchy {
        guard ok else {
            throw CompanionError(code: error, message: message)
        }
        return UIHierarchy(elements: (elements ?? []).map { $0.uiElement() })
    }
}

public struct CompanionScreenResult: Decodable, Equatable, Sendable {
    public var type: String
    public var id: String?
    public var ok: Bool
    public var error: String?
    public var message: String?
    public var locked: Bool?

    public func requireOK() throws {
        guard ok else {
            throw CompanionError(code: error, message: message)
        }
    }
}

/// Push notifications from the phone while a session is live.
public struct CompanionEvent: Decodable, Equatable, Sendable {
    public var type: String
    public var name: String
    public var package: String?
    public var level: Int?
    public var locked: Bool?

    public init(type: String = "event", name: String, package: String? = nil, level: Int? = nil, locked: Bool? = nil) {
        self.type = type
        self.name = name
        self.package = package
        self.level = level
        self.locked = locked
    }
}

// MARK: - Binary frames

/// Binary frame kinds (`docs/COMPANION-PROTOCOL.md` §1).
public enum CompanionBinaryFrame: Equatable, Sendable {
    case video(timestampMs: UInt32, isKeyframe: Bool, nalUnits: Data)
    case audio(timestampMs: UInt32, opusPacket: Data)
    case screenshot(width: UInt32, height: UInt32, png: Data)
    case unknown(kind: UInt8, payload: Data)

    public var kind: UInt8 {
        switch self {
        case .video: return 0x01
        case .audio: return 0x02
        case .screenshot: return 0x03
        case .unknown(let kind, _): return kind
        }
    }

    /// Decodes one binary frame. Enforces the 4 MiB limit and the per-kind
    /// minimum lengths. Unknown kinds are returned as `.unknown`, never fatal.
    public static func decode(_ data: Data) throws -> CompanionBinaryFrame {
        guard data.count <= CompanionProtocol.maxBinaryFrameBytes else {
            throw CompanionError(
                code: .badInput,
                message: "Binary frame exceeds the 4 MiB limit."
            )
        }
        guard let kind = data.first else {
            throw CompanionError(code: .badInput, message: "Binary frame is empty.")
        }
        let payload = data.dropFirst()
        switch kind {
        case 0x01:
            guard payload.count >= 5 else {
                throw CompanionError(code: .badInput, message: "Video frame is truncated.")
            }
            let timestampMs = payload.prefix(4).bigEndianUInt32
            let flags = payload[payload.index(payload.startIndex, offsetBy: 4)]
            let nalUnits = Data(payload.dropFirst(5))
            guard !nalUnits.isEmpty else {
                throw CompanionError(code: .badInput, message: "Video frame has no NAL data.")
            }
            return .video(
                timestampMs: timestampMs,
                isKeyframe: flags & 0x01 == 0x01,
                nalUnits: nalUnits
            )
        case 0x02:
            guard payload.count >= 4 else {
                throw CompanionError(code: .badInput, message: "Audio frame is truncated.")
            }
            return .audio(
                timestampMs: payload.prefix(4).bigEndianUInt32,
                opusPacket: Data(payload.dropFirst(4))
            )
        case 0x03:
            guard payload.count >= 8 else {
                throw CompanionError(code: .badInput, message: "Screenshot frame is truncated.")
            }
            let width = payload.prefix(4).bigEndianUInt32
            let height = payload.dropFirst(4).prefix(4).bigEndianUInt32
            let png = Data(payload.dropFirst(8))
            guard !png.isEmpty else {
                throw CompanionError(code: .badInput, message: "Screenshot frame has no PNG data.")
            }
            return .screenshot(width: width, height: height, png: png)
        default:
            return .unknown(kind: kind, payload: Data(payload))
        }
    }

    /// Encodes a frame (used by tests and the fake server in tests).
    public func encode() -> Data {
        var data = Data()
        data.append(kind)
        switch self {
        case .video(let timestampMs, let isKeyframe, let nalUnits):
            data.append(contentsOf: timestampMs.bigEndianBytes)
            data.append(isKeyframe ? 0x01 : 0x00)
            data.append(nalUnits)
        case .audio(let timestampMs, let opusPacket):
            data.append(contentsOf: timestampMs.bigEndianBytes)
            data.append(opusPacket)
        case .screenshot(let width, let height, let png):
            data.append(contentsOf: width.bigEndianBytes)
            data.append(contentsOf: height.bigEndianBytes)
            data.append(png)
        case .unknown(_, let payload):
            data.append(payload)
        }
        return data
    }
}

private extension Data {
    /// Reads the first 4 bytes as a big-endian UInt32 (byte-wise, so it is
    /// safe on unaligned slices).
    var bigEndianUInt32: UInt32 {
        precondition(count >= 4)
        let base = startIndex
        return (UInt32(self[base]) << 24)
            | (UInt32(self[index(base, offsetBy: 1)]) << 16)
            | (UInt32(self[index(base, offsetBy: 2)]) << 8)
            | UInt32(self[index(base, offsetBy: 3)])
    }
}

private extension UInt32 {
    var bigEndianBytes: [UInt8] {
        return [
            UInt8((self >> 24) & 0xFF),
            UInt8((self >> 16) & 0xFF),
            UInt8((self >> 8) & 0xFF),
            UInt8(self & 0xFF)
        ]
    }
}

// MARK: - Message codec

public enum CompanionMessageCodec {
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder = JSONDecoder()

    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        try encoder.encode(value)
    }

    public static func encodeText<T: Encodable>(_ value: T) throws -> String {
        let data = try encode(value)
        guard let text = String(data: data, encoding: .utf8) else {
            throw CompanionError(code: .badInput, message: "Message was not valid UTF-8.")
        }
        guard data.count <= CompanionProtocol.maxTextFrameBytes else {
            throw CompanionError(code: .badInput, message: "Text frame exceeds the 64 KiB limit.")
        }
        return text
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw CompanionError(
                code: .badInput,
                message: "Could not decode \(String(describing: type)): \(error.localizedDescription)"
            )
        }
    }

    /// Reads the `type` field of an incoming text frame without decoding
    /// the whole payload.
    public static func messageType(of data: Data) throws -> String {
        struct TypeProbe: Decodable { var type: String }
        return try decode(TypeProbe.self, from: data).type
    }

    public static func decodeEnvelope(_ data: Data) throws -> CompanionResultEnvelope {
        try decode(CompanionResultEnvelope.self, from: data)
    }
}
