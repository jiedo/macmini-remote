import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreImage
import CoreGraphics
import AVFoundation

/// Captures macOS main display video (JPEG frames) and system audio (16kHz mono PCM16LE)
/// using ScreenCaptureKit, excluding this app's own audio to prevent feedback loops with BlackHole 2ch.
final class ScreenAudioStreamer: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let videoQueue = DispatchQueue(label: "com.macminiremote.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.macminiremote.audio", qos: .userInteractive)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    enum VideoCodec: String {
        case jpeg
        case h264
    }

    var onVideoFrame: ((Data) -> Void)?
    var onRoiVideoFrame: ((CGRect, Data) -> Void)?
    var onH264Frame: ((_ data: Data, _ isKeyFrame: Bool, _ width: Int, _ height: Int) -> Void)?
    var onAudioPCM16LE: ((Data) -> Void)?
    var onAudioADPCM: ((Data) -> Void)?
    var onError: ((String) -> Void)?

    private let h264Encoder = H264HardwareEncoder()
    private let stateLock = NSLock()
    private var videoCodec: VideoCodec = .jpeg
    private var appliedVideoCodec: VideoCodec = .jpeg
    private var appliedWidth: Int = 1280
    private var appliedHeight: Int = 720
    private var appliedFPS: Int = 15
    private var useAdpcmAudio = false
    private var adpcmStepIndex = 0
    private var downlinkVadHangoverSamples = 0
    private let downlinkVadPeakThreshold = 32
    private let downlinkVadHangoverDurationSamples = 4_800 // 300ms @ 16kHz
    private var jpegQuality: CGFloat = 0.55
    private var appliedJpegQuality: CGFloat = 0.55
    private var sendVideo = false
    private var sendAudio = false
    private var isRunning = false
    private var isReconfiguring = false
    private var lastFrameTime: CFTimeInterval = 0
    private var minInterval: CFTimeInterval = 1.0 / 15.0
    private var currentDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var lastFPS: Int = 15
    private var lastWidth: Int = 1280
    private var showsCursor: Bool = true
    private var normalizedCropRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    private var roiActive = false
    private var normalizedRoiRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    private var appliedRoiActive = false
    private var appliedRoiRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    private var reconfigureTask: Task<Void, Never>?

    override init() {
        super.init()
        h264Encoder.onEncodedFrame = { [weak self] frame in
            self?.onH264Frame?(frame.data, frame.isKeyFrame, frame.width, frame.height)
        }
    }

    func requestKeyFrame() {
        h264Encoder.requestKeyFrame()
    }

    static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func requestScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
    }

    func selectDisplay(id: CGDirectDisplayID) {
        guard id != currentDisplayID else { return }
        currentDisplayID = id
        normalizedCropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        roiActive = false
        normalizedRoiRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        if sendVideo || sendAudio {
            scheduleReconfigure(forceFilterUpdate: true)
        }
    }

    func setCrop(x: Double, y: Double, width: Double, height: Double) {
        let cx = min(max(x, 0.0), 0.95)
        let cy = min(max(y, 0.0), 0.95)
        let cw = min(max(width, 0.05), 1.0 - cx)
        let ch = min(max(height, 0.05), 1.0 - cy)
        roiActive = false
        normalizedCropRect = CGRect(x: cx, y: cy, width: cw, height: ch)
        if sendVideo || sendAudio {
            scheduleReconfigure(forceFilterUpdate: false)
        }
    }

    func setRoi(active: Bool, x: Double, y: Double, width: Double, height: Double) {
        if !active {
            let wasActive = roiActive
            roiActive = false
            normalizedRoiRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            if wasActive && (sendVideo || sendAudio) {
                scheduleReconfigure(forceFilterUpdate: false)
            }
            return
        }
        let rx = min(max(x, 0.0), 0.95)
        let ry = min(max(y, 0.0), 0.95)
        let rw = min(max(width, 0.05), 1.0 - rx)
        let rh = min(max(height, 0.05), 1.0 - ry)
        if rw >= 0.96 && rh >= 0.96 {
            setRoi(active: false, x: 0, y: 0, width: 1, height: 1)
            return
        }
        normalizedCropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        roiActive = true
        normalizedRoiRect = CGRect(x: rx, y: ry, width: rw, height: rh)
        if sendVideo || sendAudio {
            scheduleReconfigure(forceFilterUpdate: false)
        }
    }

    func setUseAdpcmAudio(_ enabled: Bool) {
        audioQueue.async { [weak self] in
            self?.useAdpcmAudio = enabled
            self?.adpcmStepIndex = 0
            self?.downlinkVadHangoverSamples = 0
        }
    }

    func resetCrop() {
        normalizedCropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        roiActive = false
        normalizedRoiRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        showsCursor = true
        videoCodec = .jpeg
        h264Encoder.invalidate()
        stateLock.lock()
        appliedRoiActive = false
        appliedRoiRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        appliedVideoCodec = .jpeg
        stateLock.unlock()
    }

    func updateConfig(screen: Bool, downlinkAudio: Bool, fps: Int, quality: Double, width: Int, showsCursor: Bool? = nil, codec: VideoCodec? = nil) {
        sendVideo = screen
        sendAudio = downlinkAudio
        jpegQuality = CGFloat(min(max(quality, 0.15), 0.9))
        let clampedFPS = min(max(fps, 1), 30)
        let clampedWidth = min(max(width, 320), 1920)
        lastFPS = clampedFPS
        lastWidth = clampedWidth
        if let showsCursor {
            self.showsCursor = showsCursor
        }
        if let codec {
            if self.videoCodec != codec {
                self.videoCodec = codec
                if codec == .h264 {
                    h264Encoder.requestKeyFrame()
                } else {
                    h264Encoder.invalidate()
                }
            }
        }
        minInterval = 1.0 / Double(clampedFPS)

        if !screen && !downlinkAudio {
            reconfigureTask?.cancel()
            reconfigureTask = nil
            Task { await stop() }
            return
        }

        scheduleReconfigure(forceFilterUpdate: false)
    }

    private func scheduleReconfigure(forceFilterUpdate: Bool) {
        reconfigureTask?.cancel()
        let captureAudio = sendAudio
        let fps = lastFPS
        let targetWidth = lastWidth
        let wantRoi = roiActive
        let roiRect = normalizedRoiRect
        let cropRect = normalizedCropRect
        let baseQuality = jpegQuality
        let captureCursor = showsCursor
        let targetCodec = videoCodec
        reconfigureTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.startOrReconfigure(
                captureAudio: captureAudio,
                fps: fps,
                targetWidth: targetWidth,
                wantRoi: wantRoi,
                roiRect: roiRect,
                cropRect: cropRect,
                baseQuality: baseQuality,
                captureCursor: captureCursor,
                codec: targetCodec,
                forceFilterUpdate: forceFilterUpdate
            )
        }
    }

    private func startOrReconfigure(
        captureAudio: Bool,
        fps: Int,
        targetWidth: Int,
        wantRoi: Bool,
        roiRect: CGRect,
        cropRect: CGRect,
        baseQuality: CGFloat,
        captureCursor: Bool,
        codec: VideoCodec,
        forceFilterUpdate: Bool
    ) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            if Task.isCancelled { return }
            guard let display = content.displays.first(where: { $0.displayID == currentDisplayID }) ?? content.displays.first else {
                onError?("未找到可用显示器")
                return
            }

            let displayW = Double(max(display.width, 1))
            let displayH = Double(max(display.height, 1))
            let displayMode = CGDisplayCopyDisplayMode(display.displayID)
            let nativePixelW = Double(displayMode?.pixelWidth ?? display.width)
            let nativePixelH = Double(displayMode?.pixelHeight ?? display.height)
            let backingScaleX = max(1.0, nativePixelW / displayW)
            let backingScaleY = max(1.0, nativePixelH / displayH)

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            let scaledW: Int
            let scaledH: Int
            let nextAppliedRoiActive: Bool
            let nextAppliedRoiRect: CGRect
            let nextQuality: CGFloat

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
                let roiMaxW = Double(min(1600, max(targetWidth, 1280)))
                let roiMaxH = Double(min(1200, max(Int(Double(targetWidth) * 0.85), 960)))
                let scaleFactor = min(roiMaxW / max(roiNativeW, 1.0), roiMaxH / max(roiNativeH, 1.0), 1.0)
                scaledW = max(64, (Int(round(roiNativeW * scaleFactor)) / 2) * 2)
                scaledH = max(64, (Int(round(roiNativeH * scaleFactor)) / 2) * 2)

                nextAppliedRoiActive = true
                nextAppliedRoiRect = CGRect(
                    x: srcX / displayW,
                    y: srcY / displayH,
                    width: srcW / displayW,
                    height: srcH / displayH
                )
                nextQuality = min(0.80, max(baseQuality + 0.15, 0.65))
            } else {
                let isCropped = cropRect.width < 0.995 || cropRect.height < 0.995
                let aspect: Double
                if isCropped {
                    let srcX = displayW * cropRect.origin.x
                    let srcY = displayH * cropRect.origin.y
                    let srcW = max(64.0, displayW * cropRect.width)
                    let srcH = max(64.0, displayH * cropRect.height)
                    config.sourceRect = CGRect(x: srcX, y: srcY, width: srcW, height: srcH)
                    aspect = srcH / max(srcW, 1.0)
                } else {
                    config.sourceRect = .zero
                    aspect = displayH / displayW
                }
                scaledW = (targetWidth / 2) * 2
                scaledH = max(2, (Int(Double(scaledW) * aspect) / 2) * 2)
                nextAppliedRoiActive = false
                nextAppliedRoiRect = CGRect(x: 0, y: 0, width: 1, height: 1)
                nextQuality = baseQuality
            }

            let useH264Now = (codec == .h264 && !wantRoi)
            config.width = scaledW
            config.height = scaledH
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            config.queueDepth = 3
            config.pixelFormat = useH264Now ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA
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
                    if forceFilterUpdate {
                        try await existing.updateContentFilter(filter)
                    }
                    try await existing.updateConfiguration(config)
                    if useH264Now {
                        h264Encoder.requestKeyFrame()
                    }
                    stateLock.withLock {
                        appliedRoiActive = nextAppliedRoiActive
                        appliedRoiRect = nextAppliedRoiRect
                        appliedJpegQuality = nextQuality
                        appliedVideoCodec = codec
                        appliedWidth = scaledW
                        appliedHeight = scaledH
                        appliedFPS = fps
                        lastFrameTime = 0
                        isReconfiguring = false
                    }
                } catch {
                    stateLock.withLock {
                        isReconfiguring = false
                    }
                    throw error
                }
                return
            }

            if useH264Now {
                h264Encoder.requestKeyFrame()
            }
            stateLock.withLock {
                appliedRoiActive = nextAppliedRoiActive
                appliedRoiRect = nextAppliedRoiRect
                appliedJpegQuality = nextQuality
                appliedVideoCodec = codec
                appliedWidth = scaledW
                appliedHeight = scaledH
                appliedFPS = fps
                lastFrameTime = 0
                isReconfiguring = false
            }

            let newStream = SCStream(filter: filter, configuration: config, delegate: self)
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
            try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            try await newStream.startCapture()
            stream = newStream
            isRunning = true
        } catch {
            if !Task.isCancelled {
                onError?("屏幕/音频采集启动失败: \(error.localizedDescription)")
            }
        }
    }

    func stop() async {
        reconfigureTask?.cancel()
        reconfigureTask = nil
        h264Encoder.invalidate()
        guard let existing = stream else { return }
        stream = nil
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
            guard sendVideo else { return }
            // Skip ScreenCaptureKit idle/blank/suspended frames (VFR = 0 bytes/s when screen is static)
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
               let statusRaw = attachments.first?[.status] as? Int,
               let status = SCFrameStatus(rawValue: statusRaw),
               status != .complete {
                return
            }
            stateLock.lock()
            if isReconfiguring {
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
            let quality = appliedJpegQuality
            let codec = appliedVideoCodec
            let targetW = appliedWidth
            let targetH = appliedHeight
            let targetFPS = appliedFPS
            stateLock.unlock()
            handleVideoSample(
                sampleBuffer,
                isRoi: isRoi,
                roiRect: roiRect,
                quality: quality,
                codec: codec,
                width: targetW,
                height: targetH,
                fps: targetFPS
            )
        case .audio:
            guard sendAudio else { return }
            handleAudioSample(sampleBuffer)
        default:
            break
        }
    }

    private func handleVideoSample(
        _ sampleBuffer: CMSampleBuffer,
        isRoi: Bool,
        roiRect: CGRect,
        quality: CGFloat,
        codec: VideoCodec,
        width: Int,
        height: Int,
        fps: Int
    ) {
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if codec == .h264 && !isRoi {
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let bufW = CVPixelBufferGetWidth(imageBuffer)
            let bufH = CVPixelBufferGetHeight(imageBuffer)
            h264Encoder.encode(
                pixelBuffer: imageBuffer,
                presentationTimeStamp: pts,
                width: bufW > 0 ? bufW : width,
                height: bufH > 0 ? bufH : height,
                fps: fps,
                quality: quality
            )
            return
        }
        let ciImage = CIImage(cvImageBuffer: imageBuffer)
        let options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality
        ]
        if let jpegData = ciContext.jpegRepresentation(of: ciImage, colorSpace: colorSpace, options: options) {
            if isRoi {
                onRoiVideoFrame?(roiRect, jpegData)
            } else {
                onVideoFrame?(jpegData)
            }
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

        if useAdpcmAudio {
            let adpcmData = ImaAdpcmCodec.encode(outSamples, stepIndex: &adpcmStepIndex)
            if !adpcmData.isEmpty {
                onAudioADPCM?(adpcmData)
            }
        } else {
            var leSamples = outSamples
            for idx in leSamples.indices {
                leSamples[idx] = leSamples[idx].littleEndian
            }
            let pcmData = leSamples.withUnsafeBytes { Data($0) }
            onAudioPCM16LE?(pcmData)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        isRunning = false
        onError?("采集已停止: \(error.localizedDescription)")
    }
}
