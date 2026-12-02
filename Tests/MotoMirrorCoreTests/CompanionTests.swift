import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

import XCTest
@testable import MotoMirrorCore

// MARK: - Fakes

/// An in-memory token store for tests.
final class MemoryTokenStore: CompanionTokenStore, @unchecked Sendable {
    private var tokens: [String: String] = [:]
    private var fcmTokens: [String: String] = [:]
    private let lock = NSLock()

    func token(for deviceID: String) async -> String? {
        lock.withLock { tokens[deviceID] }
    }

    func save(token: String, for deviceID: String) async throws {
        guard !token.isEmpty else {
            throw MotoMirrorError.invalidInput("The pairing token is empty.")
        }
        lock.withLock { tokens[deviceID] = token }
    }

    func deleteToken(for deviceID: String) async {
        lock.withLock { tokens.removeValue(forKey: deviceID) }
    }

    func fcmToken(for deviceID: String) async -> String? {
        lock.withLock { fcmTokens[deviceID] }
    }

    func save(fcmToken: String, for deviceID: String) async throws {
        guard !fcmToken.isEmpty else {
            throw MotoMirrorError.invalidInput("The FCM token is empty.")
        }
        lock.withLock { fcmTokens[deviceID] = fcmToken }
    }

    func deleteFcmToken(for deviceID: String) async {
        lock.withLock { fcmTokens.removeValue(forKey: deviceID) }
    }
}

/// A scripted WebSocket. The test sets `replyHandler` to answer sent texts;
/// `deliver(_:)` pushes unsolicited messages (binary frames, events).
final class FakeCompanionSocket: CompanionWebSocket, @unchecked Sendable {
    var sentTexts: [String] = []
    var replyHandler: (@Sendable (String) -> [CompanionSocketMessage])?

    private let stream: AsyncStream<CompanionSocketMessage>
    private let continuation: AsyncStream<CompanionSocketMessage>.Continuation

    init() {
        var cont: AsyncStream<CompanionSocketMessage>.Continuation!
        stream = AsyncStream { cont = $0 }
        continuation = cont
    }

    func send(text: String) async throws {
        sentTexts.append(text)
        if let handler = replyHandler {
            for message in handler(text) {
                continuation.yield(message)
            }
        }
    }

    func send(data: Data) async throws {}

    func receive() async throws -> CompanionSocketMessage {
        for await message in stream {
            return message
        }
        throw CompanionError(code: .badInput, message: "The companion socket closed.")
    }

    func deliver(_ message: CompanionSocketMessage) {
        continuation.yield(message)
    }

    func close() async {}
}

final class FakeCompanionSocketFactory: CompanionWebSocketFactory, @unchecked Sendable {
    var replyHandler: (@Sendable (String) -> [CompanionSocketMessage])?
    private(set) var sockets: [FakeCompanionSocket] = []
    /// Every URL `connect(to:)` was called with, in order (direct
    /// `ws://…` dials and relay `wss://…` dials alike).
    private(set) var connectedURLs: [URL] = []
    /// When non-nil and true for a URL, `connect(to:)` throws instead of
    /// dialling — used to fail the relay (or direct) leg on demand.
    var shouldFail: (@Sendable (URL) -> Bool)?
    private let lock = NSLock()

    func connect(to url: URL) async throws -> any CompanionWebSocket {
        lock.withLock { connectedURLs.append(url) }
        if shouldFail?(url) == true {
            throw CompanionError(code: .badInput, message: "Fake dial failure.")
        }
        let socket = FakeCompanionSocket()
        socket.replyHandler = replyHandler
        lock.lock()
        sockets.append(socket)
        lock.unlock()
        return socket
    }
}

private let helloResultJSON = """
{"type":"hello_result","ok":true,"device":{"id":"moto-g85-7f3a","model":"Moto G85","manufacturer":"motorola","androidVersion":"15","sdk":"35","abi":"arm64-v8a","screen":{"width":1080,"height":2400,"density":400},"battery":{"level":72,"status":"Discharging","temperatureCelsius":28.5},"storage":{"totalBytes":274877906944,"availableBytes":198070406144}},"locked":false}
"""

/// Answers `hello` with the canned device and `ping` with a pong; any other
/// request gets a generic `{"type":"<type>_result","ok":true}` echoing its id.
func standardReplyHandler(_ text: String) -> [CompanionSocketMessage] {
    guard let data = text.data(using: .utf8),
          let type = try? CompanionMessageCodec.messageType(of: data)
    else { return [] }
    switch type {
    case "hello": return [.text(helloResultJSON)]
    case "ping": return [.text("{\"type\":\"pong\",\"t\":0}")]
    default:
        let id = requestID(from: data).map { ",\"id\":\"\($0)\"" } ?? ""
        return [.text("{\"type\":\"\(type)_result\",\"ok\":true\(id)}")]
    }
}

/// The `id` carried by a request JSON object, if any.
func requestID(from data: Data) -> String? {
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return nil
    }
    return json["id"] as? String
}

// MARK: - Video framing

final class CompanionVideoFramingTests: XCTestCase {
    func testSplitFourByteStartCodes() {
        let data = Data([0x00, 0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x28,
                         0x00, 0x00, 0x00, 0x01, 0x68, 0xEE,
                         0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84])
        let units = CompanionVideoFraming.splitNALUnits(data)
        XCTAssertEqual(units.count, 3)
        XCTAssertEqual(units[0], Data([0x67, 0x64, 0x00, 0x28]))
        XCTAssertEqual(units[1], Data([0x68, 0xEE]))
        XCTAssertEqual(units[2], Data([0x65, 0x88, 0x84]))
    }

    func testSplitThreeByteStartCodes() {
        let data = Data([0x00, 0x00, 0x01, 0x67, 0x64,
                         0x00, 0x00, 0x01, 0x65, 0x88])
        let units = CompanionVideoFraming.splitNALUnits(data)
        XCTAssertEqual(units.count, 2)
        XCTAssertEqual(units[0], Data([0x67, 0x64]))
        XCTAssertEqual(units[1], Data([0x65, 0x88]))
    }

    func testSplitEmptyAndGarbage() {
        XCTAssertEqual(CompanionVideoFraming.splitNALUnits(Data()), [])
        XCTAssertEqual(CompanionVideoFraming.splitNALUnits(Data([0x01, 0x02, 0x03])), [])
    }

    func testKeyframeAndParameterSets() {
        let units = [Data([0x67, 0x64, 0x00, 0x28]), Data([0x68, 0xEE]), Data([0x65, 0x88])]
        XCTAssertTrue(CompanionVideoFraming.containsKeyframe(units))
        let (sps, pps) = CompanionVideoFraming.parameterSets(units)
        XCTAssertEqual(sps, Data([0x67, 0x64, 0x00, 0x28]))
        XCTAssertEqual(pps, Data([0x68, 0xEE]))
        XCTAssertEqual(CompanionVideoFraming.nalType(of: units[2]), 5)
        XCTAssertFalse(CompanionVideoFraming.containsKeyframe([Data([0x41, 0x9A])]))
    }

    func testHasStartCode() {
        XCTAssertTrue(CompanionVideoFraming.hasStartCode(Data([0x00, 0x00, 0x01, 0x65])))
        XCTAssertTrue(CompanionVideoFraming.hasStartCode(Data([0x00, 0x00, 0x00, 0x01, 0x65])))
        XCTAssertFalse(CompanionVideoFraming.hasStartCode(Data([0x65, 0x88])))
    }
}

// MARK: - Binary frames

final class CompanionBinaryFrameTests: XCTestCase {
    func testVideoFrameRoundTrip() throws {
        let nal = Data([0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84])
        let frame = CompanionBinaryFrame.video(timestampMs: 1042, isKeyframe: true, nalUnits: nal)
        let decoded = try CompanionBinaryFrame.decode(frame.encode())
        XCTAssertEqual(decoded, frame)
    }

    func testAudioAndScreenshotRoundTrip() throws {
        let audio = CompanionBinaryFrame.audio(timestampMs: 500, opusPacket: Data([0x01, 0x02]))
        XCTAssertEqual(try CompanionBinaryFrame.decode(audio.encode()), audio)
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let shot = CompanionBinaryFrame.screenshot(width: 1080, height: 2400, png: png)
        XCTAssertEqual(try CompanionBinaryFrame.decode(shot.encode()), shot)
    }

    func testMalformedFramesAreRejected() {
        XCTAssertThrowsError(try CompanionBinaryFrame.decode(Data()))
        // Truncated video frame (needs 5 payload bytes).
        XCTAssertThrowsError(try CompanionBinaryFrame.decode(Data([0x01, 0x00, 0x00])))
        // Truncated screenshot frame (needs 8 payload bytes).
        XCTAssertThrowsError(try CompanionBinaryFrame.decode(Data([0x03, 0x00, 0x00, 0x00])))
        // Oversized frame.
        let huge = Data(repeating: 0, count: CompanionProtocol.maxBinaryFrameBytes + 1)
        XCTAssertThrowsError(try CompanionBinaryFrame.decode(huge))
    }

