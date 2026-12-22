#if os(macOS)
import Darwin
import XCTest
@testable import SSHTunnelKit

/// Runs against a private /usr/sbin/sshd on a loopback port with throwaway keys. Nothing outside the
/// temporary directory is read or changed.
final class SSHTunnelTests: XCTestCase {
    private static var server: SSHServer!

    override class func setUp() { server = try! SSHServer() }
    override class func tearDown() { server.stop(); server.removeFiles() }

    private var server: SSHServer { Self.server }

    // MARK: Key formats

    func testEd25519() throws { try assertLogin(["-t", "ed25519"]) }
    func testEd25519Encrypted() throws { try assertLogin(["-t", "ed25519"], passphrase: "s3cret") }
    func testECDSA() throws { try assertLogin(["-t", "ecdsa", "-b", "256"]) }
    func testECDSAEncrypted() throws { try assertLogin(["-t", "ecdsa", "-b", "384"], passphrase: "s3cret") }
    func testECDSA521() throws { try assertLogin(["-t", "ecdsa", "-b", "521"]) }
    func testRSAOpenSSH() throws { try assertLogin(["-t", "rsa", "-b", "3072"]) }
    func testRSAOpenSSHEncrypted() throws { try assertLogin(["-t", "rsa", "-b", "4096"], passphrase: "s3cret") }
    func testRSAPEM() throws { try assertLogin(["-t", "rsa", "-b", "2048", "-m", "PEM"]) }
    func testRSAPEMEncrypted() throws { try assertLogin(["-t", "rsa", "-b", "2048", "-m", "PEM"], passphrase: "s3cret") }

    /// Named-curve files as written by openssl. `ssh-keygen -m PEM` on macOS spells out the curve
    /// parameters instead, which mbedTLS rejects.
    func testECDSAPEM() throws { try assertReady(server.configuration(key: try server.makeNamedCurveKey())) }
    func testECDSAPKCS8Encrypted() throws {
        let key = try server.makeNamedCurveKey(passphrase: "s3cret")
        try assertReady(server.configuration(key: key, passphrase: "s3cret"))
    }

    /// r and s vary in length and sign bit, so one login does not cover the integer encoding.
    func testECDSASignatureEncoding() throws {
        for bits in ["256", "521"] {
            let key = try server.makeKey(["-t", "ecdsa", "-b", bits])
            for _ in 0..<12 { try assertReady(server.configuration(key: key)) }
        }
    }

    func testBase64Key() throws {
        let key = Data(try server.makeKey(["-t", "ed25519"]).utf8).base64EncodedString()
        try assertReady(server.configuration(key: key))
    }

    // MARK: Generated keys

    func testGeneratedKey() throws {
        let key = SSHKey.generateEd25519(comment: "test")
        let publicKey = try XCTUnwrap(SSHKey.publicKey(ofOpenSSH: key))
        XCTAssertEqual(try server.derivePublicKey(key), publicKey)
        XCTAssertNotEqual(key, SSHKey.generateEd25519(comment: "test"))
        XCTAssertEqual(SSHKey.fingerprint(ofPublicKey: publicKey), try server.deriveFingerprint(publicKey))
        try server.authorize(publicKey + " test\n")
        try assertReady(server.configuration(key: key))
    }

    /// The padding of the private section depends on the comment length.
    func testGeneratedKeyPadding() throws {
        for length in 0..<8 {
            let key = SSHKey.generateEd25519(comment: String(repeating: "c", count: length))
            XCTAssertEqual(try server.derivePublicKey(key), SSHKey.publicKey(ofOpenSSH: key))
        }
    }

