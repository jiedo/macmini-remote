import SwiftUI
import AppKit
import CoreGraphics

/// Observable zoom/ROI state shared between KVMViewportNSView and the SwiftUI overlay toolbar.
final class ViewportTransformState: ObservableObject {
    @Published var zoomScale: CGFloat = 1.0
    @Published var roiActive: Bool = false
    @Published var activeResolutionText: String = ""
}

/// Manages per-display video layer controllers and routes incoming H.264 packets on the main thread.
final class VideoRendererHub {
    private var controllers: [Int: DisplayVideoLayerController] = [:]
    private weak var activeHostView: KVMViewportNSView?
    private var activeDisplayIndex: Int = 0

    var onRequestKeyFrame: ((Int) -> Void)?
    var onActiveFrameResolution: ((Int, Int, Bool) -> Void)?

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

    func attach(hostView: KVMViewportNSView, displayIndex: Int) {
        activeHostView = hostView
        activeDisplayIndex = displayIndex
        hostView.attachLayerController(controller(for: displayIndex))
    }

    func switchDisplay(to displayIndex: Int) {
        activeDisplayIndex = displayIndex
        if let host = activeHostView {
            host.attachLayerController(controller(for: displayIndex))
        }
    }

    func enqueue(_ packet: H264VideoPacket) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let ctrl = self.controller(for: packet.displayIndex)
            ctrl.enqueue(packet)
            if packet.displayIndex == self.activeDisplayIndex {
                self.onActiveFrameResolution?(packet.width, packet.height, packet.isRoi)
            }
        }
    }

    func hideRoi(for displayIndex: Int) {
        DispatchQueue.main.async { [weak self] in
            self?.controllers[displayIndex]?.hideRoi()
        }
    }

    func resetAll() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for ctrl in self.controllers.values {
                ctrl.reset()
            }
        }
    }
}

/// High-performance AppKit viewport hosting the hardware H.264 AVSampleBufferDisplayLayer,
/// absolute pointer mapping, MacBook trackpad smooth scrolling & pinch-to-zoom ROI, and KVM keyboard capture.
final class KVMViewportNSView: NSView {
    weak var client: RemoteClient?
    var transformState: ViewportTransformState?

    var currentDisplay: RemoteDisplayInfo = RemoteDisplayInfo(index: 0, name: "主屏", x: 0, y: 0, width: 1920, height: 1080) {
        didSet {
            if oldValue != currentDisplay {
                resetZoom(sendRoiOff: false)
                needsLayout = true
            }
        }
    }
    var desktopBounds: CGRect = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    var kvmCaptureEnabled: Bool = true
    var onEscapeHatch: (() -> Void)?
    var onTopEdgeHover: ((Bool) -> Void)?

    private weak var layerController: DisplayVideoLayerController?
    private var trackingArea: NSTrackingArea?
    private var localKeyMonitor: Any?

    // Zoom & pan state
    private var zoomScale: CGFloat = 1.0
    private var panOffset: CGPoint = .zero
    private var roiDebounceWorkItem: DispatchWorkItem?
    private var isRoiSentActive: Bool = false

