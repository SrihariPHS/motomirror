import Foundation

/// Wakes the companion app on the phone (phase 1: direct connect).
///
/// The phone's companion service listens on TCP 17431 even while the app
/// is otherwise dormant, so "wake" is just a connect: the Mac opens a
/// WebSocket to the stored endpoint and the listening service accepts it.
/// If the phone is unreachable (asleep, off Wi-Fi, service stopped) the
/// connect fails and the caller retries with `ReconnectPolicy` backoff.
///
/// Push-based wake (FCM) is phase 4 and is **not** configured — there is
/// no Firebase project and no service-account key. See
/// `docs/COMPANION-PROTOCOL.md` §6 and `docs/SETUP-COMPANION.md`.
public enum CompanionWake {
    /// Opens a companion session to `endpoint`, retrying per `policy`.
    /// Returns `true` when the phone answered. The live session stays in
    /// `client` — callers use `client.session(forSerial:)` afterwards.
    public static func wake(
        client: CompanionClient,
        endpoint: CompanionEndpoint,
        policy: ReconnectPolicy = ReconnectPolicy()
    ) async -> Bool {
        for attempt in 1...max(1, policy.maxAttempts) {
            do {
                _ = try await client.connect(host: endpoint.host, port: endpoint.port)
                return true
            } catch {
                if attempt >= policy.maxAttempts { return false }
                let delay = policy.delay(forAttempt: attempt)
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            }
        }
        return false
    }

    /// Wakes the stored endpoint (the phone last paired with), if one
    /// exists. Returns `false` when there is no stored endpoint or the
    /// phone never answered.
    public static func wakeStored(
        client: CompanionClient,
        policy: ReconnectPolicy = ReconnectPolicy()
    ) async -> Bool {
        guard let endpoint = CompanionStoredEndpoint.load() else { return false }
        return await wake(client: client, endpoint: endpoint, policy: policy)
    }
}
