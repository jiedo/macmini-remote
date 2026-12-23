import Foundation
import AppKit
import CoreGraphics

/// Displays a full-screen black privacy overlay on every connected physical display
/// while remaining click-through (`ignoresMouseEvents = true`) and excluded from ScreenCaptureKit.
/// Verifies real WindowServer on-screen coverage and self-heals on wake, unlock, Space, or display changes.
final class PrivacyCurtainController {
    private let lock = NSLock()
    private var _isEnabled: Bool = false
    private var _isVerified: Bool = false
    private var _windowIDs: Set<CGWindowID> = []
    private var windows: [NSWindow] = []
    private var screenObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var spaceObserver: NSObjectProtocol?
    private var unlockObserver: NSObjectProtocol?
    private var watchdogTimer: Timer?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?

    var onWindowIDsChange: ((_ ids: Set<CGWindowID>, _ onFilterApplied: @escaping () -> Void) -> Void)?
    /// Fired whenever enabled or WindowServer-verified coverage state changes (or on forced refresh).
    var onStateChange: ((_ enabled: Bool, _ verified: Bool) -> Void)?

    var isEnabled: Bool {
        lock.withLock { _isEnabled }
    }

    var isVerified: Bool {
        lock.withLock { _isEnabled && _isVerified }
    }

    var windowIDs: Set<CGWindowID> {
        lock.withLock { _windowIDs }
    }

