import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreGraphics
import AVFoundation

/// Per-display ScreenCaptureKit + hardware H.264 encoder session.
/// Only display 0 captures system audio so multi-display streaming never duplicates audio.
private final class DisplayCaptureSession: NSObject, SCStreamOutput, SCStreamDelegate {
    let displayIndex: Int
    private var stream: SCStream?
    private let videoQueue: DispatchQueue
    private let audioQueue: DispatchQueue
    private let h264Encoder = H264HardwareEncoder()
    private let stateLock = NSLock()

    private var appliedDisplayID: CGDirectDisplayID = 0
    private var appliedExcludeSelfApp: Bool = false
    private var appliedWidth: Int = 1280
    private var appliedHeight: Int = 720
    private var appliedFPS: Int = 15
    private var appliedQuality: CGFloat = 0.50
    private var appliedRoiActive = false
    private var appliedRoiRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    private var sendVideo = false
    private var sendAudio = false
    private var videoPaused = false
    private var isRunning = false
    private var isReconfiguring = false
    private var lastFrameTime: CFTimeInterval = 0
    private var minInterval: CFTimeInterval = 1.0 / 15.0

    var onH264Frame: ((_ displayIndex: Int, _ data: Data, _ isKeyFrame: Bool, _ width: Int, _ height: Int) -> Void)?
    var onH264RoiFrame: ((_ displayIndex: Int, _ rect: CGRect, _ data: Data, _ isKeyFrame: Bool, _ width: Int, _ height: Int) -> Void)?
    var onAudioSample: ((CMSampleBuffer) -> Void)?
    var onError: ((String) -> Void)?

    init(displayIndex: Int, audioQueue: DispatchQueue) {
        self.displayIndex = displayIndex
        self.videoQueue = DispatchQueue(label: "com.macminiremote.video.\(displayIndex)", qos: .userInteractive)
        self.audioQueue = audioQueue
        super.init()
        h264Encoder.onEncodedFrame = { [weak self] frame in
            guard let self else { return }
            if frame.isRoi {
                self.onH264RoiFrame?(self.displayIndex, frame.roiRect, frame.data, frame.isKeyFrame, frame.width, frame.height)
            } else {
                self.onH264Frame?(self.displayIndex, frame.data, frame.isKeyFrame, frame.width, frame.height)
            }
        }
    }

    func requestKeyFrame() {
        h264Encoder.requestKeyFrame()
    }

    func setVideoPaused(_ paused: Bool) {
        stateLock.withLock {
            videoPaused = paused
        }
    }

    func beginReconfigure() {
        stateLock.withLock {
            isReconfiguring = true
        }
    }

    func resetEncoderState() {
        h264Encoder.invalidate()
        stateLock.withLock {
            appliedRoiActive = false
            appliedRoiRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        }
    }