    func testPublicKeyOfImportedKeys() throws {
        for type in ["ed25519", "ecdsa", "rsa"] {
            let key = try server.makeKey(["-t", type], authorize: false)
            XCTAssertEqual(SSHKey.publicKey(ofOpenSSH: key), try server.derivePublicKey(key))
        }
        XCTAssertNotNil(SSHKey.publicKey(ofOpenSSH: try server.makeKey(["-t", "ed25519"], passphrase: "s3cret")))
        XCTAssertNil(SSHKey.publicKey(ofOpenSSH: try server.makeKey(["-t", "rsa", "-m", "PEM"])))
        XCTAssertNil(SSHKey.publicKey(
            ofOpenSSH: "-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----"))
    }

    // MARK: Forwarding

    func testLargeTransferIsIntact() throws {
        let echo = try EchoServer()
        defer { echo.stop() }
        let session = Session(server.configuration(key: try server.makeKey(["-t", "ed25519"]), remotePort: echo.port))
        defer { session.tunnel.stop() }
        let fd = try connectLoopback(try session.localPort())
        defer { close(fd) }

        var payload = [UInt8](repeating: 0, count: 24 * 1024 * 1024)
        arc4random_buf(&payload, payload.count)
        DispatchQueue.global().async {
            var sent = 0
            while sent < payload.count {
                let n = payload.withUnsafeBytes { send(fd, $0.baseAddress! + sent, payload.count - sent, 0) }
                if n <= 0 { return }
                sent += n
            }
        }
        var received = [UInt8](repeating: 0, count: payload.count)
        var count = 0
        while count < received.count {
            let n = received.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + count, payload.count - count, 0) }
            if n <= 0 { break }
            count += n
        }
        XCTAssertEqual(count, payload.count)
        XCTAssertTrue(received == payload)
    }

    func testClosedRemotePortIsReported() throws {
        let session = Session(server.configuration(key: try server.makeKey(["-t", "ed25519"]), remotePort: freePort()))
        defer { session.tunnel.stop() }
        let fd = try connectLoopback(try session.localPort())
        defer { close(fd) }
        try session.wait { if case .forwardFailed = $0 { return true } else { return false } }
        XCTAssertNil(session.closed, "one refused channel must not take the tunnel down")
    }

    // MARK: Failures

    func testUnauthorizedKeyIsPermanent() throws {
        try assertClosed(server.configuration(key: try server.makeKey(["-t", "ed25519"], authorize: false)), permanent: true)
    }

    func testWrongPassphraseIsPermanent() throws {
        let key = try server.makeKey(["-t", "ed25519"], passphrase: "right")
        try assertClosed(server.configuration(key: key, passphrase: "wrong"), permanent: true)
        try assertClosed(server.configuration(key: key), permanent: true)
    }

    func testGarbageKeyIsPermanent() throws {
        try assertClosed(server.configuration(key: "not a key!"), permanent: true)
        try assertClosed(server.configuration(
            key: "-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----"), permanent: true)
    }

    func testFingerprint() throws {
        var config = server.configuration(key: try server.makeKey(["-t", "ed25519"]))
        let session = Session(config)
        _ = try session.localPort()
        session.tunnel.stop()
        guard case .hostFingerprint(let fingerprint)? = session.events.first else { return XCTFail("no fingerprint") }
        XCTAssertEqual(fingerprint, try server.hostFingerprint())

        config.expectedFingerprint = fingerprint
        try assertReady(config)
        config.expectedFingerprint = "SHA256:" + String(repeating: "A", count: 43)
        try assertClosed(config, permanent: true)
    }

    func testRefusedConnectionIsTemporary() throws {
        var config = server.configuration(key: try server.makeKey(["-t", "ed25519"]))
        config.port = freePort()
        try assertClosed(config, permanent: false)
    }

    func testServerLossIsTemporary() throws {
        let own = try SSHServer()
        defer { own.removeFiles() }
        let session = Session(own.configuration(key: try own.makeKey(["-t", "ed25519"])))
        defer { session.tunnel.stop() }
        _ = try session.localPort()
        own.stop()
        try session.wait { if case .closed(_, permanent: false) = $0 { return true } else { return false } }
    }

    func testStopSilencesEvents() throws {
        for _ in 0..<20 {
            let session = Session(server.configuration(key: "x"))
            session.tunnel.stop()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            XCTAssertTrue(session.events.isEmpty)
        }
    }

    // MARK: Helpers

    private func assertLogin(_ arguments: [String], passphrase: String = "", line: UInt = #line) throws {
        let key = try server.makeKey(arguments, passphrase: passphrase)
        try assertReady(server.configuration(key: key, passphrase: passphrase), line: line)
    }

    private func assertReady(_ config: SSHTunnelConfiguration, line: UInt = #line) throws {
        let session = Session(config)
        defer { session.tunnel.stop() }
        XCTAssertGreaterThan(try session.localPort(), 0, line: line)
    }

    private func assertClosed(_ config: SSHTunnelConfiguration, permanent: Bool, line: UInt = #line) throws {
        let session = Session(config)
        defer { session.tunnel.stop() }
        try session.wait { if case .closed = $0 { return true } else { return false } }
        XCTAssertEqual(session.closed?.permanent, permanent, "\(session.events)", line: line)
        XCTAssertFalse(session.closed?.reason.isEmpty ?? true, line: line)
        print("reason:", session.closed?.reason ?? "")
    }
}

