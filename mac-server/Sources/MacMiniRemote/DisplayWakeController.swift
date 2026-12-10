import Foundation
import AppKit
import IOKit.pwr_mgt

/// Wakes sleeping displays via IOKit user-activity assertions (equivalent to nudging a physical mouse)
/// and observes macOS display wake / unlock events so video streaming can recover cleanly.
final class DisplayWakeController {
    private let lock = NSLock()
    private var userActivityAssertionID: IOPMAssertionID = 0
    private var lastDeclareTime: CFAbsoluteTime = 0
    private let throttleInterval: CFAbsoluteTime = 1.5

    private var workspaceObserver: NSObjectProtocol?
    private var unlockObserver: NSObjectProtocol?

    var onDisplayDidWake: (() -> Void)?

    init() {
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.onDisplayDidWake?()
        }

        unlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.onDisplayDidWake?()
        }
    }

    deinit {
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
        if let unlockObserver {
            DistributedNotificationCenter.default().removeObserver(unlockObserver)
        }
        release()
    }

    /// Declares local user activity to wake a sleeping display and reset the display idle timer.
    func declareUserActivity(force: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        if !force && (now - lastDeclareTime) < throttleInterval {
            lock.unlock()
            return
        }
        lastDeclareTime = now
        var assertionID = userActivityAssertionID
        lock.unlock()

        let result = IOPMAssertionDeclareUserActivity(
            "MacMiniRemote remote input" as CFString,
            kIOPMUserActiveLocal,
            &assertionID
        )
        if result == kIOReturnSuccess {
            lock.lock()
            userActivityAssertionID = assertionID
            lock.unlock()
        }
    }

    func release() {
        lock.lock()
        let assertionID = userActivityAssertionID
        userActivityAssertionID = 0
        lastDeclareTime = 0
        lock.unlock()

        if assertionID != 0 {
            IOPMAssertionRelease(assertionID)
        }
    }
}
