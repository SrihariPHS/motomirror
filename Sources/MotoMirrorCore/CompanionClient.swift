import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - WebSocket abstraction

/// One message received from a WebSocket.
public enum CompanionSocketMessage: Sendable {
    case text(String)
    case binary(Data)
}

/// Minimal WebSocket surface the companion client needs. The production
/// implementation is `URLSessionCompanionWebSocket`; tests inject a fake.
public protocol CompanionWebSocket: Sendable {
    func send(text: String) async throws
    func send(data: Data) async throws
    /// Receives the next message. Throws when the socket closes or errors.
    func receive() async throws -> CompanionSocketMessage
    func close() async
}

public protocol CompanionWebSocketFactory: Sendable {
    func connect(to url: URL) async throws -> any CompanionWebSocket
}

/// `URLSessionWebSocketTask`-backed socket (macOS and Linux).
public final class URLSessionCompanionWebSocket: CompanionWebSocket, Sendable {
    private let task: URLSessionWebSocketTask

    public init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    public func send(text: String) async throws {
        try await task.send(.string(text))
    }

    public func send(data: Data) async throws {
        try await task.send(.data(data))
    }

    public func receive() async throws -> CompanionSocketMessage {
        switch try await task.receive() {
        case .string(let text):
            return .text(text)
        case .data(let data):
            return .binary(data)
        @unknown default:
            throw CompanionError(code: .badInput, message: "Unknown WebSocket message.")
        }
    }

    public func close() async {
        task.cancel(with: .normalClosure, reason: nil)
    }
}

public struct URLSessionCompanionWebSocketFactory: CompanionWebSocketFactory {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func connect(to url: URL) async throws -> any CompanionWebSocket {
        let task = session.webSocketTask(with: url)
        task.resume()
        return URLSessionCompanionWebSocket(task: task)
    }
}

// MARK: - Endpoint

/// A phone the Mac can reach over the companion protocol.
public struct CompanionEndpoint: Codable, Equatable, Sendable {
    public var host: String
    public var port: Int
    public var deviceID: String?
    public var model: String?
    public var lastSeen: Date?

    public init(
        host: String,
        port: Int = CompanionProtocol.defaultPort,
        deviceID: String? = nil,
        model: String? = nil,
        lastSeen: Date? = nil
    ) {
        self.host = host
        self.port = port
        self.deviceID = deviceID
        self.model = model
        self.lastSeen = lastSeen
    }

    public var url: URL {
        var components = URLComponents()
        components.scheme = "ws"
        components.host = host
        components.port = port
        components.path = CompanionProtocol.mirrorPath
        // URLComponents handles IPv6 bracketing for us.
        return components.url ?? URL(string: "ws://\(host):\(port)/mirror")!
    }

    public var serial: String? {
        deviceID.map { CompanionProtocol.serial(forDeviceID: $0) }
    }
}

// MARK: - Session

