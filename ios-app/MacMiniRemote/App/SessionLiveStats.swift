import Foundation
import Combine

/// High-frequency session telemetry (1 Hz stats, VAD level). Kept out of `AppViewModel` so that
/// per-second updates only re-render the small views that display them, not the whole session UI
/// (re-rendering the session view rebuilds open menus and resets their scroll position).
final class SessionLiveStats: ObservableObject {
    @Published var bandwidthKBps: Double = 0
    @Published var currentFPS = 0
    @Published var rttMs: Int?
    @Published var micSpeaking = false

    func reset() {
        bandwidthKBps = 0
        currentFPS = 0
        rttMs = nil
        micSpeaking = false
    }
}
