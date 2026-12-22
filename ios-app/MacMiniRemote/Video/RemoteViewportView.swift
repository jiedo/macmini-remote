import UIKit
import SwiftUI
import GameController

enum HapticKind {
    case tap
    case strong
    case selection
}

/// UIKit viewport hosting all remote displays on a unified desktop canvas with hardware H.264
/// decoding + Metal rendering, pinch-to-zoom with 1:1 Retina ROI, and phone-friendly gestures:
///
/// Direct mode (触屏直点)                     Trackpad mode (触控板)
/// - Tap: left click at finger                - Tap: left click at cursor
/// - Double tap: double click                 - Double tap: double click
/// - Double tap + hold-drag: left drag        - Double tap + hold-drag: left drag
/// - Long press, release: right click         - Long press, release: right click
/// - Long press, move: left drag              - Long press, move: left drag
/// - One finger drag: pan (zoomed) / scroll   - One finger drag: move cursor
/// - Two finger drag: scroll                  - Two finger drag: scroll
/// - Two finger tap: right click              - Two finger tap: right click
/// - Pinch: zoom (ROI streamed at 1:1)        - Pinch: zoom
/// - Three finger swipe: Spaces / Mission Control in both modes
///
/// A mouse or trackpad attached to the device controls the Mac pointer directly in either mode.
final class RemoteViewportView: UIView {
    weak var client: RemoteClient?
    weak var rendererHub: VideoRendererHub?
    weak var transformState: ViewportTransformState?
    weak var keyboardForwarder: KeyboardForwarder? {
        didSet { keyInputView.forwarder = keyboardForwarder }
    }
    var preferences = UserPreferences() {
        didSet {
            if preferences.hdZoomEnabled != oldValue.hdZoomEnabled {
                scheduleRoiUpdate(delay: 0)
            }
        }
    }
    var onHaptic: ((HapticKind) -> Void)?

    var displays: [RemoteDisplayInfo] = [
        RemoteDisplayInfo(index: 0, name: "主屏", x: 0, y: 0, width: 1280, height: 720)
    ]
    var desktopBounds: CGRect = CGRect(x: 0, y: 0, width: 1280, height: 720)

