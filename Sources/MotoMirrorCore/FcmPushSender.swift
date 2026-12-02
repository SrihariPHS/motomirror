import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if canImport(Security)
import Security
#endif

// MARK: - Errors

/// Failures sending an FCM wake push (`docs/COMPANION-PROTOCOL.md` §2.7).
/// A failed push never fails the wake itself — callers log it and keep
/// retrying the direct connect (`CompanionWake`).
public enum FcmError: Error, LocalizedError, Equatable, Sendable {
    /// No service-account file and/or no stored FCM token.
    case notConfigured
    /// RSA signing needs the Security framework (macOS); unavailable here.
    case signingUnavailable
    case invalidServiceAccount(String)
    case tokenExchangeFailed(String)
    /// FCM HTTP v1 returned a non-2xx status. `code` is the FCM error
    /// `status` (e.g. `"NOT_FOUND"`) or `code` field when present.
    case pushFailed(statusCode: Int, code: String?, message: String?)

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "FCM wake is not configured."
        case .signingUnavailable:
            return "FCM signing needs the Security framework, which is unavailable on this platform."
        case .invalidServiceAccount(let detail):
            return detail
        case .tokenExchangeFailed(let detail):
            return "Could not mint an FCM access token: \(detail)"
        case .pushFailed(let statusCode, let code, let message):
            let detail = [code, message].compactMap { $0 }.joined(separator: ": ")
            return detail.isEmpty
                ? "FCM returned HTTP \(statusCode)."
                : "FCM returned HTTP \(statusCode) (\(detail))."
        }
    }

    /// An FCM `NotRegistered` / `NOT_FOUND` error means the stored token
    /// is stale: the caller clears it and relies on the next `hello` to
    /// refresh it (protocol §2.7).
    public var isNotRegistered: Bool {
        guard case .pushFailed(_, let code, let message) = self else { return false }
        if code == "NotRegistered" || code == "NOT_FOUND" { return true }
        let haystack = (message ?? "").lowercased()
        return haystack.contains("not registered")
            || haystack.contains("requested entity was not found")
    }
}

// MARK: - HTTP transport (injectable for tests)

/// Minimal HTTP surface `FcmPushSender` needs. The production
/// implementation is `URLSessionFcmHTTPTransport`; tests inject a fake.
public protocol FcmHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// `URLSession`-backed transport. Implemented on `dataTask` (rather than
/// `URLSession.data(for:)`) so it works on Linux's FoundationNetworking
/// as well as macOS.
public struct URLSessionFcmHTTPTransport: FcmHTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            let task = session.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let data, let httpResponse = response as? HTTPURLResponse else {
                    continuation.resume(throwing: FcmError.tokenExchangeFailed(
                        "No HTTP response from \(request.url?.absoluteString ?? "FCM")."
                    ))
                    return
                }
                continuation.resume(returning: (data, httpResponse))
            }
            task.resume()
        }
    }
}

// MARK: - Wake message (pure)

/// The exact FCM HTTP v1 wake message from protocol §2.7: data-only, no
/// `notification` block, high priority so it is delivered in Doze.
public enum FcmWakeMessage {
    public static let senderID = "motomirror-mac"
    public static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!

    public static func url(projectID: String) -> URL {
        URL(string: "https://fcm.googleapis.com/v1/projects/\(projectID)/messages:send")!
    }

    /// Builds the message JSON. Key order is irrelevant to FCM; the
    /// encoder sorts keys so the bytes are deterministic.
    public static func jsonData(token: String) throws -> Data {
        let message: [String: Any] = [
            "message": [
                "token": token,
                "data": ["type": "wake", "sender": senderID],
                "android": ["priority": "high"],
            ]
        ]
        return try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
    }
}

// MARK: - JWT (pure construction; signing needs Security)

/// RS256 JWT construction for the OAuth2 service-account flow. The
/// header/payload/base64url helpers are pure and Linux-testable; only
/// `sign` needs the Security framework (macOS).
public enum FcmJWT {
    public static let tokenAudience = "https://oauth2.googleapis.com/token"
    public static let messagingScope = "https://www.googleapis.com/auth/firebase.messaging"
    public static let tokenLifetimeSeconds: TimeInterval = 3600