    func testUnknownKindIsNotFatal() throws {
        let frame = try CompanionBinaryFrame.decode(Data([0x77, 0x01, 0x02]))
        XCTAssertEqual(frame, .unknown(kind: 0x77, payload: Data([0x01, 0x02])))
    }
}

// MARK: - Message codec

final class CompanionMessageCodecTests: XCTestCase {
    func testHelloEncodesWithClientAndToken() throws {
        let text = try CompanionMessageCodec.encodeText(CompanionHelloRequest(token: "abc"))
        // Decode back: Linux's JSONEncoder escapes "/" as "\/", macOS does
        // not, so assert on the decoded value rather than the raw string.
        let decoded = try CompanionMessageCodec.decode(
            CompanionHelloRequest.self, from: Data(text.utf8)
        )
        XCTAssertEqual(decoded.type, "hello")
        XCTAssertEqual(decoded.client, "motomirror-mac/1.0")
        XCTAssertEqual(decoded.token, "abc")
    }

    func testPairEncodesCode() throws {
        let text = try CompanionMessageCodec.encodeText(CompanionPairRequest(id: "p1", code: "123456"))
        XCTAssertTrue(text.contains("\"type\":\"pair\""))
        XCTAssertTrue(text.contains("\"code\":\"123456\""))
        XCTAssertTrue(text.contains("\"id\":\"p1\""))
    }

    func testEnvelopeRequireOKThrowsWithPhoneError() throws {
        let data = Data("{\"type\":\"pair_result\",\"id\":\"p1\",\"ok\":false,\"error\":\"not_paired\",\"message\":\"Wrong code.\"}".utf8)
        let envelope = try CompanionMessageCodec.decodeEnvelope(data)
        XCTAssertEqual(envelope.id, "p1")
        XCTAssertThrowsError(try envelope.requireOK()) { error in
            let companionError = error as? CompanionError
            XCTAssertEqual(companionError?.code, .notPaired)
            XCTAssertEqual(companionError?.message, "Wrong code.")
        }
    }

    func testMalformedJSONIsRejected() {
        XCTAssertThrowsError(try CompanionMessageCodec.decode(CompanionHelloResult.self, from: Data("not json".utf8)))
        XCTAssertThrowsError(try CompanionMessageCodec.messageType(of: Data("{}".utf8)))
    }

    func testStartMirrorEncodesQuality() throws {
        let quality = CompanionQuality(maxSize: 1440, bitrateMbps: 8, maxFps: 60, audio: false, screenOff: false, stayAwake: true)
        let text = try CompanionMessageCodec.encodeText(
            CompanionStartMirrorRequest(id: "m1", quality: quality, record: false)
        )
        XCTAssertTrue(text.contains("\"type\":\"start_mirror\""))
        XCTAssertTrue(text.contains("\"maxSize\":1440"))
    }

    func testQualityClampsSizes() {
        XCTAssertEqual(CompanionQuality(options: ScrcpyOptions(maxSize: 0)).maxSize, 1440)
        XCTAssertEqual(CompanionQuality(options: ScrcpyOptions(maxSize: 720)).maxSize, 720)
        XCTAssertEqual(CompanionQuality(options: ScrcpyOptions(maxSize: 2000)).maxSize, 1920)
        XCTAssertEqual(CompanionQuality(options: ScrcpyOptions(maxSize: 100)).maxSize, 720)
    }
}

// MARK: - Discovery TXT parsing

final class CompanionDiscoveryTests: XCTestCase {
    func testParseRawTXTRecord() {
        // Length-prefixed: "id=moto-g85-7f3a" (15), "model=Moto G85" (13), "ver=1" (5).
        var data = Data()
        for entry in ["id=moto-g85-7f3a", "model=Moto G85", "ver=1"] {
            let bytes = Array(entry.utf8)
            data.append(UInt8(bytes.count))
            data.append(contentsOf: bytes)
        }
        let parsed = CompanionDiscoveryTXT.parse(data)
        XCTAssertEqual(parsed["id"], "moto-g85-7f3a")
        XCTAssertEqual(parsed["model"], "Moto G85")
        XCTAssertEqual(parsed["ver"], "1")
    }

    func testParseDictIsCaseInsensitive() {
        let parsed = CompanionDiscoveryTXT.parse(["ID": "abc", "Model": "Moto G85"])
        XCTAssertEqual(parsed["id"], "abc")
        XCTAssertEqual(parsed["model"], "Moto G85")
    }

    func testEndpointRequiresDeviceID() {
        XCTAssertNil(CompanionDiscoveryTXT.endpoint(
            serviceName: "MotoMirror", host: "192.168.1.5", port: 17431, txt: ["model": "Moto G85"]
        ))
        let endpoint = CompanionDiscoveryTXT.endpoint(
            serviceName: "MotoMirror", host: "192.168.1.5", port: 17431,
            txt: ["id": "moto-g85-7f3a", "model": "Moto G85"]
        )
        XCTAssertEqual(endpoint?.serial, "companion:moto-g85-7f3a")
        XCTAssertEqual(endpoint?.host, "192.168.1.5")
        XCTAssertEqual(endpoint?.port, 17431)
    }

    func testSerialHelpers() {
        XCTAssertEqual(CompanionProtocol.serial(forDeviceID: "abc"), "companion:abc")
        XCTAssertEqual(CompanionProtocol.deviceID(fromSerial: "companion:abc"), "abc")
        XCTAssertNil(CompanionProtocol.deviceID(fromSerial: "R5CX1234567"))
        XCTAssertTrue(CompanionProtocol.isCompanionSerial("companion:abc"))
        XCTAssertFalse(CompanionProtocol.isCompanionSerial("192.168.1.5:5555"))
    }

    func testStoredEndpointRoundTrip() {
        let defaults = UserDefaults(suiteName: "MotoMirrorCompanionTests")!
        defaults.removeObject(forKey: "MotoMirror.companion.endpoint")
        let endpoint = CompanionEndpoint(host: "192.168.1.5", deviceID: "moto-g85-7f3a", model: "Moto G85")
        CompanionStoredEndpoint.save(endpoint, to: defaults)
        XCTAssertEqual(CompanionStoredEndpoint.load(from: defaults), endpoint)
        CompanionStoredEndpoint.clear(from: defaults)
        XCTAssertNil(CompanionStoredEndpoint.load(from: defaults))
    }
}

// MARK: - Transport mode

final class CompanionTransportModeTests: XCTestCase {
    func testParsing() {
        XCTAssertEqual(CompanionTransportMode(rawValueLoose: "companion"), .companion)
        XCTAssertEqual(CompanionTransportMode(rawValueLoose: "ADB"), .adb)
        XCTAssertEqual(CompanionTransportMode(rawValueLoose: nil), .auto)
        XCTAssertEqual(CompanionTransportMode(rawValueLoose: "nonsense"), .auto)
    }

    func testCapabilities() {
        XCTAssertTrue(CompanionTransportMode.auto.usesADB)
        XCTAssertTrue(CompanionTransportMode.auto.usesCompanion)
        XCTAssertTrue(CompanionTransportMode.adb.usesADB)
        XCTAssertFalse(CompanionTransportMode.adb.usesCompanion)
        XCTAssertFalse(CompanionTransportMode.companion.usesADB)
        XCTAssertTrue(CompanionTransportMode.companion.usesCompanion)
    }
}

// MARK: - Client against a fake WebSocket

final class CompanionClientTests: XCTestCase {
    private func makeClient(
        replyHandler: (@Sendable (String) -> [CompanionSocketMessage])? = standardReplyHandler
    ) -> (CompanionClient, FakeCompanionSocketFactory, MemoryTokenStore) {
        let factory = FakeCompanionSocketFactory()
        factory.replyHandler = replyHandler
        let store = MemoryTokenStore()
        let client = CompanionClient(socketFactory: factory, tokenStore: store)
        return (client, factory, store)
    }

    func testDevicesReturnsCompanionDevice() async throws {
        let (client, _, _) = makeClient()
        await client.updateEndpoints([
            CompanionEndpoint(host: "192.168.1.5", deviceID: "moto-g85-7f3a", model: "Moto G85")
        ])
        let devices = try await client.devices()
        XCTAssertEqual(devices.count, 1)
        let device = try XCTUnwrap(devices.first)
        XCTAssertEqual(device.serial, "companion:moto-g85-7f3a")
        XCTAssertEqual(device.transport, .companion)
        XCTAssertEqual(device.state, .device)
        XCTAssertEqual(device.model, "Moto G85")
    }