private struct TestError: Error { let message: String }

private final class Session {
    private(set) var tunnel: SSHTunnel!
    private(set) var events: [SSHTunnelEvent] = []

    init(_ config: SSHTunnelConfiguration) {
        tunnel = SSHTunnel(config) { [weak self] in self?.events.append($0) }
    }

    var closed: (reason: String, permanent: Bool)? {
        for case .closed(let reason, let permanent) in events { return (reason, permanent) }
        return nil
    }

    func wait(for match: (SSHTunnelEvent) -> Bool) throws {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if events.contains(where: match) { return }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        throw TestError(message: "timed out, got \(events)")
    }

    func localPort() throws -> Int {
        try wait { event in
            switch event {
            case .ready, .closed: return true
            default: return false
            }
        }
        for case .ready(let port) in events { return port }
        throw TestError(message: "\(events)")
    }
}

private final class SSHServer {
    private let directory: URL
    private let port = freePort()
    private let process = Process()
    private var keyCount = 0

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ssh-kit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.run("/usr/bin/ssh-keygen", ["-q", "-t", "ecdsa", "-N", "", "-f", path("host")])
        try Data().write(to: directory.appendingPathComponent("authorized"))
        try """
        Port \(port)
        ListenAddress 127.0.0.1
        HostKey \(path("host"))
        AuthorizedKeysFile \(path("authorized"))
        PidFile none
        StrictModes no
        UsePAM no
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        MaxStartups 100
        """.write(toFile: path("config"), atomically: true, encoding: .utf8)
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        process.arguments = ["-D", "-e", "-f", path("config")]
        process.standardError = FileHandle.nullDevice
        try process.run()
        for _ in 0..<100 {
            if let fd = try? connectLoopback(port) { close(fd); return }
            usleep(50_000)
        }
        throw TestError(message: "sshd did not start")
    }

    func path(_ name: String) -> String { directory.appendingPathComponent(name).path }

    func makeKey(_ arguments: [String], passphrase: String = "", authorize: Bool = true) throws -> String {
        keyCount += 1
        let file = path("key\(keyCount)")
        try Self.run("/usr/bin/ssh-keygen", ["-q"] + arguments + ["-N", passphrase, "-f", file])
        if authorize { try self.authorize(try String(contentsOfFile: file + ".pub", encoding: .utf8)) }
        return try String(contentsOfFile: file, encoding: .utf8)
    }

    func makeNamedCurveKey(passphrase: String = "") throws -> String {
        keyCount += 1
        let file = path("key\(keyCount)")
        try Self.run("/usr/bin/openssl", ["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", file])
        chmod(file, 0o600)
        try authorize(try Self.run("/usr/bin/ssh-keygen", ["-y", "-f", file]))
        guard !passphrase.isEmpty else { return try String(contentsOfFile: file, encoding: .utf8) }
        return try Self.run("/usr/bin/openssl", ["pkcs8", "-topk8", "-v2", "aes-256-cbc", "-in", file,
                                                 "-passout", "pass:\(passphrase)"])
    }

    /// "type base64" as computed by ssh-keygen, without the comment.
    func derivePublicKey(_ privateKey: String) throws -> String {
        keyCount += 1
        let file = path("key\(keyCount)")
        try privateKey.write(toFile: file, atomically: true, encoding: .utf8)
        chmod(file, 0o600)
        return try Self.run("/usr/bin/ssh-keygen", ["-y", "-f", file])
            .split(whereSeparator: \.isWhitespace).prefix(2).joined(separator: " ")
    }

    func deriveFingerprint(_ publicKey: String) throws -> String {
        keyCount += 1
        let file = path("key\(keyCount)")
        try publicKey.write(toFile: file, atomically: true, encoding: .utf8)
        return try Self.run("/usr/bin/ssh-keygen", ["-lf", file]).split(separator: " ").map(String.init)[1]
    }

    func authorize(_ publicKey: String) throws {
        let handle = try FileHandle(forWritingTo: directory.appendingPathComponent("authorized"))
        handle.seekToEndOfFile()
        handle.write(Data(publicKey.utf8))
        try handle.close()
    }

    func hostFingerprint() throws -> String {
        try Self.run("/usr/bin/ssh-keygen", ["-lf", path("host.pub")]).split(separator: " ").map(String.init)[1]
    }

    func configuration(key: String, passphrase: String = "", remotePort: Int = 1) -> SSHTunnelConfiguration {
        SSHTunnelConfiguration(host: "127.0.0.1", port: port, username: NSUserName(), privateKey: key,
                               passphrase: passphrase, remotePort: remotePort, expectedFingerprint: "")
    }

    /// Ends the listener and the per-connection children, which outlive it otherwise.
    func stop() {
        _ = try? Self.run("/usr/bin/pkill", ["-P", "\(process.processIdentifier)"])
        process.terminate()
        process.waitUntilExit()
    }

    func removeFiles() { try? FileManager.default.removeItem(at: directory) }

    @discardableResult
    private static func run(_ tool: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw TestError(message: "\(tool) failed") }
        return String(decoding: data, as: UTF8.self)
    }
}