    func configure(
        display: SCDisplay,
        filter: SCContentFilter,
        excludeSelfApp: Bool,
        captureVideo: Bool,
        captureAudio: Bool,
        fps: Int,
        targetWidth: Int,
        wantRoi: Bool,
        roiRect: CGRect,
        baseQuality: CGFloat,
        captureCursor: Bool,
        videoPaused: Bool = false
    ) async throws {
        stateLock.withLock {
            sendVideo = captureVideo
            sendAudio = captureAudio
            minInterval = 1.0 / Double(max(fps, 1))
        }

        let displayW = Double(max(display.width, 1))
        let displayH = Double(max(display.height, 1))
        let displayMode = CGDisplayCopyDisplayMode(display.displayID)
        let nativePixelW = Double(displayMode?.pixelWidth ?? display.width)
        let nativePixelH = Double(displayMode?.pixelHeight ?? display.height)
        let backingScaleX = max(1.0, nativePixelW / displayW)
        let backingScaleY = max(1.0, nativePixelH / displayH)

        let config = SCStreamConfiguration()
        let scaledW: Int
        let scaledH: Int
        let nextAppliedRoiActive: Bool
        let nextAppliedRoiRect: CGRect

        if wantRoi {
            let rawX = floor(displayW * roiRect.origin.x)
            let rawY = floor(displayH * roiRect.origin.y)
            let srcX = min(max(rawX, 0.0), max(0.0, displayW - 64.0))
            let srcY = min(max(rawY, 0.0), max(0.0, displayH - 64.0))
            let srcW = min(max(ceil(displayW * roiRect.width), 64.0), displayW - srcX)
            let srcH = min(max(ceil(displayH * roiRect.height), 64.0), displayH - srcY)
            config.sourceRect = CGRect(x: srcX, y: srcY, width: srcW, height: srcH)

            let roiNativeW = srcW * backingScaleX
            let roiNativeH = srcH * backingScaleY
            // Orientation-agnostic ROI pixel cap: match full-screen's display aspect so portrait 4K
            // monitors aren't crushed by a landscape-only height cap (always keep 1:1 Retina pixels up to maxStreamWidth).
            let maxDim = Double(min(ScreenAudioStreamer.maxStreamWidth, max(targetWidth, 1920)))
            let scaleFactor = min(maxDim / max(roiNativeW, 1.0), maxDim / max(roiNativeH, 1.0), 1.0)
            scaledW = max(64, (Int(round(roiNativeW * scaleFactor)) / 2) * 2)
            scaledH = max(64, (Int(round(roiNativeH * scaleFactor)) / 2) * 2)

            nextAppliedRoiActive = true
            nextAppliedRoiRect = CGRect(
                x: srcX / displayW,
                y: srcY / displayH,
                width: srcW / displayW,
                height: srcH / displayH
            )
        } else {
            config.sourceRect = .zero
            let aspect = displayH / displayW
            let rawW = Double(targetWidth)
            let rawH = rawW * aspect
            // Keep H.264 dimensions within hardware-safe 4K long-edge bounds and never upscale past native Retina pixels
            // (so portrait 720×1280 HiDPI streams at exact 1:1 1440×2560 rather than upscaling to 2160×3840).
            let nativeLimitScale = min(nativePixelW / max(rawW, 1.0), nativePixelH / max(rawH, 1.0))
            let clampScale = min(1.0, 3840.0 / max(rawW, rawH), nativeLimitScale)
            scaledW = max(2, (Int(round(rawW * clampScale)) / 2) * 2)
            scaledH = max(2, (Int(round(rawH * clampScale)) / 2) * 2)
            nextAppliedRoiActive = false
            nextAppliedRoiRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        }

        config.width = scaledW
        config.height = scaledH
        config.scalesToFit = true
        if #available(macOS 14.0, *) {
            config.captureResolution = .best
        }
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.queueDepth = 3
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorSpaceName = CGColorSpace.sRGB
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        if #available(macOS 15.0, *) {
            config.captureDynamicRange = .SDR
        }
        config.showsCursor = captureCursor
        config.capturesAudio = captureAudio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2

        if Task.isCancelled { return }

        if let existing = stream, isRunning {
            stateLock.withLock {
                isReconfiguring = true
            }
            do {
                if display.displayID != appliedDisplayID || excludeSelfApp != appliedExcludeSelfApp {
                    try await existing.updateContentFilter(filter)
                    appliedDisplayID = display.displayID
                    appliedExcludeSelfApp = excludeSelfApp
                }
                try await existing.updateConfiguration(config)
                h264Encoder.requestKeyFrame()
                stateLock.withLock {
                    appliedRoiActive = nextAppliedRoiActive
                    appliedRoiRect = nextAppliedRoiRect
                    appliedQuality = baseQuality
                    appliedWidth = scaledW
                    appliedHeight = scaledH
                    appliedFPS = fps
                    lastFrameTime = 0
                    self.videoPaused = videoPaused
                    isReconfiguring = false
                }
            } catch {
                // Existing SCStream can become invalid after display sleep/wake; tear it down and recreate below.
                stateLock.withLock {
                    isReconfiguring = false
                }
                stream = nil
                appliedDisplayID = 0
                appliedExcludeSelfApp = false
                isRunning = false
                h264Encoder.invalidate()
                try? await existing.stopCapture()
            }
            if isRunning {
                return
            }
        }

        h264Encoder.requestKeyFrame()
        stateLock.withLock {
            appliedRoiActive = nextAppliedRoiActive
            appliedRoiRect = nextAppliedRoiRect
            appliedQuality = baseQuality
            appliedWidth = scaledW
            appliedHeight = scaledH
            appliedFPS = fps
            lastFrameTime = 0
            self.videoPaused = videoPaused
            isReconfiguring = false
        }

        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if captureAudio {
            try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        }
        try await newStream.startCapture()
        stream = newStream
        appliedDisplayID = display.displayID
        appliedExcludeSelfApp = excludeSelfApp
        isRunning = true
    }

    func stop() async {
        h264Encoder.invalidate()
        guard let existing = stream else { return }
        stream = nil
        appliedDisplayID = 0
        appliedExcludeSelfApp = false
        isRunning = false
        stateLock.withLock {
            isReconfiguring = false
        }
        do {
            try await existing.stopCapture()
        } catch {
            // Ignore stop errors
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            // Skip ScreenCaptureKit idle/blank/suspended frames (VFR = 0 bytes/s when screen is static)
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
               let statusRaw = attachments.first?[.status] as? Int,
               let status = SCFrameStatus(rawValue: statusRaw),
               status != .complete {
                return
            }
            stateLock.lock()
            if !sendVideo || isReconfiguring || videoPaused {
                stateLock.unlock()
                return
            }
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastFrameTime < minInterval * 0.85 {
                stateLock.unlock()
                return
            }
            lastFrameTime = now
            let isRoi = appliedRoiActive
            let roiRect = appliedRoiRect
            let quality = appliedQuality
            let targetW = appliedWidth
            let targetH = appliedHeight
            let targetFPS = appliedFPS
            stateLock.unlock()

            guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let bufW = CVPixelBufferGetWidth(imageBuffer)
            let bufH = CVPixelBufferGetHeight(imageBuffer)
            h264Encoder.encode(
                pixelBuffer: imageBuffer,
                presentationTimeStamp: pts,
                width: bufW > 0 ? bufW : targetW,
                height: bufH > 0 ? bufH : targetH,
                fps: targetFPS,
                quality: quality,
                isRoi: isRoi,
                roiRect: roiRect
            )
        case .audio:
            let shouldSendAudio = stateLock.withLock { sendAudio }
            guard shouldSendAudio else { return }
            onAudioSample?(sampleBuffer)
        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        isRunning = false
        onError?("屏幕 \(displayIndex + 1) 采集已停止: \(error.localizedDescription)")
    }
}