    func testDevicesWithNoEndpointsIsEmpty() async throws {
        let (client, _, _) = makeClient()
        let devices = try await client.devices()
        XCTAssertEqual(devices, [])
    }

    func testUnpairedPhoneListsAsOffline() async throws {
        let (client, _, _) = makeClient { text in
            guard let data = text.data(using: .utf8),
                  let type = try? CompanionMessageCodec.messageType(of: data),
                  type == "hello"
            else { return [] }
            return [.text("{\"type\":\"hello_result\",\"ok\":false,\"error\":\"not_paired\",\"message\":\"Pair first.\"}")]
        }
        await client.updateEndpoints([
            CompanionEndpoint(host: "192.168.1.5", deviceID: "moto-g85-7f3a")
        ])
        let devices = try await client.devices()
        XCTAssertEqual(devices.count, 1)
        XCTAssertEqual(devices.first?.state, .offline)
    }

    func testDetailsMapsDeviceInfo() async throws {
        let (client, _, _) = makeClient()
        await client.updateEndpoints([
            CompanionEndpoint(host: "192.168.1.5", deviceID: "moto-g85-7f3a")
        ])
        let details = try await client.details(for: "companion:moto-g85-7f3a")
        XCTAssertEqual(details.serial, "companion:moto-g85-7f3a")
        XCTAssertEqual(details.model, "Moto G85")
        XCTAssertEqual(details.manufacturer, "motorola")
        XCTAssertEqual(details.androidVersion, "15")
        XCTAssertEqual(details.screen?.width, 1080)
        XCTAssertEqual(details.screen?.height, 2400)
        XCTAssertEqual(details.battery?.level, 72)
    }

    func testPairSavesToken() async throws {
        let (client, factory, store) = makeClient { text in
            guard let data = text.data(using: .utf8),
                  let type = try? CompanionMessageCodec.messageType(of: data)
            else { return [] }
            switch type {
            case "pair":
                let id = requestID(from: data).map { ",\"id\":\"\($0)\"" } ?? ""
                return [.text("{\"type\":\"pair_result\"\(id),\"ok\":true,\"token\":\"tok-123\"}")]
            case "hello":
                return [.text(helloResultJSON)]
            default:
                return []
            }
        }
        let message = try await client.pair(host: "192.168.1.5", port: 17431, code: "123456")
        XCTAssertTrue(message.contains("Moto G85"))
        let savedToken = await store.token(for: "moto-g85-7f3a")
        XCTAssertEqual(savedToken, "tok-123")
        // The pair request carried the 6-digit code.
        let pairText = factory.sockets.first?.sentTexts.first { $0.contains("\"type\":\"pair\"") }
        XCTAssertNotNil(pairText)
        XCTAssertTrue(pairText?.contains("\"code\":\"123456\"") == true)
    }

    func testScreenshotReturnsPNGFromBinaryFrame() async throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
        let frame = CompanionBinaryFrame.screenshot(width: 1080, height: 2400, png: png)
        let (client, factory, _) = makeClient { text in
            guard let data = text.data(using: .utf8),
                  let type = try? CompanionMessageCodec.messageType(of: data)
            else { return [] }
            switch type {
            case "hello":
                return [.text(helloResultJSON)]
            case "screenshot":
                // The phone sends the binary frame first, then the result.
                let id = requestID(from: data).map { ",\"id\":\"\($0)\"" } ?? ""
                return [
                    .binary(frame.encode()),
                    .text("{\"type\":\"screenshot_result\"\(id),\"ok\":true,\"width\":1080,\"height\":2400}")
                ]
            default:
                return []
            }
        }
        await client.updateEndpoints([
            CompanionEndpoint(host: "192.168.1.5", deviceID: "moto-g85-7f3a")
        ])
        let data = try await client.screenshot(serial: "companion:moto-g85-7f3a")
        XCTAssertEqual(data, png)
        _ = factory
    }

    func testSendKeyMapsAndRejects() async throws {
        let (client, factory, _) = makeClient()
        await client.updateEndpoints([
            CompanionEndpoint(host: "192.168.1.5", deviceID: "moto-g85-7f3a")
        ])
        // Mapped key: sent as input_key BACK.
        try await client.sendKey("KEYCODE_BACK", to: "companion:moto-g85-7f3a")
        let keyText = factory.sockets.first?.sentTexts.first { $0.contains("input_key") }
        XCTAssertNotNil(keyText)
        XCTAssertTrue(keyText?.contains("\"key\":\"BACK\"") == true)
        // Unmapped key: clear error, never sent.
        do {
            try await client.sendKey("KEYCODE_F1", to: "companion:moto-g85-7f3a")
            XCTFail("F1 must be rejected")
        } catch let error as MotoMirrorError {
            if case .invalidInput(let message) = error {
                XCTAssertTrue(message.contains("BACK, HOME, RECENTS"))
            } else {
                XCTFail("Wrong error: \(error)")
            }
        }
    }

    func testADBOnlyOperationsThrowClearly() async throws {
        let (client, _, _) = makeClient()
        do {
            _ = try await client.mdnsServices()
            XCTFail("mdnsServices must throw")
        } catch let error as MotoMirrorError {
            if case .invalidInput(let message) = error {
                XCTAssertTrue(message.contains("adb"))
            } else {
                XCTFail("Wrong error: \(error)")
            }
        }
        do {
            try await client.enableTCPIP(serial: "companion:moto-g85-7f3a", port: 5555)
            XCTFail("enableTCPIP must throw")
        } catch let error as MotoMirrorError {
            if case .invalidInput(let message) = error {
                XCTAssertTrue(message.contains("adb"))
            } else {
                XCTFail("Wrong error: \(error)")
            }
        }
    }

    func testCompanionKeyMapping() {
        XCTAssertEqual(CompanionClient.companionKey(for: "KEYCODE_BACK"), "BACK")
        XCTAssertEqual(CompanionClient.companionKey(for: "home"), "HOME")
        XCTAssertEqual(CompanionClient.companionKey(for: "APP_SWITCH"), "RECENTS")
        XCTAssertEqual(CompanionClient.companionKey(for: "WAKEUP"), "POWER")
        XCTAssertEqual(CompanionClient.companionKey(for: "VOLUME_DOWN"), "VOLUME_DOWN")
        XCTAssertNil(CompanionClient.companionKey(for: "KEYCODE_F1"))
        XCTAssertNil(CompanionClient.companionKey(for: "ENTER"))
    }
}

// MARK: - Device actions gating

final class CompanionDeviceActionsTests: XCTestCase {
    private func makeActions() -> CompanionDeviceActions {
        let factory = FakeCompanionSocketFactory()
        factory.replyHandler = standardReplyHandler
        let client = CompanionClient(socketFactory: factory, tokenStore: MemoryTokenStore())
        return CompanionDeviceActions(client: client)
    }

    /// Methods with no companion equivalent must fail immediately with a
    /// clear message — never hang, never fake success.
    func testUnsupportedOperationsFailClearly() async {
        let actions = makeActions()
        let serial = "companion:moto-g85-7f3a"
        let cases: [(String, () async throws -> Void)] = [
            ("shell", { _ = try await actions.shell(serial: serial, command: "ls", timeout: 5) }),
            ("logcat", { _ = try await actions.logcat(serial: serial, lines: 10) }),
            ("push", { _ = try await actions.push(serial: serial, local: "/tmp/x", remote: "/sdcard/x") }),
            ("pull", { _ = try await actions.pull(serial: serial, remote: "/sdcard/x", local: "/tmp/x") }),
            ("listFiles", { _ = try await actions.listFiles(serial: serial, remote: "/sdcard") }),
            ("install", { _ = try await actions.install(serial: serial, apk: "/tmp/x.apk") }),
            ("uninstall", { _ = try await actions.uninstall(serial: serial, package: "com.example") }),
            ("openURL", { try await actions.openURL(serial: serial, url: "https://example.com") }),
            ("stopApp", { try await actions.stopApp(serial: serial, package: "com.example") }),
        ]
        for (name, call) in cases {
            do {
                try await call()
                XCTFail("\(name) must throw")
            } catch let error as MotoMirrorError {
                if case .invalidInput(let message) = error {
                    XCTAssertTrue(message.contains("adb") || message.contains("Companion"),
                                  "\(name): \(message)")
                } else {
                    XCTFail("\(name): wrong error \(error)")
                }
            } catch {
                XCTFail("\(name): wrong error type \(error)")
            }
        }
    }