    // Mouse move throttling (~120Hz)
    private var lastMouseMoveSentAt: CFAbsoluteTime = 0
    private var lastTopHoverState: Bool = false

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
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        roiDebounceWorkItem?.cancel()
    }

    func attachLayerController(_ controller: DisplayVideoLayerController) {
        if layerController === controller {
            layoutVideoLayers()
            return
        }
        layerController?.containerLayer.removeFromSuperlayer()
        layerController = controller
        if let rootLayer = self.layer {
            rootLayer.addSublayer(controller.containerLayer)
        }
        updateBackingScale()
        layoutVideoLayers()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBackingScale()
        window?.acceptsMouseMovedEvents = true
        window?.makeFirstResponder(self)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingScale()
    }

    private func updateBackingScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        layer?.contentsScale = scale
        layerController?.updateBackingScale(scale)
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

    // MARK: - Geometry & Zoom / ROI

    private func baseFittedRect() -> CGRect {
        let viewW = max(bounds.width, 1)
        let viewH = max(bounds.height, 1)
        let aspect = currentDisplay.aspectRatio
        let viewAspect = viewW / viewH

        let fitW: CGFloat
        let fitH: CGFloat
        if viewAspect > aspect {
            fitH = viewH
            fitW = fitH * aspect
        } else {
            fitW = viewW
            fitH = fitW / aspect
        }
        return CGRect(
            x: (viewW - fitW) * 0.5,
            y: (viewH - fitH) * 0.5,
            width: fitW,
            height: fitH
        )
    }

    private func currentVideoRect() -> CGRect {
        let base = baseFittedRect()
        let scaledW = base.width * zoomScale
        let scaledH = base.height * zoomScale
        let x = (bounds.width - scaledW) * 0.5 + panOffset.x
        let y = (bounds.height - scaledH) * 0.5 + panOffset.y
        return CGRect(x: x, y: y, width: scaledW, height: scaledH)
    }

    private func clampPanOffset() {
        let base = baseFittedRect()
        let scaledW = base.width * zoomScale
        let scaledH = base.height * zoomScale
        let maxPanX = max(0, (scaledW - bounds.width) * 0.5)
        let maxPanY = max(0, (scaledH - bounds.height) * 0.5)
        panOffset.x = min(max(panOffset.x, -maxPanX), maxPanX)
        panOffset.y = min(max(panOffset.y, -maxPanY), maxPanY)
    }

    private func layoutVideoLayers() {
        clampPanOffset()
        guard let ctrl = layerController else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ctrl.containerLayer.frame = bounds
        CATransaction.commit()
        ctrl.layout(videoRect: currentVideoRect())
    }

    func resetZoom(sendRoiOff: Bool = true) {
        zoomScale = 1.0
        panOffset = .zero
        layoutVideoLayers()
        transformState?.zoomScale = 1.0
        roiDebounceWorkItem?.cancel()
        if sendRoiOff && isRoiSentActive {
            isRoiSentActive = false
            transformState?.roiActive = false
            layerController?.hideRoi()
            client?.sendSetRoi(active: false, displayIndex: currentDisplay.index, rect: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
    }

    private func scheduleRoiUpdate() {
        roiDebounceWorkItem?.cancel()

        if zoomScale <= 1.08 {
            if isRoiSentActive {
                isRoiSentActive = false
                transformState?.roiActive = false
                layerController?.hideRoi()
                client?.sendSetRoi(active: false, displayIndex: currentDisplay.index, rect: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            return
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let videoRect = self.currentVideoRect()
            guard videoRect.width > 1, videoRect.height > 1 else { return }

            let visibleInVideo = videoRect.intersection(self.bounds)
            guard !visibleInVideo.isEmpty else { return }

            let nx = min(max((visibleInVideo.minX - videoRect.minX) / videoRect.width, 0.0), 0.95)
            let ny = min(max((visibleInVideo.minY - videoRect.minY) / videoRect.height, 0.0), 0.95)
            let nw = min(max(visibleInVideo.width / videoRect.width, 0.05), 1.0 - nx)
            let nh = min(max(visibleInVideo.height / videoRect.height, 0.05), 1.0 - ny)

            // Add a small 4% margin around the visible viewport so subtle pans stay crisp
            let padX = nw * 0.04
            let padY = nh * 0.04
            let rx = max(0.0, nx - padX)
            let ry = max(0.0, ny - padY)
            let rw = min(1.0 - rx, nw + padX * 2)
            let rh = min(1.0 - ry, nh + padY * 2)

            self.isRoiSentActive = true
            self.transformState?.roiActive = true
            self.client?.sendSetRoi(
                active: true,
                displayIndex: self.currentDisplay.index,
                rect: CGRect(x: rx, y: ry, width: rw, height: rh)
            )
        }
        roiDebounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: work)
    }

    // MARK: - Trackpad Pinch-to-Zoom & Smooth Scroll

    override func magnify(with event: NSEvent) {
        let anchor = convert(event.locationInWindow, from: nil)
        let oldScale = zoomScale
        let newScale = min(max(oldScale * (1.0 + event.magnification), 1.0), 4.0)
        guard abs(newScale - oldScale) > 0.0005 else { return }

        // Keep the point under the cursor fixed while zooming
        let oldRect = currentVideoRect()
        let relX = oldRect.width > 0 ? (anchor.x - oldRect.minX) / oldRect.width : 0.5
        let relY = oldRect.height > 0 ? (anchor.y - oldRect.minY) / oldRect.height : 0.5

        zoomScale = newScale
        let base = baseFittedRect()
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
        // When zoomed in, holding Option + two-finger scroll pans the zoomed viewport
        if zoomScale > 1.05 && event.modifierFlags.contains(.option) {
            let mult: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 12.0
            panOffset.x += event.scrollingDeltaX * mult
            panOffset.y += event.scrollingDeltaY * mult
            layoutVideoLayers()
            scheduleRoiUpdate()
            return
        }

        guard let client else { return }
        let dx: Double
        let dy: Double
        if event.hasPreciseScrollingDeltas {
            // Trackpad precise pixel deltas -> scale gently for server's 120Hz smooth-scroll interpolator
            dx = Double(event.scrollingDeltaX) * 0.35
            dy = Double(event.scrollingDeltaY) * 0.35
        } else {
            dx = Double(event.scrollingDeltaX) * 6.0
            dy = Double(event.scrollingDeltaY) * 6.0
        }
        if abs(dx) > 0.01 || abs(dy) > 0.01 {
            client.sendScroll(dx: dx, dy: dy)
        }
    }

    // MARK: - Pointer Coordinate Mapping & Mouse Events

    private func sendAbsoluteCursor(for event: NSEvent, force: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        if !force && (now - lastMouseMoveSentAt) < 0.008 {
            return
        }

        let pt = convert(event.locationInWindow, from: nil)
        let isNearTop = pt.y <= 36
        if isNearTop != lastTopHoverState {
            lastTopHoverState = isNearTop
            onTopEdgeHover?(isNearTop)
        }

        let videoRect = currentVideoRect()
        guard videoRect.width > 1, videoRect.height > 1 else { return }

        let localNx = min(max((pt.x - videoRect.minX) / videoRect.width, 0.0), 1.0)
        let localNy = min(max((pt.y - videoRect.minY) / videoRect.height, 0.0), 1.0)

        let dispFrame = currentDisplay.frame
        let globalX = dispFrame.minX + localNx * dispFrame.width
        let globalY = dispFrame.minY + localNy * dispFrame.height

        let union = desktopBounds
        let globalNx = min(max((globalX - union.minX) / max(union.width, 1), 0.0), 1.0)
        let globalNy = min(max((globalY - union.minY) / max(union.height, 1), 0.0), 1.0)

        lastMouseMoveSentAt = now
        client?.sendMouseAbs(nx: Double(globalNx), ny: Double(globalNy))
    }

    override func mouseMoved(with event: NSEvent) {
        sendAbsoluteCursor(for: event, force: false)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendAbsoluteCursor(for: event, force: true)
        client?.sendMouseDown(button: "left")
    }

    override func mouseUp(with event: NSEvent) {
        sendAbsoluteCursor(for: event, force: true)
        client?.sendMouseUp(button: "left")
    }

    override func mouseDragged(with event: NSEvent) {
        sendAbsoluteCursor(for: event, force: false)
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendAbsoluteCursor(for: event, force: true)
        client?.sendMouseDown(button: "right")
    }

    override func rightMouseUp(with event: NSEvent) {
        sendAbsoluteCursor(for: event, force: true)
        client?.sendMouseUp(button: "right")
    }

    override func rightMouseDragged(with event: NSEvent) {
        sendAbsoluteCursor(for: event, force: false)
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendAbsoluteCursor(for: event, force: true)
        client?.sendMouseDown(button: "middle")
    }

    override func otherMouseUp(with event: NSEvent) {
        sendAbsoluteCursor(for: event, force: true)
        client?.sendMouseUp(button: "middle")
    }

    override func otherMouseDragged(with event: NSEvent) {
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
                if let modName = KeyMapper.modifierName(for: keyCode) {
                    let isDown = KeyMapper.isModifierDown(keyCode: keyCode, flags: flags)
                    self.client?.sendKeyEvent(code: modName, down: isDown)
                    return nil
                }
            case .keyDown:
                if let keyName = KeyMapper.keyName(for: keyCode) {
                    let mods = KeyMapper.modifiers(from: flags)
                    self.client?.sendKeyEvent(code: keyName, down: true, modifiers: mods)
                    return nil
                }
            case .keyUp:
                if let keyName = KeyMapper.keyName(for: keyCode) {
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
    let display: RemoteDisplayInfo
    let desktopBounds: CGRect
    let kvmCaptureEnabled: Bool
    let resetZoomTrigger: Int
    let onEscapeHatch: () -> Void
    let onTopEdgeHover: (Bool) -> Void

    final class Coordinator {
        var lastResetTrigger: Int = 0
        var lastDisplayIndex: Int = -1
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> KVMViewportNSView {
        let view = KVMViewportNSView(frame: .zero)
        view.client = client
        view.transformState = transformState
        view.currentDisplay = display
        view.desktopBounds = desktopBounds
        view.kvmCaptureEnabled = kvmCaptureEnabled
        view.onEscapeHatch = onEscapeHatch
        view.onTopEdgeHover = onTopEdgeHover
        rendererHub.attach(hostView: view, displayIndex: display.index)
        context.coordinator.lastDisplayIndex = display.index
        context.coordinator.lastResetTrigger = resetZoomTrigger
        return view
    }

    func updateNSView(_ nsView: KVMViewportNSView, context: Context) {
        nsView.client = client
        nsView.transformState = transformState
        nsView.currentDisplay = display
        nsView.desktopBounds = desktopBounds
        nsView.kvmCaptureEnabled = kvmCaptureEnabled
        nsView.onEscapeHatch = onEscapeHatch
        nsView.onTopEdgeHover = onTopEdgeHover

        if context.coordinator.lastDisplayIndex != display.index {
            context.coordinator.lastDisplayIndex = display.index
            rendererHub.attach(hostView: nsView, displayIndex: display.index)
        }
        if context.coordinator.lastResetTrigger != resetZoomTrigger {
            context.coordinator.lastResetTrigger = resetZoomTrigger
            nsView.resetZoom(sendRoiOff: true)
        }
    }
}
