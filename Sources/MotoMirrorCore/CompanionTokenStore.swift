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
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: deviceID,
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

    public func save(token: String, for deviceID: String) async throws {
        guard let data = token.data(using: .utf8), !data.isEmpty else {
            throw MotoMirrorError.invalidInput("The pairing token is empty.")
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: deviceID
        ]
        let attributes: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else {
            throw MotoMirrorError.commandFailed(
                executable: "Keychain",
                code: status,
                stderr: "Could not save the pairing token."
            )
        }
        var addQuery = query
        addQuery[kSecValueData as String] = data
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw MotoMirrorError.commandFailed(
                executable: "Keychain",
                code: addStatus,
                stderr: "Could not save the pairing token."
            )
        }
    }

    public func deleteToken(for deviceID: String) async {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: deviceID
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
}