    func testInputTextValidation() async {
        let actions = makeActions()
        let serial = "companion:moto-g85-7f3a"
        do {
            try await actions.inputText(serial: serial, text: "line1\nline2")
            XCTFail("Newlines must be rejected")
        } catch let error as MotoMirrorError {
            if case .invalidInput = error { /* expected */ }
            else { XCTFail("Wrong error: \(error)") }
        } catch {
            XCTFail("Wrong error type: \(error)")
        }
        do {
            try await actions.inputText(serial: serial, text: "")
            XCTFail("Empty text must be rejected")
        } catch let error as MotoMirrorError {
            if case .invalidInput = error { /* expected */ }
            else { XCTFail("Wrong error: \(error)") }
        } catch {
            XCTFail("Wrong error type: \(error)")
        }
    }
}

// MARK: - Normalizer companion guard

final class CompanionNormalizerTests: XCTestCase {
    func testCompanionRowIsNeverMergedWithADBRow() {
        let adb = AndroidDevice(
            serial: "192.168.1.5:5555", state: .device, model: "Moto G85",
            product: "Moto G85", device: "moto-g85-7f3a", transport: .wireless
        )
        let companion = AndroidDevice(
            serial: "companion:moto-g85-7f3a", state: .device, model: "Moto G85",
            product: "Moto G85", device: "moto-g85-7f3a", transport: .companion
        )
        let normalized = DeviceListNormalizer.normalize([adb, companion])
        XCTAssertEqual(normalized.count, 2)
        XCTAssertTrue(normalized.contains(adb))
        XCTAssertTrue(normalized.contains(companion))
    }
}

// MARK: - FCM wake (phase 4)

/// Fake service-account values for tests. These are not real credentials:
/// the private key is the base64 of "fake-key" and signs nothing.
private let testServiceAccountJSON = """
{"type":"service_account","project_id":"motomirror-test","private_key_id":"key1","private_key":"-----BEGIN PRIVATE KEY-----\\nZmFrZS1rZXk=\\n-----END PRIVATE KEY-----\\n","client_email":"test@motomirror-test.iam.gserviceaccount.com","client_id":"123456789"}
"""

private func testServiceAccount() throws -> FcmServiceAccount {
    try FcmServiceAccount.parse(from: Data(testServiceAccountJSON.utf8))
}

private let helloResultWithFcmJSON = """
{"type":"hello_result","ok":true,"fcm_token":"fcm-abc-123","device":{"id":"moto-g85-7f3a","model":"Moto G85","manufacturer":"motorola","androidVersion":"15","sdk":"35","abi":"arm64-v8a","screen":{"width":1080,"height":2400,"density":400},"battery":{"level":72,"status":"Discharging","temperatureCelsius":28.5},"storage":{"totalBytes":274877906944,"availableBytes":198070406144}},"locked":false}
"""

/// A scripted FCM HTTP transport. The test sets `handler` to answer by
/// URL; every request is recorded for assertions.
final class FakeFcmHTTPTransport: FcmHTTPTransport, @unchecked Sendable {
    var handler: ((URLRequest) -> (Data, Int))?
    private(set) var requests: [URLRequest] = []
    private let lock = NSLock()

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { requests.append(request) }
        let (data, status) = handler?(request) ?? (Data(), 200)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil
        )!
        return (data, response)
    }

    func requestCount(containing substring: String) -> Int {
        lock.withLock {
            requests.filter { $0.url?.absoluteString.contains(substring) == true }.count
        }
    }
}

/// Answers token exchange with a canned access token and the FCM send
/// with a canned status.
func fcmSuccessHandler(accessToken: String = "ya29.test-token") -> (URLRequest) -> (Data, Int) {
    { request in
        let url = request.url?.absoluteString ?? ""
        if url.contains("oauth2.googleapis.com") {
            return (Data("{\"access_token\":\"\(accessToken)\",\"expires_in\":3600,\"token_type\":\"Bearer\"}".utf8), 200)
        }
        if url.contains("fcm.googleapis.com") {
            return (Data("{\"name\":\"projects/motomirror-test/messages/123\"}".utf8), 200)
        }
        return (Data(), 404)
    }
}

final class FcmServiceAccountTests: XCTestCase {
    func testParseValidServiceAccount() throws {
        let account = try testServiceAccount()
        XCTAssertEqual(account.type, "service_account")
        XCTAssertEqual(account.projectID, "motomirror-test")
        XCTAssertEqual(account.clientEmail, "test@motomirror-test.iam.gserviceaccount.com")
        XCTAssertTrue(account.privateKey.contains("BEGIN PRIVATE KEY"))
    }

    func testParseRejectsWrongType() {
        let json = """
        {"type":"authorized_user","project_id":"p","private_key":"k","client_email":"e@example.com"}
        """
        XCTAssertThrowsError(try FcmServiceAccount.parse(from: Data(json.utf8))) { error in
            XCTAssertEqual(error as? FcmError, .invalidServiceAccount(
                "The service-account JSON has type \"authorized_user\"; expected \"service_account\"."
            ))
        }
    }

    func testParseRejectsMissingFields() {
        for json in [
            "{\"type\":\"service_account\",\"private_key\":\"k\",\"client_email\":\"e@example.com\"}",
            "{\"type\":\"service_account\",\"project_id\":\"p\",\"client_email\":\"e@example.com\"}",
            "{\"type\":\"service_account\",\"project_id\":\"p\",\"private_key\":\"k\"}",
            "not json",
        ] {
            XCTAssertThrowsError(
                try FcmServiceAccount.parse(from: Data(json.utf8)),
                "Should reject: \(json)"
            ) { error in
                XCTAssertTrue(error is FcmError, "\(error)")
            }
        }
    }

    func testLoadIfPresentMissingFileIsNil() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("motomirror-no-such-account-\(UUID().uuidString).json")
        XCTAssertNil(try FcmServiceAccount.loadIfPresent(at: url))
        XCTAssertNil(try FcmPushSender.makeFromFile(at: url))
    }

    func testLoadInvalidFileThrows() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("motomirror-bad-account-\(UUID().uuidString).json")
        try Data("{\"type\":\"authorized_user\"}".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try FcmServiceAccount.load(from: url))
        XCTAssertThrowsError(try FcmPushSender.makeFromFile(at: url))
    }
}

final class FcmWakeMessageTests: XCTestCase {
    func testWakeMessageExactShape() throws {
        let data = try FcmWakeMessage.jsonData(token: "fcm-token-123")
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let message = try XCTUnwrap(json["message"] as? [String: Any])
        XCTAssertEqual(message["token"] as? String, "fcm-token-123")
        XCTAssertNil(json["notification"], "Wake messages are data-only.")
        let payload = try XCTUnwrap(message["data"] as? [String: String])
        XCTAssertEqual(payload, ["type": "wake", "sender": "motomirror-mac"])
        let android = try XCTUnwrap(message["android"] as? [String: String])
        XCTAssertEqual(android, ["priority": "high"])
        XCTAssertEqual(Set(message.keys), ["token", "data", "android"])
    }

    func testWakeMessageURLUsesProjectID() {
        XCTAssertEqual(
            FcmWakeMessage.url(projectID: "motomirror-test").absoluteString,
            "https://fcm.googleapis.com/v1/projects/motomirror-test/messages:send"
        )
    }
}

final class FcmJWTTests: XCTestCase {
    func testBase64URLHasNoPaddingOrUnsafeCharacters() {
        // 0xfb 0xff -> standard base64 "+/8=" -> base64url "-_8".
        XCTAssertEqual(FcmJWT.base64URLEncode(Data([0xfb, 0xff])), "-_8")
        XCTAssertEqual(FcmJWT.base64URLEncode(Data([0x01])), "AQ")
        XCTAssertEqual(FcmJWT.base64URLEncode(Data()), "")
    }

    func testHeaderConstruction() throws {
        let header = try JSONSerialization.jsonObject(with: FcmJWT.headerData()) as? [String: String]
        XCTAssertEqual(header, ["alg": "RS256", "typ": "JWT"])
    }

    func testPayloadClaimsAndExpiry() throws {
        let account = try testServiceAccount()
        let issuedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let payload = try JSONSerialization.jsonObject(
            with: FcmJWT.payloadData(account: account, issuedAt: issuedAt)
        ) as? [String: Any]
        XCTAssertEqual(payload?["iss"] as? String, account.clientEmail)
        XCTAssertEqual(payload?["sub"] as? String, account.clientEmail)
        XCTAssertEqual(payload?["aud"] as? String, "https://oauth2.googleapis.com/token")
        XCTAssertEqual(payload?["scope"] as? String, "https://www.googleapis.com/auth/firebase.messaging")
        XCTAssertEqual(payload?["iat"] as? Int, 1_700_000_000)
        XCTAssertEqual(payload?["exp"] as? Int, 1_700_003_600)
    }

