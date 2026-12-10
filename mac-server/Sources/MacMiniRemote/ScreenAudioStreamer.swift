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

    var onVideoFrame: ((Data) -> Void)?
    var onAudioPCM16LE: ((Data) -> Void)?
    var onError: ((String) -> Void)?

    private var jpegQuality: CGFloat = 0.55
    private var sendVideo = false
    private var sendAudio = false
    private var isRunning = false
    private var lastFrameTime: CFTimeInterval = 0
    private var minInterval: CFTimeInterval = 1.0 / 15.0
    private var currentDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var lastFPS: Int = 15
    private var lastWidth: Int = 1280
    private var normalizedCropRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)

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
        if sendVideo || sendAudio {
            Task {
                await startOrReconfigure(
                    captureAudio: sendAudio,
                    fps: lastFPS,
                    targetWidth: lastWidth,
                    forceFilterUpdate: true
                )
            }
        }
    }

    func setCrop(x: Double, y: Double, width: Double, height: Double) {
        let cx = min(max(x, 0.0), 0.95)
        let cy = min(max(y, 0.0), 0.95)
        let cw = min(max(width, 0.05), 1.0 - cx)
        let ch = min(max(height, 0.05), 1.0 - cy)
        normalizedCropRect = CGRect(x: cx, y: cy, width: cw, height: ch)
        if sendVideo || sendAudio {
            Task {
                await startOrReconfigure(
                    captureAudio: sendAudio,
                    fps: lastFPS,
                    targetWidth: lastWidth,
                    forceFilterUpdate: false
                )
            }
        }
    }

    func resetCrop() {
        normalizedCropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    func updateConfig(screen: Bool, downlinkAudio: Bool, fps: Int, quality: Double, width: Int) {
        sendVideo = screen
        sendAudio = downlinkAudio
        jpegQuality = CGFloat(min(max(quality, 0.15), 0.9))
        let clampedFPS = min(max(fps, 1), 30)
        let clampedWidth = min(max(width, 320), 1920)
        lastFPS = clampedFPS
        lastWidth = clampedWidth
        minInterval = 1.0 / Double(clampedFPS)

        if !screen && !downlinkAudio {
            Task { await stop() }
            return
        }

        Task {
            await startOrReconfigure(
                captureAudio: downlinkAudio,
                fps: clampedFPS,
                targetWidth: clampedWidth,
                forceFilterUpdate: false
            )
        }
    }

    private func startOrReconfigure(captureAudio: Bool, fps: Int, targetWidth: Int, forceFilterUpdate: Bool) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == currentDisplayID }) ?? content.displays.first else {
                onError?("未找到可用显示器")
                return
            }

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            let crop = normalizedCropRect
            let isCropped = crop.width < 0.995 || crop.height < 0.995
            let aspect: Double
            if isCropped {
                let srcX = Double(display.width) * crop.origin.x
                let srcY = Double(display.height) * crop.origin.y
                let srcW = max(64.0, Double(display.width) * crop.width)
                let srcH = max(64.0, Double(display.height) * crop.height)
                config.sourceRect = CGRect(x: srcX, y: srcY, width: srcW, height: srcH)
                aspect = srcH / max(srcW, 1.0)
            } else {
                config.sourceRect = .zero
                aspect = Double(display.height) / Double(max(display.width, 1))
            }
            let scaledW = (targetWidth / 2) * 2
            let scaledH = max(2, (Int(Double(scaledW) * aspect) / 2) * 2)

            config.width = scaledW
            config.height = scaledH
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            config.queueDepth = 3
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.showsCursor = true
            config.capturesAudio = captureAudio
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000
            config.channelCount = 2

            if let existing = stream, isRunning {
                if forceFilterUpdate {
                    try await existing.updateContentFilter(filter)
                }
                try await existing.updateConfiguration(config)
                return
            }

            let newStream = SCStream(filter: filter, configuration: config, delegate: self)
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
            try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            try await newStream.startCapture()
            stream = newStream
            isRunning = true
        } catch {
            onError?("屏幕/音频采集启动失败: \(error.localizedDescription)")
        }
    }

    func stop() async {
        guard let existing = stream else { return }
        stream = nil
        isRunning = false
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
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastFrameTime < minInterval * 0.85 { return }
            lastFrameTime = now
            handleVideoSample(sampleBuffer)
        case .audio:
            guard sendAudio else { return }
            handleAudioSample(sampleBuffer)
        default:
            break
        }
    }

    private func handleVideoSample(_ sampleBuffer: CMSampleBuffer) {
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ciImage = CIImage(cvImageBuffer: imageBuffer)
        let options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): jpegQuality
        ]
        if let jpegData = ciContext.jpegRepresentation(of: ciImage, colorSpace: colorSpace, options: options) {
            onVideoFrame?(jpegData)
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
                outSamples.append(Int16(avg * 32767.0).littleEndian)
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
                outSamples.append(Int16(avg * 32767.0).littleEndian)
                i += step
            }
        }

        if !outSamples.isEmpty {
            let pcmData = outSamples.withUnsafeBytes { Data($0) }
            onAudioPCM16LE?(pcmData)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        isRunning = false
        onError?("采集已停止: \(error.localizedDescription)")
    }
}