    init() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isEnabled else { return }
            self.rebuildCurtainWindows(revealAfterFilter: true)
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isEnabled else { return }
            self.rebuildCurtainWindows(revealAfterFilter: true)
        }

        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isEnabled else { return }
            self.verifyAndHealOnMain(reason: "activeSpaceDidChange", forceNotify: false)
        }

        unlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isEnabled else { return }
            self.rebuildCurtainWindows(revealAfterFilter: true)
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
        }
        if let unlockObserver {
            DistributedNotificationCenter.default().removeObserver(unlockObserver)
        }
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        removeEscapeMonitors()
        let existing = windows
        windows.removeAll()
        if !existing.isEmpty {
            DispatchQueue.main.async {
                for w in existing {
                    w.orderOut(nil)
                }
            }
        }
    }

    func setEnabled(_ enabled: Bool, forceRefresh: Bool = false) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let changed = self.lock.withLock { () -> Bool in
                if self._isEnabled == enabled { return false }
                self._isEnabled = enabled
                self._isVerified = false
                return true
            }
            if !changed {
                if forceRefresh {
                    if enabled {
                        self.verifyAndHealOnMain(reason: "forceRefresh", forceNotify: true)
                    } else {
                        self.onStateChange?(false, false)
                    }
                }
                return
            }

            if enabled {
                self.installEscapeMonitors()
                self.startWatchdogOnMain()
                self.onStateChange?(true, false)
                self.rebuildCurtainWindows(revealAfterFilter: true)
            } else {
                self.stopWatchdogOnMain()
                self.removeEscapeMonitors()
                self.tearDownCurtainWindows()
                self.onStateChange?(false, false)
            }
        }
    }

    private func startWatchdogOnMain() {
        dispatchPrecondition(condition: .onQueue(.main))
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self, self.isEnabled else { return }
            self.verifyAndHealOnMain(reason: "watchdog", forceNotify: false)
        }
    }

    private func stopWatchdogOnMain() {
        dispatchPrecondition(condition: .onQueue(.main))
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }

    private func fetchOnScreenSelfWindowIDs() -> Set<CGWindowID> {
        let myPID = ProcessInfo.processInfo.processIdentifier
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var result: Set<CGWindowID> = []
        for info in infoList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID == myPID,
                  let windowNumber = info[kCGWindowNumber as String] as? UInt32 else {
                continue
            }
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            if alpha >= 0.99 {
                result.insert(CGWindowID(windowNumber))
            }
        }
        return result
    }

    private func verifyCoverageOnMain() -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard isEnabled else { return false }
        let screens = NSScreen.screens
        guard !screens.isEmpty, windows.count == screens.count else { return false }
        let onScreenIDs = fetchOnScreenSelfWindowIDs()
        guard !onScreenIDs.isEmpty else { return false }

        for screen in screens {
            let targetFrame = screen.frame
            let covered = windows.contains { w in
                w.windowNumber > 0
                    && onScreenIDs.contains(CGWindowID(w.windowNumber))
                    && w.isVisible
                    && w.alphaValue >= 0.99
                    && abs(w.frame.origin.x - targetFrame.origin.x) <= 2.0
                    && abs(w.frame.origin.y - targetFrame.origin.y) <= 2.0
                    && abs(w.frame.width - targetFrame.width) <= 2.0
                    && abs(w.frame.height - targetFrame.height) <= 2.0
            }
            if !covered {
                return false
            }
        }
        return true
    }

    private func updateVerifiedStateOnMain(_ verified: Bool, forceNotify: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        let state = lock.withLock { () -> (enabled: Bool, changed: Bool) in
            let enabled = _isEnabled
            let effectiveVerified = enabled && verified
            let changed = (_isVerified != effectiveVerified)
            _isVerified = effectiveVerified
            return (enabled, changed)
        }
        if state.changed || forceNotify {
            onStateChange?(state.enabled, state.enabled && verified)
        }
    }

    private func verifyAndHealOnMain(reason: String, forceNotify: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard isEnabled else {
            stopWatchdogOnMain()
            return
        }
        for w in windows {
            w.orderFrontRegardless()
        }
        if verifyCoverageOnMain() {
            updateVerifiedStateOnMain(true, forceNotify: forceNotify)
        } else {
            ServerLogger.warn("PrivacyCurtain", "Curtain coverage unverified (\(reason)); rebuilding windows")
            updateVerifiedStateOnMain(false, forceNotify: forceNotify)
            rebuildCurtainWindows(revealAfterFilter: true)
        }
    }

    private func rebuildCurtainWindows(revealAfterFilter: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))

        for w in windows {
            w.orderOut(nil)
        }
        windows.removeAll()

        var created: [NSWindow] = []
        var ids: Set<CGWindowID> = []

        for screen in NSScreen.screens {
            let window = makeCurtainWindow(for: screen, initialAlpha: revealAfterFilter ? 0.005 : 1.0)
            window.orderFrontRegardless()
            if window.windowNumber > 0 {
                ids.insert(CGWindowID(window.windowNumber))
            }
            created.append(window)
        }

        windows = created
        lock.withLock {
            _windowIDs = ids
        }

        let revealBlock: () -> Void = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isEnabled else { return }
                for w in self.windows {
                    w.alphaValue = 1.0
                    w.orderFrontRegardless()
                }
                let verified = self.verifyCoverageOnMain()
                self.updateVerifiedStateOnMain(verified, forceNotify: true)
            }
        }

        if let onWindowIDsChange {
            onWindowIDsChange(ids, revealBlock)
            // Fallback reveal in case no capture stream is currently active
            if revealAfterFilter {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self, self.isEnabled else { return }
                    var revealedAny = false
                    for w in self.windows where w.alphaValue < 1.0 {
                        w.alphaValue = 1.0
                        w.orderFrontRegardless()
                        revealedAny = true
                    }
                    if revealedAny || !self.isVerified {
                        let verified = self.verifyCoverageOnMain()
                        self.updateVerifiedStateOnMain(verified, forceNotify: false)
                    }
                }
            }
        } else {
            revealBlock()
        }
    }

    private func tearDownCurtainWindows() {
        dispatchPrecondition(condition: .onQueue(.main))
        for w in windows {
            w.orderOut(nil)
        }
        windows.removeAll()
        lock.withLock {
            _windowIDs = []
            _isVerified = false
        }
        onWindowIDsChange?([], {})
    }

    private func installEscapeMonitors() {
        removeEscapeMonitors()
        let isEmergencyExit: (NSEvent) -> Bool = { event in
            let mods = event.modifierFlags.intersection([.control, .option, .command])
            return event.keyCode == 53 && mods == [.control, .option, .command] // Ctrl+Opt+Cmd+Esc
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if isEmergencyExit(event) {
                self?.setEnabled(false)
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if isEmergencyExit(event) {
                self?.setEnabled(false)
                return nil
            }
            return event
        }
    }

    private func removeEscapeMonitors() {
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }

    private func makeCurtainWindow(for screen: NSScreen, initialAlpha: CGFloat) -> NSWindow {
        let frame = screen.frame
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        window.setFrame(frame, display: true)
        window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        window.backgroundColor = .black
        window.isOpaque = true
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        window.alphaValue = initialAlpha

        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.cgColor

        let label = NSTextField(labelWithString: "隐私遮罩（按 ⌃⌥⌘Esc 退出）")
        label.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        label.textColor = NSColor(white: 0.28, alpha: 1.0)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)

        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])

        window.contentView = container
        return window
    }
}