/// One live WebSocket session to one phone. Owns the socket, the
/// request/response correlation, the heartbeat, and the frame/event fan-out.
public actor CompanionSession {
    private static let requestTimeout: TimeInterval = 30

    let endpoint: CompanionEndpoint
    private let socket: any CompanionWebSocket
    private let tokenStore: any CompanionTokenStore

    private(set) var deviceInfo: CompanionDeviceInfo?
    private(set) var locked: Bool = false
    private(set) var isClosed = false

    private var pending: [String: CheckedContinuation<Data, Error>] = [:]
    private var pendingScreenshotFrame: CheckedContinuation<CompanionBinaryFrame, Error>?
    private var frameHandler: (@Sendable (CompanionBinaryFrame) -> Void)?
    private var eventHandler: (@Sendable (CompanionEvent) -> Void)?
    private var receiveTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var lastActivity = Date()

    init(
        endpoint: CompanionEndpoint,
        socket: any CompanionWebSocket,
        tokenStore: any CompanionTokenStore
    ) {
        self.endpoint = endpoint
        self.socket = socket
        self.tokenStore = tokenStore
    }

    /// Starts the receive loop. Call before sending any request.
    func begin() {
        guard receiveTask == nil else { return }
        receiveTask = Task { [weak self] in
            guard let self else { return }
            await self.receiveLoop()
        }
    }

    /// Sends `hello` and returns the device info. Throws `CompanionError`
    /// (`not_paired` / `not_authorized`) when the phone rejects this Mac.
    func start(helloTimeout: TimeInterval = 10) async throws -> CompanionDeviceInfo {
        begin()
        var token: String?
        if let deviceID = endpoint.deviceID {
            token = await tokenStore.token(for: deviceID)
        }
        let hello = CompanionHelloRequest(token: token)
        let data = try await sendHello(hello, timeout: helloTimeout)
        let result = try CompanionMessageCodec.decode(CompanionHelloResult.self, from: data)
        try result.requireOK()
        guard let device = result.device else {
            throw CompanionError(code: .badInput, message: "The phone's hello reply had no device info.")
        }
        deviceInfo = device
        locked = result.locked ?? false
        lastActivity = Date()
        // FCM token (protocol §2.1): store it whenever the phone sends a
        // newer one; absence is not an error and never fails the session.
        if let fcmToken = result.fcmToken, !fcmToken.isEmpty {
            try? await tokenStore.save(fcmToken: fcmToken, for: device.id)
        }

        heartbeatTask = Task { [weak self] in
            guard let self else { return }
            await self.heartbeatLoop()
        }
        return device
    }

    func setFrameHandler(_ handler: (@Sendable (CompanionBinaryFrame) -> Void)?) {
        frameHandler = handler
    }

    func setEventHandler(_ handler: (@Sendable (CompanionEvent) -> Void)?) {
        eventHandler = handler
    }

    /// Sends a request and awaits its `*_result` reply. The `id` must be
    /// the same value carried inside the request struct — the phone echoes
    /// it, and the reply is correlated on it.
    func request<T: Encodable, R: Decodable>(
        _ request: T,
        id: String,
        as resultType: R.Type,
        timeout: TimeInterval = 30
    ) async throws -> R {
        let text = try CompanionMessageCodec.encodeText(request)
        let data = try await sendRequestText(text, id: id, timeout: timeout)
        return try CompanionMessageCodec.decode(resultType, from: data)
    }

    /// Sends a request that expects only the common `{ok, error, message}`
    /// envelope back.
    func requestOK<T: Encodable>(
        _ request: T,
        id: String,
        timeout: TimeInterval = 30
    ) async throws {
        let text = try CompanionMessageCodec.encodeText(request)
        let data = try await sendRequestText(text, id: id, timeout: timeout)
        let envelope = try CompanionMessageCodec.decodeEnvelope(data)
        try envelope.requireOK()
    }

    func sendFireAndForget<T: Encodable>(_ request: T) async {
        guard let text = try? CompanionMessageCodec.encodeText(request) else { return }
        try? await socket.send(text: text)
    }

    /// Screenshot: the phone answers with a binary `0x03` frame plus a
    /// `screenshot_result` text message. Both are awaited; an error reply
    /// throws instead of returning bytes.
    func screenshot() async throws -> Data {
        let id = UUID().uuidString
        let request = CompanionIDRequest(type: "screenshot", id: id)
        let text = try CompanionMessageCodec.encodeText(request)
        do {
            async let frame = awaitScreenshotFrame()
            async let resultData = sendRequestText(text, id: id, timeout: Self.requestTimeout)
            let (binaryFrame, result) = try await (frame, resultData)
            let envelope = try CompanionMessageCodec.decodeEnvelope(result)
            try envelope.requireOK()
            guard case .screenshot(_, _, let png) = binaryFrame else {
                throw CompanionError(code: .badInput, message: "The phone did not return a screenshot frame.")
            }
            return png
        } catch {
            // The frame child is cancelled with the scope; resume its
            // continuation so it does not stay suspended forever.
            if let continuation = pendingScreenshotFrame {
                pendingScreenshotFrame = nil
                continuation.resume(throwing: error)
            }
            throw error
        }
    }

    func close(reason: String? = nil) async {
        guard !isClosed else { return }
        isClosed = true
        receiveTask?.cancel()
        heartbeatTask?.cancel()
        receiveTask = nil
        heartbeatTask = nil
        if let reason {
            await sendFireAndForget(CompanionByeRequest(reason: reason))
        }
        failAllPending(CompanionError(code: .badInput, message: "The companion session closed."))
        await socket.close()
    }

    // MARK: - Private

    private func awaitScreenshotFrame() async throws -> CompanionBinaryFrame {
        try await withCheckedThrowingContinuation { continuation in
            pendingScreenshotFrame = continuation
        }
    }

    /// `hello` carries no `id`; its reply is correlated by type instead.
    private func sendHello(
        _ request: CompanionHelloRequest,
        timeout: TimeInterval
    ) async throws -> Data {
        let text = try CompanionMessageCodec.encodeText(request)
        return try await sendRequestText(text, id: "__hello__", timeout: timeout)
    }

    /// Registers a continuation for `id`, sends the text, and awaits the
    /// reply. A watchdog task fails the request after `timeout` so a lost
    /// reply can never hang the caller.
    private func sendRequestText(
        _ text: String,
        id: String,
        timeout: TimeInterval
    ) async throws -> Data {
        guard !isClosed else {
            throw CompanionError(code: .badInput, message: "The companion session is closed.")
        }
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            Task {
                do {
                    try await self.socket.send(text: text)
                } catch {
                    self.failRequest(id: id, error: error)
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                self.failRequest(
                    id: id,
                    error: MotoMirrorError.timeout(executable: "companion")
                )
            }
        }
    }

    private func failRequest(id: String, error: Error) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        continuation.resume(throwing: error)
    }

    private func failAllPending(_ error: Error) {
        let continuations = pending.values
        pending.removeAll()
        for continuation in continuations {
            continuation.resume(throwing: error)
        }
        if let frameContinuation = pendingScreenshotFrame {
            pendingScreenshotFrame = nil
            frameContinuation.resume(throwing: error)
        }
    }

    private func receiveLoop() async {
        while !isClosed, !Task.isCancelled {
            do {
                let message = try await socket.receive()
                lastActivity = Date()
                switch message {
                case .text(let text):
                    await handleText(text)
                case .binary(let data):
                    await handleBinary(data)
                }
            } catch {
                // Socket closed or errored. End the session; the client
                // treats this like a scrcpy exit (reconnect flow).
                if !isClosed {
                    isClosed = true
                    failAllPending(
                        CompanionError(code: .badInput, message: "The companion connection closed.")
                    )
                    frameHandler = nil
                    eventHandler = nil
                }
                return
            }
        }
    }

    private func handleText(_ text: String) async {
        guard let data = text.data(using: .utf8) else { return }
        guard data.count <= CompanionProtocol.maxTextFrameBytes else {
            await close(reason: "text frame too large")
            return
        }
        let type: String
        do {
            type = try CompanionMessageCodec.messageType(of: data)
        } catch {
            return
        }

        // Events are pushed, not replies.
        if type == "event" {
            if let event = try? CompanionMessageCodec.decode(CompanionEvent.self, from: data) {
                if event.name == "locked" { locked = true }
                if event.name == "unlocked" { locked = false }
                eventHandler?(event)
            }
            return
        }
        if type == "pong" { return }

        // Reply to a pending request (correlated by id, or by type for hello).
        let envelope = try? CompanionMessageCodec.decodeEnvelope(data)
        let id = envelope?.id ?? (type == "hello_result" ? "__hello__" : nil)
        guard let id, let continuation = pending.removeValue(forKey: id) else { return }
        continuation.resume(returning: data)
    }

    private func handleBinary(_ data: Data) async {
        let frame: CompanionBinaryFrame
        do {
            frame = try CompanionBinaryFrame.decode(data)
        } catch {
            return
        }
        switch frame {
        case .screenshot:
            if let continuation = pendingScreenshotFrame {
                pendingScreenshotFrame = nil
                continuation.resume(returning: frame)
            }
        case .video, .audio:
            frameHandler?(frame)
        case .unknown:
            break
        }
    }

    private func heartbeatLoop() async {
        while !isClosed, !Task.isCancelled {
            try? await Task.sleep(
                nanoseconds: UInt64(CompanionProtocol.heartbeatIntervalSeconds * 1_000_000_000)
            )
            guard !isClosed, !Task.isCancelled else { return }
            let ping = CompanionPingRequest(t: Int(Date().timeIntervalSince1970 * 1000))
            guard let text = try? CompanionMessageCodec.encodeText(ping) else { continue }
            do {
                try await socket.send(text: text)
            } catch {
                return
            }
        }
    }
}

