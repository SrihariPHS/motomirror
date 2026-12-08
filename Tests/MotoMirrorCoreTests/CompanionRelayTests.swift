import XCTest
@testable import MotoMirrorCore

/// Loopback integration tests for the relay security protocol: mutual
/// HMAC proofs, role-scoped tokens, encrypted session frames, pairing
/// hardening. Uses a fake phone built on the internal LineConnection.
final class CompanionRelayTests: XCTestCase {
    private let masterToken = "master-token-for-test-0123456789"
    private let phoneToken = "phone-token-for-test-0123456789"

    private func config(port: UInt16, token: String) -> CompanionConfig {
        CompanionConfig(host: "127.0.0.1", port: Int(port), token: token)
    }

    /// Connects a fake phone: verifies the relay's server proof, answers
    /// the challenge with the phone-scoped token, returns the connection
    /// (session key installed) ready to exchange encrypted frames.
    private func fakePhone(port: UInt16) async throws -> CompanionControlClient.LineConnection {
        let connection = CompanionControlClient.LineConnection(host: "127.0.0.1", port: port)
        try await connection.connect()
        let clientNonce = "clientnonce123"
        try connection.send(["type": "hello", "role": "phone", "nonce": clientNonce])
        let challengeLine = await connection.nextLine(timeout: 5)
        let challenge = try XCTUnwrap(
            challengeLine.flatMap { try? CompanionJSON.object(from: Data($0.utf8)) }
        )
        XCTAssertEqual(challenge["type"] as? String, "challenge")
        let serverNonce = try XCTUnwrap(challenge["nonce"] as? String)
        let expectedProof = CompanionAuth.serverProof(
            token: phoneToken, clientNonce: clientNonce, serverNonce: serverNonce
        )
        XCTAssertEqual(challenge["proof"] as? String, expectedProof, "relay must prove itself")
        try connection.send([
            "type": "auth",
            "proof": CompanionAuth.proof(
                token: phoneToken, serverNonce: serverNonce,
                clientNonce: clientNonce, role: "phone"
            )
        ])
        let welcomeLine = await connection.nextLine(timeout: 5)
        let welcome = try XCTUnwrap(
            welcomeLine.flatMap { try? CompanionJSON.object(from: Data($0.utf8)) }
        )
        XCTAssertEqual(welcome["type"] as? String, "welcome")
        connection.sessionKey = CompanionAuth.sessionKey(
            token: phoneToken, serverNonce: serverNonce, clientNonce: clientNonce
        )
        return connection
    }

    func testMutualAuthEncryptedCommandRoundTrip() async throws {
        let port: UInt16 = 18791
        let relay = CompanionRelay(port: port, token: masterToken, phoneToken: phoneToken)
        try relay.start()
        defer { relay.stop() }

        let phone = try await fakePhone(port: port)
        defer { phone.close() }

        let session = try await CompanionControlClient.Session.connect(
            config: config(port: port, token: masterToken)
        )
        defer { session.close() }

        // Fake phone replies to the (encrypted) ping command.
        let phoneTask = Task {
            while let line = await phone.nextLine(timeout: 10) {
                guard let message = try? CompanionJSON.object(from: Data(line.utf8)) else { continue }
                if message["type"] as? String == "command" {
                    let id = message["id"] as? String ?? ""
                    try? phone.send([
                        "type": "result", "id": id, "ok": true,
                        "result": ["pong": 123]
                    ])
                    return
                }
            }
        }
        let response = try await session.send(CompanionCommand(cmd: "ping"), timeout: 10)
        XCTAssertTrue(response.ok)
        XCTAssertTrue(response.text.contains("123"))
        _ = await phoneTask.result
    }

    func testPhoneTokenCannotActAsControl() async throws {
        let port: UInt16 = 18792
        let relay = CompanionRelay(port: port, token: masterToken, phoneToken: phoneToken)
        try relay.start()
        defer { relay.stop() }

        // Control role must prove with the master token; phone token fails.
        do {
            let session = try await CompanionControlClient.Session.connect(
                config: config(port: port, token: phoneToken)
            )
            session.close()
            XCTFail("phone-scoped token must not authenticate as control")
        } catch {
            // Relay rejects (close during auth) — expected.
        }
    }

    func testPairingWrongCodeThenCorrectGivesPhoneToken() async throws {
        let port: UInt16 = 18793
        let relay = CompanionRelay(
            port: port, token: masterToken, phoneToken: phoneToken, pairingCode: "424242"
        )
        try relay.start()
        defer { relay.stop() }

        func pairAttempt(_ code: String) async throws -> [String: Any] {
            let connection = CompanionControlClient.LineConnection(host: "127.0.0.1", port: port)
            try await connection.connect()
            defer { connection.close() }
            try connection.send(["type": "pair", "code": code])
            let line = await connection.nextLine(timeout: 5)
            return try XCTUnwrap(line.flatMap { try? CompanionJSON.object(from: Data($0.utf8)) })
        }

        let wrong = try await pairAttempt("111111")
        XCTAssertEqual(wrong["type"] as? String, "pairError")

        // Rate limit is 1s between attempts (by design).
        try await Task.sleep(nanoseconds: 1_200_000_000)

        let right = try await pairAttempt("424242")
        XCTAssertEqual(right["type"] as? String, "paired")
        XCTAssertEqual(right["token"] as? String, phoneToken, "pairing hands out the phone-scoped token")
        XCTAssertNotEqual(right["token"] as? String, masterToken)
    }

    func testSessionSealOpenRoundTripAndTamper() throws {
        let key = CompanionAuth.sessionKey(token: "t", serverNonce: "s", clientNonce: "c")
        let sealed = try CompanionAuth.seal(Data("hello".utf8), key: key)
        XCTAssertEqual(String(decoding: try CompanionAuth.open(sealed, key: key), as: UTF8.self), "hello")
        let wrongKey = CompanionAuth.sessionKey(token: "other", serverNonce: "s", clientNonce: "c")
        XCTAssertThrowsError(try CompanionAuth.open(sealed, key: wrongKey))
    }
}
