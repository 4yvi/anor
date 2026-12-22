import CommonCrypto
import CryptoKit
import Foundation

/// SCRAM-SHA-256 client side (RFC 5802, RFC 7677), without channel binding. Used by PostgreSQL and MongoDB.
struct Scram {
    private let password: String
    private let nonce: String
    private let firstBare: String
    private var serverSignature: Data?

    var clientFirst: String { "n,," + firstBare }

    /// PostgreSQL takes the user name from the startup message and ignores the one here.
    init(password: String, user: String = "", nonce: String? = nil) {
        self.password = password
        let value = nonce ?? Data((0..<18).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
        self.nonce = value
        firstBare = "n=\(user),r=\(value)"
    }

    mutating func clientFinal(serverFirst: String, minimumRounds: Int = 1) throws -> String {
        let fields = Self.fields(serverFirst)
        guard let full = fields["r"], full.hasPrefix(nonce), full.count > nonce.count,
              let salt = fields["s"].flatMap({ Data(base64Encoded: $0) }),
              let rounds = fields["i"].flatMap(Int.init), rounds >= minimumRounds, rounds <= 10_000_000
        else { throw DatabaseError(message: "The server sent an invalid SCRAM challenge.") }

        let salted = try Self.pbkdf2(password, salt: salt, rounds: rounds)
        let clientKey = Self.hmac(salted, "Client Key")
        let withoutProof = "c=biws,r=\(full)"
        let message = "\(firstBare),\(serverFirst),\(withoutProof)"
        let signature = Self.hmac(Data(SHA256.hash(data: clientKey)), message)
        let proof = Data(zip(clientKey, signature).map { $0 ^ $1 })
        serverSignature = Self.hmac(Self.hmac(salted, "Server Key"), message)
        return "\(withoutProof),p=\(proof.base64EncodedString())"
    }

    /// The server has to prove that it knows the password too.
    func verify(serverFinal: String) throws {
        guard let serverSignature, Self.fields(serverFinal)["v"] == serverSignature.base64EncodedString() else {
            throw DatabaseError(message: "The server could not prove its identity.")
        }
    }

    private static func fields(_ message: String) -> [String: String] {
        Dictionary(message.split(separator: ",").compactMap { part in
            guard part.count >= 2, part.dropFirst().first == "=" else { return nil }
            return (String(part.prefix(1)), String(part.dropFirst(2)))
        }, uniquingKeysWith: { first, _ in first })
    }

    private static func hmac(_ key: Data, _ text: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: key)))
    }

    private static func pbkdf2(_ password: String, salt: Data, rounds: Int) throws -> Data {
        var derived = [UInt8](repeating: 0, count: 32)
        let status = salt.withUnsafeBytes { bytes in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count,
                                 bytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                 CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(rounds), &derived, derived.count)
        }
        guard status == kCCSuccess else { throw DatabaseError(message: "Could not derive the password key.") }
        return Data(derived)
    }
}