// MARK: - Client

/// `ADBServicing` over the companion protocol. The Mac app and the CLI use
/// this exactly like `ADBClient`; the transport underneath is a WebSocket to
/// the phone instead of the `adb` binary.
public actor CompanionClient: ADBServicing {
    public static let connectTimeout: TimeInterval = 8

    private let socketFactory: any CompanionWebSocketFactory
    private let tokenStore: any CompanionTokenStore

    /// Endpoints the client knows about (from discovery, stored endpoints,
    /// or an explicit host). Set via `updateEndpoints(_:)`.
    private var endpoints: [CompanionEndpoint] = []
    private var sessions: [String: CompanionSession] = [:]
    private var connectTasks: [String: Task<CompanionSession, Error>] = [:]

    /// When set, screenshots come from the last decoded mirror frame instead
    /// of asking the phone (see `docs/COMPANION-PROTOCOL.md` §4).
    public var frameScreenshotProvider: (@Sendable () -> Data?)?
    /// Called with video/audio frames while mirroring.
    public var frameHandler: (@Sendable (CompanionBinaryFrame) -> Void)?
    /// Called with `event` push messages (lock state, app changes, battery).
    public var eventHandler: (@Sendable (CompanionEvent) -> Void)?

    public init(
        socketFactory: any CompanionWebSocketFactory = URLSessionCompanionWebSocketFactory(),
        tokenStore: any CompanionTokenStore = CompanionTokenStoreFactory.make()
    ) {
        self.socketFactory = socketFactory
        self.tokenStore = tokenStore
    }

    public func updateEndpoints(_ endpoints: [CompanionEndpoint]) {
        self.endpoints = endpoints
    }

    public func knownEndpoints() -> [CompanionEndpoint] {
        endpoints
    }

    /// Applies a frame handler to this client and to every live session.
    public func setFrameHandler(_ handler: (@Sendable (CompanionBinaryFrame) -> Void)?) async {
        frameHandler = handler
        for session in sessions.values {
            await session.setFrameHandler(handler)
        }
    }

    /// Applies an event handler to this client and to every live session.
    public func setEventHandler(_ handler: (@Sendable (CompanionEvent) -> Void)?) async {
        eventHandler = handler
        for session in sessions.values {
            await session.setEventHandler(handler)
        }
    }

    // MARK: - ADBServicing

    public func version() async throws -> String {
        "motomirror-companion/\(CompanionProtocol.version)"
    }

    public func devices() async throws -> [AndroidDevice] {
        guard !endpoints.isEmpty else { return [] }
        var devices: [AndroidDevice] = []
        await withTaskGroup(of: AndroidDevice?.self) { group in
            for endpoint in endpoints {
                group.addTask {
                    do {
                        // The session's hello returns the device id, so
                        // endpoints without a known id (Tailscale peers)
                        // still resolve to a device row.
                        let session = try await self.session(for: endpoint, timeout: Self.connectTimeout)
                        if let info = await session.deviceInfo {
                            return info.androidDevice(state: .device)
                        }
                        return Self.offlineRow(for: endpoint)
                    } catch {
                        return Self.offlineRow(for: endpoint)
                    }
                }
            }
            for await device in group {
                if let device { devices.append(device) }
            }
        }
        return devices.sorted { lhs, rhs in
            if lhs.isUsable != rhs.isUsable { return lhs.isUsable }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    private static func offlineRow(for endpoint: CompanionEndpoint) -> AndroidDevice? {
        guard let serial = endpoint.serial else { return nil }
        return AndroidDevice(
            serial: serial, state: .offline, model: endpoint.model,
            product: endpoint.model, device: endpoint.deviceID, transport: .companion
        )
    }

    public func details(for serial: String) async throws -> DeviceDetails {
        let session = try await session(forSerial: serial)
        guard let info = await session.deviceInfo else {
            throw MotoMirrorError.deviceNotFound(serial)
        }
        return info.deviceDetails(serial: serial)
    }

    public func screenshot(serial: String) async throws -> Data {
        if let provider = frameScreenshotProvider, let png = provider() {
            return png
        }
        let session = try await session(forSerial: serial)
        let png = try await session.screenshot()
        let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard png.count >= pngMagic.count,
              Array(png.prefix(pngMagic.count)) == pngMagic
        else {
            throw MotoMirrorError.parseFailure("The phone returned data that is not a PNG image.")
        }
        return png
    }

    public func pair(host: String, port: Int, code: String) async throws -> String {
        let address = try WirelessAddress(host: host, port: port)
        let pairingCode = try WirelessValidation.pairingCode(code)
        let endpoint = CompanionEndpoint(host: address.host, port: address.port)
        let socket = try await socketFactory.connect(to: endpoint.url)
        let session = CompanionSession(endpoint: endpoint, socket: socket, tokenStore: tokenStore)
        await session.begin()
        // Pair first, then hello with the fresh token to learn the device id.
        let pairID = UUID().uuidString
        let pairRequest = CompanionPairRequest(id: pairID, code: pairingCode)
        let pairData = try await session.request(
            pairRequest, id: pairID, as: CompanionPairResult.self, timeout: 30
        )
        let token = try pairData.requireOK()
        await session.close()
        let pairedSession = try await openSession(endpoint: endpoint, token: token)
        guard let info = await pairedSession.deviceInfo else {
            throw MotoMirrorError.deviceNotFound("\(host):\(port)")
        }
        try await tokenStore.save(token: token, for: info.id)
        // FCM token from pair_result (protocol §2.1): store it once the
        // device id is known. The follow-up hello stores it again if the
        // phone sends a newer one; absence is not an error.
        if let fcmToken = pairData.fcmToken, !fcmToken.isEmpty {
            try? await tokenStore.save(fcmToken: fcmToken, for: info.id)
        }
        sessions[CompanionProtocol.serial(forDeviceID: info.id)] = pairedSession
        updateEndpoint(CompanionEndpoint(
            host: address.host,
            port: address.port,
            deviceID: info.id,
            model: info.model,
            lastSeen: Date()
        ))
        return "Paired with \(info.model ?? info.id)."
    }

    public func connect(host: String, port: Int) async throws -> String {
        let address = try WirelessAddress(host: host, port: port)
        let endpoint = CompanionEndpoint(host: address.host, port: address.port)
        let session = try await openSession(endpoint: endpoint)
        guard let info = await session.deviceInfo else {
            throw MotoMirrorError.deviceNotFound("\(host):\(port)")
        }
        sessions[CompanionProtocol.serial(forDeviceID: info.id)] = session
        updateEndpoint(CompanionEndpoint(
            host: address.host,
            port: address.port,
            deviceID: info.id,
            model: info.model,
            lastSeen: Date()
        ))
        return "Connected to \(info.model ?? info.id) at \(host):\(port)."
    }

    /// Connects via the relay (protocol §2.8): dials the relay, sends
    /// `relay_hello` with the stored pairing token, then runs the session
    /// `hello` over the bridged socket. `timeout` bounds the `hello` —
    /// which is also the wait for the phone to dial in and pair; if the
    /// phone never arrives, this throws (cleanly) instead of hanging.
    /// Throws when there is no stored pairing token for the device.
    public func connectViaRelay(
        relayURL: URL,
        endpoint: CompanionEndpoint,
        timeout: TimeInterval = CompanionClient.connectTimeout
    ) async throws -> String {
        guard let deviceID = endpoint.deviceID else {
            throw CompanionError(
                code: .badInput,
                message: "The relay needs a paired device id to look up its pairing token."
            )
        }
        guard let token = await tokenStore.token(for: deviceID), !token.isEmpty else {
            throw CompanionError(
                code: .badInput,
                message: "No pairing token is stored for this device, so the relay cannot pair this Mac."
            )
        }
        let socket = try await RelayConnector(socketFactory: socketFactory)
            .connect(url: relayURL, token: token)
        do {
            let session = try await openSession(
                endpoint: endpoint, socket: socket, token: token, timeout: timeout
            )
            guard let info = await session.deviceInfo else {
                throw MotoMirrorError.deviceNotFound(relayURL.host ?? "relay")
            }
            sessions[CompanionProtocol.serial(forDeviceID: info.id)] = session
            updateEndpoint(CompanionEndpoint(
                host: endpoint.host,
                port: endpoint.port,
                deviceID: info.id,
                model: info.model,
                lastSeen: Date()
            ))
            return "Connected to \(info.model ?? info.id) via the relay."
        } catch {
            // The phone never paired (or hello failed): close the relay
            // socket instead of leaving an unpaired connection hanging.
            await socket.close()
            throw error
        }
    }

    public func mdnsServices() async throws -> [ADBMDNSService] {
        throw MotoMirrorError.invalidInput(
            "Wireless debugging services need adb. Use companion discovery instead."
        )
    }

    public func disconnect(host: String, port: Int) async throws {
        let address = try WirelessAddress(host: host, port: port)
        for (serial, session) in sessions where session.endpoint.host == address.host && session.endpoint.port == address.port {
            await session.close(reason: "disconnect requested")
            sessions.removeValue(forKey: serial)
        }
    }

    public func enableTCPIP(serial: String, port: Int) async throws {
        throw MotoMirrorError.invalidInput(
            "Switching a device to TCP/IP mode needs adb. The companion app does not use adb."
        )
    }

    public func sendKey(_ key: String, to serial: String) async throws {
        let mapped = Self.companionKey(for: key)
        guard let mapped else {
            throw MotoMirrorError.invalidInput(
                "Companion mode supports BACK, HOME, RECENTS, POWER, VOLUME_UP and VOLUME_DOWN only. "
                    + "Arbitrary keycodes need adb."
            )
        }
        let session = try await session(forSerial: serial)
        let id = UUID().uuidString
        try await session.requestOK(CompanionInputKeyRequest(id: id, key: mapped), id: id)
    }

    public func isReady(serial: String) async -> Bool {
        guard let session = try? await session(forSerial: serial, timeout: Self.connectTimeout),
              await session.deviceInfo != nil
        else {
            return false
        }
        return true
    }

    // MARK: - Session management

    /// The live session for a serial, connecting on demand.
    public func session(forSerial serial: String, timeout: TimeInterval = 30) async throws -> CompanionSession {
        guard let endpoint = endpoint(forSerial: serial) else {
            throw MotoMirrorError.deviceNotFound(serial)
        }
        return try await session(for: endpoint, timeout: timeout)
    }

    public func session(for endpoint: CompanionEndpoint, timeout: TimeInterval = 30) async throws -> CompanionSession {
        let key = endpoint.serial ?? "\(endpoint.host):\(endpoint.port)"
        if let existing = sessions[key], await !existing.isClosed {
            return existing
        }
        if let inFlight = connectTasks[key] {
            return try await inFlight.value
        }
        let task = Task { [weak self] () throws -> CompanionSession in
            guard let self else {
                throw CompanionError(code: .badInput, message: "The companion client is gone.")
            }
            return try await self.openSession(endpoint: endpoint, timeout: timeout)
        }
        connectTasks[key] = task
        do {
            let session = try await task.value
            connectTasks.removeValue(forKey: key)
            if let serial = endpoint.serial {
                sessions[serial] = session
            } else if let info = await session.deviceInfo {
                sessions[CompanionProtocol.serial(forDeviceID: info.id)] = session
            }
            return session
        } catch {
            connectTasks.removeValue(forKey: key)
            throw error
        }
    }

    private func openSession(
        endpoint: CompanionEndpoint,
        token: String? = nil,
        timeout: TimeInterval = 30
    ) async throws -> CompanionSession {
        let socket = try await socketFactory.connect(to: endpoint.url)
        return try await openSession(endpoint: endpoint, socket: socket, token: token, timeout: timeout)
    }

    /// Opens a session over an already-connected socket (relay path:
    /// the socket was dialled by `RelayConnector`).
    private func openSession(
        endpoint: CompanionEndpoint,
        socket: any CompanionWebSocket,
        token: String? = nil,
        timeout: TimeInterval = 30
    ) async throws -> CompanionSession {
        let session = CompanionSession(endpoint: endpoint, socket: socket, tokenStore: tokenStore)
        // When the caller already holds a token (pair flow), persist it
        // before hello so `start()` picks it up.
        if let token, let deviceID = endpoint.deviceID {
            try await tokenStore.save(token: token, for: deviceID)
        }
        let info = try await session.start(helloTimeout: timeout)
        sessions[CompanionProtocol.serial(forDeviceID: info.id)] = session
        if let handler = frameHandler {
            await session.setFrameHandler(handler)
        }
        if let handler = eventHandler {
            await session.setEventHandler(handler)
        }
        return session
    }

    private func endpoint(forSerial serial: String) -> CompanionEndpoint? {
        guard let deviceID = CompanionProtocol.deviceID(fromSerial: serial) else {
            return nil
        }
        if let found = endpoints.first(where: { $0.deviceID == deviceID }) {
            return found
        }
        // A session may exist for a device whose endpoint dropped from the
        // list; rebuild it from the session itself.
        if let session = sessions[serial] {
            return session.endpoint
        }
        return nil
    }

    private func updateEndpoint(_ endpoint: CompanionEndpoint) {
        if let index = endpoints.firstIndex(where: {
            $0.host == endpoint.host && $0.port == endpoint.port
        }) {
            endpoints[index] = endpoint
        } else {
            endpoints.append(endpoint)
        }
    }

    /// Maps an adb-style key name to the companion `input_key` set.
    static func companionKey(for key: String) -> String? {
        let normalized = key
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .replacingOccurrences(of: "KEYCODE_", with: "")
        switch normalized {
        case "BACK": return "BACK"
        case "HOME": return "HOME"
        case "APP_SWITCH", "RECENTS": return "RECENTS"
        case "POWER", "WAKEUP", "SLEEP": return "POWER"
        case "VOLUME_UP": return "VOLUME_UP"
        case "VOLUME_DOWN": return "VOLUME_DOWN"
        default: return nil
        }
    }
}
