import Foundation
import Security
import SSHTunnelKit

struct SSHCredential: Codable, Equatable {
    var privateKey: String
    var passphrase: String

    enum KeyError: LocalizedError {
        case publicKey
        case unrecognized

        var errorDescription: String? {
            switch self {
            case .publicKey: return "这是公钥，请选择不带 .pub 后缀的私钥"
            case .unrecognized: return "不是有效的 SSH 私钥（应以 -----BEGIN 开头）"
            }
        }
    }

    /// Accepts PEM text or the same text wrapped in Base64, and returns the PEM text.
    static func normalizeKey(_ raw: String) throws -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("-----BEGIN"), text.contains("PRIVATE KEY-----") { return text }
        if text.hasPrefix("ssh-") || text.hasPrefix("ecdsa-") || text.contains("PUBLIC KEY-----") {
            throw KeyError.publicKey
        }
        if let data = Data(base64Encoded: text, options: .ignoreUnknownCharacters),
           let decoded = String(data: data, encoding: .utf8), decoded.contains("PRIVATE KEY-----") {
            return decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        throw KeyError.unrecognized
    }

    private static let keyComment = "mac-remote-ios"

    static func generate() -> SSHCredential {
        SSHCredential(privateKey: SSHKey.generateEd25519(comment: keyComment), passphrase: "")
    }

    /// The authorized_keys line; nil when the key format does not expose its public half.
    var publicKey: String? {
        barePublicKey.map { "\($0) \(Self.keyComment)" }
    }

    /// The public key without a comment, as exchanged with the Mac.
    var barePublicKey: String? { SSHKey.publicKey(ofOpenSSH: privateKey) }

    /// Shell command that authorizes `publicKey` for the user running it. The leading newline protects
    /// an existing last line that lacks one.
    static func authorizeCommand(for publicKey: String) -> String {
        "mkdir -p ~/.ssh && chmod 700 ~/.ssh && printf '\\n%s\\n' '\(publicKey)' >> ~/.ssh/authorized_keys"
            + " && chmod 600 ~/.ssh/authorized_keys"
    }

    var isEncrypted: Bool {
        if privateKey.contains("ENCRYPTED") { return true }
        guard privateKey.contains("BEGIN OPENSSH") else { return false }
        // The container names its cipher right after the magic: "openssh-key-v1\0", uint32 length, name.
        let body = privateKey.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        guard let data = Data(base64Encoded: body), data.count > 23 else { return false }
        return data[19..<23] != Data("none".utf8)
    }
}

/// Keychain storage, one item per host. Items are not synced and cannot move to another device.
enum SSHCredentialStore {
    private static let service = "com.macminiremote.ios.ssh"

    static func load(for id: UUID) -> SSHCredential? {
        var query = baseQuery(id)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(SSHCredential.self, from: data)
    }

    static func save(_ credential: SSHCredential, for id: UUID) throws {
        let data = try JSONEncoder().encode(credential)
        var status = SecItemUpdate(baseQuery(id) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = baseQuery(id)
            item[kSecValueData as String] = data
            // Reconnecting must work while the phone is locked with audio playing.
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    static func delete(for id: UUID) {
        SecItemDelete(baseQuery(id) as CFDictionary)
    }

    private static func baseQuery(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString
        ]
    }
}
