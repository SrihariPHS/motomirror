import Foundation

/// Wakes the companion app on the phone.
///
/// Wake order (`docs/COMPANION-PROTOCOL.md` §2.7, §2.8, §3 step 2):
///
/// 1. Direct connect to the stored endpoint first — if it answers, no
///    push is sent and the relay is never tried.
/// 2. If the direct connect fails **and** a relay URL is configured
///    (`~/.config/motomirror/relay.json` or `MOTOMIRROR_RELAY_URL`), try
///    the relay: dial it, send `relay_hello` with the pairing token, and
///    run the session `hello` over the bridged socket. A failed relay
///    attempt never fails the wake.
/// 3. If FCM is configured (a service-account file exists at
///    `~/.config/motomirror/fcm-service-account.json` and an FCM token is
///    stored for the device), send the FCM wake push **at most once per
///    wake attempt**, wait briefly, then retry.
/// 4. Retry alternating relay and direct with `ReconnectPolicy` backoff
///    (attempt 2 is direct — the relay was already tried once above, so
///    the sequence never repeats a transport twice in a row).
/// 5. If neither relay nor FCM is configured, direct-connect retries
///    only, with a log line saying FCM wake is not configured.
///
/// A failed push never fails the wake: it is logged and the retries
/// continue. An FCM `NotRegistered` error means the stored token is
/// stale, so it is cleared and the next `hello` refreshes it.
public enum CompanionWake {
    /// Direct-connect wake. Returns `true` when the phone answered. The
    /// live session stays in `client` — callers use
    /// `client.session(forSerial:)` afterwards.
    public static func wake(
        client: CompanionClient,
        endpoint: CompanionEndpoint,
        policy: ReconnectPolicy = ReconnectPolicy()
    ) async -> Bool {
        await wake(client: client, endpoint: endpoint, policy: policy, fcm: nil)
    }

    /// Wake with an optional FCM push step and an optional relay step.
    /// Pass `fcm: nil` (the default) for no push, and `relay: nil` (the
    /// default) for no relay — with both nil this is exactly the old
    /// direct-connect-only behaviour. `log` receives progress lines
    /// (relay / FCM configured / push sent / push failed / stale token
    /// cleared); it defaults to `print`.
    public static func wake(
        client: CompanionClient,
        endpoint: CompanionEndpoint,
        policy: ReconnectPolicy = ReconnectPolicy(),
        fcm: FcmWakeConfig?,
        relay: RelayWakeConfig? = nil,
        log: (@Sendable (String) -> Void)? = nil
    ) async -> Bool {
        let log = log ?? { print($0) }
        // Attempt 1: direct connect (fast path — the service is already
        // listening). If it answers, no push is sent and the relay is
        // never tried.
        do {
            _ = try await client.connect(host: endpoint.host, port: endpoint.port)
            return true
        } catch {
            // Fall through to the relay / FCM steps / retries below.
        }
        guard policy.maxAttempts > 1 else { return false }

        // Relay (protocol §2.8): tried once, right after the direct
        // failure. A failed relay attempt never fails the wake.
        if let relay {
            log("[CompanionWake] Direct connect to \(endpoint.host):\(endpoint.port) failed; trying the relay at \(relay.url.absoluteString).")
            do {
                _ = try await client.connectViaRelay(
                    relayURL: relay.url,
                    endpoint: endpoint,
                    timeout: relay.pairingTimeoutSeconds
                )
                return true
            } catch {
                log("[CompanionWake] Relay connect failed (\(error.localizedDescription)); continuing.")
            }
        }

        // FCM push, sent at most once per wake attempt. A failed push
        // never fails the wake.
        let retryDescription = relay == nil ? "direct connect" : "the relay and direct connect"
        if let fcm {
            log("[CompanionWake] Direct connect to \(endpoint.host):\(endpoint.port) failed; sending FCM wake push.")
            do {
                try await fcm.sender.sendWake(token: fcm.fcmToken)
                log("[CompanionWake] FCM wake push sent; retrying \(retryDescription).")
            } catch let error as FcmError where error.isNotRegistered {
                // The stored token is stale: clear it; the next hello
                // refreshes it (protocol §2.7).
                await fcm.tokenStore.deleteFcmToken(for: fcm.deviceID)
                log("[CompanionWake] FCM token is no longer registered; cleared the stored token. Retrying \(retryDescription).")
            } catch {
                log("[CompanionWake] FCM wake push failed (\(error.localizedDescription)); retrying \(retryDescription).")
            }
            if fcm.waitAfterPushSeconds > 0 {
                try? await Task.sleep(
                    nanoseconds: UInt64(fcm.waitAfterPushSeconds * 1_000_000_000)
                )
            }
        } else if relay == nil {
            log("[CompanionWake] Direct connect to \(endpoint.host):\(endpoint.port) failed; FCM wake is not configured (no service-account file or no stored FCM token for this device). Retrying direct connect only.")
        } else {
            log("[CompanionWake] FCM wake is not configured (no service-account file or no stored FCM token for this device). Retrying with the relay and direct connect.")
        }

        // Remaining attempts with ReconnectPolicy backoff, alternating
        // relay and direct (protocol §2.8). Attempt 2 is direct — the
        // relay was already tried once above, so the sequence never
        // repeats a transport twice in a row. With no relay configured
        // every retry is direct, exactly as before. Attempt 2 waits
        // delay(forAttempt: 1), matching the pre-FCM loop.
        for attempt in 2...max(1, policy.maxAttempts) {
            let delay = policy.delay(forAttempt: attempt - 1)
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            let useRelay = relay != nil && attempt % 2 == 1
            do {
                if useRelay, let relay {
                    _ = try await client.connectViaRelay(
                        relayURL: relay.url,
                        endpoint: endpoint,
                        timeout: relay.pairingTimeoutSeconds
                    )
                } else {
                    _ = try await client.connect(host: endpoint.host, port: endpoint.port)
                }
                return true
            } catch {
                if attempt >= policy.maxAttempts { return false }
            }
        }
        return false
    }

