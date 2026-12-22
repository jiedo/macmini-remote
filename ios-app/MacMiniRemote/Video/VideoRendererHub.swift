import UIKit
import Combine

/// Observable zoom/ROI state shared between `RemoteViewportView` and the SwiftUI overlay.
final class ViewportTransformState: ObservableObject {
    @Published var zoomScale: CGFloat = 1.0
    @Published var roiActive: Bool = false
    @Published var activeResolutionText: String = ""
    @Published var hasRenderedFrame: Bool = false
}

/// Owns one `DisplayVideoLayerController` per remote display and routes incoming H.264 packets
/// onto the main thread. All displays are composited on one unified desktop canvas.
final class VideoRendererHub {
    private var controllers: [Int: DisplayVideoLayerController] = [:]
    private weak var hostView: RemoteViewportView?
    private var displayResolutions: [Int: (w: Int, h: Int)] = [:]

    var onRequestKeyFrame: ((Int) -> Void)?
    var onResolutionSummaryChange: ((String) -> Void)?
    var onFirstFrame: (() -> Void)?
    private var deliveredFirstFrame = false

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

    func attach(hostView: RemoteViewportView, displays: [RemoteDisplayInfo]) {
        self.hostView = hostView
        let activeIndices = Set(displays.map(\.index))
        for (idx, ctrl) in controllers where !activeIndices.contains(idx) {
            ctrl.reset()
            ctrl.containerLayer.removeFromSuperlayer()
        }
        controllers = controllers.filter { activeIndices.contains($0.key) }
        displayResolutions = displayResolutions.filter { activeIndices.contains($0.key) }
        publishResolutionSummary()

        let pairs: [(RemoteDisplayInfo, DisplayVideoLayerController)] = displays.map { disp in
            (disp, controller(for: disp.index))
        }
        hostView.attachDisplayLayers(pairs)
    }

    func enqueue(_ packet: H264VideoPacket) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let ctrl = self.controller(for: packet.displayIndex)
            ctrl.enqueue(packet)
            if packet.isRoi {
                self.onResolutionSummaryChange?("\(packet.width)×\(packet.height) 高清")
            } else {
                self.displayResolutions[packet.displayIndex] = (packet.width, packet.height)
                self.publishResolutionSummary()
                if !self.deliveredFirstFrame, ctrl.hasFrame {
                    self.deliveredFirstFrame = true
                    self.onFirstFrame?()
                }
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
            self?.controllers.values.forEach { $0.hideRoi() }
        }
    }

    func updateBackingScale(_ scale: CGFloat) {
        controllers.values.forEach { $0.updateBackingScale(scale) }
    }

    /// Drops decoded frames and decoder state (topology change, reconnect, disconnect).
    func resetAll() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.deliveredFirstFrame = false
            self.displayResolutions.removeAll()
            self.publishResolutionSummary()
            self.controllers.values.forEach { $0.reset() }
        }
    }

    /// Prepares for a new link while the last picture stays on screen.
    func resetDecoders() {
        DispatchQueue.main.async { [weak self] in
            self?.controllers.values.forEach { $0.resetDecoders() }
        }
    }

    private func publishResolutionSummary() {
        let summary = displayResolutions
            .sorted { $0.key < $1.key }
            .map { "\($0.value.w)×\($0.value.h)" }
            .joined(separator: " + ")
        onResolutionSummaryChange?(summary)
    }
}