    func testUnsignedTokenHasTwoSegments() throws {
        let account = try testServiceAccount()
        let unsigned = try FcmJWT.unsignedToken(
            account: account, issuedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        XCTAssertEqual(unsigned.split(separator: ".").count, 2)
        // The payload segment decodes to the same claims.
        let payloadSegment = String(unsigned.split(separator: ".")[1])
        let padded = payloadSegment
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
            + String(repeating: "=", count: (4 - payloadSegment.count % 4) % 4)
        let payloadData = try XCTUnwrap(Data(base64Encoded: padded))
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: payloadData) as? [String: Any]
        )
        XCTAssertEqual(payload["iss"] as? String, account.clientEmail)
    }

    func testDERExtractionFromPEM() throws {
        let account = try testServiceAccount()
        let der = try XCTUnwrap(FcmJWT.derData(fromPEM: account.privateKey))
        XCTAssertEqual(der, Data("fake-key".utf8))
        XCTAssertNil(FcmJWT.derData(fromPEM: "not a pem at all"))
        XCTAssertNil(FcmJWT.derData(fromPEM: ""))
    }

    func testSigningUnavailableOnLinux() throws {
        #if !canImport(Security)
        let account = try testServiceAccount()
        XCTAssertThrowsError(
            try FcmJWT.sign(unsignedToken: "header.payload", privateKeyPEM: account.privateKey)
        ) { error in
            XCTAssertEqual(error as? FcmError, .signingUnavailable)
        }
        #endif
    }
}

final class FcmTokenStoreTests: XCTestCase {
    func testUserDefaultsFcmTokenRoundTrip() async throws {
        let defaults = UserDefaults(suiteName: "MotoMirrorFcmTests")!
        for key in defaults.dictionaryRepresentation().keys {
            defaults.removeObject(forKey: key)
        }
        let store = UserDefaultsCompanionTokenStore(defaults: defaults)
        let deviceID = "moto-g85-7f3a"
        let initiallyEmpty = await store.fcmToken(for: deviceID)
        XCTAssertNil(initiallyEmpty)

        try await store.save(fcmToken: "fcm-first", for: deviceID)
        let first = await store.fcmToken(for: deviceID)
        XCTAssertEqual(first, "fcm-first")
        // Overwrite: a rotated token replaces the old one.
        try await store.save(fcmToken: "fcm-rotated", for: deviceID)
        let rotated = await store.fcmToken(for: deviceID)
        XCTAssertEqual(rotated, "fcm-rotated")
        // The pairing token is stored independently.
        let noPairingYet = await store.token(for: deviceID)
        XCTAssertNil(noPairingYet)
        try await store.save(token: "pair-123", for: deviceID)
        let pairing = await store.token(for: deviceID)
        XCTAssertEqual(pairing, "pair-123")
        let stillFcm = await store.fcmToken(for: deviceID)
        XCTAssertEqual(stillFcm, "fcm-rotated")

        await store.deleteFcmToken(for: deviceID)
        let deletedFcm = await store.fcmToken(for: deviceID)
        XCTAssertNil(deletedFcm)
        let pairingAfterDelete = await store.token(for: deviceID)
        XCTAssertEqual(pairingAfterDelete, "pair-123")
        await store.deleteToken(for: deviceID)
        let deletedPairing = await store.token(for: deviceID)
        XCTAssertNil(deletedPairing)
    }

    func testUserDefaultsFcmTokenEmptySaveThrows() async {
        let defaults = UserDefaults(suiteName: "MotoMirrorFcmTests")!
        let store = UserDefaultsCompanionTokenStore(defaults: defaults)
        do {
            try await store.save(fcmToken: "", for: "moto-g85-7f3a")
            XCTFail("Empty FCM token must throw")
        } catch let error as MotoMirrorError {
            if case .invalidInput = error { /* expected */ }
            else { XCTFail("Wrong error: \(error)") }
        } catch {
            XCTFail("Wrong error type: \(error)")
        }
    }
}

final class FcmPushSenderTests: XCTestCase {
    private func makeSender(
        transport: FakeFcmHTTPTransport
    ) throws -> FcmPushSender {
        FcmPushSender(
            serviceAccount: try testServiceAccount(),
            transport: transport,
            jwtSigner: { _, _ in "fake.jwt.signature" }
        )
    }

    func testSendWakePostsExactMessageAndCachesAccessToken() async throws {
        let transport = FakeFcmHTTPTransport()
        transport.handler = fcmSuccessHandler()
        let sender = try makeSender(transport: transport)

        try await sender.sendWake(token: "fcm-token-123")
        try await sender.sendWake(token: "fcm-token-123")

        // The access token is minted once and cached for the second push.
        XCTAssertEqual(transport.requestCount(containing: "oauth2.googleapis.com"), 1)
        XCTAssertEqual(transport.requestCount(containing: "fcm.googleapis.com"), 2)

        let sendRequest = try XCTUnwrap(
            transport.requests.first { $0.url?.absoluteString.contains("fcm.googleapis.com") == true }
        )
        XCTAssertEqual(sendRequest.httpMethod, "POST")
        XCTAssertEqual(sendRequest.value(forHTTPHeaderField: "Authorization"), "Bearer ya29.test-token")
        XCTAssertEqual(sendRequest.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try XCTUnwrap(sendRequest.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let message = try XCTUnwrap(json["message"] as? [String: Any])
        XCTAssertEqual(message["token"] as? String, "fcm-token-123")
        XCTAssertEqual(message["data"] as? [String: String], ["type": "wake", "sender": "motomirror-mac"])
        XCTAssertEqual(message["android"] as? [String: String], ["priority": "high"])
    }

    func testSendWakeNotRegisteredError() async throws {
        let transport = FakeFcmHTTPTransport()
        transport.handler = { request in
            if request.url?.absoluteString.contains("oauth2.googleapis.com") == true {
                return (Data("{\"access_token\":\"ya29.test-token\",\"expires_in\":3600}".utf8), 200)
            }
            return (Data("{\"error\":{\"code\":404,\"status\":\"NOT_FOUND\",\"message\":\"Requested entity was not found.\"}}".utf8), 404)
        }
        let sender = try makeSender(transport: transport)
        do {
            try await sender.sendWake(token: "fcm-stale-token")
            XCTFail("A 404 push must throw")
        } catch let error as FcmError {
            XCTAssertTrue(error.isNotRegistered, "\(error)")
            if case .pushFailed(let status, let code, _) = error {
                XCTAssertEqual(status, 404)
                XCTAssertEqual(code, "NOT_FOUND")
            } else {
                XCTFail("Wrong error: \(error)")
            }
        }
    }

    func testTokenExchangeFailure() async throws {
        let transport = FakeFcmHTTPTransport()
        transport.handler = { _ in
            (Data("{\"error\":{\"status\":\"UNAVAILABLE\",\"message\":\"Service unavailable.\"}}".utf8), 503)
        }
        let sender = try makeSender(transport: transport)
        do {
            try await sender.sendWake(token: "fcm-token-123")
            XCTFail("A failed token exchange must throw")
        } catch let error as FcmError {
            if case .tokenExchangeFailed = error { /* expected */ }
            else { XCTFail("Wrong error: \(error)") }
        }
    }
}

// MARK: - FCM token capture in hello / pair

final class CompanionFcmTokenCaptureTests: XCTestCase {
    func testHelloResultDecodesFcmToken() throws {
        let result = try CompanionMessageCodec.decode(
            CompanionHelloResult.self, from: Data(helloResultWithFcmJSON.utf8)
        )
        XCTAssertEqual(result.fcmToken, "fcm-abc-123")
        XCTAssertEqual(result.device?.id, "moto-g85-7f3a")
        // And a hello without the field decodes with nil, not an error.
        let plain = try CompanionMessageCodec.decode(
            CompanionHelloResult.self, from: Data(helloResultJSON.utf8)
        )
        XCTAssertNil(plain.fcmToken)
    }

    func testPairResultDecodesFcmToken() throws {
        let data = Data("{\"type\":\"pair_result\",\"id\":\"p1\",\"ok\":true,\"token\":\"tok-123\",\"fcm_token\":\"fcm-pair-1\"}".utf8)
        let result = try CompanionMessageCodec.decode(CompanionPairResult.self, from: data)
        XCTAssertEqual(try result.requireOK(), "tok-123")
        XCTAssertEqual(result.fcmToken, "fcm-pair-1")
        let without = try CompanionMessageCodec.decode(
            CompanionPairResult.self,
            from: Data("{\"type\":\"pair_result\",\"ok\":true,\"token\":\"tok-123\"}".utf8)
        )
        XCTAssertNil(without.fcmToken)
    }

    func testHelloStoresFcmToken() async throws {
        let factory = FakeCompanionSocketFactory()
        factory.replyHandler = { text in
            guard let data = text.data(using: .utf8),
                  let type = try? CompanionMessageCodec.messageType(of: data),
                  type == "hello"
            else { return [] }
            return [.text(helloResultWithFcmJSON)]
        }
        let store = MemoryTokenStore()
        let client = CompanionClient(socketFactory: factory, tokenStore: store)
        await client.updateEndpoints([
            CompanionEndpoint(host: "192.168.1.5", deviceID: "moto-g85-7f3a")
        ])
        let devices = try await client.devices()
        XCTAssertEqual(devices.count, 1)
        let helloFcm = await store.fcmToken(for: "moto-g85-7f3a")
        XCTAssertEqual(helloFcm, "fcm-abc-123")
    }

    func testHelloWithoutFcmTokenStoresNothing() async throws {
        let factory = FakeCompanionSocketFactory()
        factory.replyHandler = standardReplyHandler
        let store = MemoryTokenStore()
        let client = CompanionClient(socketFactory: factory, tokenStore: store)
        await client.updateEndpoints([
            CompanionEndpoint(host: "192.168.1.5", deviceID: "moto-g85-7f3a")
        ])
        _ = try await client.devices()
        let noFcm = await store.fcmToken(for: "moto-g85-7f3a")
        XCTAssertNil(noFcm)
    }

    func testPairStoresFcmToken() async throws {
        let factory = FakeCompanionSocketFactory()
        factory.replyHandler = { text in
            guard let data = text.data(using: .utf8),
                  let type = try? CompanionMessageCodec.messageType(of: data)
            else { return [] }
            switch type {
            case "pair":
                let id = requestID(from: data).map { ",\"id\":\"\($0)\"" } ?? ""
                return [.text("{\"type\":\"pair_result\"\(id),\"ok\":true,\"token\":\"tok-123\",\"fcm_token\":\"fcm-pair-1\"}")]
            case "hello":
                return [.text(helloResultJSON)]
            default:
                return []
            }
        }
        let store = MemoryTokenStore()
        let client = CompanionClient(socketFactory: factory, tokenStore: store)
        _ = try await client.pair(host: "192.168.1.5", port: 17431, code: "123456")
        let savedPairing = await store.token(for: "moto-g85-7f3a")
        XCTAssertEqual(savedPairing, "tok-123")
        let savedFcm = await store.fcmToken(for: "moto-g85-7f3a")
        XCTAssertEqual(savedFcm, "fcm-pair-1")
    }
}

// MARK: - Wake with FCM

/// Thread-safe log collector for wake tests (avoids mutating a captured
/// var from a @Sendable log closure).
final class LogCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.withLock { lines.append(line) }
    }

