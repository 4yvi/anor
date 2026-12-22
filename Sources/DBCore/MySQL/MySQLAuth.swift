import CryptoKit
import Foundation
import Security

/// The sign-in answers of MySQL and MariaDB. The password itself is never put into them.
enum MySQLAuth {
    static func answer(plugin: String, password: String, seed: [UInt8]) throws -> [UInt8] {
        switch plugin {
        case "mysql_native_password":
            if password.isEmpty { return [] }
            let once = Array(Insecure.SHA1.hash(data: Array(password.utf8)))
            let twice = Array(Insecure.SHA1.hash(data: once))
            return xor(once, Array(Insecure.SHA1.hash(data: seed + twice)))
        case "caching_sha2_password":
            if password.isEmpty { return [] }
            let once = Array(SHA256.hash(data: Array(password.utf8)))
            let twice = Array(SHA256.hash(data: once))
            return xor(once, Array(SHA256.hash(data: twice + seed)))
        default:
            throw DatabaseError(message: "The server asks for an unsupported sign-in method: \(plugin).")
        }
    }

    /// The password for a connection without TLS, readable only by the holder of the server's private key.
    static func sealed(password: String, seed: [UInt8], publicKey pem: String) throws -> [UInt8] {
        let failure = DatabaseError(message: "The server sent an unusable public key.")
        let encoded = pem.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        guard let der = Data(base64Encoded: encoded), !seed.isEmpty,
              let key = SecKeyCreateWithData(der as CFData, attributes, nil) else { throw failure }
        let secret = (Array(password.utf8) + [0]).enumerated().map { $1 ^ seed[$0 % seed.count] }
        guard let sealed = SecKeyCreateEncryptedData(key, .rsaEncryptionOAEPSHA1, Data(secret) as CFData, nil)
        else { throw failure }
        return Array(sealed as Data)
    }

    private static func xor(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] { zip(a, b).map { $0 ^ $1 } }
}
