import Foundation

/// A Google service-account key (JSON) used to mint OAuth2 access tokens
/// for FCM HTTP v1 (`docs/COMPANION-PROTOCOL.md` §2.7).
///
/// The file lives outside the repo at
/// `~/.config/motomirror/fcm-service-account.json` and is never committed.
/// A missing file means FCM is unconfigured — that is a normal state, not
/// an error. This type only parses and validates the JSON; it never logs
/// or prints the private key.
public struct FcmServiceAccount: Decodable, Equatable, Sendable {
    public var type: String
    public var projectID: String
    public var privateKey: String
    public var clientEmail: String
    public var privateKeyID: String?
    public var clientID: String?

    public init(
        type: String,
        projectID: String,
        privateKey: String,
        clientEmail: String,
        privateKeyID: String? = nil,
        clientID: String? = nil
    ) {
        self.type = type
        self.projectID = projectID
        self.privateKey = privateKey
        self.clientEmail = clientEmail
        self.privateKeyID = privateKeyID
        self.clientID = clientID
    }

    enum CodingKeys: String, CodingKey {
        case type
        case projectID = "project_id"
        case privateKey = "private_key"
        case clientEmail = "client_email"
        case privateKeyID = "private_key_id"
        case clientID = "client_id"
    }

    /// The standard location on the Mac.
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/motomirror/fcm-service-account.json")
    }

    /// Parses service-account JSON, validating the fields FCM needs.
    /// Throws `FcmError.invalidServiceAccount` on bad JSON, a wrong
    /// `type`, or a missing/empty required field.
    public static func parse(from data: Data) throws -> FcmServiceAccount {
        let account: FcmServiceAccount
        do {
            account = try JSONDecoder().decode(FcmServiceAccount.self, from: data)
        } catch {
            throw FcmError.invalidServiceAccount(
                "Could not parse the service-account JSON: \(error.localizedDescription)"
            )
        }
        guard account.type == "service_account" else {
            throw FcmError.invalidServiceAccount(
                "The service-account JSON has type \"\(account.type)\"; expected \"service_account\"."
            )
        }
        guard !account.projectID.isEmpty else {
            throw FcmError.invalidServiceAccount("The service-account JSON has no project_id.")
        }
        guard !account.privateKey.isEmpty else {
            throw FcmError.invalidServiceAccount("The service-account JSON has no private_key.")
        }
        guard !account.clientEmail.isEmpty else {
            throw FcmError.invalidServiceAccount("The service-account JSON has no client_email.")
        }
        return account
    }

    /// Loads the service account from `url`. Throws when the file cannot
    /// be read or is invalid.
    public static func load(from url: URL) throws -> FcmServiceAccount {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw FcmError.invalidServiceAccount(
                "Could not read \(url.path): \(error.localizedDescription)"
            )
        }
        return try parse(from: data)
    }

    /// Loads the service account from the default location. Returns `nil`
    /// when the file does not exist (FCM unconfigured); throws when the
    /// file exists but is invalid.
    public static func loadFromDefaultLocation() throws -> FcmServiceAccount? {
        try loadIfPresent(at: defaultURL)
    }

    /// Loads the service account from `url`, or `nil` when the file does
    /// not exist. Throws when the file exists but is invalid.
    public static func loadIfPresent(at url: URL) throws -> FcmServiceAccount? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try load(from: url)
    }
}