    var snapshot: [String] {
        lock.withLock { lines }
    }

    func contains(_ substring: String) -> Bool {
        snapshot.contains { $0.contains(substring) }
    }
}

/// Thread-safe counter shared by a stateful fake reply handler.
final class HelloAttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var count = 0

    func next() -> Int {
        lock.withLock { count += 1; return count }
    }
}

final class CompanionWakeFcmTests: XCTestCase {
    private static let notPairedJSON =
        "{\"type\":\"hello_result\",\"ok\":false,\"error\":\"not_paired\",\"message\":\"Pair first.\"}"

    private func makeClient(
        replyHandler: @escaping @Sendable (String) -> [CompanionSocketMessage]
    ) -> (CompanionClient, MemoryTokenStore) {
        let factory = FakeCompanionSocketFactory()
        factory.replyHandler = replyHandler
        let store = MemoryTokenStore()
        let client = CompanionClient(socketFactory: factory, tokenStore: store)
        return (client, store)
    }

    private func fcmConfig(
        store: MemoryTokenStore,
        transport: FakeFcmHTTPTransport,
        token: String = "fcm-token-123"
    ) throws -> FcmWakeConfig {
        var config = FcmWakeConfig(
            sender: FcmPushSender(
                serviceAccount: try testServiceAccount(),
                transport: transport,
                jwtSigner: { _, _ in "fake.jwt.signature" }
            ),
            fcmToken: token,
            tokenStore: store,
            deviceID: "moto-g85-7f3a"
        )
        config.waitAfterPushSeconds = 0
        return config
    }

    private func fastPolicy(maxAttempts: Int = 3) -> ReconnectPolicy {
        ReconnectPolicy(maxAttempts: maxAttempts, baseDelaySeconds: 0, maxDelaySeconds: 0)
    }

    func testFcmConfigIsNilWithoutStoredToken() async {
        let store = MemoryTokenStore()
        let config = await CompanionWake.fcmConfig(forDeviceID: "moto-g85-7f3a", tokenStore: store)
        XCTAssertNil(config, "No stored token means no FCM config.")
    }

    func testFcmConfigIsNilWithoutServiceAccountFile() async throws {
        // A stored token alone is not enough: with no service-account
        // file, no sender can be built and the config is nil.
        let store = MemoryTokenStore()
        try await store.save(fcmToken: "fcm-token-123", for: "moto-g85-7f3a")
        guard !FileManager.default.fileExists(atPath: FcmServiceAccount.defaultURL.path) else {
            // A real service-account file exists on this machine; the
            // no-file case cannot be exercised here.
            return
        }
        let config = await CompanionWake.fcmConfig(forDeviceID: "moto-g85-7f3a", tokenStore: store)
        XCTAssertNil(config)
    }

    func testWakeDirectOnlyWhenFcmUnconfigured() async throws {
        // No FCM config: the phone answers on the first direct connect,
        // so no push is ever attempted.
        let (client, _) = makeClient(replyHandler: standardReplyHandler)
        let logs = LogCollector()
        let woken = await CompanionWake.wake(
            client: client,
            endpoint: CompanionEndpoint(host: "192.168.1.5", port: 17431),
            policy: fastPolicy(maxAttempts: 2),
            fcm: nil,
            log: { logs.append($0) }
        )
        XCTAssertTrue(woken)
        XCTAssertTrue(logs.snapshot.isEmpty, "A first-attempt success logs nothing: \(logs.snapshot)")
    }

    func testWakeDirectOnlyRetriesAndLogsWhenUnconfigured() async {
        // Direct connect always fails and there is no FCM: retries only,
        // with a clear "not configured" log line.
        let (client, _) = makeClient { text in
            guard let data = text.data(using: .utf8),
                  let type = try? CompanionMessageCodec.messageType(of: data),
                  type == "hello"
            else { return [] }
            return [.text(Self.notPairedJSON)]
        }
        let logs = LogCollector()
        let woken = await CompanionWake.wake(
            client: client,
            endpoint: CompanionEndpoint(host: "192.168.1.5", port: 17431),
            policy: fastPolicy(maxAttempts: 2),
            fcm: nil,
            log: { logs.append($0) }
        )
        XCTAssertFalse(woken)
        XCTAssertTrue(logs.contains("FCM wake is not configured"), "\(logs.snapshot)")
    }

    func testWakeSendsPushAfterFailedDirectConnectThenRetries() async throws {
        // First hello fails (service asleep), then the phone answers.
        let counter = HelloAttemptCounter()
        let (client, store) = makeClient { text in
            guard let data = text.data(using: .utf8),
                  let type = try? CompanionMessageCodec.messageType(of: data),
                  type == "hello"
            else { return [] }
            return counter.next() == 1
                ? [.text(Self.notPairedJSON)]
                : [.text(helloResultJSON)]
        }
        let transport = FakeFcmHTTPTransport()
        transport.handler = fcmSuccessHandler()
        let config = try fcmConfig(store: store, transport: transport)
        let logs = LogCollector()
        let woken = await CompanionWake.wake(
            client: client,
            endpoint: CompanionEndpoint(host: "192.168.1.5", port: 17431),
            policy: fastPolicy(maxAttempts: 3),
            fcm: config,
            log: { logs.append($0) }
        )
        XCTAssertTrue(woken)
        XCTAssertEqual(transport.requestCount(containing: "fcm.googleapis.com"), 1,
                       "Exactly one wake push after the failed direct connect.")
        XCTAssertTrue(logs.contains("FCM wake push sent"), "\(logs.snapshot)")
    }

    func testFailedPushNeverFailsWake() async throws {
        // The push fails (token exchange down) but the phone answers on
        // the retry: wake still succeeds.
        let counter = HelloAttemptCounter()
        let (client, store) = makeClient { text in
            guard let data = text.data(using: .utf8),
                  let type = try? CompanionMessageCodec.messageType(of: data),
                  type == "hello"
            else { return [] }
            return counter.next() == 1
                ? [.text(Self.notPairedJSON)]
                : [.text(helloResultJSON)]
        }
        let transport = FakeFcmHTTPTransport()
        transport.handler = { _ in (Data(), 503) }
        let config = try fcmConfig(store: store, transport: transport)
        let logs = LogCollector()
        let woken = await CompanionWake.wake(
            client: client,
            endpoint: CompanionEndpoint(host: "192.168.1.5", port: 17431),
            policy: fastPolicy(maxAttempts: 3),
            fcm: config,
            log: { logs.append($0) }
        )
        XCTAssertTrue(woken)
        XCTAssertTrue(logs.contains("FCM wake push failed"), "\(logs.snapshot)")
    }

