import CryptoKit
import Foundation

/// A public key rebuilt from its decoded parts, so nothing a client sends reaches authorized_keys verbatim.
struct SSHPublicKey: Equatable {
    private static let allowedTypes: Set<String> = [
        "ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521"
    ]
    private static let maxBlobSize = 4096

    let type: String
    let blob: Data

    var line: String { "\(type) \(blob.base64EncodedString())" }

    /// Same text as `ssh-keygen -l`, for comparison with the one shown on the client.
    var fingerprint: String {
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.prefix { $0 != "=" }
    }

    /// Accepts "type base64" with an optional comment, which is dropped.
    init?(_ text: String) {
        let fields = text.split(separator: " ")
        guard fields.count >= 2, let type = Self.allowedTypes.first(where: { $0 == fields[0] }),
              let blob = Data(base64Encoded: String(fields[1])), blob.count <= Self.maxBlobSize else { return nil }
        // Every field is length-prefixed, and the first one repeats the type.
        var parts: [Data] = []
        var rest = blob[...]
        while !rest.isEmpty {
            guard rest.count >= 4 else { return nil }
            let length = rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            rest = rest.dropFirst(4)
            guard length <= rest.count else { return nil }
            parts.append(Data(rest.prefix(length)))
            rest = rest.dropFirst(length)
        }
        guard parts.first == Data(type.utf8), parts.count == (type == "ssh-ed25519" ? 2 : 3),
              type != "ssh-ed25519" || parts[1].count == 32 else { return nil }
        self.type = type
        self.blob = blob
    }
}

/// Reads and extends the authorized_keys file of the user running this app. Existing content is never rewritten.
struct SSHKeyAuthorizer {
    var home = FileManager.default.homeDirectoryForCurrentUser

    private var directory: URL { home.appendingPathComponent(".ssh") }
    private var file: URL { directory.appendingPathComponent("authorized_keys") }

    func isAuthorized(_ key: SSHPublicKey) -> Bool {
        guard let data = try? Data(contentsOf: file) else { return false }
        let encoded = key.blob.base64EncodedString()
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).contains { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            return fields.first?.hasPrefix("#") == false && fields.contains { $0 == encoded }
        }
    }

    func authorize(_ key: SSHPublicKey, comment: String) throws {
        guard !isAuthorized(key) else { return }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(file.path, O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        // The leading newline protects an existing last line that lacks one.
        var entry = "\(key.line) \(Self.sanitizedComment(comment))\n"
        let size = try handle.seekToEnd()
        if size > 0 {
            try handle.seek(toOffset: size - 1)
            if try handle.read(upToCount: 1) != Data("\n".utf8) { entry = "\n" + entry }
        }
        try handle.write(contentsOf: Data(entry.utf8))
        try handle.close()
    }

    private static func sanitizedComment(_ text: String) -> String {
        let safe = text.unicodeScalars.map { scalar -> Character in
            scalar.isASCII && (scalar.properties.isAlphabetic || scalar.properties.numericType != nil
                || "-_.".unicodeScalars.contains(scalar)) ? Character(scalar) : "-"
        }
        return "mac-remote-" + String(safe.prefix(40))
    }
}

/// Keys offered by clients, waiting for a decision in the menu bar panel.
@MainActor
final class SSHKeyApprovals: ObservableObject {
    struct Request: Identifiable {
        let key: SSHPublicKey
        let device: String
        var id: String { key.line }
    }

    enum State: String {
        case pending, authorized, rejected, failed
    }

    private static let maxRequests = 5

    @Published private(set) var requests: [Request] = []
    @Published private(set) var errorText: String?
    /// Tells the connected client about a key; `publicKey` is the text it can match its own key against.
    var onStateChange: ((_ publicKey: String, _ state: State, _ message: String) -> Void)?

    private let authorizer: SSHKeyAuthorizer

    init(authorizer: SSHKeyAuthorizer = SSHKeyAuthorizer()) {
        self.authorizer = authorizer
    }

    func submit(publicKey: String, device: String) {
        guard let key = SSHPublicKey(publicKey) else {
            onStateChange?(publicKey, .failed, "Mac 无法识别此公钥")
            return
        }
        if authorizer.isAuthorized(key) {
            requests.removeAll { $0.key == key }
            onStateChange?(key.line, .authorized, "Mac 已授权此密钥，可以使用 SSH 连接")
            return
        }
        if !requests.contains(where: { $0.key == key }) {
            guard requests.count < Self.maxRequests else {
                onStateChange?(key.line, .failed, "Mac 上待处理的授权请求过多，请先处理")
                return
            }
            let name = device.filter { !$0.isNewline }.prefix(40)
            requests.append(Request(key: key, device: name.isEmpty ? "未知设备" : String(name)))
        }
        onStateChange?(key.line, .pending, "已请求 SSH 授权，请在 Mac 菜单栏中批准")
    }

    func approve(_ request: Request) {
        do {
            try authorizer.authorize(request.key, comment: request.device)
        } catch {
            errorText = "写入 authorized_keys 失败：\(error.localizedDescription)"
            onStateChange?(request.key.line, .failed, "Mac 写入授权失败，请查看菜单栏面板")
            return
        }
        finish(request, state: .authorized, message: "Mac 已授权此密钥，可以使用 SSH 连接")
    }

    func reject(_ request: Request) {
        finish(request, state: .rejected, message: "Mac 拒绝了 SSH 授权请求")
    }

    private func finish(_ request: Request, state: State, message: String) {
        errorText = nil
        requests.removeAll { $0.id == request.id }
        onStateChange?(request.key.line, state, message)
    }
}
