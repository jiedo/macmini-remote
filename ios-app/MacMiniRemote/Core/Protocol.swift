// Mirrors mac-client/Sources/MacMiniClient/Protocol.swift (protocol v2). Keep both in sync when changing the wire format.
import Foundation
import CoreGraphics

enum ClientProtocol {
    static let appVersion = "2.0.0"
    static let protocolMajor = 2
}

enum BinaryPacketTag: UInt8 {
    case uplinkAudioAdpcm = 0x05    // Client Mic -> Mac BlackHole 2ch (16kHz mono IMA-ADPCM)
    case downlinkAudioAdpcm = 0x06  // Mac System Audio -> Client Speaker (16kHz mono IMA-ADPCM)
    case screenH264Frame = 0x07     // Mac Screen -> Client (flags:1B + width:2B + height:2B + Annex-B H.264)
    case screenH264RoiFrame = 0x08  // Mac Screen ROI -> Client (flags:1B + width:2B + height:2B + 16B Float32LE rect + Annex-B H.264)
}

struct RemoteDisplayInfo: Identifiable, Hashable {
    let index: Int
    let name: String
    let x: Int
    let y: Int
    let width: Int
    let height: Int

    var id: Int { index }

    var frame: CGRect {
        CGRect(x: x, y: y, width: max(width, 1), height: max(height, 1))
    }

    var aspectRatio: CGFloat {
        CGFloat(max(width, 1)) / CGFloat(max(height, 1))
    }
}

struct ServerHelloInfo {
    let host: String
    let serverVersion: String
    let protocolMajor: Int
    let desktopX: Int
    let desktopY: Int
    let desktopWidth: Int
    let desktopHeight: Int
    let activeDisplayIndex: Int
    let displays: [RemoteDisplayInfo]
    let blackholeFound: Bool
    let blackholeName: String
    let accessibilityGranted: Bool
    let screenRecordingGranted: Bool
    let privacyCurtain: Bool
    let privacyCurtainVerified: Bool
    let isSSHConnection: Bool

    var desktopBounds: CGRect {
        CGRect(
            x: desktopX,
            y: desktopY,
            width: max(desktopWidth, 1),
            height: max(desktopHeight, 1)
        )
    }
}

struct HostProfile: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var host: String
    var port: Int
    var lastConnectedAt: Date?
    /// Set when the host is reached through SSH; `port` is then the service port on the Mac itself.
    var ssh: SSHSettings?

    var addressSummary: String {
        guard let ssh else { return "\(host):\(port)" }
        let address = "\(ssh.username)@\(host)"
        return ssh.port == SSHSettings.defaultPort ? address : "\(address):\(ssh.port)"
    }
}

/// The private key and passphrase live in the Keychain, see `SSHCredentialStore`.
struct SSHSettings: Codable, Hashable {
    static let defaultPort = 22

    var port: Int = SSHSettings.defaultPort
    var username: String = ""
    /// Host key pinned on the first successful handshake; empty until then.
    var hostFingerprint: String = ""
    /// Offer the public key to Macs reached directly until one of them accepts or rejects it.
    /// Optional so hosts saved before this field existed still decode.
    var requestsAuthorization: Bool?
}

/// Answer to an offered SSH public key.
struct KeyAuthorizationState {
    let publicKey: String
    /// "pending", "authorized", "rejected" or "failed".
    let state: String
    let message: String
}

struct StreamSettings: Equatable, Codable {
    var width: Int = 2560
    var fps: Int = 5
    var quality: Double = 0.25
    var showsCursor: Bool = true
    /// Lets the server raise the frame rate above `fps` while input is arriving.
    /// Optional so settings saved before this field existed still decode.
    var adaptiveFps: Bool?
}

struct H264VideoPacket {
    let displayIndex: Int
    let isKeyFrame: Bool
    let width: Int
    let height: Int
    let isRoi: Bool
    let roiRect: CGRect
    let annexBData: Data
}