    func testNotRegisteredClearsStoredToken() async throws {
        // Direct connect never answers and FCM says the token is gone:
        // wake fails, but the stale token is cleared for the next hello.
        let (client, store) = makeClient { text in
            guard let data = text.data(using: .utf8),
                  let type = try? CompanionMessageCodec.messageType(of: data),
                  type == "hello"
            else { return [] }
            return [.text(Self.notPairedJSON)]
        }
        try await store.save(fcmToken: "fcm-stale-token", for: "moto-g85-7f3a")
        let transport = FakeFcmHTTPTransport()
        transport.handler = { request in
            if request.url?.absoluteString.contains("oauth2.googleapis.com") == true {
                return (Data("{\"access_token\":\"ya29.test-token\",\"expires_in\":3600}".utf8), 200)
            }
            return (Data("{\"error\":{\"code\":404,\"status\":\"NOT_FOUND\",\"message\":\"Requested entity was not found.\"}}".utf8), 404)
        }
        let config = try fcmConfig(store: store, transport: transport, token: "fcm-stale-token")
        let logs = LogCollector()
        let woken = await CompanionWake.wake(
            client: client,
            endpoint: CompanionEndpoint(host: "192.168.1.5", port: 17431),
            policy: fastPolicy(maxAttempts: 2),
            fcm: config,
            log: { logs.append($0) }
        )
        XCTAssertFalse(woken)
        let clearedToken = await store.fcmToken(for: "moto-g85-7f3a")
        XCTAssertNil(clearedToken, "Stale token must be cleared.")
        XCTAssertTrue(logs.contains("no longer registered"), "\(logs.snapshot)")
    }
}

// MARK: - Relay transport (phase 4)

final class RelayConfigTests: XCTestCase {
    private static let relayURL = "wss://relay.example.test/mirror"

    private func tempFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("motomirror-relay-\(UUID().uuidString).json")
    }

    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    func testLoadFromFileWinsOverEnv() throws {
        let file = tempFileURL()
        defer { try? FileManager.default.removeItem(at: file) }
        try write("{\"url\": \"\(Self.relayURL)\"}", to: file)
        let loaded = RelayConfig.load(
            fileURL: file,
            environment: [RelayConfig.environmentVariable: "wss://other.example.test/mirror"]
        )
        XCTAssertEqual(loaded?.absoluteString, Self.relayURL)
    }

    func testLoadFromEnvWhenFileAbsent() {
        let loaded = RelayConfig.load(
            fileURL: tempFileURL(), // never written
            environment: [RelayConfig.environmentVariable: Self.relayURL]
        )
        XCTAssertEqual(loaded?.absoluteString, Self.relayURL)
    }

    func testLoadReturnsNilWhenNeitherConfigured() {
        XCTAssertNil(RelayConfig.load(fileURL: tempFileURL(), environment: [:]))
    }

    func testInvalidJSONFallsBackToEnv() throws {
        let file = tempFileURL()
        defer { try? FileManager.default.removeItem(at: file) }
        try write("{not json", to: file)
        let loaded = RelayConfig.load(
            fileURL: file,
            environment: [RelayConfig.environmentVariable: Self.relayURL]
        )
        XCTAssertEqual(loaded?.absoluteString, Self.relayURL)
    }

    func testInvalidJSONAndNoEnvReturnsNil() throws {
        let file = tempFileURL()
        defer { try? FileManager.default.removeItem(at: file) }
        try write("{not json", to: file)
        XCTAssertNil(RelayConfig.load(fileURL: file, environment: [:]))
    }

    func testMissingURLKeyFallsBackToEnv() throws {
        let file = tempFileURL()
        defer { try? FileManager.default.removeItem(at: file) }
        try write("{\"other\": \"x\"}", to: file)
        let loaded = RelayConfig.load(
            fileURL: file,
            environment: [RelayConfig.environmentVariable: Self.relayURL]
        )
        XCTAssertEqual(loaded?.absoluteString, Self.relayURL)
        XCTAssertNil(RelayConfig.load(fileURL: file, environment: [:]))
    }

    func testNonWebSocketSchemeRejected() throws {
        // An https URL is not a relay URL, in either source.
        let file = tempFileURL()
        defer { try? FileManager.default.removeItem(at: file) }
        try write("{\"url\": \"https://relay.example.test/mirror\"}", to: file)
        XCTAssertNil(RelayConfig.load(fileURL: file, environment: [:]))
        XCTAssertNil(RelayConfig.load(
            fileURL: tempFileURL(),
            environment: [RelayConfig.environmentVariable: "http://relay.example.test/mirror"]
        ))
        XCTAssertNil(RelayConfig.load(
            fileURL: tempFileURL(),
            environment: [RelayConfig.environmentVariable: ""]
        ))
        XCTAssertNil(RelayConfig.load(
            fileURL: tempFileURL(),
            environment: [RelayConfig.environmentVariable: "not a url"]
        ))
    }

    func testBareHostGetsMirrorPath() {
        let loaded = RelayConfig.load(
            fileURL: tempFileURL(),
            environment: [RelayConfig.environmentVariable: "wss://relay.example.test"]
        )
        XCTAssertEqual(loaded?.absoluteString, "wss://relay.example.test/mirror")
        // A ws:// URL is accepted too (plain relay behind a tunnel).
        let plain = RelayConfig.load(
            fileURL: tempFileURL(),
            environment: [RelayConfig.environmentVariable: "ws://relay.example.test/mirror"]
        )
        XCTAssertEqual(plain?.absoluteString, "ws://relay.example.test/mirror")
    }
}

final class RelayHelloTests: XCTestCase {
    func testRelayHelloExactShape() throws {
        let text = try RelayHello.jsonText(token: "pairing-token-abc")
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        )
        XCTAssertEqual(Set(json.keys), ["type", "role", "token"], "relay_hello carries exactly these fields.")
        XCTAssertEqual(json["type"] as? String, "relay_hello")
        XCTAssertEqual(json["role"] as? String, "mac")
        XCTAssertEqual(json["token"] as? String, "pairing-token-abc")
    }
}

final class RelayConnectorTests: XCTestCase {
    func testConnectSendsRelayHelloFirst() async throws {
        let factory = FakeCompanionSocketFactory()
        let connector = RelayConnector(socketFactory: factory)
        let relayURL = URL(string: "wss://relay.example.test/mirror")!
        let socket = try await connector.connect(url: relayURL, token: "pairing-token-abc")
        XCTAssertEqual(factory.connectedURLs, [relayURL])
        let sent = try XCTUnwrap((socket as? FakeCompanionSocket)?.sentTexts)
        XCTAssertEqual(sent.count, 1, "relay_hello is the first (and only) frame sent by the connector.")
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(sent[0].utf8)) as? [String: Any]
        )
        XCTAssertEqual(json["type"] as? String, "relay_hello")
        XCTAssertEqual(json["role"] as? String, "mac")
        XCTAssertEqual(json["token"] as? String, "pairing-token-abc")
    }
}

final class CompanionWakeRelayTests: XCTestCase {
    private static let notPairedJSON =
        "{\"type\":\"hello_result\",\"ok\":false,\"error\":\"not_paired\",\"message\":\"Pair first.\"}"
    private static let relayURL = URL(string: "wss://relay.example.test/mirror")!
    private static let directURL = URL(string: "ws://192.168.1.5:17431/mirror")!

    private func makeClient(
        replyHandler: @escaping @Sendable (String) -> [CompanionSocketMessage]
    ) -> (CompanionClient, MemoryTokenStore, FakeCompanionSocketFactory) {
        let factory = FakeCompanionSocketFactory()
        factory.replyHandler = replyHandler
        let store = MemoryTokenStore()
        let client = CompanionClient(socketFactory: factory, tokenStore: store)
        return (client, store, factory)
    }

    private func endpoint() -> CompanionEndpoint {
        CompanionEndpoint(host: "192.168.1.5", port: 17431, deviceID: "moto-g85-7f3a")
    }

    private func relayConfig(pairingTimeoutSeconds: TimeInterval = 10) -> RelayWakeConfig {
        RelayWakeConfig(url: Self.relayURL, pairingTimeoutSeconds: pairingTimeoutSeconds)
    }

    private func fcmConfig(
        store: MemoryTokenStore,
        transport: FakeFcmHTTPTransport,
        token: String = "fcm-token-123"
    ) throws -> FcmWakeConfig {
        var config = FcmWakeConfig(
            sender: FcmPushSender(
                serviceAccount: try testServiceAccount(),
                transport: transport,
                jwtSigner: { _, _ in "fake.jwt.signature" }
            ),
            fcmToken: token,
            tokenStore: store,
            deviceID: "moto-g85-7f3a"
        )
        config.waitAfterPushSeconds = 0
        return config
    }

