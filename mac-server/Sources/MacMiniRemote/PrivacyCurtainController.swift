import Foundation
import AppKit
import CoreGraphics

/// Displays a full-screen black privacy overlay on every connected physical display
/// while remaining click-through (`ignoresMouseEvents = true`) and excluded from ScreenCaptureKit.
final class PrivacyCurtainController {
    private let lock = NSLock()
    private var _isEnabled: Bool = false
    private var _windowIDs: Set<CGWindowID> = []
    private var windows: [NSWindow] = []
    private var screenObserver: NSObjectProtocol?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?

    var onWindowIDsChange: ((_ ids: Set<CGWindowID>, _ onFilterApplied: @escaping () -> Void) -> Void)?
    var onStateChange: ((Bool) -> Void)?

    var isEnabled: Bool {
        lock.withLock { _isEnabled }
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
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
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

    func setEnabled(_ enabled: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let changed = self.lock.withLock { () -> Bool in
                if self._isEnabled == enabled { return false }
                self._isEnabled = enabled
                return true
            }
            guard changed else { return }

            if enabled {
                self.installEscapeMonitors()
                self.rebuildCurtainWindows(revealAfterFilter: true)
            } else {
                self.removeEscapeMonitors()
                self.tearDownCurtainWindows()
            }
            self.onStateChange?(enabled)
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
                }
            }
        }

        if let onWindowIDsChange {
            onWindowIDsChange(ids, revealBlock)
            // Fallback reveal in case no capture stream is currently active
            if revealAfterFilter {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self, self.isEnabled else { return }
                    for w in self.windows where w.alphaValue < 1.0 {
                        w.alphaValue = 1.0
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
        window.level = .screenSaver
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
