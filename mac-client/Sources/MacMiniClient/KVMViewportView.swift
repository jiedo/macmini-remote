import SwiftUI
import AppKit
import CoreGraphics

/// Observable zoom/ROI state shared between KVMViewportNSView and the SwiftUI overlay toolbar.
final class ViewportTransformState: ObservableObject {
    @Published var zoomScale: CGFloat = 1.0
    @Published var roiActive: Bool = false
    @Published var activeResolutionText: String = ""
    @Published var bottomBlackBarHeight: CGFloat = 0
}

/// Manages per-display video layer controllers and routes incoming H.264 packets on the main thread.
/// All connected displays are rendered simultaneously on a unified multi-display desktop canvas.
final class VideoRendererHub {
    private var controllers: [Int: DisplayVideoLayerController] = [:]
    private weak var hostView: KVMViewportNSView?
    private var displayResolutions: [Int: (w: Int, h: Int)] = [:]

    var onRequestKeyFrame: ((Int) -> Void)?
    var onResolutionSummaryChange: ((String) -> Void)?

    func controller(for displayIndex: Int) -> DisplayVideoLayerController {
        if let existing = controllers[displayIndex] {
            return existing
        }
        let ctrl = DisplayVideoLayerController()
        ctrl.onRequestKeyFrame = { [weak self] in
            self?.onRequestKeyFrame?(displayIndex)
        }
        controllers[displayIndex] = ctrl
        return ctrl
    }

    func attach(hostView: KVMViewportNSView, displays: [RemoteDisplayInfo]) {
        self.hostView = hostView
        let activeIndices = Set(displays.map(\.index))
        for (idx, ctrl) in controllers where !activeIndices.contains(idx) {
            ctrl.reset()
        }
        controllers = controllers.filter { activeIndices.contains($0.key) }
        displayResolutions = displayResolutions.filter { activeIndices.contains($0.key) }
        publishResolutionSummary()

        let pairs: [(RemoteDisplayInfo, DisplayVideoLayerController)] = displays.map { disp in
            (disp, controller(for: disp.index))
        }
        hostView.attachDisplayLayers(pairs)
    }

    func flushActiveLayers() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.displayResolutions.removeAll()
            self.publishResolutionSummary()
            for ctrl in self.controllers.values {
                ctrl.reset()
            }
        }
    }

    private func publishResolutionSummary() {
        let summary = displayResolutions
            .sorted { $0.key < $1.key }
            .map { "\($0.value.w)×\($0.value.h)" }
            .joined(separator: " + ")
        onResolutionSummaryChange?(summary)
    }

    func enqueue(_ packet: H264VideoPacket) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let ctrl = self.controller(for: packet.displayIndex)
            ctrl.enqueue(packet)
            if packet.isRoi {
                self.onResolutionSummaryChange?("\(packet.width)×\(packet.height) ROI")
            } else {
                self.displayResolutions[packet.displayIndex] = (packet.width, packet.height)
                self.publishResolutionSummary()
            }
        }
    }

    func hideRoi(for displayIndex: Int) {
        DispatchQueue.main.async { [weak self] in
            self?.controllers[displayIndex]?.hideRoi()
        }
    }

    func hideAllRoi() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for ctrl in self.controllers.values {
                ctrl.hideRoi()
            }
        }
    }

    func resetAll() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.displayResolutions.removeAll()
            for ctrl in self.controllers.values {
                ctrl.reset()
            }
        }
    }
}

/// High-performance AppKit viewport hosting all remote displays simultaneously on a unified
/// multi-display desktop canvas, with hardware H.264 decoding, cross-display pointer mapping,
/// MacBook trackpad smooth scrolling & pinch-to-zoom ROI, and KVM keyboard capture.
final class KVMViewportNSView: NSView {
    weak var client: RemoteClient?
    weak var rendererHub: VideoRendererHub?
    var transformState: ViewportTransformState?

    var displays: [RemoteDisplayInfo] = [
        RemoteDisplayInfo(index: 0, name: "主屏", x: 0, y: 0, width: 1920, height: 1080)
    ]
    var desktopBounds: CGRect = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    var kvmCaptureEnabled: Bool = true {
        didSet {
            if oldValue && !kvmCaptureEnabled {
                releaseLocalTrackedInputs()
            }
        }
    }
    var onEscapeHatch: (() -> Void)?

    private var attachedLayers: [(display: RemoteDisplayInfo, controller: DisplayVideoLayerController)] = []
    private var trackingArea: NSTrackingArea?
    private var localKeyMonitor: Any?

