import Foundation

/// On-screen voice key: hold to talk, or tap to latch and tap again to finish (same behaviour as pad-app).
/// Drives the Mac Fn key and the phone microphone as a single session. Main thread only.
final class VoiceKeyController {
    enum State {
        case idle
        case holding
        case latched
    }

    private static let latchTapDuration: TimeInterval = 0.3
    /// Keeps Fn and the mic open briefly so the last syllable reaches the Mac before Fn is released.
    private static let tailDuration: TimeInterval = 0.22

    /// Returns false (after informing the user) when a session cannot start now.
    var prepareStart: () -> Bool = { true }
    var setFn: (Bool) -> Void = { _ in }
    var setMic: (Bool) -> Void = { _ in }
    var onStateChange: (State) -> Void = { _ in }

    private var state: State = .idle
    private var pressedAt: TimeInterval = 0
    private var tail: DispatchWorkItem?
    private var engaged = false

    func press() {
        if state == .latched {
            finish()
            return
        }
        guard state == .idle else { return }
        // Complete a pending tail first so the Mac sees a clean Fn up -> down edge.
        disengage()
        guard prepareStart() else { return }
        pressedAt = Self.now
        engaged = true
        setState(.holding)
        setFn(true)
        setMic(true)
    }

    func release() {
        guard state == .holding else { return }
        if Self.now - pressedAt < Self.latchTapDuration {
            setState(.latched)
        } else {
            finish()
        }
    }

    /// Stops immediately without a tail (disconnect, focus loss, microphone failure).
    func abort() {
        setState(.idle)
        disengage()
    }

    private func finish() {
        setState(.idle)
        let work = DispatchWorkItem { [weak self] in self?.disengage() }
        tail = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.tailDuration, execute: work)
    }

    private func disengage() {
        tail?.cancel()
        tail = nil
        guard engaged else { return }
        engaged = false
        setFn(false)
        setMic(false)
    }

    private func setState(_ next: State) {
        guard state != next else { return }
        state = next
        onStateChange(next)
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
}