/// Captures all macOS displays simultaneously (hardware H.264 full-screen + targeted ROI)
/// and system audio (16kHz mono IMA-ADPCM) using ScreenCaptureKit, excluding this app's own audio
/// to prevent feedback loops with BlackHole 2ch.
final class ScreenAudioStreamer {
    static let maxDisplays = 4
    static let maxStreamWidth = 2940

    private let audioQueue = DispatchQueue(label: "com.macminiremote.audio", qos: .userInteractive)
    private var sessions: [Int: DisplayCaptureSession] = [:]

    var onH264Frame: ((_ displayIndex: Int, _ data: Data, _ isKeyFrame: Bool, _ width: Int, _ height: Int) -> Void)?
    var onH264RoiFrame: ((_ displayIndex: Int, _ rect: CGRect, _ data: Data, _ isKeyFrame: Bool, _ width: Int, _ height: Int) -> Void)?
    var onAudioADPCM: ((Data) -> Void)?
    var onError: ((String) -> Void)?

    private var adpcmStepIndex = 0
    private var downlinkVadHangoverSamples = 0
    private let downlinkVadPeakThreshold = 32
    private let downlinkVadHangoverDurationSamples = 4_800 // 300ms @ 16kHz

    private var streamQuality: CGFloat = 0.50
    private var sendVideo = false
    private var sendAudio = false
    private var videoPaused = false
    private var lastFPS: Int = 15
    private var lastWidth: Int = 1280
    private var showsCursor: Bool = false
    private var roiActive = false
    private var roiDisplayIndex: Int = 0
    private var normalizedRoiRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    private var excludeSelfApp: Bool = false
    private var reconfigureTask: Task<Void, Never>?

