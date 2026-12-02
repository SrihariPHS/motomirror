import Foundation

#if canImport(Security)
import Security
#endif

/// Stores companion pairing tokens, keyed by phone device id.
///
/// On macOS the token lives in the Keychain (never UserDefaults). On other
/// platforms it falls back to UserDefaults — that path exists only so the
/// protocol logic stays testable on Linux; the shipped Mac app always uses
/// the Keychain.
public protocol CompanionTokenStore: Sendable {
    func token(for deviceID: String) async -> String?
    func save(token: String, for deviceID: String) async throws
    func deleteToken(for deviceID: String) async

    /// The phone's FCM registration token, stored alongside the pairing
    /// token (protocol §2.1/§2.7). Absent when FCM is not configured on
    /// the phone; absence is never an error.
    func fcmToken(for deviceID: String) async -> String?
    func save(fcmToken: String, for deviceID: String) async throws
    func deleteFcmToken(for deviceID: String) async
}

public enum CompanionTokenStoreFactory {
    public static func make() -> any CompanionTokenStore {
        #if canImport(Security)
        return KeychainCompanionTokenStore()
        #else
        return UserDefaultsCompanionTokenStore()
        #endif
    }
}

#if canImport(Security)
/// Keychain-backed token store (macOS).
public final class KeychainCompanionTokenStore: CompanionTokenStore, Sendable {
    private static let service = "com.srihari.motomirror.companion"

    public init() {}

    public func token(for deviceID: String) async -> String? {
        tokenString(account: deviceID)
    }

    public func save(token: String, for deviceID: String) async throws {
        try await save(tokenString: token, account: deviceID)
    }

    public func deleteToken(for deviceID: String) async {
        delete(account: deviceID)
    }

    /// FCM token: same service, account `"<deviceID>:fcm"` (protocol §2.1).
    public func fcmToken(for deviceID: String) async -> String? {
        tokenString(account: "\(deviceID):fcm")
    }

    public func save(fcmToken: String, for deviceID: String) async throws {
        try await save(tokenString: fcmToken, account: "\(deviceID):fcm")
    }

    public func deleteFcmToken(for deviceID: String) async {
        delete(account: "\(deviceID):fcm")
    }

    private func tokenString(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let token = String(data: data, encoding: .utf8),
              !token.isEmpty
        else {
            return nil
        }
        return token
    }

    private func save(tokenString token: String, account: String) async throws {
        guard let data = token.data(using: .utf8), !data.isEmpty else {
            throw MotoMirrorError.invalidInput("The token is empty.")
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else {
            throw MotoMirrorError.commandFailed(
                executable: "Keychain",
                code: status,
                stderr: "Could not save the token."
            )
        }
        var addQuery = query
        addQuery[kSecValueData as String] = data
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw MotoMirrorError.commandFailed(
                executable: "Keychain",
                code: addStatus,
                stderr: "Could not save the token."
            )
        }
    }

    private func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
#endif

/// UserDefaults-backed token store. Used only where the Keychain is
/// unavailable (Linux tests). Never used by the shipped Mac app.
/// `UserDefaults` is thread-safe; the unchecked conformance covers the
/// compiler not knowing that.
public final class UserDefaultsCompanionTokenStore: CompanionTokenStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let prefix = "MotoMirror.companionToken."

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func token(for deviceID: String) async -> String? {
        defaults.string(forKey: prefix + deviceID)
    }

    public func save(token: String, for deviceID: String) async throws {
        guard !token.isEmpty else {
            throw MotoMirrorError.invalidInput("The pairing token is empty.")
        }
        defaults.set(token, forKey: prefix + deviceID)
    }

    public func deleteToken(for deviceID: String) async {
        defaults.removeObject(forKey: prefix + deviceID)
    }

    /// FCM token: key `"<prefix><deviceID>:fcm"` (protocol §2.1).
    public func fcmToken(for deviceID: String) async -> String? {
        defaults.string(forKey: prefix + deviceID + ":fcm")
    }

    public func save(fcmToken: String, for deviceID: String) async throws {
        guard !fcmToken.isEmpty else {
            throw MotoMirrorError.invalidInput("The FCM token is empty.")
        }
        defaults.set(fcmToken, forKey: prefix + deviceID + ":fcm")
    }

    public func deleteFcmToken(for deviceID: String) async {
        defaults.removeObject(forKey: prefix + deviceID + ":fcm")
    }
}
