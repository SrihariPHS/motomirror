import CryptoKit
import Foundation
import Network

// MARK: - Wire format

/// The companion link is newline-delimited JSON over one TCP connection.
/// Both the phone and local control clients dial the same relay port and
/// identify themselves with a `hello` line that carries the shared token.
public enum CompanionJSON {
    public static func line(_ object: [String: Any]) throws -> Data {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return data + Data([0x0A])
    }

    public static func object(from line: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            throw MotoMirrorError.parseFailure("Companion message was not a JSON object.")
        }
        return object
    }

    public static func token(bytes: Int = 16) -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<bytes).map { _ in
            String(format: "%02x", UInt8.random(in: 0...255, using: &generator))
        }.joined()
    }

    /// Length-independent comparison for the shared token.
    public static func secureEquals(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        var difference = UInt8(left.count ^ right.count)
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            difference |= a ^ b
        }
        return difference == 0
    }
}

/// Challenge-response authentication. The pairing token is never sent over
/// the wire; both sides prove they know it by answering a fresh nonce.
public enum CompanionAuth {
    public static func proof(
        token: String, serverNonce: String, clientNonce: String, role: String
    ) -> String {
        let key = SymmetricKey(data: Data(token.utf8))
        let message = Data("\(serverNonce):\(clientNonce):\(role)".utf8)
        return HMAC<SHA256>.authenticationCode(for: message, using: key)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

public enum CompanionHeartbeat {
    public static let timeout: TimeInterval = 150

    public static func isStale(
        lastSeen: Date,
        now: Date,
        timeout: TimeInterval = CompanionHeartbeat.timeout
    ) -> Bool {
        now.timeIntervalSince(lastSeen) > timeout
    }
}

public struct CompanionCommand: Sendable {
    public let id: String
    public let cmd: String
    public let argsJSON: String

    public init(cmd: String, argsJSON: String = "{}") {
        self.id = UUID().uuidString.lowercased()
        self.cmd = cmd
        self.argsJSON = argsJSON
    }

    public var message: [String: Any] {
        let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8))) as? [String: Any] ?? [:]
        return ["type": "command", "id": id, "cmd": cmd, "args": args]
    }
}

public struct CompanionResponse: Sendable {
    public let ok: Bool
    public let text: String
    public let imageBase64: String?
    public let raw: [String: Any]

    public init(ok: Bool, text: String, imageBase64: String? = nil, raw: [String: Any] = [:]) {
        self.ok = ok
        self.text = text
        self.imageBase64 = imageBase64
        self.raw = raw
    }

    public static func from(_ object: [String: Any]) -> CompanionResponse {
        let ok = object["ok"] as? Bool ?? false
        if let error = object["error"] as? String {
            return CompanionResponse(ok: false, text: error, raw: object)
        }
        let result = object["result"] as? [String: Any] ?? [:]
        let image = result["base64"] as? String
        var text: String
        if result.isEmpty {
            text = ok ? "ok" : "failed"
        } else if let data = try? JSONSerialization.data(
            withJSONObject: result, options: [.prettyPrinted, .sortedKeys]
        ) {
            text = String(decoding: data, as: UTF8.self)
        } else {
            text = "\(result)"
        }
        if image != nil, let width = result["width"], let height = result["height"] {
            text = "screenshot \(width)x\(height) png"
        }
        return CompanionResponse(ok: ok, text: text, imageBase64: image, raw: object)
    }
}

// MARK: - Config

public struct CompanionConfig: Codable, Equatable, Sendable {
    public var host: String
    public var port: Int
    public var token: String

    public init(host: String, port: Int = 8765, token: String) {
        self.host = host
        self.port = port
        self.token = token
    }