    /// Hidden first responder that summons the software keyboard.
    let keyInputView = RemoteKeyInputView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))

    static let maxZoom: CGFloat = 5.0

    private var attachedLayers: [(display: RemoteDisplayInfo, controller: DisplayVideoLayerController)] = []

    // Zoom & pan (panOffset is the desktop center offset from the view center)
    private var zoomScale: CGFloat = 1.0
    private var panOffset: CGPoint = .zero
    private var roiDebounceWorkItem: DispatchWorkItem?
    private var isRoiSentActive = false
    private var lastRoiDisplayIndex: Int?
    private var lastRoiRect: CGRect = .zero
    private var lastLayoutSize: CGSize = .zero

    // Touch tracking
    private enum SingleMode { case none, pan, scroll, vscroll, hscroll, drag, pointer }
    private enum TwoMode { case none, undecided, pinch, scroll }

    private var trackedTouches: [UITouch] = []
    private var ignoreUntilAllUp = false

    private var singleMode: SingleMode = .none
    private var touchDownPoint: CGPoint = .zero
    private var lastTouchPoint: CGPoint = .zero
    private var lastTouchTimestamp: TimeInterval = 0
    private var touchDownTime: CFAbsoluteTime = 0
    private var touchMoved = false
    private var longPressTimer: Timer?
    /// Long press recognized: releasing right-clicks, moving starts a left drag.
    private var longPressArmed = false
    private let longPressRing = CAShapeLayer()
    private var pendingDoubleTapDrag = false
    private var lastTapTime: CFAbsoluteTime = 0
    private var lastTapPoint: CGPoint = .zero
    private var pointerRemainder: CGPoint = .zero

    private var isTwoFinger = false
    private var twoMode: TwoMode = .none
    private var twoStartTime: CFAbsoluteTime = 0
    private var twoStartDist: CGFloat = 1
    private var twoStartMid: CGPoint = .zero
    private var twoPrevMid: CGPoint = .zero
    private var pinchStartScale: CGFloat = 1
    private var pinchStartOffset: CGPoint = .zero

    // Three-finger swipe
    private var isThreeFinger = false
    private var threeFingerFired = false
    private var threeStartMid: CGPoint = .zero

    // Momentum after a pan or scroll flick
    private var momentumLink: CADisplayLink?
    private var momentumVelocity: CGPoint = .zero
    private var momentumMode: SingleMode = .none
    private var momentumTimestamp: CFTimeInterval = 0
    private var trackedVelocity: CGPoint = .zero
    private var trackedVelocityAt: TimeInterval = 0

    // Attached mouse / trackpad
    private var pointerButton: String?
    private var pointerTouch: UITouch?
    private var pendingMouseAbs: DispatchWorkItem?

    private var lastMouseAbsSentAt: CFAbsoluteTime = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        layer.masksToBounds = true
        keyInputView.alpha = 0.01
        keyInputView.isUserInteractionEnabled = false
        addSubview(keyInputView)
        setUpLongPressRing()
        setUpPointerRecognizers()
        for name in [Notification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect] {
            NotificationCenter.default.addObserver(self, selector: #selector(hardwareKeyboardChanged), name: name, object: nil)
        }
        registerForTraitChanges([UITraitDisplayScale.self]) { (view: RemoteViewportView, _: UITraitCollection) in
            view.rendererHub?.updateBackingScale(view.traitCollection.displayScale)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        roiDebounceWorkItem?.cancel()
        pendingMouseAbs?.cancel()
        longPressTimer?.invalidate()
        momentumLink?.invalidate()
    }

    // MARK: - Responder (hardware keyboard)

    /// Focus only serves hardware keys. Holding it without a keyboard makes system menus bring up the
    /// software keyboard.
    override var canBecomeFirstResponder: Bool { GCKeyboard.coalesced != nil }

    @objc private func hardwareKeyboardChanged() {
        if canBecomeFirstResponder {
            reclaimKeyboardFocusIfIdle()
        } else if isFirstResponder {
            _ = resignFirstResponder()
        }
    }

    // The system three-finger undo/copy gestures would swallow the Spaces swipes.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else {
            // CADisplayLink retains its target; never leave it running off screen.
            stopMomentum()
            return
        }
        rendererHub?.updateBackingScale(traitCollection.displayScale)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil, !self.keyInputView.isFirstResponder else { return }
            _ = self.becomeFirstResponder()
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = keyboardForwarder?.handlePresses(presses, down: true) ?? presses
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = keyboardForwarder?.handlePresses(presses, down: false) ?? presses
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = keyboardForwarder?.handlePresses(presses, down: false) ?? presses
        if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
    }

    func setSoftKeyboardVisible(_ visible: Bool) {
        if visible {
            if !keyInputView.isFirstResponder {
                _ = keyInputView.becomeFirstResponder()
            }
        } else if keyInputView.isFirstResponder {
            _ = keyInputView.resignFirstResponder()
            _ = becomeFirstResponder()
        }
    }

    /// Re-acquires hardware keyboard focus after SwiftUI text fields release it.
    func reclaimKeyboardFocusIfIdle() {
        guard window != nil, !isFirstResponder, !keyInputView.isFirstResponder else { return }
        _ = becomeFirstResponder()
    }

    // MARK: - Layers

    func attachDisplayLayers(_ pairs: [(RemoteDisplayInfo, DisplayVideoLayerController)]) {
        let newControllers = Set(pairs.map { ObjectIdentifier($0.1) })
        for existing in attachedLayers where !newControllers.contains(ObjectIdentifier(existing.controller)) {
            existing.controller.containerLayer.removeFromSuperlayer()
        }
        attachedLayers = pairs.map { (display: $0.0, controller: $0.1) }
        for (_, ctrl) in pairs where ctrl.containerLayer.superlayer !== layer {
            layer.insertSublayer(ctrl.containerLayer, below: keyInputView.layer)
        }
        for (_, ctrl) in pairs {
            ctrl.updateBackingScale(traitCollection.displayScale)
        }
        layoutVideoLayers()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutVideoLayers()
        if bounds.size != lastLayoutSize {
            lastLayoutSize = bounds.size
            // Rotation or the software keyboard changed what is visible.
            if zoomScale > 1.08 { scheduleRoiUpdate() }
        }
    }

    // MARK: - Geometry

    private func baseDesktopRect() -> CGRect {
        let viewW = max(bounds.width, 1)
        let viewH = max(bounds.height, 1)
        let deskW = max(desktopBounds.width, 1)
        let deskH = max(desktopBounds.height, 1)
        let scale = min(viewW / deskW, viewH / deskH)
        let fitW = deskW * scale
        let fitH = deskH * scale
        return CGRect(x: (viewW - fitW) * 0.5, y: (viewH - fitH) * 0.5, width: fitW, height: fitH)
    }

    private func currentDesktopRect() -> CGRect {
        let base = baseDesktopRect()
        let scaledW = base.width * zoomScale
        let scaledH = base.height * zoomScale
        return CGRect(
            x: (bounds.width - scaledW) * 0.5 + panOffset.x,
            y: (bounds.height - scaledH) * 0.5 + panOffset.y,
            width: scaledW,
            height: scaledH
        )
    }

    private func maxPan(for scale: CGFloat) -> CGPoint {
        let base = baseDesktopRect()
        return CGPoint(
            x: max(0, (base.width * scale - bounds.width) * 0.5),
            y: max(0, (base.height * scale - bounds.height) * 0.5)
        )
    }

    private func clampPanOffset() {
        let limit = maxPan(for: zoomScale)
        panOffset.x = min(max(panOffset.x, -limit.x), limit.x)
        panOffset.y = min(max(panOffset.y, -limit.y), limit.y)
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

    /// True only inside an actual remote display (excludes letterbox bars and multi-display dead space).
    private func isPointInRemoteDisplay(_ pt: CGPoint) -> Bool {
        let deskRect = currentDesktopRect()
        guard bounds.contains(pt), deskRect.contains(pt) else { return false }
        if displays.isEmpty { return true }
        return displays.contains { displayRectInView(for: $0, in: deskRect).contains(pt) }
    }

    private func layoutVideoLayers() {
        clampPanOffset()
        let deskRect = currentDesktopRect()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in attachedLayers {
            item.controller.containerLayer.frame = bounds
            item.controller.layout(videoRect: displayRectInView(for: item.display, in: deskRect))
        }
        CATransaction.commit()
    }

    private var canPanHorizontally: Bool { maxPan(for: zoomScale).x > 0.5 }
    private var canPanVertically: Bool { maxPan(for: zoomScale).y > 0.5 }

    // MARK: - Zoom & ROI

    func resetZoom(sendRoiOff: Bool = true) {
        stopMomentum()
        roiDebounceWorkItem?.cancel()
        zoomScale = 1.0
        panOffset = .zero
        layoutVideoLayers()
        publishZoom()
        if sendRoiOff && isRoiSentActive {
            disableRoi()
        }
    }

    private func publishZoom() {
        if let state = transformState, abs(state.zoomScale - zoomScale) > 0.001 {
            state.zoomScale = zoomScale
        }
    }

    private func disableRoi() {
        let prevIdx = lastRoiDisplayIndex ?? 0
        isRoiSentActive = false
        lastRoiDisplayIndex = nil
        lastRoiRect = .zero
        if transformState?.roiActive == true {
            transformState?.roiActive = false
        }
        rendererHub?.hideAllRoi()
        client?.sendSetRoi(active: false, displayIndex: prevIdx, rect: CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    /// A new link starts without any ROI on the server: request the visible area again.
    func resyncRoi() {
        isRoiSentActive = false
        lastRoiDisplayIndex = nil
        lastRoiRect = .zero
        if transformState?.roiActive == true, zoomScale <= 1.08 {
            transformState?.roiActive = false
        }
        scheduleRoiUpdate(delay: 0)
    }

    private func scheduleRoiUpdate(delay: TimeInterval = 0.16) {
        roiDebounceWorkItem?.cancel()
        if zoomScale <= 1.08 || !preferences.hdZoomEnabled {
            if isRoiSentActive { disableRoi() }
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.sendVisibleRoiIfNeeded()
        }
        roiDebounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Picks the display with the largest visible area and requests a 1:1 Retina ROI stream for it
    /// (same selection rules as pad-app and mac-client).
    private func sendVisibleRoiIfNeeded() {
        let deskRect = currentDesktopRect()
        guard deskRect.width > 1, deskRect.height > 1 else { return }

        let visibleInDesk = deskRect.intersection(bounds)
        guard !visibleInDesk.isNull, !visibleInDesk.isEmpty else {
            if isRoiSentActive { disableRoi() }
            return
        }

        let union = desktopBounds
        let visDesktopRect = CGRect(
            x: union.minX + ((visibleInDesk.minX - deskRect.minX) / deskRect.width) * union.width,
            y: union.minY + ((visibleInDesk.minY - deskRect.minY) / deskRect.height) * union.height,
            width: (visibleInDesk.width / deskRect.width) * union.width,
            height: (visibleInDesk.height / deskRect.height) * union.height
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
        if transformState?.roiActive != true {
            transformState?.roiActive = true
        }
        client?.sendSetRoi(active: true, displayIndex: targetDisp.index, rect: newRect)
    }

    // MARK: - Pointer helpers

    private func normalizedDesktopPoint(_ pt: CGPoint) -> (Double, Double)? {
        let deskRect = currentDesktopRect()
        guard deskRect.width > 1, deskRect.height > 1 else { return nil }
        let nx = min(max((pt.x - deskRect.minX) / deskRect.width, 0), 1)
        let ny = min(max((pt.y - deskRect.minY) / deskRect.height, 0), 1)
        return (Double(nx), Double(ny))
    }

    @discardableResult
    private func sendMouseAbs(at pt: CGPoint, force: Bool) -> Bool {
        guard isPointInRemoteDisplay(pt), let (nx, ny) = normalizedDesktopPoint(pt) else { return false }
        pendingMouseAbs?.cancel()
        pendingMouseAbs = nil
        let now = CFAbsoluteTimeGetCurrent()
        if !force && now - lastMouseAbsSentAt < 0.008 {
            // Deliver the last position even if no further move follows.
            let work = DispatchWorkItem { [weak self] in
                self?.pendingMouseAbs = nil
                self?.sendMouseAbs(at: pt, force: true)
            }
            pendingMouseAbs = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.008, execute: work)
            return true
        }
        lastMouseAbsSentAt = now
        client?.sendMouseAbs(nx: nx, ny: ny)
        return true
    }

    private func sendRelativePointer(delta: CGPoint, timestamp: TimeInterval) {
        let dt = max(timestamp - lastTouchTimestamp, 1.0 / 240.0)
        let speed = hypot(delta.x, delta.y) / CGFloat(dt) // pt/s
        // Gentle acceleration curve: precise when slow, covers the whole desktop on a flick.
        let accel = min(max(0.55 + speed / 900.0, 0.55), 2.6)
        let gain = CGFloat(preferences.trackpadSensitivity) * accel
        let fx = delta.x * gain + pointerRemainder.x
        let fy = delta.y * gain + pointerRemainder.y
        let ix = fx.rounded(.towardZero)
        let iy = fy.rounded(.towardZero)
        pointerRemainder = CGPoint(x: fx - ix, y: fy - iy)
        if ix != 0 || iy != 0 {
            client?.sendMouseMove(dx: Double(ix), dy: Double(iy))
        }
    }

    private func sendScrollDelta(_ dx: CGFloat, _ dy: CGFloat) {
        guard dx != 0 || dy != 0 else { return }
        let dir: CGFloat = preferences.invertScroll ? -1 : 1
        let speed = CGFloat(preferences.scrollSpeed)
        client?.sendScroll(dx: Double(dx * speed * dir), dy: Double(dy * speed * dir))
    }

    private func haptic(_ kind: HapticKind) {
        guard preferences.hapticsEnabled else { return }
        onHaptic?(kind)
    }

    private func clearLongPress() {
        longPressTimer?.invalidate()
        longPressTimer = nil
        hideLongPressRing()
    }

    private func setUpLongPressRing() {
        let radius: CGFloat = 34
        longPressRing.path = UIBezierPath(ovalIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)).cgPath
        longPressRing.fillColor = UIColor.white.withAlphaComponent(0.08).cgColor
        longPressRing.strokeColor = UIColor.white.withAlphaComponent(0.9).cgColor
        longPressRing.lineWidth = 2.5
        longPressRing.shadowOpacity = 0.5
        longPressRing.shadowRadius = 3
        longPressRing.shadowOffset = .zero
        longPressRing.zPosition = 10
        longPressRing.isHidden = true
        layer.addSublayer(longPressRing)
    }

    private func showLongPressRing(at point: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        longPressRing.position = point
        longPressRing.isHidden = false
        CATransaction.commit()
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        let pop = CABasicAnimation(keyPath: "transform.scale")
        pop.fromValue = 0.6
        pop.toValue = 1
        pop.duration = 0.15
        pop.timingFunction = CAMediaTimingFunction(name: .easeOut)
        longPressRing.add(pop, forKey: "pop")
    }

    private func hideLongPressRing() {
        guard !longPressRing.isHidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        longPressRing.isHidden = true
        CATransaction.commit()
    }

    // MARK: - Momentum

    private func trackVelocity(dx: CGFloat, dy: CGFloat, timestamp: TimeInterval, since previous: TimeInterval) {
        let dt = CGFloat(max(timestamp - previous, 1.0 / 240.0))
        let sample = CGPoint(x: dx / dt, y: dy / dt)
        trackedVelocity = CGPoint(
            x: trackedVelocity.x * 0.4 + sample.x * 0.6,
            y: trackedVelocity.y * 0.4 + sample.y * 0.6
        )
        trackedVelocityAt = timestamp
    }

    private func startMomentum(mode: SingleMode, releasedAt timestamp: TimeInterval) {
        // Fingers that rested before lifting mean "stop here".
        guard timestamp - trackedVelocityAt < 0.05 else { return }
        var velocity = trackedVelocity
        if mode == .vscroll { velocity.x = 0 }
        if mode == .hscroll { velocity.y = 0 }
        guard hypot(velocity.x, velocity.y) > 180 else { return }
        momentumMode = mode
        momentumVelocity = velocity
        momentumTimestamp = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(stepMomentum(_:)))
        link.add(to: .main, forMode: .common)
        momentumLink = link
    }

    @objc private func stepMomentum(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let dt = CGFloat(min(now - momentumTimestamp, 0.05))
        momentumTimestamp = now
        let dx = momentumVelocity.x * dt
        let dy = momentumVelocity.y * dt
        let decay = CGFloat(exp(-3.2 * Double(dt)))
        momentumVelocity = CGPoint(x: momentumVelocity.x * decay, y: momentumVelocity.y * decay)

        if momentumMode == .pan {
            let before = panOffset
            panOffset.x += dx
            panOffset.y += dy
            layoutVideoLayers()
            if panOffset == before {
                stopMomentum()
                return
            }
        } else {
            sendScrollDelta(dx, dy)
        }
        if hypot(momentumVelocity.x, momentumVelocity.y) < 24 {
            stopMomentum()
        }
    }

    /// Returns true when a glide was in progress.
    @discardableResult
    private func stopMomentum() -> Bool {
        guard let link = momentumLink else { return false }
        link.invalidate()
        momentumLink = nil
        if momentumMode == .pan {
            scheduleRoiUpdate(delay: 0.08)
        }
        momentumMode = .none
        return true
    }

    // MARK: - Attached mouse / trackpad

    private func setUpPointerRecognizers() {
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:))))
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(handleWheel(_:)))
        wheel.allowedScrollTypesMask = .all
        // Scroll events only; finger touches keep going through touchesBegan and friends.
        wheel.allowedTouchTypes = []
        addGestureRecognizer(wheel)
    }

    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        guard pointerButton == nil, trackedTouches.isEmpty else { return }
        switch recognizer.state {
        case .began, .changed:
            sendMouseAbs(at: recognizer.location(in: self), force: false)
        default:
            break
        }
    }

    @objc private func handleWheel(_ recognizer: UIPanGestureRecognizer) {
        guard recognizer.state == .began || recognizer.state == .changed else { return }
        let delta = recognizer.translation(in: self)
        recognizer.setTranslation(.zero, in: self)
        guard delta != .zero else { return }
        let dir: Double = preferences.invertScroll ? -1 : 1
        // The system already accelerated and smoothed these deltas, so the Mac must not do it again.
        client?.sendScroll(dx: Double(delta.x) * dir, dy: Double(delta.y) * dir, precise: true)
    }

    private func pointerBegan(_ touch: UITouch, event: UIEvent?) {
        guard pointerButton == nil, sendMouseAbs(at: touch.location(in: self), force: true) else { return }
        stopMomentum()
        let mask = event?.buttonMask ?? .primary
        let button = mask.contains(.secondary) ? "right" : (mask.contains(.button(3)) ? "middle" : "left")
        pointerTouch = touch
        pointerButton = button
        client?.sendMouseDown(button: button)
    }

    private func pointerFinished(at point: CGPoint?) {
        guard let button = pointerButton else { return }
        if let point {
            sendMouseAbs(at: point, force: true)
        }
        client?.sendMouseUp(button: button)
        pointerButton = nil
        pointerTouch = nil
    }

    /// Routes attached-pointer presses away from the finger gestures; returns the remaining finger touches.
    private func consumePointerTouches(_ touches: Set<UITouch>, handler: (UITouch) -> Void) -> Set<UITouch> {
        let pointers = touches.filter { $0.type == .indirectPointer }
        pointers.forEach(handler)
        return touches.subtracting(pointers)
    }

    // MARK: - Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if !isFirstResponder && !keyInputView.isFirstResponder {
            _ = becomeFirstResponder()
        }
        let touches = consumePointerTouches(touches) { pointerBegan($0, event: event) }
        guard !touches.isEmpty else { return }
        let stoppedGlide = stopMomentum()
        for t in touches where !trackedTouches.contains(t) {
            trackedTouches.append(t)
        }
        guard !ignoreUntilAllUp, client != nil else { return }

        if trackedTouches.count >= 3 {
            beginThreeFingerIfPossible()
        } else if trackedTouches.count == 2 {
            if !isTwoFinger {
                beginTwoFinger()
            }
        } else if let t = trackedTouches.first {
            singleBegan(t)
            if stoppedGlide {
                // This touch only catches the moving content; a tap must not click the Mac.
                clearLongPress()
                touchMoved = true
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let touches = consumePointerTouches(touches) {
            if $0 === pointerTouch { sendMouseAbs(at: $0.location(in: self), force: false) }
        }
        guard !touches.isEmpty, !ignoreUntilAllUp, client != nil else { return }
        if isThreeFinger {
            threeFingerMoved()
        } else if isTwoFinger {
            if trackedTouches.count >= 2 {
                twoFingerMoved(trackedTouches[0], trackedTouches[1])
            }
        } else if trackedTouches.count == 1, let t = trackedTouches.first {
            singleMoved(t)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        handleTouchesFinished(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        handleTouchesFinished(touches, cancelled: true)
    }

    private func handleTouchesFinished(_ touches: Set<UITouch>, cancelled: Bool) {
        let touches = consumePointerTouches(touches) {
            if $0 === pointerTouch { pointerFinished(at: cancelled ? nil : $0.location(in: self)) }
        }
        guard !touches.isEmpty else { return }
        let wasSingle = !isTwoFinger && trackedTouches.count == 1
        let singleTouch = trackedTouches.first
        trackedTouches.removeAll { touches.contains($0) }

        defer {
            if trackedTouches.isEmpty {
                ignoreUntilAllUp = false
            }
        }
        guard !ignoreUntilAllUp, client != nil else { return }

        if isThreeFinger {
            // The remaining fingers must not turn into a scroll or click while they lift.
            isThreeFinger = false
            ignoreUntilAllUp = !trackedTouches.isEmpty
            return
        }

        if isTwoFinger {
            // Leave two-finger mode only once at most one finger remains, and ignore the survivor so
            // lifting one finger never turns into a pan/scroll jump.
            if trackedTouches.count <= 1 {
                endTwoFinger(cancelled: cancelled)
                if !trackedTouches.isEmpty {
                    ignoreUntilAllUp = true
                }
            }
            return
        }

        if wasSingle, let t = singleTouch, touches.contains(t) {
            singleEnded(t, cancelled: cancelled)
        }
    }

    // MARK: Single finger

    private func singleBegan(_ t: UITouch) {
        let pt = t.location(in: self)
        clearLongPress()
        roiDebounceWorkItem?.cancel()
        touchDownPoint = pt
        lastTouchPoint = pt
        lastTouchTimestamp = t.timestamp
        touchDownTime = CFAbsoluteTimeGetCurrent()
        touchMoved = false
        singleMode = .none
        longPressArmed = false
        pointerRemainder = .zero
        trackedVelocity = .zero

        let now = CFAbsoluteTimeGetCurrent()
        pendingDoubleTapDrag = (now - lastTapTime < 0.3) && hypot(pt.x - lastTapPoint.x, pt.y - lastTapPoint.y) < 36
        guard !pendingDoubleTapDrag else { return }

        let pressPoint = pt
        longPressTimer = Timer.scheduledTimer(withTimeInterval: 0.42, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.longPressTimer = nil
            guard !self.touchMoved, !self.isTwoFinger else { return }
            if self.preferences.inputMode == .direct {
                guard self.sendMouseAbs(at: pressPoint, force: true) else { return }
            }
            self.longPressArmed = true
            self.showLongPressRing(at: pressPoint)
            self.haptic(.strong)
        }
    }

    private func singleMoved(_ t: UITouch) {
        let pt = t.location(in: self)
        let dx = pt.x - lastTouchPoint.x
        let dy = pt.y - lastTouchPoint.y
        let totalDx = pt.x - touchDownPoint.x
        let totalDy = pt.y - touchDownPoint.y
        let movedPastSlop = hypot(totalDx, totalDy) > (longPressArmed ? 8 : 6)
        defer {
            lastTouchPoint = pt
            lastTouchTimestamp = t.timestamp
        }

        if !touchMoved && movedPastSlop {
            touchMoved = true
            clearLongPress()
        }

        if singleMode == .none && movedPastSlop {
            if pendingDoubleTapDrag || longPressArmed {
                // Press the left button where the finger went down, then drag.
                longPressArmed = false
                let canStart: Bool
                if preferences.inputMode == .direct {
                    canStart = sendMouseAbs(at: touchDownPoint, force: true)
                } else {
                    canStart = true
                }
                if canStart {
                    singleMode = .drag
                    lastTapTime = 0
                    client?.sendMouseDown(button: "left")
                    haptic(.strong)
                }
            } else if preferences.inputMode == .trackpad {
                singleMode = .pointer
            } else {
                let canH = canPanHorizontally
                let canV = canPanVertically
                if !canH && !canV {
                    singleMode = .scroll
                } else if !canV && abs(totalDy) > abs(totalDx) {
                    singleMode = .vscroll
                } else if !canH && abs(totalDx) > abs(totalDy) {
                    singleMode = .hscroll
                } else {
                    singleMode = .pan
                }
                if singleMode != .pan {
                    // Scroll the content under the finger, not wherever the cursor happens to be.
                    sendMouseAbs(at: touchDownPoint, force: true)
                }
            }
        }

        trackVelocity(dx: dx, dy: dy, timestamp: t.timestamp, since: lastTouchTimestamp)
        switch singleMode {
        case .none:
            break
        case .drag:
            if preferences.inputMode == .direct {
                sendMouseAbs(at: pt, force: false)
            } else {
                sendRelativePointer(delta: CGPoint(x: dx, y: dy), timestamp: t.timestamp)
            }
        case .pointer:
            sendRelativePointer(delta: CGPoint(x: dx, y: dy), timestamp: t.timestamp)
        case .scroll:
            sendScrollDelta(dx, dy)
        case .vscroll:
            sendScrollDelta(0, dy)
        case .hscroll:
            sendScrollDelta(dx, 0)
        case .pan:
            panOffset.x += dx
            panOffset.y += dy
            layoutVideoLayers()
        }
    }

    private func singleEnded(_ t: UITouch, cancelled: Bool) {
        clearLongPress()
        // Touching down paused the ROI update; the glide, if any, requests it when it settles.
        defer {
            if momentumLink == nil { scheduleRoiUpdate(delay: 0.08) }
        }
        let mode = singleMode
        singleMode = .none
        let wasDoubleTap = pendingDoubleTapDrag
        pendingDoubleTapDrag = false

        let wasLongPress = longPressArmed
        longPressArmed = false

        if mode == .drag {
            if preferences.inputMode == .direct, !cancelled {
                sendMouseAbs(at: t.location(in: self), force: true)
            }
            client?.sendMouseUp(button: "left")
            return
        }
        if cancelled { return }
        if wasLongPress {
            client?.sendMouseClick(button: "right", count: 1)
            return
        }
        if touchMoved {
            switch mode {
            case .pan, .scroll, .vscroll, .hscroll:
                startMomentum(mode: mode, releasedAt: t.timestamp)
            default:
                break
            }
            return
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - touchDownTime
        guard elapsed < 0.3 else { return }
        let pt = t.location(in: self)
        if preferences.inputMode == .direct {
            guard sendMouseAbs(at: pt, force: true) else { return }
        }
        if wasDoubleTap {
            client?.sendMouseClick(button: "left", count: 2)
            lastTapTime = 0
        } else {
            client?.sendMouseClick(button: "left", count: 1)
            lastTapTime = CFAbsoluteTimeGetCurrent()
            lastTapPoint = pt
        }
        haptic(.tap)
    }

    // MARK: Two fingers

    private func beginTwoFinger() {
        clearLongPress()
        if singleMode == .drag {
            client?.sendMouseUp(button: "left")
        }
        if singleMode == .pan && zoomScale > 1.08 {
            scheduleRoiUpdate(delay: 0.08)
        }
        singleMode = .none
        pendingDoubleTapDrag = false
        longPressArmed = false
        touchMoved = true
        trackedVelocity = .zero

        guard trackedTouches.count >= 2 else { return }
        let p0 = trackedTouches[0].location(in: self)
        let p1 = trackedTouches[1].location(in: self)
        isTwoFinger = true
        twoMode = .undecided
        twoStartTime = CFAbsoluteTimeGetCurrent()
        twoStartDist = max(hypot(p1.x - p0.x, p1.y - p0.y), 1)
        twoStartMid = CGPoint(x: (p0.x + p1.x) / 2, y: (p0.y + p1.y) / 2)
        twoPrevMid = twoStartMid
        pinchStartScale = zoomScale
        pinchStartOffset = panOffset
    }

    private func twoFingerMoved(_ t0: UITouch, _ t1: UITouch) {
        let p0 = t0.location(in: self)
        let p1 = t1.location(in: self)
        let mid = CGPoint(x: (p0.x + p1.x) / 2, y: (p0.y + p1.y) / 2)
        let dist = hypot(p1.x - p0.x, p1.y - p0.y)
        defer { twoPrevMid = mid }

        if twoMode == .undecided {
            let distDelta = abs(dist - twoStartDist)
            let ratio = dist / twoStartDist
            let midMove = hypot(mid.x - twoStartMid.x, mid.y - twoStartMid.y)
            if distDelta > 16 || ratio > 1.14 || ratio < 0.87 {
                twoMode = .pinch
                roiDebounceWorkItem?.cancel()
            } else if midMove > 10 {
                twoMode = .scroll
                if preferences.inputMode == .direct {
                    sendMouseAbs(at: mid, force: true)
                }
            }
        }

        switch twoMode {
        case .pinch:
            let next = min(max(pinchStartScale * dist / twoStartDist, 1.0), Self.maxZoom)
            let ratio = next / max(pinchStartScale, 0.1)
            let cx = bounds.width / 2
            let cy = bounds.height / 2
            // Keep the content under the pinch midpoint anchored while also following its translation.
            panOffset = CGPoint(
                x: (mid.x - cx) - ((twoStartMid.x - cx) - pinchStartOffset.x) * ratio,
                y: (mid.y - cy) - ((twoStartMid.y - cy) - pinchStartOffset.y) * ratio
            )
            zoomScale = next
            layoutVideoLayers()
            publishZoom()
        case .scroll:
            let dx = mid.x - twoPrevMid.x
            let dy = mid.y - twoPrevMid.y
            // Both fingers are reported in one event; a repeated timestamp would inflate the velocity.
            let timestamp = max(t0.timestamp, t1.timestamp)
            if timestamp > lastTouchTimestamp {
                trackVelocity(dx: dx, dy: dy, timestamp: timestamp, since: lastTouchTimestamp)
                lastTouchTimestamp = timestamp
            }
            sendScrollDelta(dx, dy)
        case .undecided, .none:
            break
        }
    }

    private func endTwoFinger(cancelled: Bool) {
        let mode = twoMode
        let elapsed = CFAbsoluteTimeGetCurrent() - twoStartTime
        isTwoFinger = false
        twoMode = .none

        switch mode {
        case .pinch:
            if zoomScale < 1.05 {
                resetZoom(sendRoiOff: true)
                haptic(.selection)
            } else {
                scheduleRoiUpdate(delay: 0.08)
            }
        case .scroll where !cancelled:
            startMomentum(mode: .scroll, releasedAt: ProcessInfo.processInfo.systemUptime)
        case .undecided where !cancelled && elapsed < 0.3:
            // Two-finger tap -> right click
            if preferences.inputMode == .direct {
                guard sendMouseAbs(at: twoStartMid, force: true) else { return }
            }
            client?.sendMouseClick(button: "right", count: 1)
            haptic(.strong)
        default:
            break
        }
    }

    // MARK: Three fingers

    private func beginThreeFingerIfPossible() {
        // A third finger landing during an established pinch or scroll is accidental.
        guard preferences.threeFingerGestures, !isThreeFinger, isTwoFinger ? twoMode == .undecided : singleMode == .none else {
            if !isTwoFinger && !isThreeFinger { beginTwoFinger() }
            return
        }
        clearLongPress()
        longPressArmed = false
        pendingDoubleTapDrag = false
        singleMode = .none
        isTwoFinger = false
        twoMode = .none
        isThreeFinger = true
        threeFingerFired = false
        threeStartMid = threeFingerMid()
    }

    private func threeFingerMid() -> CGPoint {
        let points = trackedTouches.prefix(3).map { $0.location(in: self) }
        let count = CGFloat(max(points.count, 1))
        return CGPoint(x: points.reduce(0) { $0 + $1.x } / count, y: points.reduce(0) { $0 + $1.y } / count)
    }

    private func threeFingerMoved() {
        guard !threeFingerFired, trackedTouches.count >= 3 else { return }
        let mid = threeFingerMid()
        let dx = mid.x - threeStartMid.x
        let dy = mid.y - threeStartMid.y
        let threshold: CGFloat = 56
        let code: String
        if abs(dx) >= threshold && abs(dx) > abs(dy) * 1.5 {
            code = dx < 0 ? "right" : "left"
        } else if dy <= -threshold && abs(dy) > abs(dx) * 1.5 {
            code = "up"
        } else {
            return
        }
        threeFingerFired = true
        client?.sendKey(code: code, modifiers: ["ctrl"])
        haptic(.selection)
    }

    /// Cancels in-flight gestures (e.g. app backgrounded) and releases any pressed mouse button.
    func cancelActiveGestures() {
        clearLongPress()
        longPressArmed = false
        stopMomentum()
        pendingMouseAbs?.cancel()
        pendingMouseAbs = nil
        pointerFinished(at: nil)
        isThreeFinger = false
        if singleMode == .drag {
            client?.sendMouseUp(button: "left")
        }
        singleMode = .none
        isTwoFinger = false
        twoMode = .none
        // Fingers still down must lift before the next gesture; their pending events are ignored.
        ignoreUntilAllUp = !trackedTouches.isEmpty
    }
}

// MARK: - SwiftUI bridge

struct RemoteViewportRepresentable: UIViewRepresentable {
    @ObservedObject var model: AppViewModel

    final class Coordinator {
        var lastDisplays: [RemoteDisplayInfo] = []
        var lastDesktopBounds: CGRect = .zero
        var lastResetTrigger = 0
        var lastKeyboardVisible = false
        let lightHaptic = UIImpactFeedbackGenerator(style: .light)
        let strongHaptic = UIImpactFeedbackGenerator(style: .medium)
        let selectionHaptic = UISelectionFeedbackGenerator()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> RemoteViewportView {
        let view = RemoteViewportView(frame: .zero)
        let coordinator = context.coordinator
        view.client = model.client
        view.rendererHub = model.rendererHub
        view.transformState = model.transformState
        view.keyboardForwarder = model.keyboard
        view.preferences = model.preferences
        view.displays = model.renderDisplays
        view.desktopBounds = model.desktopBounds
        view.onHaptic = { kind in
            switch kind {
            case .tap: coordinator.lightHaptic.impactOccurred()
            case .strong: coordinator.strongHaptic.impactOccurred()
            case .selection: coordinator.selectionHaptic.selectionChanged()
            }
        }
        view.keyInputView.onFocusChange = { [weak model] focused in
            DispatchQueue.main.async {
                guard let model, model.softKeyboardVisible != focused else { return }
                model.softKeyboardVisible = focused
            }
        }
        model.rendererHub.attach(hostView: view, displays: model.renderDisplays)
        model.viewportCommands = ViewportCommands(
            resetZoom: { [weak view] in view?.resetZoom(sendRoiOff: true) },
            cancelGestures: { [weak view] in view?.cancelActiveGestures() },
            resyncRoi: { [weak view] in view?.resyncRoi() },
            reclaimKeyboardFocus: { [weak view] in view?.reclaimKeyboardFocusIfIdle() }
        )
        coordinator.lastDisplays = model.renderDisplays
        coordinator.lastDesktopBounds = model.desktopBounds
        coordinator.lastResetTrigger = model.resetZoomTrigger
        return view
    }

    func updateUIView(_ view: RemoteViewportView, context: Context) {
        let coordinator = context.coordinator
        view.preferences = model.preferences
        view.displays = model.renderDisplays
        view.desktopBounds = model.desktopBounds

        if coordinator.lastDisplays != model.renderDisplays || coordinator.lastDesktopBounds != model.desktopBounds {
            coordinator.lastDisplays = model.renderDisplays
            coordinator.lastDesktopBounds = model.desktopBounds
            view.resetZoom(sendRoiOff: true)
            model.rendererHub.attach(hostView: view, displays: model.renderDisplays)
        }
        if coordinator.lastResetTrigger != model.resetZoomTrigger {
            coordinator.lastResetTrigger = model.resetZoomTrigger
            view.resetZoom(sendRoiOff: true)
        }
        if coordinator.lastKeyboardVisible != model.softKeyboardRequested {
            coordinator.lastKeyboardVisible = model.softKeyboardRequested
            // Changing the first responder inside a SwiftUI update re-enters its focus system and hangs the app.
            DispatchQueue.main.async { [weak view, weak model] in
                guard let view, let model else { return }
                view.setSoftKeyboardVisible(model.softKeyboardRequested)
            }
        }
    }
}

/// Imperative hooks from the view model into the live viewport.
struct ViewportCommands {
    var resetZoom: () -> Void
    var cancelGestures: () -> Void
    var resyncRoi: () -> Void
    var reclaimKeyboardFocus: () -> Void
}