    // Zoom & pan state (applied across the unified multi-display desktop)
    private var zoomScale: CGFloat = 1.0
    private var panOffset: CGPoint = .zero
    private var roiDebounceWorkItem: DispatchWorkItem?
    private var isRoiSentActive: Bool = false
    private var lastRoiDisplayIndex: Int?
    private var lastRoiRect: CGRect = .zero

    // Game-style edge-scrolling state when zoomed in
    private var isMouseInsideViewport: Bool = false
    private var edgeScrollTimer: Timer?
    private var lastEdgeScrollTickAt: CFAbsoluteTime = 0

    // Mouse move throttling (~120Hz) & active pressed remote buttons/modifiers
    private var lastMouseMoveSentAt: CFAbsoluteTime = 0
    private var activeRemoteButtons: Set<String> = []
    private var activeRemoteModifiers: Set<String> = []
    private var windowResignKeyObserver: NSObjectProtocol?
    private var windowExitFullScreenObserver: NSObjectProtocol?
    private var appResignActiveObserver: NSObjectProtocol?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        installKeyMonitor()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        stopEdgeScroll()
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let observer = windowResignKeyObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = windowExitFullScreenObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = appResignActiveObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        roiDebounceWorkItem?.cancel()
    }

    func attachDisplayLayers(_ pairs: [(RemoteDisplayInfo, DisplayVideoLayerController)]) {
        // Remove any previous layers not in the new set
        let newControllers = Set(pairs.map { ObjectIdentifier($0.1) })
        for existing in attachedLayers {
            if !newControllers.contains(ObjectIdentifier(existing.controller)) {
                existing.controller.containerLayer.removeFromSuperlayer()
            }
        }

        attachedLayers = pairs
        if let rootLayer = self.layer {
            for (_, ctrl) in pairs {
                if ctrl.containerLayer.superlayer !== rootLayer {
                    rootLayer.addSublayer(ctrl.containerLayer)
                }
            }
        }
        updateBackingScale()
        layoutVideoLayers()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            stopEdgeScroll()
            releaseLocalTrackedInputs()
            setWindowChromeHidden(false, on: window)
        }
        if let observer = windowResignKeyObserver {
            NotificationCenter.default.removeObserver(observer)
            windowResignKeyObserver = nil
        }
        if let observer = windowExitFullScreenObserver {
            NotificationCenter.default.removeObserver(observer)
            windowExitFullScreenObserver = nil
        }
        if let observer = appResignActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            appResignActiveObserver = nil
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBackingScale()
        setWindowChromeHidden(true, on: window)
        window?.acceptsMouseMovedEvents = true
        window?.makeFirstResponder(self)
        installFocusObservers()
    }

    private func setWindowChromeHidden(_ hidden: Bool, on win: NSWindow?) {
        guard let win else { return }
        if hidden {
            win.styleMask.insert(.fullSizeContentView)
            win.titlebarAppearsTransparent = true
            win.titleVisibility = .hidden
        }
        win.standardWindowButton(.closeButton)?.isHidden = hidden
        win.standardWindowButton(.miniaturizeButton)?.isHidden = hidden
        win.standardWindowButton(.zoomButton)?.isHidden = hidden
    }

    private func installFocusObservers() {
        if let win = window {
            windowResignKeyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                self?.releaseLocalTrackedInputs()
            }
            windowExitFullScreenObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didExitFullScreenNotification,
                object: win,
                queue: .main
            ) { [weak self, weak win] _ in
                self?.setWindowChromeHidden(true, on: win)
            }
        }
        appResignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.releaseLocalTrackedInputs()
        }
    }

    func releaseLocalTrackedInputs() {
        let hadTrackedInputs = !activeRemoteModifiers.isEmpty || !activeRemoteButtons.isEmpty
        activeRemoteModifiers.removeAll()
        activeRemoteButtons.removeAll()
        if hadTrackedInputs {
            client?.sendReleaseAll()
        }
    }

    /// Reconciles remote modifier state against the authoritative local `NSEvent.modifierFlags`.
    /// When `pressMissing` is false (e.g. before mouse events), only releases stale modifiers that
    /// are no longer physically held locally so a missed key-up (like Control after a system shortcut)
    /// can never turn subsequent left-clicks into Control+Click (right-click).
    private func syncRemoteModifiers(with flags: NSEvent.ModifierFlags, pressMissing: Bool) {
        let currentMods = Set(KeyMapper.modifiers(from: flags))
        if !activeRemoteModifiers.isEmpty {
            let staleMods = activeRemoteModifiers.subtracting(currentMods)
            for mod in staleMods {
                activeRemoteModifiers.remove(mod)
                client?.sendKeyEvent(code: mod, down: false)
            }
        }
        if pressMissing {
            let newMods = currentMods.subtracting(activeRemoteModifiers)
            for mod in newMods {
                activeRemoteModifiers.insert(mod)
                client?.sendKeyEvent(code: mod, down: true)
            }
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingScale()
    }

    private func updateBackingScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        layer?.contentsScale = scale
        for item in attachedLayers {
            item.controller.updateBackingScale(scale)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func layout() {
        super.layout()
        layoutVideoLayers()
    }

    // MARK: - Unified Multi-Display Geometry & Zoom / ROI

    private func baseDesktopRect() -> CGRect {
        let viewW = max(bounds.width, 1)
        let viewH = max(bounds.height, 1)
        let deskW = max(desktopBounds.width, 1)
        let deskH = max(desktopBounds.height, 1)
        let scale = min(viewW / deskW, viewH / deskH)
        let fitW = deskW * scale
        let fitH = deskH * scale
        return CGRect(
            x: (viewW - fitW) * 0.5,
            y: (viewH - fitH) * 0.5,
            width: fitW,
            height: fitH
        )
    }

    private func currentDesktopRect() -> CGRect {
        let base = baseDesktopRect()
        let scaledW = base.width * zoomScale
        let scaledH = base.height * zoomScale
        let x = (bounds.width - scaledW) * 0.5 + panOffset.x
        let y = (bounds.height - scaledH) * 0.5 + panOffset.y
        return CGRect(x: x, y: y, width: scaledW, height: scaledH)
    }

    private func defaultPanOffsetY(for scaledH: CGFloat) -> CGFloat {
        let spareY = max(0, bounds.height - scaledH)
        guard spareY > 0 else { return 0 }
        // Reserve just enough bottom black bar for the single-row floating HUD
        // (panelHeight + snug top/bottom clearance) and shift the remote desktop
        // downward with the remaining vertical space (capped at vertical centering)
        // so it isn't flush against the top edge while staying snug above the HUD.
        let reservedBottomBar = FloatingHudView.panelHeight + FloatingHudView.dockedVerticalClearance
        let topInset = min(max(0, spareY - reservedBottomBar), spareY * 0.5)
        return -spareY * 0.5 + topInset
    }

    private func clampPanOffset() {
        let base = baseDesktopRect()
        let scaledW = base.width * zoomScale
        let scaledH = base.height * zoomScale
        let maxPanX = max(0, (scaledW - bounds.width) * 0.5)
        let maxPanY = max(0, (scaledH - bounds.height) * 0.5)
        panOffset.x = min(max(panOffset.x, -maxPanX), maxPanX)
        if maxPanY > 0 {
            panOffset.y = min(max(panOffset.y, -maxPanY), maxPanY)
        } else {
            panOffset.y = defaultPanOffsetY(for: scaledH)
        }
    }

    private func displayRectInView(for display: RemoteDisplayInfo, in deskRect: CGRect) -> CGRect {
        let union = desktopBounds
        let unionW = max(union.width, 1)
        let unionH = max(union.height, 1)
        let rx = (CGFloat(display.x) - union.minX) / unionW
        let ry = (CGFloat(display.y) - union.minY) / unionH
        let rw = CGFloat(max(display.width, 1)) / unionW
        let rh = CGFloat(max(display.height, 1)) / unionH
        return CGRect(
            x: deskRect.minX + rx * deskRect.width,
            y: deskRect.minY + ry * deskRect.height,
            width: rw * deskRect.width,
            height: rh * deskRect.height
        )
    }

    /// Returns true only when `pt` is inside both the viewport bounds and an actual remote display area
    /// (excluding letterbox/pillarbox black bars and multi-display dead space).
    private func isPointInRemoteDisplay(_ pt: CGPoint, deskRect: CGRect) -> Bool {
        guard bounds.contains(pt), deskRect.contains(pt) else {
            return false
        }
        if displays.isEmpty {
            return true
        }
        return displays.contains { display in
            displayRectInView(for: display, in: deskRect).contains(pt)
        }
    }

    private func layoutVideoLayers() {
        clampPanOffset()
        let deskRect = currentDesktopRect()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in attachedLayers {
            let dispRectInView = displayRectInView(for: item.display, in: deskRect)
            item.controller.containerLayer.frame = bounds
            item.controller.layout(videoRect: dispRectInView)
        }
        CATransaction.commit()

        let bottomBar = max(0, bounds.height - deskRect.maxY)
        if let state = transformState, abs(state.bottomBlackBarHeight - bottomBar) > 0.5 {
            DispatchQueue.main.async {
                state.bottomBlackBarHeight = bottomBar
            }
        }
    }

    func resetZoom(sendRoiOff: Bool = true) {
        stopEdgeScroll()
        zoomScale = 1.0
        panOffset = .zero
        layoutVideoLayers()
        transformState?.zoomScale = 1.0
        roiDebounceWorkItem?.cancel()
        if sendRoiOff && isRoiSentActive {
            disableRoi()
        }
    }

    private func disableRoi() {
        let prevIdx = lastRoiDisplayIndex ?? 0
        isRoiSentActive = false
        lastRoiDisplayIndex = nil
        lastRoiRect = .zero
        transformState?.roiActive = false
        rendererHub?.hideAllRoi()
        client?.sendSetRoi(active: false, displayIndex: prevIdx, rect: CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    private func scheduleRoiUpdate() {
        roiDebounceWorkItem?.cancel()

        if zoomScale <= 1.08 {
            if isRoiSentActive {
                disableRoi()
            }
            return
        }

        let work = DispatchWorkItem { [weak self] in
            self?.sendVisibleRoiIfNeeded()
        }
        roiDebounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: work)
    }

    /// Mirrors pad-app's multi-display ROI selection: picks the display with the largest visible
    /// intersection area in the zoomed viewport and requests 1:1 Retina ROI for that region.
    private func sendVisibleRoiIfNeeded() {
        let deskRect = currentDesktopRect()
        guard deskRect.width > 1, deskRect.height > 1 else { return }

        let visibleInDesk = deskRect.intersection(bounds)
        guard !visibleInDesk.isEmpty else {
            if isRoiSentActive { disableRoi() }
            return
        }

        let union = desktopBounds
        let visDeskMinX = union.minX + ((visibleInDesk.minX - deskRect.minX) / deskRect.width) * union.width
        let visDeskMinY = union.minY + ((visibleInDesk.minY - deskRect.minY) / deskRect.height) * union.height
        let visDeskMaxX = union.minX + ((visibleInDesk.maxX - deskRect.minX) / deskRect.width) * union.width
        let visDeskMaxY = union.minY + ((visibleInDesk.maxY - deskRect.minY) / deskRect.height) * union.height
        let visDesktopRect = CGRect(
            x: visDeskMinX,
            y: visDeskMinY,
            width: max(visDeskMaxX - visDeskMinX, 0),
            height: max(visDeskMaxY - visDeskMinY, 0)
        )

        var bestDisplay: RemoteDisplayInfo?
        var bestIntersection: CGRect = .null
        var bestArea: CGFloat = 0

        for disp in displays {
            let inter = visDesktopRect.intersection(disp.frame)
            if !inter.isNull && !inter.isEmpty {
                let area = inter.width * inter.height
                if area > bestArea {
                    bestArea = area
                    bestDisplay = disp
                    bestIntersection = inter
                }
            }
        }

        guard let targetDisp = bestDisplay, bestArea > 0 else {
            if isRoiSentActive { disableRoi() }
            return
        }

        let dispW = max(targetDisp.frame.width, 1)
        let dispH = max(targetDisp.frame.height, 1)
        let visX = (bestIntersection.minX - targetDisp.frame.minX) / dispW
        let visY = (bestIntersection.minY - targetDisp.frame.minY) / dispH
        let visW = max(bestIntersection.width / dispW, 0.05)
        let visH = max(bestIntersection.height / dispH, 0.05)

        let padX = visW * 0.08
        let padY = visH * 0.08
        let rx = min(max(visX - padX, 0.0), 0.94)
        let ry = min(max(visY - padY, 0.0), 0.94)
        let right = min(max(visX + visW + padX, rx + 0.06), 1.0)
        let bottom = min(max(visY + visH + padY, ry + 0.06), 1.0)
        let rw = right - rx
        let rh = bottom - ry

        if rw >= 0.95 && rh >= 0.95 {
            if isRoiSentActive { disableRoi() }
            return
        }

        let newRect = CGRect(x: rx, y: ry, width: rw, height: rh)
        if isRoiSentActive, lastRoiDisplayIndex == targetDisp.index {
            let dx = abs(newRect.origin.x - lastRoiRect.origin.x)
            let dy = abs(newRect.origin.y - lastRoiRect.origin.y)
            let dw = abs(newRect.width - lastRoiRect.width)
            let dh = abs(newRect.height - lastRoiRect.height)
            if dx < rw * 0.03 && dy < rh * 0.03 && dw < rw * 0.05 && dh < rh * 0.05 {
                return
            }
        }

        if let prevIdx = lastRoiDisplayIndex, prevIdx != targetDisp.index {
            rendererHub?.hideRoi(for: prevIdx)
        }

        isRoiSentActive = true
        lastRoiDisplayIndex = targetDisp.index
        lastRoiRect = newRect
        transformState?.roiActive = true
        client?.sendSetRoi(active: true, displayIndex: targetDisp.index, rect: newRect)
    }

    // MARK: - Game-Style Edge Scrolling (Zoomed Viewport Panning)

    private func maxPanBounds() -> (x: CGFloat, y: CGFloat) {
        let base = baseDesktopRect()
        let scaledW = base.width * zoomScale
        let scaledH = base.height * zoomScale
        return (
            x: max(0, (scaledW - bounds.width) * 0.5),
            y: max(0, (scaledH - bounds.height) * 0.5)
        )
    }

    private func edgeScrollSpeed(for penetrationRatio: CGFloat) -> CGFloat {
        guard penetrationRatio > 0 else { return 0 }
        let minSpeed: CGFloat = 220.0
        let maxSpeed: CGFloat = 780.0
        return minSpeed + (maxSpeed - minSpeed) * penetrationRatio
    }

    private func edgeScrollVelocity(at pt: CGPoint) -> CGPoint {
        guard zoomScale > 1.01, bounds.width > 1, bounds.height > 1 else {
            return .zero
        }
        guard bounds.insetBy(dx: -2, dy: -2).contains(pt) else {
            return .zero
        }

        let maxPan = maxPanBounds()
        guard maxPan.x > 0.5 || maxPan.y > 0.5 else {
            return .zero
        }

        let edgeMargin = min(max(min(bounds.width, bounds.height) * 0.045, 28), 48)
        var vx: CGFloat = 0
        var vy: CGFloat = 0

        if maxPan.x > 0.5 {
            if pt.x < edgeMargin && panOffset.x < maxPan.x - 0.5 {
                let ratio = min(max((edgeMargin - pt.x) / edgeMargin, 0), 1)
                vx = edgeScrollSpeed(for: ratio)
            } else if pt.x > bounds.width - edgeMargin && panOffset.x > -maxPan.x + 0.5 {
                let ratio = min(max((pt.x - (bounds.width - edgeMargin)) / edgeMargin, 0), 1)
                vx = -edgeScrollSpeed(for: ratio)
            }
        }

        if maxPan.y > 0.5 {
            if pt.y < edgeMargin && panOffset.y < maxPan.y - 0.5 {
                let ratio = min(max((edgeMargin - pt.y) / edgeMargin, 0), 1)
                vy = edgeScrollSpeed(for: ratio)
            } else if pt.y > bounds.height - edgeMargin && panOffset.y > -maxPan.y + 0.5 {
                let ratio = min(max((pt.y - (bounds.height - edgeMargin)) / edgeMargin, 0), 1)
                vy = -edgeScrollSpeed(for: ratio)
            }
        }

        return CGPoint(x: vx, y: vy)
    }

    private func isCursorOverViewport(windowPoint winPt: CGPoint) -> Bool {
        guard let window, window.isKeyWindow, NSApp.isActive else { return false }
        let localPt = convert(winPt, from: nil)
        guard bounds.insetBy(dx: -2, dy: -2).contains(localPt) else { return false }

        if let contentView = window.contentView {
            let clampedLocal = CGPoint(
                x: min(max(localPt.x, 1), max(bounds.width - 1, 1)),
                y: min(max(localPt.y, 1), max(bounds.height - 1, 1))
            )
            let clampedWinPt = convert(clampedLocal, to: nil)
            if let hitView = contentView.hitTest(clampedWinPt),
               hitView !== self && !hitView.isDescendant(of: self) {
                return false
            }
        }
        return true
    }

    private func updateEdgeScrollState(windowPoint winPt: CGPoint) {
        guard isMouseInsideViewport, isCursorOverViewport(windowPoint: winPt) else {
            stopEdgeScroll()
            return
        }
        let localPt = convert(winPt, from: nil)
        let vel = edgeScrollVelocity(at: localPt)
        if vel.x != 0 || vel.y != 0 {
            startEdgeScrollIfNeeded()
        } else {
            stopEdgeScroll()
        }
    }

    private func startEdgeScrollIfNeeded() {
        guard edgeScrollTimer == nil else { return }
        lastEdgeScrollTickAt = CFAbsoluteTimeGetCurrent()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.edgeScrollTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        edgeScrollTimer = timer
    }

    private func stopEdgeScroll() {
        edgeScrollTimer?.invalidate()
        edgeScrollTimer = nil
    }

    private func edgeScrollTick() {
        guard isMouseInsideViewport, let window else {
            stopEdgeScroll()
            return
        }
        let winPt = window.mouseLocationOutsideOfEventStream
        guard isCursorOverViewport(windowPoint: winPt) else {
            stopEdgeScroll()
            return
        }

        let localPt = convert(winPt, from: nil)
        let vel = edgeScrollVelocity(at: localPt)
        guard vel.x != 0 || vel.y != 0 else {
            stopEdgeScroll()
            return
        }

        let now = CFAbsoluteTimeGetCurrent()
        let dt = CGFloat(min(max(now - lastEdgeScrollTickAt, 0.001), 0.05))
        lastEdgeScrollTickAt = now

        let prevPan = panOffset
        panOffset.x += vel.x * dt
        panOffset.y += vel.y * dt
        clampPanOffset()

        if abs(panOffset.x - prevPan.x) > 0.01 || abs(panOffset.y - prevPan.y) > 0.01 {
            layoutVideoLayers()
            scheduleRoiUpdate()

            let clampedPt = CGPoint(
                x: min(max(localPt.x, 0), max(bounds.width - 0.5, 0)),
                y: min(max(localPt.y, 0), max(bounds.height - 0.5, 0))
            )
            sendAbsoluteCursor(at: clampedPt, force: false)
        } else {
            stopEdgeScroll()
        }
    }

    // MARK: - Trackpad Pinch-to-Zoom & Smooth Scroll

    override func magnify(with event: NSEvent) {
        stopEdgeScroll()
        let anchor = convert(event.locationInWindow, from: nil)
        let oldScale = zoomScale
        let newScale = min(max(oldScale * (1.0 + event.magnification), 1.0), 4.0)
        guard abs(newScale - oldScale) > 0.0005 else { return }

        // Keep the point under the cursor fixed while zooming
        let oldRect = currentDesktopRect()
        let relX = oldRect.width > 0 ? (anchor.x - oldRect.minX) / oldRect.width : 0.5
        let relY = oldRect.height > 0 ? (anchor.y - oldRect.minY) / oldRect.height : 0.5

        zoomScale = newScale
        let base = baseDesktopRect()
        let newW = base.width * zoomScale
        let newH = base.height * zoomScale
        let desiredMinX = anchor.x - relX * newW
        let desiredMinY = anchor.y - relY * newH
        panOffset = CGPoint(
            x: desiredMinX - (bounds.width - newW) * 0.5,
            y: desiredMinY - (bounds.height - newH) * 0.5
        )

        layoutVideoLayers()
        transformState?.zoomScale = zoomScale
        scheduleRoiUpdate()
    }

    override func scrollWheel(with event: NSEvent) {
        // When zoomed in, holding Option + two-finger scroll pans the zoomed multi-display viewport
        if zoomScale > 1.05 && event.modifierFlags.contains(.option) {
            let mult: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 12.0
            panOffset.x += event.scrollingDeltaX * mult
            panOffset.y += event.scrollingDeltaY * mult
            layoutVideoLayers()
            scheduleRoiUpdate()
            return
        }

        let pt = convert(event.locationInWindow, from: nil)
        let deskRect = currentDesktopRect()
        guard deskRect.width > 1, deskRect.height > 1,
              isPointInRemoteDisplay(pt, deskRect: deskRect) else {
            return
        }

        guard let client else { return }
        syncRemoteModifiers(with: event.modifierFlags, pressMissing: false)
        let precise = event.hasPreciseScrollingDeltas
        let dx: Double
        let dy: Double
        if precise {
            // Precise deltas (Trackpad, Magic Mouse, Logitech smooth/high-res scroll) are already in 1:1 points
            dx = Double(event.scrollingDeltaX)
            dy = Double(event.scrollingDeltaY)
        } else {
            // Non-precise mouse wheels report macOS-accelerated line deltas (starting at 0.1 lines/tick);
            // scale to pixels to match native macOS / pad-app scroll distance without losing fine ticks.
            dx = Double(event.scrollingDeltaX) * 32.0
            dy = Double(event.scrollingDeltaY) * 32.0
        }
        if abs(dx) > 0.001 || abs(dy) > 0.001 {
            client.sendScroll(dx: dx, dy: dy, precise: precise)
        }
    }

    // MARK: - Unified Cross-Display Pointer Mapping & Mouse Events

    @discardableResult
    private func sendAbsoluteCursor(for event: NSEvent, force: Bool) -> Bool {
        let pt = convert(event.locationInWindow, from: nil)
        return sendAbsoluteCursor(at: pt, force: force)
    }

    @discardableResult
    private func sendAbsoluteCursor(at pt: CGPoint, force: Bool) -> Bool {
        let deskRect = currentDesktopRect()
        guard deskRect.width > 1, deskRect.height > 1 else { return false }
        guard isPointInRemoteDisplay(pt, deskRect: deskRect) else { return false }

        let now = CFAbsoluteTimeGetCurrent()
        if !force && (now - lastMouseMoveSentAt) < 0.008 {
            return true
        }

        let globalNx = min(max((pt.x - deskRect.minX) / deskRect.width, 0.0), 1.0)
        let globalNy = min(max((pt.y - deskRect.minY) / deskRect.height, 0.0), 1.0)

        lastMouseMoveSentAt = now
        client?.sendMouseAbs(nx: Double(globalNx), ny: Double(globalNy))
        return true
    }

    override func mouseEntered(with event: NSEvent) {
        isMouseInsideViewport = true
        updateEdgeScrollState(windowPoint: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        isMouseInsideViewport = false
        stopEdgeScroll()
    }

    override func mouseMoved(with event: NSEvent) {
        isMouseInsideViewport = true
        if !activeRemoteModifiers.isEmpty {
            syncRemoteModifiers(with: event.modifierFlags, pressMissing: false)
        }
        updateEdgeScrollState(windowPoint: event.locationInWindow)
        sendAbsoluteCursor(for: event, force: false)
    }

    override func mouseDown(with event: NSEvent) {
        isMouseInsideViewport = true
        window?.makeFirstResponder(self)
        syncRemoteModifiers(with: event.modifierFlags, pressMissing: false)
        guard sendAbsoluteCursor(for: event, force: true) else {
            // Allow dragging the borderless KVM window by clicking the black bar outside the remote desktop
            if let win = window, !win.styleMask.contains(.fullScreen) {
                win.performDrag(with: event)
            }
            return
        }
        activeRemoteButtons.insert("left")
        client?.sendMouseDown(button: "left")
    }

    override func mouseUp(with event: NSEvent) {
        guard activeRemoteButtons.remove("left") != nil else { return }
        _ = sendAbsoluteCursor(for: event, force: true)
        client?.sendMouseUp(button: "left")
    }

    override func mouseDragged(with event: NSEvent) {
        isMouseInsideViewport = true
        updateEdgeScrollState(windowPoint: event.locationInWindow)
        guard activeRemoteButtons.contains("left") else { return }
        sendAbsoluteCursor(for: event, force: false)
    }

    override func rightMouseDown(with event: NSEvent) {
        isMouseInsideViewport = true
        window?.makeFirstResponder(self)
        syncRemoteModifiers(with: event.modifierFlags, pressMissing: false)
        guard sendAbsoluteCursor(for: event, force: true) else { return }
        activeRemoteButtons.insert("right")
        client?.sendMouseDown(button: "right")
    }

    override func rightMouseUp(with event: NSEvent) {
        guard activeRemoteButtons.remove("right") != nil else { return }
        _ = sendAbsoluteCursor(for: event, force: true)
        client?.sendMouseUp(button: "right")
    }

    override func rightMouseDragged(with event: NSEvent) {
        isMouseInsideViewport = true
        updateEdgeScrollState(windowPoint: event.locationInWindow)
        guard activeRemoteButtons.contains("right") else { return }
        sendAbsoluteCursor(for: event, force: false)
    }

    override func otherMouseDown(with event: NSEvent) {
        isMouseInsideViewport = true
        window?.makeFirstResponder(self)
        syncRemoteModifiers(with: event.modifierFlags, pressMissing: false)
        guard sendAbsoluteCursor(for: event, force: true) else { return }
        activeRemoteButtons.insert("middle")
        client?.sendMouseDown(button: "middle")
    }

    override func otherMouseUp(with event: NSEvent) {
        guard activeRemoteButtons.remove("middle") != nil else { return }
        _ = sendAbsoluteCursor(for: event, force: true)
        client?.sendMouseUp(button: "middle")
    }

    override func otherMouseDragged(with event: NSEvent) {
        isMouseInsideViewport = true
        updateEdgeScrollState(windowPoint: event.locationInWindow)
        guard activeRemoteButtons.contains("middle") else { return }
        sendAbsoluteCursor(for: event, force: false)
    }

    // MARK: - Local KVM Keyboard Monitor

    private func installKeyMonitor() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            guard self.kvmCaptureEnabled,
                  let win = self.window,
                  win.isKeyWindow,
                  self.client != nil else {
                return event
            }

            // Do not hijack typing if a text field / popover editor currently has focus
            if let firstResp = win.firstResponder, firstResp is NSTextView {
                return event
            }

            let keyCode = event.keyCode
            let flags = event.modifierFlags

            // Local escape hatch: Control + Option + Escape
            if keyCode == 53 && flags.contains(.control) && flags.contains(.option) {
                if event.type == .keyDown {
                    self.releaseLocalTrackedInputs()
                    self.onEscapeHatch?()
                }
                return nil
            }

            // Local zoom reset: Control + Option + 0
            if keyCode == 29 && flags.contains(.control) && flags.contains(.option) {
                if event.type == .keyDown {
                    self.resetZoom(sendRoiOff: true)
                }
                return nil
            }

            // Local pan when zoomed in: Control + Option + Arrow keys
            if self.zoomScale > 1.05 && flags.contains(.control) && flags.contains(.option) {
                let step: CGFloat = 90
                switch keyCode {
                case 123: // left
                    if event.type == .keyDown { self.panOffset.x += step; self.layoutVideoLayers(); self.scheduleRoiUpdate() }
                    return nil
                case 124: // right
                    if event.type == .keyDown { self.panOffset.x -= step; self.layoutVideoLayers(); self.scheduleRoiUpdate() }
                    return nil
                case 125: // down
                    if event.type == .keyDown { self.panOffset.y -= step; self.layoutVideoLayers(); self.scheduleRoiUpdate() }
                    return nil
                case 126: // up
                    if event.type == .keyDown { self.panOffset.y += step; self.layoutVideoLayers(); self.scheduleRoiUpdate() }
                    return nil
                default:
                    break
                }
            }

            switch event.type {
            case .flagsChanged:
                if KeyMapper.modifierName(for: keyCode) != nil {
                    self.syncRemoteModifiers(with: flags, pressMissing: true)
                    return nil
                }
            case .keyDown:
                if let keyName = KeyMapper.keyName(for: keyCode) {
                    self.syncRemoteModifiers(with: flags, pressMissing: false)
                    let mods = KeyMapper.modifiers(from: flags)
                    self.client?.sendKeyEvent(code: keyName, down: true, modifiers: mods)
                    return nil
                }
            case .keyUp:
                if let keyName = KeyMapper.keyName(for: keyCode) {
                    self.syncRemoteModifiers(with: flags, pressMissing: false)
                    let mods = KeyMapper.modifiers(from: flags)
                    self.client?.sendKeyEvent(code: keyName, down: false, modifiers: mods)
                    return nil
                }
            default:
                break
            }

            return event
        }
    }
}

/// SwiftUI wrapper around KVMViewportNSView.
struct KVMViewportRepresentable: NSViewRepresentable {
    let client: RemoteClient
    let rendererHub: VideoRendererHub
    let transformState: ViewportTransformState
    let displays: [RemoteDisplayInfo]
    let desktopBounds: CGRect
    let kvmCaptureEnabled: Bool
    let resetZoomTrigger: Int
    let onEscapeHatch: () -> Void

    final class Coordinator {
        var lastResetTrigger: Int = 0
        var lastDisplays: [RemoteDisplayInfo] = []
        var lastDesktopBounds: CGRect = .zero
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> KVMViewportNSView {
        let view = KVMViewportNSView(frame: .zero)
        view.client = client
        view.rendererHub = rendererHub
        view.transformState = transformState
        view.displays = displays
        view.desktopBounds = desktopBounds
        view.kvmCaptureEnabled = kvmCaptureEnabled
        view.onEscapeHatch = onEscapeHatch
        rendererHub.attach(hostView: view, displays: displays)
        context.coordinator.lastDisplays = displays
        context.coordinator.lastDesktopBounds = desktopBounds
        context.coordinator.lastResetTrigger = resetZoomTrigger
        return view
    }

    func updateNSView(_ nsView: KVMViewportNSView, context: Context) {
        nsView.client = client
        nsView.rendererHub = rendererHub
        nsView.transformState = transformState
        nsView.displays = displays
        nsView.desktopBounds = desktopBounds
        nsView.kvmCaptureEnabled = kvmCaptureEnabled
        nsView.onEscapeHatch = onEscapeHatch

        if context.coordinator.lastDisplays != displays || context.coordinator.lastDesktopBounds != desktopBounds {
            let hadPrevious = !context.coordinator.lastDisplays.isEmpty
            context.coordinator.lastDisplays = displays
            context.coordinator.lastDesktopBounds = desktopBounds
            if hadPrevious {
                nsView.resetZoom(sendRoiOff: true)
            }
            rendererHub.attach(hostView: nsView, displays: displays)
        }
        if context.coordinator.lastResetTrigger != resetZoomTrigger {
            context.coordinator.lastResetTrigger = resetZoomTrigger
            nsView.resetZoom(sendRoiOff: true)
        }
    }
}