    private func fastPolicy(maxAttempts: Int = 3) -> ReconnectPolicy {
        ReconnectPolicy(maxAttempts: maxAttempts, baseDelaySeconds: 0, maxDelaySeconds: 0)
    }

    func testRelayTriedAfterDirectFails() async throws {
        // Direct hello fails, then the phone answers over the relay.
        let counter = HelloAttemptCounter()
        let (client, store, factory) = makeClient { text in
            guard let data = text.data(using: .utf8),
                  let type = try? CompanionMessageCodec.messageType(of: data),
                  type == "hello"
            else { return [] }
            return counter.next() == 1
                ? [.text(Self.notPairedJSON)]
                : [.text(helloResultJSON)]
        }
        try await store.save(token: "pairing-token-abc", for: "moto-g85-7f3a")
        let logs = LogCollector()
        let woken = await CompanionWake.wake(
            client: client,
            endpoint: endpoint(),
            policy: fastPolicy(maxAttempts: 3),
            fcm: nil,
            relay: relayConfig(),
            log: { logs.append($0) }
        )
        XCTAssertTrue(woken)
        // Direct first, relay second — and nothing else.
        XCTAssertEqual(factory.connectedURLs, [Self.directURL, Self.relayURL])
        // The relay socket's first frame is relay_hello, before hello.
        let relaySocket = try XCTUnwrap(factory.sockets.last)
        let first = try XCTUnwrap(relaySocket.sentTexts.first)
        let hello = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any]
        )
        XCTAssertEqual(hello["type"] as? String, "relay_hello")
        XCTAssertEqual(hello["token"] as? String, "pairing-token-abc")
        XCTAssertTrue(logs.contains("trying the relay"), "\(logs.snapshot)")
    }

    func testRelaySkippedWhenDirectSucceeds() async throws {
        let (client, store, factory) = makeClient(replyHandler: standardReplyHandler)
        try await store.save(token: "pairing-token-abc", for: "moto-g85-7f3a")
        let woken = await CompanionWake.wake(
            client: client,
            endpoint: endpoint(),
            policy: fastPolicy(maxAttempts: 2),
            fcm: nil,
            relay: relayConfig(),
            log: { _ in }
        )
        XCTAssertTrue(woken)
        XCTAssertEqual(factory.connectedURLs, [Self.directURL], "A first-attempt direct success never dials the relay.")
    }

    func testRelaySkippedWithoutPairingToken() async {
        // No stored pairing token: the relay cannot pair, so it is never
        // dialled and the wake falls back to direct retries.
        let (client, _, factory) = makeClient { text in
            guard let data = text.data(using: .utf8),
                  let type = try? CompanionMessageCodec.messageType(of: data),
                  type == "hello"
            else { return [] }
            return [.text(Self.notPairedJSON)]
        }
        let logs = LogCollector()
        let woken = await CompanionWake.wake(
            client: client,
            endpoint: endpoint(),
            policy: fastPolicy(maxAttempts: 2),
            fcm: nil,
            relay: relayConfig(),
            log: { logs.append($0) }
        )
        XCTAssertFalse(woken)
        XCTAssertFalse(factory.connectedURLs.contains(Self.relayURL), "No pairing token means no relay dial.")
        XCTAssertTrue(logs.contains("Relay connect failed"), "\(logs.snapshot)")
    }

    func testFailedRelayNeverFailsWake() async throws {
        // Direct fails, the relay dial fails, the FCM push goes out, and
        // the phone answers on the direct retry: wake still succeeds and
        // exactly one push was sent.
        let counter = HelloAttemptCounter()
        let (client, store, factory) = makeClient { text in
            guard let data = text.data(using: .utf8),
                  let type = try? CompanionMessageCodec.messageType(of: data),
                  type == "hello"
            else { return [] }
            return counter.next() == 1
                ? [.text(Self.notPairedJSON)]
                : [.text(helloResultJSON)]
        }
        factory.shouldFail = { $0.scheme == "wss" }
        try await store.save(token: "pairing-token-abc", for: "moto-g85-7f3a")
        let transport = FakeFcmHTTPTransport()
        transport.handler = fcmSuccessHandler()
        let config = try fcmConfig(store: store, transport: transport)
        let logs = LogCollector()
        let woken = await CompanionWake.wake(
            client: client,
            endpoint: endpoint(),
            policy: fastPolicy(maxAttempts: 3),
            fcm: config,
            relay: relayConfig(),
            log: { logs.append($0) }
        )
        XCTAssertTrue(woken)
        XCTAssertEqual(transport.requestCount(containing: "fcm.googleapis.com"), 1,
                       "Exactly one wake push.")
        XCTAssertEqual(factory.connectedURLs, [Self.directURL, Self.relayURL, Self.directURL])
        XCTAssertTrue(logs.contains("Relay connect failed"), "\(logs.snapshot)")
        XCTAssertTrue(logs.contains("FCM wake push sent"), "\(logs.snapshot)")
    }

    func testRetriesAlternateRelayAndDirectWithFcmSentOnce() async throws {
        // Nothing ever answers. The retry loop must alternate relay and
        // direct, and the FCM push must still go out exactly once.
        let (client, store, factory) = makeClient { text in
            guard let data = text.data(using: .utf8),
                  let type = try? CompanionMessageCodec.messageType(of: data),
                  type == "hello"
            else { return [] }
            return [.text(Self.notPairedJSON)]
        }
        factory.shouldFail = { $0.scheme == "wss" }
        try await store.save(token: "pairing-token-abc", for: "moto-g85-7f3a")
        let transport = FakeFcmHTTPTransport()
        transport.handler = fcmSuccessHandler()
        let config = try fcmConfig(store: store, transport: transport)
        let woken = await CompanionWake.wake(
            client: client,
            endpoint: endpoint(),
            policy: fastPolicy(maxAttempts: 4),
            fcm: config,
            relay: relayConfig(),
            log: { _ in }
        )
        XCTAssertFalse(woken)
        XCTAssertEqual(transport.requestCount(containing: "fcm.googleapis.com"), 1,
                       "The FCM push is sent at most once per wake attempt.")
        // direct(1), relay, [FCM], direct(2), relay(3), direct(4).
        XCTAssertEqual(factory.connectedURLs, [
            Self.directURL, Self.relayURL, Self.directURL, Self.relayURL, Self.directURL
        ])
    }

    func testRelayAndFcmSkippedWhenUnconfigured() async {
        // Neither relay nor FCM: direct retries only, no relay dial.
        let (client, _, factory) = makeClient { text in
            guard let data = text.data(using: .utf8),
                  let type = try? CompanionMessageCodec.messageType(of: data),
                  type == "hello"
            else { return [] }
            return [.text(Self.notPairedJSON)]
        }
        let logs = LogCollector()
        let woken = await CompanionWake.wake(
            client: client,
            endpoint: endpoint(),
            policy: fastPolicy(maxAttempts: 2),
            fcm: nil,
            relay: nil,
            log: { logs.append($0) }
        )
        XCTAssertFalse(woken)
        XCTAssertEqual(factory.connectedURLs, [Self.directURL, Self.directURL])
        XCTAssertTrue(logs.contains("FCM wake is not configured"), "\(logs.snapshot)")
    }

    func testRelayPhoneNeverArrivesFailsCleanly() async throws {
        // The relay dials fine but the phone never dials in, so the
        // session hello over the relay times out; the wake then succeeds
        // on the direct retry. The relay wait is bounded by the pairing
        // timeout, not the relay's 60 s unpaired window.
        let counter = HelloAttemptCounter()
        let (client, store, factory) = makeClient { text in
            guard let data = text.data(using: .utf8),
                  let type = try? CompanionMessageCodec.messageType(of: data),
                  type == "hello"
            else { return [] }
            switch counter.next() {
            case 1: return [.text(Self.notPairedJSON)] // direct attempt 1
            case 2: return [] // relay attempt: phone never arrives, no reply
            default: return [.text(helloResultJSON)] // direct retry
            }
        }
        try await store.save(token: "pairing-token-abc", for: "moto-g85-7f3a")
        let woken = await CompanionWake.wake(
            client: client,
            endpoint: endpoint(),
            policy: fastPolicy(maxAttempts: 3),
            fcm: nil,
            relay: relayConfig(pairingTimeoutSeconds: 0.5),
            log: { _ in }
        )
        XCTAssertTrue(woken)
        XCTAssertEqual(factory.connectedURLs, [Self.directURL, Self.relayURL, Self.directURL])
    }
}
