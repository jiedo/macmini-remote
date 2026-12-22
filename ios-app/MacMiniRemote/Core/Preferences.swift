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
    var autoReconnect: Bool = true
    var keepScreenAwake: Bool = true
    var pauseVideoInBackground: Bool = true
    var sendEnterAfterCompose: Bool = false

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
        autoReconnect = (try? c.decode(Bool.self, forKey: .autoReconnect)) ?? d.autoReconnect
        keepScreenAwake = (try? c.decode(Bool.self, forKey: .keepScreenAwake)) ?? d.keepScreenAwake
        pauseVideoInBackground = (try? c.decode(Bool.self, forKey: .pauseVideoInBackground)) ?? d.pauseVideoInBackground
        sendEnterAfterCompose = (try? c.decode(Bool.self, forKey: .sendEnterAfterCompose)) ?? d.sendEnterAfterCompose
    }

    static let defaults = UserPreferences()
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

    var detail: String {
        let s = settings
        return "\(s.width)px · \(s.fps)fps · Q\(Int((s.quality * 100).rounded()))"
    }

    var settings: StreamSettings {
        switch self {
        case .dataSaver: return StreamSettings(width: 1280, fps: 5, quality: 0.2, showsCursor: true)
        case .balanced: return StreamSettings(width: 1920, fps: 10, quality: 0.25, showsCursor: true)
        case .sharp: return StreamSettings(width: 2560, fps: 5, quality: 0.25, showsCursor: true)
        case .smooth: return StreamSettings(width: 1920, fps: 30, quality: 0.3, showsCursor: true)
        }
    }

    static func matching(_ settings: StreamSettings) -> StreamPreset? {
        allCases.first { p in
            let s = p.settings
            return s.width == settings.width && s.fps == settings.fps && abs(s.quality - settings.quality) < 0.001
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

    var symbol: String {
        switch self {
        case .landscape720p: return "rectangle"
        case .portrait720p, .portrait1080p: return "rectangle.portrait"
        }
    }
}
