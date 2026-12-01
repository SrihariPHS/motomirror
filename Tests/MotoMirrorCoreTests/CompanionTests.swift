import Foundation
import XCTest
@testable import MotoMirrorCore

// MARK: - Fakes

/// An in-memory token store for tests.
final class MemoryTokenStore: CompanionTokenStore, @unchecked Sendable {
    private var tokens: [String: String] = [:]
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
    private let lock = NSLock()

    func connect(to url: URL) async throws -> any CompanionWebSocket {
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
