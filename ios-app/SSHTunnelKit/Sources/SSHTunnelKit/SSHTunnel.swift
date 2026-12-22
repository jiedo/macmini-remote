import CryptoKit
import CSSHTunnel
import Foundation

public struct SSHTunnelConfiguration: Sendable {
    public var host: String
    public var port: Int
    public var username: String
    /// PEM text (OpenSSH, PKCS#1, PKCS#8 or SEC1), or the same text encoded as Base64.
    public var privateKey: String
    public var passphrase: String
    /// Port on the SSH host's own loopback interface.
    public var remotePort: Int
    /// `SHA256:...` as printed by ssh-keygen; empty accepts any host key and reports it.
    public var expectedFingerprint: String

    public init(host: String, port: Int, username: String, privateKey: String, passphrase: String,
                remotePort: Int, expectedFingerprint: String) {
        self.host = host
        self.port = port
        self.username = username
        self.privateKey = privateKey
        self.passphrase = passphrase
        self.remotePort = remotePort
        self.expectedFingerprint = expectedFingerprint
    }
}

public enum SSHTunnelEvent: Equatable, Sendable {
    case hostFingerprint(String)
    /// Logged in; connections to 127.0.0.1 on this port reach the remote service.
    case ready(localPort: Int)
    /// The tunnel is up but the host refused to open the remote port.
    case forwardFailed(String)
    /// `permanent` means the same configuration will be rejected again.
    case closed(reason: String, permanent: Bool)
}

/// One SSH login with local port forwarding. Create a new instance for every attempt. Main thread only.
public final class SSHTunnel {
    private final class Receiver {
        let deliver: (String, String) -> Void
        init(deliver: @escaping (String, String) -> Void) { self.deliver = deliver }
    }

    private var handle: OpaquePointer?
    private var receiver: Unmanaged<Receiver>?
    private var onEvent: ((SSHTunnelEvent) -> Void)?
    private var lastError = ""
    private var isReady = false

    /// `onEvent` runs on the main thread and is never called after `stop()`.
    public init(_ configuration: SSHTunnelConfiguration, onEvent: @escaping (SSHTunnelEvent) -> Void) {
        self.onEvent = onEvent
        let receiver = Unmanaged.passRetained(Receiver { [weak self] type, value in
            DispatchQueue.main.async { self?.handleEvent(type, value) }
        })
        self.receiver = receiver
        handle = Self.withCStrings([
            configuration.host, configuration.username, configuration.privateKey,
            configuration.passphrase, configuration.expectedFingerprint
        ]) { s in
            var config = SshTunnelConfig(
                host: s[0], port: Int32(clamping: configuration.port), username: s[1], private_key: s[2],
                passphrase: s[3], remote_port: Int32(clamping: configuration.remotePort), expected_fingerprint: s[4]
            )
            return ssh_tunnel_start(&config, signEd25519, { context, type, value in
                guard let context, let type, let value else { return }
                Unmanaged<Receiver>.fromOpaque(context).takeUnretainedValue()
                    .deliver(String(cString: type), String(cString: value))
            }, receiver.toOpaque())
        }
    }

    deinit { stop() }

    /// Returns at once. `delay` keeps forwarding for a moment so data already written still goes out.
    public func stop(after delay: TimeInterval = 0) {
        onEvent = nil
        guard let handle, let receiver else { return }
        self.handle = nil
        self.receiver = nil
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) {
            ssh_tunnel_destroy(handle)
            receiver.release()
        }
    }

    private func handleEvent(_ type: String, _ value: String) {
        guard let onEvent else { return }
        switch type {
        case "host-fingerprint":
            onEvent(.hostFingerprint(value))
        case "local-port":
            guard let port = Int(value) else { return }
            isReady = true
            onEvent(.ready(localPort: port))
        case "error":
            lastError = value
            if isReady { onEvent(.forwardFailed(value)) }
        case "state" where value == "failed" || value == "rejected" || value == "disconnected":
            onEvent(.closed(reason: lastError.isEmpty ? "SSH 隧道已断开" : lastError, permanent: value == "rejected"))
        default:
            break
        }
    }

    private static func withCStrings<R>(_ strings: [String], _ body: ([UnsafePointer<CChar>]) -> R) -> R {
        let copies = strings.map { strdup($0)! }
        defer {
            for copy in copies {
                memset_s(copy, strlen(copy), 0, strlen(copy))
                free(copy)
            }
        }
        return body(copies.map { UnsafePointer($0) })
    }
}

private func signEd25519(seed: UnsafePointer<UInt8>?, message: UnsafePointer<UInt8>?, length: Int,
                         signature: UnsafeMutablePointer<UInt8>?) -> Int32 {
    guard let seed, let message, let signature,
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: Data(bytes: seed, count: 32)),
          let result = try? key.signature(for: Data(bytes: message, count: length)), result.count == 64 else {
        return -1
    }
    result.copyBytes(to: signature, count: 64)
    return 0
}
