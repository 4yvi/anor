import Foundation
import Security

/// Passwords live in the login keychain, keyed by the connection id.
enum Keychain {
    /// The second secret of a connection: its SSH key passphrase or password.
    static let sshSuffix = ".ssh"

    private static func query(_ id: UUID, _ suffix: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "io.github.4yvi.DBClient",
         kSecAttrAccount as String: id.uuidString + suffix]
    }

    static func password(for id: UUID, suffix: String = "") -> String {
        var request = query(id, suffix)
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess, let data = item as? Data else {
            return ""
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func save(_ password: String, for id: UUID, suffix: String = "") throws {
        delete(for: id, suffix: suffix)
        guard !password.isEmpty else { return }
        var request = query(id, suffix)
        request[kSecValueData as String] = Data(password.utf8)
        let status = SecItemAdd(request as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    static func delete(for id: UUID, suffix: String = "") {
        SecItemDelete(query(id, suffix) as CFDictionary)
    }
}