    func requestKeyFrame(displayIndex: Int? = nil) {
        if let idx = displayIndex {
            sessions[idx]?.requestKeyFrame()
        } else {
            for session in sessions.values {
                session.requestKeyFrame()
            }
        }
    }

    func setVideoPaused(_ paused: Bool) {
        videoPaused = paused
        for session in sessions.values {
            session.setVideoPaused(paused)
        }
    }

    /// Rebuilds encoder state and reconfigures/restarts capture streams after macOS wakes from display sleep
    /// or finishes a display profile switch.
    func recoverAfterDisplayWake(unpauseVideo: Bool = false) {
        if unpauseVideo {
            videoPaused = false
        }
        guard sendVideo || sendAudio else {
            if unpauseVideo {
                for session in sessions.values {
                    session.setVideoPaused(false)
                }
            }
            return
        }
        for session in sessions.values {
            session.beginReconfigure()
            session.resetEncoderState()
        }
        scheduleReconfigure()
    }

    static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func requestScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
    }

    func setRoi(active: Bool, displayIndex: Int, x: Double, y: Double, width: Double, height: Double) {
        if !active {
            let wasActive = roiActive
            roiActive = false
            normalizedRoiRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            if wasActive && (sendVideo || sendAudio) {
                scheduleReconfigure()
            }
            return
        }
        let rx = min(max(x, 0.0), 0.95)
        let ry = min(max(y, 0.0), 0.95)
        let rw = min(max(width, 0.05), 1.0 - rx)
        let rh = min(max(height, 0.05), 1.0 - ry)
        if rw >= 0.96 && rh >= 0.96 {
            setRoi(active: false, displayIndex: displayIndex, x: 0, y: 0, width: 1, height: 1)
            return
        }
        roiActive = true
        roiDisplayIndex = max(0, displayIndex)
        normalizedRoiRect = CGRect(x: rx, y: ry, width: rw, height: rh)
        if sendVideo || sendAudio {
            scheduleReconfigure()
        }
    }

    func resetState() {
        videoPaused = false
        roiActive = false
        roiDisplayIndex = 0
        normalizedRoiRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        showsCursor = false
        for session in sessions.values {
            session.resetEncoderState()
        }
        audioQueue.async { [weak self] in
            self?.adpcmStepIndex = 0
            self?.downlinkVadHangoverSamples = 0
        }
    }

    func updateConfig(screen: Bool, downlinkAudio: Bool, fps: Int, quality: Double, width: Int, showsCursor: Bool? = nil, unpauseVideo: Bool = false) {
        if unpauseVideo {
            for session in sessions.values {
                session.beginReconfigure()
                session.resetEncoderState()
            }
            videoPaused = false
        }
        sendVideo = screen
        sendAudio = downlinkAudio
        streamQuality = CGFloat(min(max(quality, 0.15), 0.9))
        lastFPS = min(max(fps, 1), 30)
        lastWidth = min(max(width, 320), Self.maxStreamWidth)
        if let showsCursor {
            self.showsCursor = showsCursor
        }

        if !screen && !downlinkAudio {
            reconfigureTask?.cancel()
            reconfigureTask = nil
            Task { await stop() }
            return
        }

        scheduleReconfigure()
    }

    /// Toggles process-level exclusion of this app's windows (e.g. local privacy curtain overlays) from capture.
    func setExcludeSelfApp(_ exclude: Bool, onApplied: (() -> Void)? = nil) {
        excludeSelfApp = exclude
        if sendVideo || sendAudio {
            scheduleReconfigure(onComplete: onApplied)
        } else {
            onApplied?()
        }
    }

    private func scheduleReconfigure(onComplete: (() -> Void)? = nil) {
        reconfigureTask?.cancel()
        let captureVideo = sendVideo
        let captureAudio = sendAudio
        let fps = lastFPS
        let targetWidth = lastWidth
        let wantRoi = roiActive
        let targetRoiDisplay = roiDisplayIndex
        let roiRect = normalizedRoiRect
        let baseQuality = streamQuality
        let captureCursor = showsCursor
        let shouldExcludeSelf = excludeSelfApp
        let isVideoPaused = videoPaused
        reconfigureTask = Task { [weak self] in
            guard let self, !Task.isCancelled else {
                onComplete?()
                return
            }
            await self.startOrReconfigure(
                captureVideo: captureVideo,
                captureAudio: captureAudio,
                fps: fps,
                targetWidth: targetWidth,
                wantRoi: wantRoi,
                roiDisplayIndex: targetRoiDisplay,
                roiRect: roiRect,
                baseQuality: baseQuality,
                captureCursor: captureCursor,
                excludeSelfApp: shouldExcludeSelf,
                videoPaused: isVideoPaused
            )
            onComplete?()
        }
    }

    private func startOrReconfigure(
        captureVideo: Bool,
        captureAudio: Bool,
        fps: Int,
        targetWidth: Int,
        wantRoi: Bool,
        roiDisplayIndex: Int,
        roiRect: CGRect,
        baseQuality: CGFloat,
        captureCursor: Bool,
        excludeSelfApp: Bool,
        videoPaused: Bool
    ) async {
        do {
            // Use onScreenWindowsOnly: false so this menu-bar app is always discoverable in applications/windows
            // even before privacy curtain windows become opaque.
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            if Task.isCancelled { return }

            let orderedDisplays = Array(InputController.listDisplays().prefix(Self.maxDisplays))
            var matchedDisplays: [(index: Int, scDisplay: SCDisplay)] = []
            for info in orderedDisplays {
                if let scDisp = content.displays.first(where: { $0.displayID == info.id }) {
                    matchedDisplays.append((info.index, scDisp))
                }
            }
            if matchedDisplays.isEmpty, let first = content.displays.first {
                matchedDisplays.append((0, first))
            }
            guard !matchedDisplays.isEmpty else {
                onError?("未找到可用显示器")
                return
            }

            // If only audio is requested (no video), keep just display 0 running for system audio
            let activeTargets = captureVideo ? matchedDisplays : [matchedDisplays[0]]
            let activeIndices = Set(activeTargets.map { $0.index })

            // Stop any stale display sessions
            for (idx, session) in sessions where !activeIndices.contains(idx) {
                await session.stop()
                sessions.removeValue(forKey: idx)
            }

            let myPID = ProcessInfo.processInfo.processIdentifier
            let excludedApps: [SCRunningApplication]
            let excludedWindows: [SCWindow]
            if excludeSelfApp {
                excludedApps = content.applications.filter { $0.processID == myPID }
                excludedWindows = content.windows.filter { $0.owningApplication?.processID == myPID }
            } else {
                excludedApps = []
                excludedWindows = []
            }

            for target in activeTargets {
                if Task.isCancelled { return }
                let session: DisplayCaptureSession
                if let existing = sessions[target.index] {
                    session = existing
                } else {
                    let created = DisplayCaptureSession(displayIndex: target.index, audioQueue: audioQueue)
                    created.onH264Frame = { [weak self] idx, data, isKey, w, h in
                        self?.onH264Frame?(idx, data, isKey, w, h)
                    }
                    created.onH264RoiFrame = { [weak self] idx, rect, data, isKey, w, h in
                        self?.onH264RoiFrame?(idx, rect, data, isKey, w, h)
                    }
                    created.onAudioSample = { [weak self] sampleBuffer in
                        self?.handleAudioSample(sampleBuffer)
                    }
                    created.onError = { [weak self] msg in
                        self?.onError?(msg)
                    }
                    sessions[target.index] = created
                    session = created
                }

                let isPrimaryAudioHost = (target.index == activeTargets[0].index)
                let sessionWantRoi = captureVideo && wantRoi && (target.index == roiDisplayIndex)
                let filter: SCContentFilter
                if !excludedApps.isEmpty {
                    filter = SCContentFilter(
                        display: target.scDisplay,
                        excludingApplications: excludedApps,
                        exceptingWindows: []
                    )
                } else {
                    filter = SCContentFilter(
                        display: target.scDisplay,
                        excludingWindows: excludedWindows
                    )
                }
                let appliedExclude = excludeSelfApp && (!excludedApps.isEmpty || !excludedWindows.isEmpty)
                do {
                    try await session.configure(
                        display: target.scDisplay,
                        filter: filter,
                        excludeSelfApp: appliedExclude,
                        captureVideo: captureVideo,
                        captureAudio: isPrimaryAudioHost && captureAudio,
                        fps: fps,
                        targetWidth: targetWidth,
                        wantRoi: sessionWantRoi,
                        roiRect: sessionWantRoi ? roiRect : CGRect(x: 0, y: 0, width: 1, height: 1),
                        baseQuality: baseQuality,
                        captureCursor: captureCursor,
                        videoPaused: videoPaused
                    )
                } catch {
                    if !Task.isCancelled {
                        onError?("屏幕 \(target.index + 1) 采集启动失败: \(error.localizedDescription)")
                    }
                }
            }
        } catch {
            if !Task.isCancelled {
                onError?("屏幕/音频采集启动失败: \(error.localizedDescription)")
            }
        }
    }

    func stop() async {
        reconfigureTask?.cancel()
        reconfigureTask = nil
        let existing = sessions
        sessions.removeAll()
        for session in existing.values {
            await session.stop()
        }
    }

    private func handleAudioSample(_ sampleBuffer: CMSampleBuffer) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else { return }
        let asbd = asbdPtr.pointee
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0 else { return }

        var blockBuffer: CMBlockBuffer?
        var bufferListSizeNeeded = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )

        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: max(bufferListSizeNeeded, MemoryLayout<AudioBufferList>.size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }
        let ablPtr = rawPtr.bindMemory(to: AudioBufferList.self, capacity: 1)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: max(bufferListSizeNeeded, MemoryLayout<AudioBufferList>.size),
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard !abl.isEmpty else { return }

        // ScreenCaptureKit outputs 48kHz Float32 (usually non-interleaved stereo: 2 buffers).
        // Downsample to 16kHz mono Int16LE (exact 3:1 ratio when 48kHz, or general ratio).
        let srcRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48_000.0
        let step = max(1, Int(round(srcRate / 16_000.0)))
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let channels = Int(max(1, asbd.mChannelsPerFrame))

        guard isFloat else { return }

        var outSamples: [Int16] = []
        outSamples.reserveCapacity(numFrames / step + 1)
        var peakAbs = 0

        if isNonInterleaved {
            guard let ch0Data = abl[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            let ch1Data = abl.count > 1 ? abl[1].mData?.assumingMemoryBound(to: Float.self) : nil
            var i = 0
            while i < numFrames {
                var sum: Float = 0
                let count = min(step, numFrames - i)
                for k in 0..<count {
                    let s0 = ch0Data[i + k]
                    let s = ch1Data != nil ? (s0 + ch1Data![i + k]) * 0.5 : s0
                    sum += s
                }
                let avg = max(-1.0, min(1.0, sum / Float(count)))
                let sample = Int16(avg * 32767.0)
                let absVal = abs(Int(sample))
                if absVal > peakAbs { peakAbs = absVal }
                outSamples.append(sample)
                i += step
            }
        } else {
            guard let interleaved = abl[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            var i = 0
            while i < numFrames {
                var sum: Float = 0
                let count = min(step, numFrames - i)
                for k in 0..<count {
                    var chSum: Float = 0
                    for c in 0..<channels {
                        chSum += interleaved[(i + k) * channels + c]
                    }
                    sum += chSum / Float(channels)
                }
                let avg = max(-1.0, min(1.0, sum / Float(count)))
                let sample = Int16(avg * 32767.0)
                let absVal = abs(Int(sample))
                if absVal > peakAbs { peakAbs = absVal }
                outSamples.append(sample)
                i += step
            }
        }

        guard !outSamples.isEmpty else { return }

        // Lightweight downlink silence gate (0 KB/s when Mac is silent)
        if peakAbs >= downlinkVadPeakThreshold {
            downlinkVadHangoverSamples = downlinkVadHangoverDurationSamples
        } else if downlinkVadHangoverSamples > 0 {
            downlinkVadHangoverSamples = max(0, downlinkVadHangoverSamples - outSamples.count)
        } else {
            adpcmStepIndex = 0
            return
        }

        let adpcmData = ImaAdpcmCodec.encode(outSamples, stepIndex: &adpcmStepIndex)
        if !adpcmData.isEmpty {
            onAudioADPCM?(adpcmData)
        }
    }
}
