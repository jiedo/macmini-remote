import Foundation
import AppKit
import CoreGraphics
import Darwin
import IOKit.pwr_mgt

/// Wakes all sleeping displays (including external multi-monitor 4K setups) via IOKit power assertions
/// and HID wake nudges, keeps displays awake while a remote session is active, and observes macOS
/// display wake / unlock / reconfiguration events so video streaming and display topology recover cleanly.
final class DisplayWakeController {
    private let lock = NSLock()
    private var userActivityAssertionID: IOPMAssertionID = 0
    private var preventSleepAssertionID: IOPMAssertionID = 0
    private var lastDeclareTime: CFAbsoluteTime = 0
    private let throttleInterval: CFAbsoluteTime = 1.5
    private var wakeRetryWorkItems: [DispatchWorkItem] = []
    private var reconfigurationRegistered = false

    private var workspaceObserver: NSObjectProtocol?
    private var unlockObserver: NSObjectProtocol?
    private var screenParamsObserver: NSObjectProtocol?

    var onDisplayDidWake: (() -> Void)?
    var onDisplaysChanged: (() -> Void)?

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

        screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.onDisplaysChanged?()
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        if CGDisplayRegisterReconfigurationCallback(displayReconfigurationCallback, selfPtr) == .success {
            reconfigurationRegistered = true
        }
    }

    deinit {
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
        if let unlockObserver {
            DistributedNotificationCenter.default().removeObserver(unlockObserver)
        }
        if let screenParamsObserver {
            NotificationCenter.default.removeObserver(screenParamsObserver)
        }
        if reconfigurationRegistered {
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            CGDisplayRemoveReconfigurationCallback(displayReconfigurationCallback, selfPtr)
            reconfigurationRegistered = false
        }
        release()
    }

    /// Returns true if any physically connected (online) display is currently asleep.
    func hasSleepingDisplays() -> Bool {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            return false
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else {
            return false
        }
        return ids.prefix(Int(count)).contains { CGDisplayIsAsleep($0) != 0 }
    }

    /// Holds or releases a PreventUserIdleDisplaySleep assertion so multi-monitor setups stay awake
    /// while a remote client is actively connected.
    func setPreventDisplaySleep(_ prevent: Bool) {
        lock.lock()
        let existingID = preventSleepAssertionID
        if !prevent {
            preventSleepAssertionID = 0
            lock.unlock()
            if existingID != 0 {
                IOPMAssertionRelease(existingID)
            }
            return
        }
        if existingID != 0 {
            lock.unlock()
            return
        }
        lock.unlock()

        var newID: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "MacMiniRemote active remote session" as CFString,
            &newID
        )
        if result == kIOReturnSuccess {
            lock.lock()
            if preventSleepAssertionID == 0 {
                preventSleepAssertionID = newID
                lock.unlock()
            } else {
                lock.unlock()
                IOPMAssertionRelease(newID)
            }
        }
    }

    /// Periodically refreshes local user activity while a remote viewer is watching without keyboard/mouse input,
    /// preventing macOS software display dimming (gamma LUT dimming) and screen savers on external monitors.
    func keepDisplayAwakeIfIdle(minInterval: CFAbsoluteTime = 25.0) {
        let now = CFAbsoluteTimeGetCurrent()
        let shouldRefresh = lock.withLock { (now - lastDeclareTime) >= minInterval }
        if shouldRefresh {
            declareUserActivity(force: false)
        }
    }

    /// Declares local user activity to wake all sleeping displays and reset the display idle timer.
    func declareUserActivity(force: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        let sleeping = hasSleepingDisplays()
        lock.lock()
        if !force && !sleeping && (now - lastDeclareTime) < throttleInterval {
            lock.unlock()
            return
        }
        lastDeclareTime = now
        var assertionID = userActivityAssertionID
        // When waking from sleep or forced, release stale assertion so powerd treats this as a fresh wake trigger.
        if force || sleeping {
            userActivityAssertionID = 0
        }
        lock.unlock()

        if (force || sleeping) && assertionID != 0 {
            IOPMAssertionRelease(assertionID)
            assertionID = 0
        }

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

        if force || sleeping {
            if sleeping {
                postHidWakeNudge()
            }
            scheduleWakeRetries()
        }
    }

    /// Posts a zero-delta mouseMoved HID event to nudge external DisplayPort/USB-C/HDMI monitors out of standby.
    private func postHidWakeNudge() {
        let pos = CGEvent(source: nil)?.location ?? CGPoint(x: 100, y: 100)
        if let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pos, mouseButton: .left) {
            ev.setIntegerValueField(.mouseEventDeltaX, value: 0)
            ev.setIntegerValueField(.mouseEventDeltaY, value: 0)
            ev.post(tap: .cghidEventTap)
        }
    }

    /// Secondary 4K DisplayPort/USB-C monitors can take 1-3s to finish link training after initial wake.
    /// Retry waking if any online display is still asleep, and notify listeners once displays come online.
    private func scheduleWakeRetries() {
        cancelWakeRetries()
        let delays: [TimeInterval] = [0.7, 1.8, 3.2]
        var items: [DispatchWorkItem] = []
        for delay in delays {
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if self.hasSleepingDisplays() {
                    var freshID: IOPMAssertionID = 0
                    let res = IOPMAssertionDeclareUserActivity(
                        "MacMiniRemote multi-display wake retry" as CFString,
                        kIOPMUserActiveLocal,
                        &freshID
                    )
                    if res == kIOReturnSuccess {
                        self.lock.lock()
                        let oldID = self.userActivityAssertionID
                        self.userActivityAssertionID = freshID
                        self.lock.unlock()
                        if oldID != 0 && oldID != freshID {
                            IOPMAssertionRelease(oldID)
                        }
                    }
                    self.postHidWakeNudge()
                }
                self.onDisplaysChanged?()
            }
            items.append(item)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay, execute: item)
        }
        lock.lock()
        wakeRetryWorkItems = items
        lock.unlock()
    }

    private func cancelWakeRetries() {
        lock.lock()
        let items = wakeRetryWorkItems
        wakeRetryWorkItems.removeAll()
        lock.unlock()
        for item in items {
            item.cancel()
        }
    }

    func release() {
        cancelWakeRetries()
        lock.lock()
        let activityID = userActivityAssertionID
        let sleepID = preventSleepAssertionID
        userActivityAssertionID = 0
        preventSleepAssertionID = 0
        lastDeclareTime = 0
        lock.unlock()

        if activityID != 0 {
            IOPMAssertionRelease(activityID)
        }
        if sleepID != 0 {
            IOPMAssertionRelease(sleepID)
        }
    }

    /// Immediately locks the macOS login session via login.framework's SACLockScreenImmediate.
    @discardableResult
    func lockScreen() -> Bool {
        release()
        typealias SACLockScreenImmediateFn = @convention(c) () -> Void
        guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
              let sym = dlsym(handle, "SACLockScreenImmediate") else {
            return false
        }
        let lockFn = unsafeBitCast(sym, to: SACLockScreenImmediateFn.self)
        DispatchQueue.main.async {
            lockFn()
        }
        return true
    }

    fileprivate func handleDisplayReconfiguration(flags: CGDisplayChangeSummaryFlags) {
        // Ignore the pre-change phase; react once the display reconfiguration has completed.
        guard !flags.contains(.beginConfigurationFlag) else { return }
        onDisplaysChanged?()
    }
}

private func displayReconfigurationCallback(
    _ display: CGDirectDisplayID,
    _ flags: CGDisplayChangeSummaryFlags,
    _ userInfo: UnsafeMutableRawPointer?
) {
    guard let userInfo else { return }
    let controller = Unmanaged<DisplayWakeController>.fromOpaque(userInfo).takeUnretainedValue()
    controller.handleDisplayReconfiguration(flags: flags)
}