private final class EchoServer {
    let port: Int
    private let listener: Int32

    init() throws {
        (listener, port) = listenLoopback()
        let listener = listener
        Thread.detachNewThread {
            while true {
                let fd = accept(listener, nil, nil)
                guard fd >= 0 else { return }
                Thread.detachNewThread {
                    var buffer = [UInt8](repeating: 0, count: 65536)
                    while true {
                        let n = recv(fd, &buffer, buffer.count, 0)
                        if n <= 0 { break }
                        var sent = 0
                        while sent < n {
                            let m = buffer.withUnsafeBytes { send(fd, $0.baseAddress! + sent, n - sent, 0) }
                            if m <= 0 { close(fd); return }
                            sent += m
                        }
                    }
                    close(fd)
                }
            }
        }
    }

    func stop() { close(listener) }
}

private func loopback(_ port: Int) -> sockaddr_in {
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(port).bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    return address
}

private func listenLoopback() -> (fd: Int32, port: Int) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var address = loopback(0)
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            _ = bind(fd, $0, length)
            _ = listen(fd, 8)
            _ = getsockname(fd, $0, &length)
        }
    }
    return (fd, Int(in_port_t(bigEndian: address.sin_port)))
}

private func freePort() -> Int {
    let (fd, port) = listenLoopback()
    close(fd)
    return port
}

private func connectLoopback(_ port: Int) throws -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var address = loopback(port)
    let rc = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard rc == 0 else { close(fd); throw TestError(message: "connect: \(errno)") }
    return fd
}
#endif
