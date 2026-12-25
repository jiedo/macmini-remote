import Foundation
import CoreGraphics

/// How single-finger touches on the remote screen are interpreted.
enum TouchInputMode: String, Codable, CaseIterable, Identifiable {
    /// Tap where you want to click (absolute pointer). Best for quick taps on a zoomed screen.
    case direct
    /// The phone screen acts like a MacBook trackpad (relative pointer).
    case trackpad

    var id: String { rawValue }

    var title: String {
        switch self {
        case .direct: return "触屏直点"
        case .trackpad: return "触控板"
        }
    }

    var symbol: String {
        switch self {
        case .direct: return "hand.tap"
        case .trackpad: return "rectangle.and.hand.point.up.left"
        }
    }
}

/// Client-side preferences persisted in UserDefaults.
struct UserPreferences: Codable, Equatable {
    var inputMode: TouchInputMode = .direct
    var invertScroll: Bool = false
    var trackpadSensitivity: Double = 1.8
    var scrollSpeed: Double = 2.2
    var hapticsEnabled: Bool = true
    var showStatsOverlay: Bool = true
    var autoPrivacyCurtainOnConnect: Bool = true
    var autoDisplayProfileOnConnect: Bool = true
    var autoPlayMacAudioOnConnect: Bool = true
    var autoReconnect: Bool = true
    var keepScreenAwake: Bool = true
    var pauseVideoInBackground: Bool = true
    var sendEnterAfterCompose: Bool = false
    var hdZoomEnabled: Bool = true
    var threeFingerGestures: Bool = true
    var voiceKeyHoldsFn: Bool = true

    init() {}

    // Decode leniently so new fields never wipe previously saved preferences.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = UserPreferences.defaults
        inputMode = (try? c.decode(TouchInputMode.self, forKey: .inputMode)) ?? d.inputMode
        invertScroll = (try? c.decode(Bool.self, forKey: .invertScroll)) ?? d.invertScroll
        trackpadSensitivity = (try? c.decode(Double.self, forKey: .trackpadSensitivity)) ?? d.trackpadSensitivity
        scrollSpeed = (try? c.decode(Double.self, forKey: .scrollSpeed)) ?? d.scrollSpeed
        hapticsEnabled = (try? c.decode(Bool.self, forKey: .hapticsEnabled)) ?? d.hapticsEnabled
        showStatsOverlay = (try? c.decode(Bool.self, forKey: .showStatsOverlay)) ?? d.showStatsOverlay
        autoPrivacyCurtainOnConnect = (try? c.decode(Bool.self, forKey: .autoPrivacyCurtainOnConnect)) ?? d.autoPrivacyCurtainOnConnect
        autoDisplayProfileOnConnect = (try? c.decode(Bool.self, forKey: .autoDisplayProfileOnConnect)) ?? d.autoDisplayProfileOnConnect
        autoPlayMacAudioOnConnect = (try? c.decode(Bool.self, forKey: .autoPlayMacAudioOnConnect)) ?? d.autoPlayMacAudioOnConnect
        autoReconnect = (try? c.decode(Bool.self, forKey: .autoReconnect)) ?? d.autoReconnect
        keepScreenAwake = (try? c.decode(Bool.self, forKey: .keepScreenAwake)) ?? d.keepScreenAwake
        pauseVideoInBackground = (try? c.decode(Bool.self, forKey: .pauseVideoInBackground)) ?? d.pauseVideoInBackground
        sendEnterAfterCompose = (try? c.decode(Bool.self, forKey: .sendEnterAfterCompose)) ?? d.sendEnterAfterCompose
        hdZoomEnabled = (try? c.decode(Bool.self, forKey: .hdZoomEnabled)) ?? d.hdZoomEnabled
        threeFingerGestures = (try? c.decode(Bool.self, forKey: .threeFingerGestures)) ?? d.threeFingerGestures
        voiceKeyHoldsFn = (try? c.decode(Bool.self, forKey: .voiceKeyHoldsFn)) ?? d.voiceKeyHoldsFn
    }

    static let defaults = UserPreferences()
}

extension StreamSettings {
    /// Idle rate of the automatic frame rate; the server raises it to 30 while the user is operating.
    static let adaptiveBaseFps = 4
    static let widthOptions = [1280, 1600, 1920, 2560, 2940]
    static let fpsOptions = [2, 4, 8, 15, 30]
    static let qualityOptions = [0.2, 0.25, 0.3, 0.45, 0.6, 0.75, 0.9]

    var isAdaptive: Bool { adaptiveFps == true }

    var summary: String {
        "\(width)px · \(isAdaptive ? "自动帧率" : "\(fps)fps") · 质量 \(Int((quality * 100).rounded()))%"
    }
}

/// Stream quality presets tuned for phone screens (server clamps fps to 1...30, quality to 0.15...0.9).
enum StreamPreset: String, CaseIterable, Identifiable {
    case dataSaver
    case balanced
    case sharp
    case smooth

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dataSaver: return "省流"
        case .balanced: return "均衡"
        case .sharp: return "清晰（推荐）"
        case .smooth: return "流畅"
        }
    }

    var purpose: String {
        switch self {
        case .dataSaver: return "蜂窝网络，流量最低"
        case .balanced: return "网络一般时使用"
        case .sharp: return "文字最清楚，操作时自动提帧"
        case .smooth: return "看视频、动画，流量较高"
        }
    }

    var settings: StreamSettings {
        switch self {
        case .dataSaver: return StreamSettings(width: 1280, fps: 4, quality: 0.2, adaptiveFps: false)
        case .balanced: return StreamSettings(width: 1920, fps: StreamSettings.adaptiveBaseFps, quality: 0.25, adaptiveFps: true)
        case .sharp: return StreamSettings(width: 2560, fps: StreamSettings.adaptiveBaseFps, quality: 0.25, adaptiveFps: true)
        case .smooth: return StreamSettings(width: 1920, fps: 30, quality: 0.3, adaptiveFps: false)
        }
    }

    static func matching(_ settings: StreamSettings) -> StreamPreset? {
        allCases.first { p in
            let s = p.settings
            return s.width == settings.width && s.fps == settings.fps && s.isAdaptive == settings.isAdaptive
                && abs(s.quality - settings.quality) < 0.001
        }
    }
}

/// Display profiles supported by mac-server's `apply_display_profile`.
enum RemoteDisplayProfile: String, CaseIterable, Identifiable {
    case landscape720p = "remote_mirrored_720p"
    case portrait720p = "remote_mirrored_720p_portrait"
    case portrait1080p = "remote_mirrored_1080p_portrait"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .landscape720p: return "横屏 720p 镜像"
        case .portrait720p: return "竖屏 720p 镜像"
        case .portrait1080p: return "竖屏 1080p 镜像"
        }
    }

    func matches(_ hello: ServerHelloInfo) -> Bool {
        guard hello.displays.count <= 1 else { return false }
        switch self {
        case .landscape720p: return hello.desktopWidth == 1280 && hello.desktopHeight == 720
        case .portrait720p: return hello.desktopWidth == 720 && hello.desktopHeight == 1280
        case .portrait1080p: return hello.desktopWidth == 1080 && hello.desktopHeight == 1920
        }
    }

    var symbol: String {
        switch self {
        case .landscape720p: return "rectangle"
        case .portrait720p, .portrait1080p: return "rectangle.portrait"
        }
    }
}