    /// Base64url without padding (RFC 7515 §2).
    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func headerData() throws -> Data {
        try JSONSerialization.data(
            withJSONObject: ["alg": "RS256", "typ": "JWT"],
            options: [.sortedKeys]
        )
    }

    public static func payloadData(
        account: FcmServiceAccount,
        issuedAt: Date,
        expiresAt: Date? = nil
    ) throws -> Data {
        let expiry = expiresAt ?? issuedAt.addingTimeInterval(tokenLifetimeSeconds)
        let claims: [String: Any] = [
            "iss": account.clientEmail,
            "sub": account.clientEmail,
            "aud": tokenAudience,
            "scope": messagingScope,
            "iat": Int(issuedAt.timeIntervalSince1970),
            "exp": Int(expiry.timeIntervalSince1970),
        ]
        return try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
    }

    /// `header.payload` (unsigned). Sign it with `sign`, then append
    /// `.` + the base64url signature.
    public static func unsignedToken(
        account: FcmServiceAccount,
        issuedAt: Date = Date()
    ) throws -> String {
        let header = base64URLEncode(try headerData())
        let payload = base64URLEncode(try payloadData(account: account, issuedAt: issuedAt))
        return "\(header).\(payload)"
    }

    /// Extracts the DER bytes from a PEM `-----BEGIN PRIVATE KEY-----`
    /// (PKCS#8) block. Returns `nil` when the PEM is malformed — the
    /// `BEGIN`/`END PRIVATE KEY` markers must be present, so arbitrary
    /// text is never mistaken for a key.
    public static func derData(fromPEM pem: String) -> Data? {
        guard pem.contains("-----BEGIN PRIVATE KEY-----"),
              pem.contains("-----END PRIVATE KEY-----") else {
            return nil
        }
        let lines = pem.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("-----") && !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        return Data(base64Encoded: lines.joined(), options: .ignoreUnknownCharacters)
    }

    /// Signs `unsignedToken` with the account's PEM PKCS#8 RSA key and
    /// returns the complete JWT. macOS only — on Linux this throws
    /// `FcmError.signingUnavailable` (CryptoKit has no RSA signing).
    public static func sign(
        unsignedToken: String,
        privateKeyPEM: String
    ) throws -> String {
        #if canImport(Security)
        guard let keyData = derData(fromPEM: privateKeyPEM) else {
            throw FcmError.invalidServiceAccount(
                "The service-account private_key is not a valid PEM PKCS#8 key."
            )
        }
        guard let unsignedData = unsignedToken.data(using: .utf8) else {
            throw FcmError.invalidServiceAccount("Could not encode the JWT.")
        }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        ]
        var error: Unmanaged<CFError>?
        guard let secKey = SecKeyCreateWithData(keyData as CFData, attributes as CFDictionary, &error) else {
            throw FcmError.invalidServiceAccount(
                "Could not load the service-account private key: "
                    + (error?.takeRetainedValue().localizedDescription ?? "unknown error")
            )
        }
        guard let signature = SecKeyCreateSignature(
            secKey,
            .rsaSignatureMessagePKCS1v15SHA256,
            unsignedData as CFData,
            &error
        ) else {
            throw FcmError.invalidServiceAccount(
                "Could not sign the FCM JWT: "
                    + (error?.takeRetainedValue().localizedDescription ?? "unknown error")
            )
        }
        return unsignedToken + "." + base64URLEncode(signature as Data)
        #else
        throw FcmError.signingUnavailable
        #endif
    }
}

// MARK: - Sender

