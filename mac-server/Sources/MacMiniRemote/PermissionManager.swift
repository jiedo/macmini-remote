import Foundation
import AppKit

/// Manages macOS TCC permissions (Accessibility & Screen Recording) and
/// automatically clears stale TCC records left behind after recompilation / re-signing.
final class PermissionManager {
    enum PermissionKind: String, CaseIterable {
        case accessibility = "Accessibility"
        case screenCapture = "ScreenCapture"

        var displayName: String {
            switch self {
            case .accessibility: return "辅助功能"
            case .screenCapture: return "屏幕录制"
            }
        }

        var systemSettingsURL: URL? {
            switch self {
            case .accessibility:
                return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
            case .screenCapture:
                return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
            }
        }
    }

    static let shared = PermissionManager()

    /// Serial queue so startup cleanup and manual authorization clicks never race.
    private let tccQueue = DispatchQueue(label: "com.macminiremote.tcc", qos: .userInitiated)

    /// Tracks which permissions have already been reset in the current app launch,
    /// so we never wipe a permission the user just granted in System Settings before restarting.
    private var cleanedThisSession: Set<PermissionKind> = []

    private init() {}

    static func isGranted(_ kind: PermissionKind) -> Bool {
        switch kind {
        case .accessibility:
            return InputController.isAccessibilityGranted(prompt: false)
        case .screenCapture:
            return ScreenAudioStreamer.hasScreenRecordingPermission()
        }
    }

    /// On app startup, if a permission is not granted, clear any stale TCC record for
    /// this bundle identifier so macOS will allow adding the newly compiled binary.
    func cleanupStalePermissionsOnLaunch(completion: @escaping @Sendable ([PermissionKind]) -> Void) {
        tccQueue.async { [weak self] in
            guard let self else { return }
            var cleaned: [PermissionKind] = []
            for kind in PermissionKind.allCases {
                if !Self.isGranted(kind), !self.cleanedThisSession.contains(kind) {
                    if Self.resetTCCRecord(for: kind) {
                        self.cleanedThisSession.insert(kind)
                        cleaned.append(kind)
                    }
                }
            }
            completion(cleaned)
        }
    }

    /// Ensures any stale TCC record for `kind` is cleared (at most once per launch),
    /// then triggers the system authorization prompt and opens System Settings.
    func requestPermission(_ kind: PermissionKind, completion: (@Sendable (_ didClean: Bool) -> Void)? = nil) {
        tccQueue.async { [weak self] in
            guard let self else { return }
            var didClean = false
            if !Self.isGranted(kind), !self.cleanedThisSession.contains(kind) {
                didClean = Self.resetTCCRecord(for: kind)
                if didClean {
                    self.cleanedThisSession.insert(kind)
                }
            }

            DispatchQueue.main.async {
                switch kind {
                case .accessibility:
                    _ = InputController.isAccessibilityGranted(prompt: true)
                case .screenCapture:
                    ScreenAudioStreamer.requestScreenRecordingPermission()
                }
                if let url = kind.systemSettingsURL {
                    NSWorkspace.shared.open(url)
                }
                completion?(didClean)
            }
        }
    }

    /// Resets the TCC database entry for the current app's bundle identifier only.
    @discardableResult
    static func resetTCCRecord(for kind: PermissionKind) -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else {
            return false
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", kind.rawValue, bundleID]
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}