    public static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/motomirror/companion.json")
    }

    public static func load() -> CompanionConfig? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(CompanionConfig.self, from: data)
    }

    public func save() throws {
        let url = CompanionConfig.fileURL
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

// MARK: - Relay

/// Accepts the phone's outbound connection and local control clients,
/// then routes commands and results between them.
public final class CompanionRelay {
    public typealias Log = @Sendable (String) -> Void

    private final class Peer {
        let connection: NWConnection
        var buffer = Data()
        var role: String?
        var device: [String: Any]?
        var pendingRole: String?
        var pendingDevice: [String: Any]?
        var clientNonce: String?
        var serverNonce: String?
        var pushToken: String?
        var pairAttempts = 0
        var lastSeen = Date()

        init(connection: NWConnection) {
            self.connection = connection
        }
    }

    /// Sends a wake push for a device token. Nil disables wake-on-push:
    /// `wake` requests and offline unlocks then fail cleanly.
    public typealias WakeHandler = @Sendable (String) async throws -> Void

    private struct QueuedUnlock {
        let message: [String: Any]
        let control: Peer
        let id: String
    }

    private let port: UInt16
    private let token: String
    private var pairingCode: String?
    private let log: Log
    private let wakePhone: WakeHandler?
    private let pushTokenURL: URL
    private let wakeGrace: TimeInterval
    private let queue = DispatchQueue(label: "motomirror.companion.relay")
    private var listener: NWListener?
    private var heartbeat: DispatchSourceTimer?
    private var peers: [ObjectIdentifier: Peer] = [:]
    private var phone: Peer?
    private var controls: [ObjectIdentifier: Peer] = [:]
    private var pending: [String: Peer] = [:]
    private var pushToken: String?
    private var wakeRequestedAt: Date?
    private var lastWakeConnectMs: TimeInterval?
    private var queuedUnlock: QueuedUnlock?

    public init(
        port: UInt16,
        token: String,
        pairingCode: String? = nil,
        wakePhone: WakeHandler? = nil,
        pushTokenURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/motomirror/fcm-token.txt"),
        wakeGrace: TimeInterval = 45,
        log: @escaping Log = { _ in }
    ) {
        self.port = port
        self.token = token
        self.pairingCode = pairingCode
        self.wakePhone = wakePhone
        self.pushTokenURL = pushTokenURL
        self.wakeGrace = wakeGrace
        self.log = log
    }

    public var phoneConnected: Bool {
        queue.sync { phone != nil }
    }

    public func start() throws {
        if let saved = try? String(contentsOf: pushTokenURL, encoding: .utf8) {
            let token = saved.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty { pushToken = token }
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(
            using: parameters, on: NWEndpoint.Port(rawValue: port) ?? .any
        )
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.log("Relay listening on port \(self.port)")
            case .failed(let error):
                self.log("Relay failed: \(error.localizedDescription)")
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        // Zero-config discovery for the companion app on the same network.
        listener.service = NWListener.Service(name: "MotoMirror Relay", type: "_motomirror._tcp")
        listener.start(queue: queue)
        self.listener = listener

        // A phone that silently lost its network stays ESTABLISHED for a long
        // time. Ping it and drop it when it stops answering, so "connected"
        // never lies and the next reconnect can take over.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 60, repeating: 60)
        timer.setEventHandler { [weak self] in self?.heartbeatFired() }
        timer.resume()
        heartbeat = timer
    }

    private func heartbeatFired() {
        guard let phone else { return }
        if CompanionHeartbeat.isStale(lastSeen: phone.lastSeen, now: Date()) {
            log("Phone stopped answering; dropping the stale connection")
            close(phone)
            return
        }
        send(["type": "ping"], to: phone)
    }

    public func stop() {
        queue.sync {
            heartbeat?.cancel()
            heartbeat = nil
            listener?.cancel()
            listener = nil
            phone?.connection.cancel()
            phone = nil
            controls.values.forEach { $0.connection.cancel() }
            controls.removeAll()
            pending.removeAll()
        }
    }

    private func accept(_ connection: NWConnection) {
        let peer = Peer(connection: connection)
        peers[ObjectIdentifier(peer)] = peer
        connection.stateUpdateHandler = { [weak self, weak peer] state in
            guard let self, let peer else { return }
            if case .failed = state { self.close(peer) }
            if case .cancelled = state { self.close(peer) }
        }
        connection.start(queue: queue)
        receive(on: peer)
    }

    private func receive(on peer: Peer) {
        peer.connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self, weak peer] data, _, isComplete, error in
            guard let self, let peer else { return }
            if let data, !data.isEmpty {
                peer.buffer.append(data)
                if peer.buffer.count > 16 * 1024 * 1024 {
                    self.close(peer)
                    return
                }
                self.drain(peer)
            }
            if isComplete || error != nil {
                self.close(peer)
            } else {
                self.receive(on: peer)
            }
        }
    }

    private func drain(_ peer: Peer) {
        while let newline = peer.buffer.firstIndex(of: 0x0A) {
            let line = peer.buffer[peer.buffer.startIndex..<newline]
            peer.buffer.removeSubrange(peer.buffer.startIndex...newline)
            guard !line.isEmpty else { continue }
            do {
                let message = try CompanionJSON.object(from: Data(line))
                handle(message, from: peer)
            } catch {
                send(["type": "error", "error": "Malformed message"], to: peer)
            }
        }
    }

    private func handle(_ message: [String: Any], from peer: Peer) {
        let type = message["type"] as? String ?? ""
        if peer.role == nil {
            switch type {
            case "hello": hello(message, from: peer)
            case "auth": authenticate(message, from: peer)
            case "pair": pair(message, from: peer)
            default:
                send(["type": "error", "error": "Say hello first"], to: peer)
                close(peer)
            }
            return
        }

        if peer.role == "phone" {
            peer.lastSeen = Date()
        }

        switch peer.role {
        case "phone":
            switch type {
            case "result":
                let id = message["id"] as? String ?? ""
                if let control = pending.removeValue(forKey: id) {
                    send(message, to: control)
                }
            case "pushToken":
                if let token = message["token"] as? String, !token.isEmpty {
                    storePushToken(token)
                }
            case "ping":
                var pong: [String: Any] = ["type": "pong"]
                if let ts = message["ts"] { pong["ts"] = ts }
                send(pong, to: peer)
            default:
                break
            }
        case "control":
            switch type {
            case "command":
                guard let phone else {
                    // Offline unlock: wake the phone by push and queue the
                    // command until it reconnects (P1+P2 integration).
                    let cmd = message["cmd"] as? String ?? ""
                    if cmd == "unlock", wakePhone != nil, pushToken != nil, queuedUnlock == nil {
                        queueUnlock(message, control: peer)
                        return
                    }
                    var failure: [String: Any] = [
                        "type": "result", "ok": false,
                        "error": "No phone is connected to the relay."
                    ]
                    if cmd == "unlock" { failure["error"] = offlineUnlockError() }
                    if let id = message["id"] { failure["id"] = id }
                    send(failure, to: peer)
                    return
                }
                if let id = message["id"] as? String {
                    pending[id] = peer
                }
                send(message, to: phone)
            case "wake":
                wakeRequested(from: peer)
            case "status":
                var reply: [String: Any] = [
                    "type": "statusResult",
                    "phoneConnected": phone != nil,
                    "pushTokenPresent": pushToken != nil,
                    "unlockQueued": queuedUnlock != nil
                ]
                if let device = phone?.device { reply["device"] = device }
                if let lastWakeConnectMs { reply["lastWakeConnectMs"] = lastWakeConnectMs * 1000 }
                send(reply, to: peer)
            case "ping":
                send(["type": "pong"], to: peer)
            default:
                break
            }
        default:
            break
        }
    }

    private func hello(_ message: [String: Any], from peer: Peer) {
        let role = message["role"] as? String ?? "phone"
        let device = message["device"] as? [String: Any]
        if let token = message["pushToken"] as? String, !token.isEmpty {
            peer.pushToken = token
        }
        // Legacy clients send the token itself; new ones answer a challenge.
        if let supplied = message["token"] as? String {
            guard CompanionJSON.secureEquals(supplied, token) else { return reject(peer) }
            return complete(peer, role: role, device: device)
        }
        guard let clientNonce = message["nonce"] as? String, !clientNonce.isEmpty else {
            return reject(peer)
        }
        let serverNonce = CompanionJSON.token()
        peer.pendingRole = role
        peer.pendingDevice = device
        peer.clientNonce = clientNonce
        peer.serverNonce = serverNonce
        send(["type": "challenge", "nonce": serverNonce], to: peer)
    }

    private func authenticate(_ message: [String: Any], from peer: Peer) {
        guard let serverNonce = peer.serverNonce,
              let clientNonce = peer.clientNonce,
              let role = peer.pendingRole,
              let proof = message["proof"] as? String
        else { return reject(peer) }
        let expected = CompanionAuth.proof(
            token: token, serverNonce: serverNonce, clientNonce: clientNonce, role: role
        )
        guard CompanionJSON.secureEquals(proof, expected) else { return reject(peer) }
        complete(peer, role: role, device: peer.pendingDevice)
    }

    private func complete(_ peer: Peer, role: String, device: [String: Any]?) {
        peer.role = role
        peer.serverNonce = nil
        peer.clientNonce = nil
        if role == "phone" {
            phone?.connection.cancel()
            phone = peer
            peer.device = device
            let model = (device?["model"] as? String) ?? "Android"
            log("Phone connected: \(model)")
            if let token = peer.pushToken, !token.isEmpty {
                storePushToken(token)
            }
            if let wakeRequestedAt {
                lastWakeConnectMs = Date().timeIntervalSince(wakeRequestedAt)
                self.wakeRequestedAt = nil
                log("Push-to-connected: \(Int(lastWakeConnectMs! * 1000)) ms")
            }
        } else {
            controls[ObjectIdentifier(peer)] = peer
            log("Control client connected")
        }
        send(["type": "welcome", "role": role], to: peer)
        // Flush AFTER welcome: the phone expects welcome as its first line
        // after auth, and a command arriving first breaks its handshake.
        if role == "phone", let queued = queuedUnlock {
            queuedUnlock = nil
            log("Forwarding queued unlock to reconnected phone")
            send(queued.message, to: peer)
        }
    }

    /// One short code pairs a phone without typing a host, port, or token.
    /// The relay only offers this until the code is used or too many tries fail.
    private func pair(_ message: [String: Any], from peer: Peer) {
        guard let pairingCode, !pairingCode.isEmpty else {
            send(["type": "pairError", "error": "Pairing is not enabled on this relay."], to: peer)
            close(peer)
            return
        }
        peer.pairAttempts += 1
        let supplied = message["code"] as? String ?? ""
        guard CompanionJSON.secureEquals(supplied, pairingCode) else {
            send(["type": "pairError", "error": "Wrong pairing code."], to: peer)
            if peer.pairAttempts >= 3 { close(peer) }
            return
        }
        log("Paired a phone with the pairing code")
        self.pairingCode = nil  // one-time code
        send(["type": "paired", "token": token], to: peer)
    }

    private func reject(_ peer: Peer) {
        log("Rejected a connection with a bad token")
        send(["type": "error", "error": "Bad token"], to: peer)
        close(peer)
    }

    // MARK: - Wake on push

    private func offlineUnlockError() -> String {
        if wakePhone == nil {
            return "No phone is connected, and FCM wake is not configured on this relay " +
                "(missing service-account key), so it cannot be woken."
        }
        if pushToken == nil {
            return "No phone is connected, and the phone has not registered a push token yet."
        }
        if queuedUnlock != nil {
            return "An unlock request is already queued waiting for the phone to wake."
        }
        return "No phone is connected to the relay."
    }

    private func storePushToken(_ token: String) {
        pushToken = token
        try? FileManager.default.createDirectory(
            at: pushTokenURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? Data(token.utf8).write(to: pushTokenURL, options: .atomic)
    }

    private func sendWakeNow() {
        guard let wakePhone, let token = pushToken else { return }
        wakeRequestedAt = Date()
        Task { [weak self] in
            guard let self else { return }
            do {
                try await wakePhone(token)
                self.queue.async { self.log("Wake push sent") }
            } catch {
                self.queue.async { self.log("Wake push failed: \(error.localizedDescription)") }
            }
        }
    }

    private func wakeRequested(from peer: Peer) {
        if phone != nil {
            send(["type": "wakeResult", "ok": true, "alreadyConnected": true], to: peer)
            return
        }
        guard wakePhone != nil, pushToken != nil else {
            send([
                "type": "wakeResult", "ok": false,
                "error": offlineUnlockError()
            ], to: peer)
            return
        }
        wakeRequestedAt = Date()
        // Reply after the send settles: FCM accepts (or errors) in ~1 s.
        let token = pushToken ?? ""
        let handler = wakePhone
        let control = peer
        Task { [weak self] in
            guard let self else { return }
            do {
                try await handler?(token)
                self.queue.async {
                    self.send(["type": "wakeResult", "ok": true, "pushSent": true], to: control)
                }
            } catch {
                self.queue.async {
                    self.send([
                        "type": "wakeResult", "ok": false,
                        "error": error.localizedDescription
                    ], to: control)
                }
            }
        }
    }

    private func queueUnlock(_ message: [String: Any], control: Peer) {
        let id = message["id"] as? String ?? UUID().uuidString.lowercased()
        queuedUnlock = QueuedUnlock(message: message, control: control, id: id)
        pending[id] = control
        log("Phone offline; waking by push and queueing unlock")
        sendWakeNow()
        let grace = wakeGrace
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((grace + 15) * 1_000_000_000))
            self?.queue.async { self?.expireQueuedUnlock(id: id) }
        }
    }

    private func expireQueuedUnlock(id: String) {
        guard let queued = queuedUnlock, queued.id == id else { return }
        queuedUnlock = nil
        pending.removeValue(forKey: id)
        log("Queued unlock timed out waiting for the phone to wake")
        send([
            "type": "result", "id": id, "ok": false,
            "error": "timeout: phone did not wake and reconnect within \(Int(wakeGrace + 15))s of the push."
        ], to: queued.control)
    }

    private func send(_ object: [String: Any], to peer: Peer) {
        guard let data = try? CompanionJSON.line(object) else { return }
        // A failed send to the phone means the peer is gone even if the
        // socket has not noticed yet: drop it so pending commands fail
        // fast instead of hanging until heartbeat staleness (90 s).
        peer.connection.send(content: data, completion: .contentProcessed { [weak self, weak peer] error in
            guard let self, let peer, error != nil else { return }
            self.close(peer)
        })
    }

    private func close(_ peer: Peer) {
        if phone === peer {
            phone = nil
            log("Phone disconnected")
            for (id, control) in pending {
                send(
                    ["type": "result", "id": id, "ok": false, "error": "Phone disconnected."],
                    to: control
                )
            }
            pending.removeAll()
        }
        controls.removeValue(forKey: ObjectIdentifier(peer))
        peers.removeValue(forKey: ObjectIdentifier(peer))
        peer.connection.cancel()
    }
}

