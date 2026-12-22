import Foundation

/// Exponential backoff timer (1s, 2s, 4s ... 15s) for re-opening a dropped link. Main thread only.
final class ReconnectScheduler {
    private static let baseDelay: TimeInterval = 1
    private static let maxDelay: TimeInterval = 15
    /// A link must survive this long before the next drop starts over from the shortest delay.
    private static let stableLinkDuration: TimeInterval = 10

    private let open: () -> Void
    private(set) var attempt = 0
    private var pending: DispatchWorkItem?
    private var linkUpSince: TimeInterval?

    init(open: @escaping () -> Void) {
        self.open = open
    }

    func linkUp() {
        cancelPending()
        linkUpSince = Self.now
    }

    func schedule() {
        if let since = linkUpSince, Self.now - since >= Self.stableLinkDuration {
            attempt = 0
        }
        linkUpSince = nil
        cancelPending()
        let delay = min(Self.baseDelay * pow(2, Double(min(attempt, 10))), Self.maxDelay)
        attempt += 1
        let work = DispatchWorkItem { [weak self] in
            self?.pending = nil
            self?.open()
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Opens the link immediately and restarts the backoff.
    func retryNow() {
        cancelPending()
        attempt = 1
        open()
    }

    /// Skips the remaining wait; does nothing while an attempt is already in progress.
    func retryIfWaiting() {
        guard pending != nil else { return }
        retryNow()
    }

    func cancelPending() {
        pending?.cancel()
        pending = nil
    }

    func reset() {
        cancelPending()
        attempt = 0
        linkUpSince = nil
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
}
