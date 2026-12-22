import CryptoKit
import Foundation

public enum SSHKey {
    private static let magic = Data("openssh-key-v1\0".utf8)

    /// Returns a new unencrypted Ed25519 private key in OpenSSH format.
    public static func generateEd25519(comment: String) -> String {
        let key = Curve25519.Signing.PrivateKey()
        let type = Data("ssh-ed25519".utf8)
        let point = key.publicKey.rawRepresentation

        // Two equal check values let readers detect a wrong passphrase.
        let check = uint32(UInt32.random(in: .min ... .max))
        var secret = check + check
        secret += string(type) + string(point) + string(key.rawRepresentation + point) + string(Data(comment.utf8))
        var padding: UInt8 = 1
        while secret.count % 8 != 0 {
            secret.append(padding)
            padding += 1
        }

        var file = magic
        file += string(Data("none".utf8)) + string(Data("none".utf8)) + string(Data())
        file += uint32(1) + string(string(type) + string(point)) + string(secret)
        let body = file.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN OPENSSH PRIVATE KEY-----\n\(body)\n-----END OPENSSH PRIVATE KEY-----\n"
    }

    /// Returns "type base64" for an authorized_keys line. OpenSSH files keep the public key in clear text,
    /// so no passphrase is needed. Returns nil for PEM formats and damaged files.
    public static func publicKey(ofOpenSSH privateKey: String) -> String? {
        guard privateKey.contains("BEGIN OPENSSH") else { return nil }
        let body = privateKey.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        guard let file = Data(base64Encoded: body, options: .ignoreUnknownCharacters), file.starts(with: magic) else {
            return nil
        }
        var rest = file.dropFirst(magic.count)
        // Cipher name, KDF name, KDF options.
        for _ in 0..<3 { guard readString(&rest) != nil else { return nil } }
        guard readUInt32(&rest) == 1, let blob = readString(&rest) else { return nil }
        var fields = blob
        // The type ends up in a shell command, so accept only the characters real names use.
        guard let name = readString(&fields), !name.isEmpty, name.allSatisfy(isTypeCharacter) else { return nil }
        return "\(String(decoding: name, as: UTF8.self)) \(blob.base64EncodedString())"
    }

    /// Same text as `ssh-keygen -l`; takes the result of `publicKey(ofOpenSSH:)`.
    public static func fingerprint(ofPublicKey publicKey: String) -> String? {
        let fields = publicKey.split(separator: " ")
        guard fields.count >= 2, let blob = Data(base64Encoded: String(fields[1])) else { return nil }
        return "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().prefix { $0 != "=" }
    }

    private static func isTypeCharacter(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "@"): return true
        default: return false
        }
    }

    private static func uint32(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private static func string(_ data: Data) -> Data { uint32(UInt32(data.count)) + data }

    private static func readUInt32(_ data: inout Data) -> Int? {
        guard data.count >= 4 else { return nil }
        defer { data = data.dropFirst(4) }
        return data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
    }

    private static func readString(_ data: inout Data) -> Data? {
        guard let count = readUInt32(&data), count <= data.count else { return nil }
        defer { data = data.dropFirst(count) }
        return data.prefix(count)
    }
}
