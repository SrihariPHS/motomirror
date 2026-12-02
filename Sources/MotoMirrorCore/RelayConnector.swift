import Foundation

/// The relay transport (`docs/COMPANION-PROTOCOL.md` §2.8, phase 4).
///
/// When the Mac and the phone are not on the same network and Tailscale is
/// not available, both sides dial **out** to the user's own relay server
/// (`wss://<relay-host>/mirror`) and the relay bridges them by pairing
/// token. The Mac's relay URL is configured by the user, never hardcoded:
/// `~/.config/motomirror/relay.json` (`{"url": "wss://…"}`) or the
/// `MOTOMIRROR_RELAY_URL` env var. Absent on either side = relay disabled.
///
/// One honest limitation, verified against `relay/main.go`: the relay sends
/// no "paired" notification — it only starts forwarding frames once both
/// sides have dialled in. So the Mac cannot observe pairing directly. The
/// pairing wait is therefore the session `hello` over the relay socket
/// (`CompanionClient.connectViaRelay`, bounded by
/// `RelayWakeConfig.pairingTimeoutSeconds`): if the phone has not dialled
/// in, no `hello_result` ever arrives and the attempt fails cleanly on
/// that timeout. Frames sent before pairing sit in the relay's buffers
/// and are forwarded once the bridge starts, so a phone that dials in
/// during the wait still answers.

// MARK: - Config

public enum RelayConfig {
    /// Env var fallback for the relay URL.
    public static let environmentVariable = "MOTOMIRROR_RELAY_URL"

    /// `~/.config/motomirror/relay.json` (same directory as the FCM
    /// service-account file).
    public static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/motomirror/relay.json")
    }

    /// Loads the relay URL: `relay.json` first, then
    /// `MOTOMIRROR_RELAY_URL`. Returns `nil` when neither yields a valid
    /// `ws`/`wss` URL — relay disabled. A bad file (missing, invalid JSON,
    /// no `url` key, bad URL) falls through to the env var.
    ///
    /// `fileURL` and `environment` are injectable so the loader is a
    /// small testable unit; production callers use the defaults.
    public static func load(
        fileURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        if let fromFile = loadFromFile(fileURL ?? defaultFileURL) {
            return fromFile
        }
        if let raw = environment[environmentVariable] {
            return validated(raw)
        }
        return nil
    }

    private static func loadFromFile(_ url: URL) -> URL? {
        struct FileConfig: Decodable {
            var url: String?
        }
        guard let data = try? Data(contentsOf: url),
              let config = try? JSONDecoder().decode(FileConfig.self, from: data),
              let raw = config.url
        else {
            return nil
        }
        return validated(raw)
    }

    /// A relay URL must be `ws`/`wss` with a host. A bare host (empty or
    /// `/` path) gets `/mirror`, the relay's endpoint.
    static func validated(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss",
              let host = components.host, !host.isEmpty
        else {
            return nil
        }
        if components.path.isEmpty || components.path == "/" {
            components.path = CompanionProtocol.mirrorPath
        }
        return components.url
    }
}

// MARK: - Handshake

/// The first text frame on a relay connection (protocol §2.8). The relay
/// never forwards it; it pairs connections by token and then bridges them.
public struct RelayHello: Codable, Equatable, Sendable {
    public var type: String = "relay_hello"
    public var role: String = "mac"
    public var token: String

    public init(token: String) {
        self.token = token
    }

    public static func jsonText(token: String) throws -> String {
        try CompanionMessageCodec.encodeText(RelayHello(token: token))
    }
}

// MARK: - Connector

/// Dials the relay and sends `relay_hello` as the first frame, returning
/// the connected socket. The session then runs over that socket exactly
/// as on a direct WebSocket (`hello`, `pair`, `start_mirror`, …).
public struct RelayConnector: Sendable {
    private let socketFactory: any CompanionWebSocketFactory

    public init(socketFactory: any CompanionWebSocketFactory) {
        self.socketFactory = socketFactory
    }

    /// Dials `url` and sends `relay_hello` with the pairing token. The
    /// returned socket is ready for the session; pairing itself is
    /// confirmed when the session's `hello` succeeds (see the file header).
    public func connect(url: URL, token: String) async throws -> any CompanionWebSocket {
        let socket = try await socketFactory.connect(to: url)
        do {
            try await socket.send(text: RelayHello.jsonText(token: token))
        } catch {
            await socket.close()
            throw error
        }
        return socket
    }
}

// MARK: - Wake config

/// Everything the wake flow needs for the relay step: the relay URL and
/// how long the session `hello` may take over it — which is also the wait
/// for the phone to dial in and pair (protocol §2.8).
public struct RelayWakeConfig: Sendable {
    public let url: URL
    public var pairingTimeoutSeconds: TimeInterval

    public init(url: URL, pairingTimeoutSeconds: TimeInterval = 10) {
        self.url = url
        self.pairingTimeoutSeconds = pairingTimeoutSeconds
    }

    /// Builds the config from the user's relay URL, or `nil` when the
    /// relay is not configured — the caller then wakes without it.
    public static func load() -> RelayWakeConfig? {
        RelayConfig.load().map { RelayWakeConfig(url: $0) }
    }
}