// MARK: - Control client

/// A one-shot client for the relay's local control socket.
public final class CompanionControlClient {
    private final class ResumeFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false

        func take() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    private final class LineConnection: @unchecked Sendable {
        let connection: NWConnection
        let queue = DispatchQueue(label: "motomirror.companion.control")
        var buffer = Data()
        var lines: [String] = []
        var waiter: CheckedContinuation<String?, Never>?
        var closed = false

        init(host: String, port: UInt16) {
            connection = NWConnection(
                host: NWEndpoint.Host(host),
                port: NWEndpoint.Port(rawValue: port) ?? .any,
                using: .tcp
            )
        }

        func connect(timeout: TimeInterval = 5) async throws {
            let resumed = ResumeFlag()
            try await withCheckedThrowingContinuation { continuation in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if resumed.take() { continuation.resume() }
                    case .failed(let error):
                        if resumed.take() { continuation.resume(throwing: error) }
                    case .cancelled:
                        if resumed.take() {
                            continuation.resume(
                                throwing: MotoMirrorError.invalidInput("Connection cancelled.")
                            )
                        }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    if resumed.take() {
                        continuation.resume(
                            throwing: MotoMirrorError.timeout(executable: "relay connect")
                        )
                    }
                }
            }
            receive()
        }

        private func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
                [weak self] data, _, isComplete, error in
                guard let self else { return }
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    self.drain()
                }
                if isComplete || error != nil {
                    self.finishLines()
                } else {
                    self.receive()
                }
            }
        }

        private func drain() {
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...newline)
                if let waiter {
                    self.waiter = nil
                    waiter.resume(returning: line)
                } else {
                    lines.append(line)
                }
            }
        }

        private func finishLines() {
            closed = true
            if let waiter {
                self.waiter = nil
                waiter.resume(returning: nil)
            }
        }

        func send(_ object: [String: Any]) throws {
            let data = try CompanionJSON.line(object)
            connection.send(content: data, completion: .contentProcessed { _ in })
        }

        func nextLine(timeout: TimeInterval = 15) async -> String? {
            if !lines.isEmpty { return lines.removeFirst() }
            if closed { return nil }
            return await withCheckedContinuation { continuation in
                waiter = continuation
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self, let waiter = self.waiter else { return }
                    self.waiter = nil
                    waiter.resume(returning: nil)
                }
            }
        }

        func close() {
            connection.cancel()
        }
    }

    public init() {}

    private static func authenticate(
        _ connection: LineConnection, config: CompanionConfig
    ) async throws {
        let clientNonce = CompanionJSON.token()
        try connection.send(["type": "hello", "role": "control", "nonce": clientNonce])
        guard let challengeLine = await connection.nextLine(),
              let challenge = try? CompanionJSON.object(from: Data(challengeLine.utf8)),
              challenge["type"] as? String == "challenge",
              let serverNonce = challenge["nonce"] as? String
        else {
            throw MotoMirrorError.invalidInput("The relay rejected this control connection.")
        }
        try connection.send([
            "type": "auth",
            "proof": CompanionAuth.proof(
                token: config.token,
                serverNonce: serverNonce,
                clientNonce: clientNonce,
                role: "control"
            )
        ])
        guard let welcome = await connection.nextLine(),
              let object = try? CompanionJSON.object(from: Data(welcome.utf8)),
              object["type"] as? String == "welcome"
        else {
            throw MotoMirrorError.invalidInput("The relay rejected this control connection.")
        }
    }

    public static func status(config: CompanionConfig) async throws -> [String: Any] {
        let connection = LineConnection(host: config.host, port: UInt16(config.port))
        try await connection.connect()
        defer { connection.close() }
        try await authenticate(connection, config: config)
        try connection.send(["type": "status"])
        guard let line = await connection.nextLine(),
              let reply = try? CompanionJSON.object(from: Data(line.utf8))
        else {
            throw MotoMirrorError.timeout(executable: "relay status")
        }
        return reply
    }

    /// Asks the relay to wake the phone by push. Returns the relay's
    /// wakeResult object (ok / alreadyConnected / pushSent / error).
    public static func wake(config: CompanionConfig, timeout: TimeInterval = 20) async throws -> [String: Any] {
        let connection = LineConnection(host: config.host, port: UInt16(config.port))
        try await connection.connect()
        defer { connection.close() }
        try await authenticate(connection, config: config)
        try connection.send(["type": "wake"])
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard let line = await connection.nextLine(timeout: max(1, deadline.timeIntervalSinceNow)),
                  let reply = try? CompanionJSON.object(from: Data(line.utf8))
            else { break }
            if reply["type"] as? String == "wakeResult" {
                return reply
            }
        }
        throw MotoMirrorError.timeout(executable: "relay wake")
    }

    public static func send(
        _ command: CompanionCommand,
        config: CompanionConfig,
        timeout: TimeInterval = 30
    ) async throws -> CompanionResponse {
        let connection = LineConnection(host: config.host, port: UInt16(config.port))
        try await connection.connect()
        defer { connection.close() }
        try await authenticate(connection, config: config)
        try connection.send(command.message)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard let line = await connection.nextLine(timeout: max(1, deadline.timeIntervalSinceNow)),
                  let reply = try? CompanionJSON.object(from: Data(line.utf8))
            else {
                break
            }
            if reply["id"] as? String == command.id {
                return CompanionResponse.from(reply)
            }
        }
        throw MotoMirrorError.timeout(executable: "companion \(command.cmd)")
    }
}