/// Sends FCM wake pushes with an OAuth2 access token minted from a
/// Google service account (protocol §2.7).
///
/// An actor so the cached access token is safe to share: the token is
/// fetched once and reused until shortly before expiry.
public actor FcmPushSender {
    public let serviceAccount: FcmServiceAccount
    private let transport: any FcmHTTPTransport
    /// Test seam: when set, signs JWTs with this closure instead of the
    /// Security framework, so the HTTP flow is testable on Linux.
    private let jwtSigner: (@Sendable (String, FcmServiceAccount) throws -> String)?

    private var cachedAccessToken: String?
    private var cachedAccessTokenExpiry: Date?

    public init(
        serviceAccount: FcmServiceAccount,
        transport: any FcmHTTPTransport = URLSessionFcmHTTPTransport(),
        jwtSigner: (@Sendable (String, FcmServiceAccount) throws -> String)? = nil
    ) {
        self.serviceAccount = serviceAccount
        self.transport = transport
        self.jwtSigner = jwtSigner
    }

    /// Builds a sender from the default service-account file. Returns
    /// `nil` when the file does not exist (FCM unconfigured); throws when
    /// the file exists but is invalid.
    public static func makeFromDefaultFile(
        transport: any FcmHTTPTransport = URLSessionFcmHTTPTransport()
    ) throws -> FcmPushSender? {
        try makeFromFile(at: FcmServiceAccount.defaultURL, transport: transport)
    }

    /// Builds a sender from the service-account file at `url`. Returns
    /// `nil` when the file does not exist; throws when it is invalid.
    public static func makeFromFile(
        at url: URL,
        transport: any FcmHTTPTransport = URLSessionFcmHTTPTransport()
    ) throws -> FcmPushSender? {
        guard let account = try FcmServiceAccount.loadIfPresent(at: url) else {
            return nil
        }
        return FcmPushSender(serviceAccount: account, transport: transport)
    }

    /// Sends the wake push to `token` (the phone's FCM registration
    /// token). Throws `FcmError` on failure; a failed push never fails
    /// the wake — the caller logs it and keeps retrying direct connect.
    public func sendWake(token: String) async throws {
        let accessToken = try await accessToken()
        var request = URLRequest(url: FcmWakeMessage.url(projectID: serviceAccount.projectID))
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try FcmWakeMessage.jsonData(token: token)
        let (data, response) = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw FcmError.pushFailed(
                statusCode: response.statusCode,
                code: Self.fcmErrorCode(from: data),
                message: Self.fcmErrorMessage(from: data)
            )
        }
    }

    /// The cached OAuth2 access token, minting a fresh one when needed.
    /// Cached until 60 s before expiry so a token never dies mid-request.
    public func accessToken() async throws -> String {
        if let cached = cachedAccessToken,
           let expiry = cachedAccessTokenExpiry,
           expiry > Date().addingTimeInterval(60) {
            return cached
        }
        let (token, expiresIn) = try await mintAccessToken()
        cachedAccessToken = token
        cachedAccessTokenExpiry = Date().addingTimeInterval(TimeInterval(max(0, expiresIn - 60)))
        return token
    }

    // MARK: - Private

    private func mintAccessToken() async throws -> (String, Int) {
        let unsigned = try FcmJWT.unsignedToken(account: serviceAccount)
        let jwt: String
        if let jwtSigner {
            jwt = try jwtSigner(unsigned, serviceAccount)
        } else {
            jwt = try FcmJWT.sign(unsignedToken: unsigned, privateKeyPEM: serviceAccount.privateKey)
        }
        var request = URLRequest(url: FcmWakeMessage.tokenURL)
        request.httpMethod = "POST"
        request.setValue(
            "application/x-www-form-urlencoded",
            forHTTPHeaderField: "Content-Type"
        )
        let body = "grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer"
            + "&assertion=\(jwt)"
        request.httpBody = body.data(using: .utf8)
        let (data, response) = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw FcmError.tokenExchangeFailed(
                "OAuth2 token endpoint returned HTTP \(response.statusCode)"
                    + (Self.fcmErrorMessage(from: data).map { ": \($0)" } ?? ".")
            )
        }
        struct TokenResponse: Decodable {
            var access_token: String
            var expires_in: Int?
        }
        let decoded: TokenResponse
        do {
            decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
        } catch {
            throw FcmError.tokenExchangeFailed(
                "Could not parse the OAuth2 token response: \(error.localizedDescription)"
            )
        }
        return (decoded.access_token, decoded.expires_in ?? 3600)
    }

    /// Reads the FCM error `status`/`code` out of an error body like
    /// `{"error": {"code": 404, "status": "NOT_FOUND", "message": "..."}}`.
    private static func fcmErrorCode(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = json["error"] as? [String: Any] else {
            return nil
        }
        if let status = error["status"] as? String { return status }
        if let code = error["code"] as? String { return code }
        return nil
    }

    private static func fcmErrorMessage(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = json["error"] as? [String: Any],
              let message = error["message"] as? String else {
            return nil
        }
        return message
    }
}