    /// Wakes the stored endpoint (the phone last paired with), if one
    /// exists. Returns `false` when there is no stored endpoint or the
    /// phone never answered. Direct-connect only unless `useFCM` and/or
    /// `useRelay` are true, in which case the full chain runs: direct →
    /// relay → FCM → retry alternating relay and direct.
    public static func wakeStored(
        client: CompanionClient,
        policy: ReconnectPolicy = ReconnectPolicy(),
        useFCM: Bool = false,
        useRelay: Bool = false,
        tokenStore: (any CompanionTokenStore)? = nil,
        log: (@Sendable (String) -> Void)? = nil
    ) async -> Bool {
        guard let endpoint = CompanionStoredEndpoint.load() else { return false }
        let store = tokenStore ?? CompanionTokenStoreFactory.make()
        var fcm: FcmWakeConfig?
        if useFCM {
            fcm = await fcmConfig(
                for: endpoint,
                tokenStore: store
            )
        }
        let relay = useRelay ? RelayWakeConfig.load() : nil
        return await wake(client: client, endpoint: endpoint, policy: policy, fcm: fcm, relay: relay, log: log)
    }

    /// Builds the FCM config for an endpoint: the stored FCM token for
    /// its device id plus a sender built from the default service-account
    /// file. Returns `nil` when either is missing (FCM unconfigured) —
    /// the caller then wakes direct-only.
    public static func fcmConfig(
        for endpoint: CompanionEndpoint,
        tokenStore: any CompanionTokenStore,
        transport: (any FcmHTTPTransport)? = nil
    ) async -> FcmWakeConfig? {
        guard let deviceID = endpoint.deviceID else { return nil }
        return await fcmConfig(forDeviceID: deviceID, tokenStore: tokenStore, transport: transport)
    }

    /// Builds the FCM config for a device id. Returns `nil` when there
    /// is no stored FCM token for the device or no service-account file.
    public static func fcmConfig(
        forDeviceID deviceID: String,
        tokenStore: any CompanionTokenStore,
        transport: (any FcmHTTPTransport)? = nil
    ) async -> FcmWakeConfig? {
        guard let token = await tokenStore.fcmToken(for: deviceID), !token.isEmpty else {
            return nil
        }
        let sender: FcmPushSender?
        do {
            sender = try FcmPushSender.makeFromDefaultFile(
                transport: transport ?? URLSessionFcmHTTPTransport()
            )
        } catch {
            return nil
        }
        guard let sender else { return nil }
        return FcmWakeConfig(sender: sender, fcmToken: token, tokenStore: tokenStore, deviceID: deviceID)
    }
}

/// Everything the FCM wake step needs: the sender, the phone's stored
/// FCM token, and the store to clear that token from when FCM reports
/// it as stale (`NotRegistered`).
public struct FcmWakeConfig: Sendable {
    public let sender: FcmPushSender
    public let fcmToken: String
    public let tokenStore: any CompanionTokenStore
    public let deviceID: String
    /// How long to wait after the push before retrying direct connect.
    public var waitAfterPushSeconds: TimeInterval

    public init(
        sender: FcmPushSender,
        fcmToken: String,
        tokenStore: any CompanionTokenStore,
        deviceID: String,
        waitAfterPushSeconds: TimeInterval = 2
    ) {
        self.sender = sender
        self.fcmToken = fcmToken
        self.tokenStore = tokenStore
        self.deviceID = deviceID
        self.waitAfterPushSeconds = waitAfterPushSeconds
    }
}
