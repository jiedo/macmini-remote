import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox

/// Hardware-accelerated low-latency H.264 encoder backed by Apple VideoToolbox.
/// Produces Annex-B byte streams (0x00000001 start codes) with inline SPS/PPS on every IDR keyframe,
/// ready for direct feeding into HarmonyOS OH_VideoDecoder.
final class H264HardwareEncoder {
    struct EncodedFrame {
        let data: Data
        let isKeyFrame: Bool
        let width: Int
        let height: Int
        let isRoi: Bool
        let roiRect: CGRect
    }

    var onEncodedFrame: ((EncodedFrame) -> Void)?

    /// Serializes VTCompressionSession create/encode/invalidate so `VTCompressionSessionEncodeFrame`
    /// and `VTCompressionSessionInvalidate` never race on the same session.
    /// Callbacks (`outputHandler`) never acquire `sessionLock`, preventing deadlocks with invalidate.
    private let sessionLock = NSLock()
    /// Protects lightweight encoder state accessed from both caller threads and VideoToolbox callbacks.
    private let stateLock = NSLock()
    private var session: VTCompressionSession?
    private var configuredWidth: Int = 0
    private var configuredHeight: Int = 0
    private var configuredBitrate: Int = 0
    private var configuredFPS: Int = 15
    private var forceKeyFrameNext: Bool = true
    private var lastPTS: CMTime = .invalid

    /// Called when a submitted frame produced no output (encoder error or rate-control drop).
    var onFrameLost: (() -> Void)?

    /// True until a frame carrying the requested IDR has been submitted.
    var hasPendingKeyFrameRequest: Bool {
        stateLock.withLock { forceKeyFrameNext }
    }

    deinit {
        invalidate()
    }

    /// Request that the next encoded frame be an IDR keyframe (with inline SPS/PPS).
    func requestKeyFrame() {
        stateLock.withLock {
            forceKeyFrameNext = true
        }
    }

    /// Tear down the current compression session.
    func invalidate() {
        sessionLock.lock()
        invalidateLocked()
        sessionLock.unlock()
    }

    private func invalidateLocked() {
        let oldSession = session
        session = nil
        configuredWidth = 0
        configuredHeight = 0
        configuredBitrate = 0
        stateLock.withLock {
            forceKeyFrameNext = true
        }
        if let oldSession {
            VTCompressionSessionInvalidate(oldSession)
        }
    }

    /// Compute a balanced 4G-friendly target bitrate (bps) from frame dimensions, fps, quality (0.15...0.90), and ROI mode.
    static func targetBitrate(width: Int, height: Int, fps: Int, quality: CGFloat, isRoi: Bool = false) -> Int {
        // Use pixel area relative to 1280x720 so portrait and landscape frames get equal bitrate per pixel.
        let areaRatio = Double(max(width * height, 320 * 180)) / (1280.0 * 720.0)
        let dimFactor = sqrt(areaRatio)
        let qClamped = min(max(Double(quality), 0.15), 0.90)
        // Map quality [0.15, 0.90] -> multiplier [0.45, 2.00]
        let qFactor = 0.45 + (qClamped - 0.15) * (1.55 / 0.75)
        // Gentle FPS factor (H.264 P-frames scale sub-linearly with FPS for desktop content)
        let fpsFactor = 0.70 + 0.30 * min(max(Double(fps), 1.0), 30.0) / 15.0
        let roiMultiplier = isRoi ? 1.85 : 1.0
        let rawBps = 900_000.0 * (dimFactor * dimFactor * 0.7 + dimFactor * 0.3) * qFactor * fpsFactor * roiMultiplier
        let minBps = isRoi ? 1_400_000 : 280_000
        return min(max(Int(rawBps), minBps), 12_000_000)
    }

    /// Encode a CVPixelBuffer (NV12 or BGRA) synchronously or asynchronously via VideoToolbox.
    func encode(
        pixelBuffer: CVPixelBuffer,
        presentationTimeStamp: CMTime,
        width: Int,
        height: Int,
        fps: Int,
        quality: CGFloat,
        isRoi: Bool = false,
        roiRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    ) {
        let evenW = max(64, (width / 2) * 2)
        let evenH = max(64, (height / 2) * 2)
        let bitrate = Self.targetBitrate(width: evenW, height: evenH, fps: fps, quality: quality, isRoi: isRoi)

        sessionLock.lock()
        guard let activeSession = ensureSessionLocked(width: evenW, height: evenH, fps: fps, bitrate: bitrate) else {
            sessionLock.unlock()
            return
        }

        let needKey: Bool = stateLock.withLock {
            let v = forceKeyFrameNext
            forceKeyFrameNext = false
            return v
        }

        var frameProps: CFDictionary? = nil
        if needKey {
            let dict: [CFString: Any] = [
                kVTEncodeFrameOptionKey_ForceKeyFrame: true
            ]
            frameProps = dict as CFDictionary
        }

        // Re-encoded frames are stamped "now", so a captured frame delivered right after one can carry an older PTS.
        // Keep the encoder timeline strictly increasing regardless of the source.
        let pts: CMTime = stateLock.withLock {
            var next = presentationTimeStamp.isNumeric
                ? presentationTimeStamp
                : CMClockGetTime(CMClockGetHostTimeClock())
            if lastPTS.isNumeric && next <= lastPTS {
                next = lastPTS + CMTime(value: 1, timescale: 1_000)
            }
            lastPTS = next
            return next
        }

        // Use block-based outputHandler so ARC owns per-frame metadata (isRoi/roiRect/needKey)
        // and never double-frees when VideoToolbox fails or invalidates concurrently.
        let status = VTCompressionSessionEncodeFrame(
            activeSession,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: frameProps,
            infoFlagsOut: nil
        ) { [weak self] callbackStatus, _, sampleBuffer in
            guard let self else { return }
            guard callbackStatus == noErr,
                  let sampleBuffer,
                  CMSampleBufferDataIsReady(sampleBuffer) else {
                if callbackStatus != noErr {
                    ServerLogger.warn("H264Encoder", "Output callback failed: OSStatus \(callbackStatus) (isRoi=\(isRoi))")
                }
                if needKey {
                    self.requestKeyFrame()
                }
                self.onFrameLost?()
                return
            }
            self.handleEncodedSampleBuffer(
                sampleBuffer,
                isRoi: isRoi,
                roiRect: roiRect
            )
        }

        var encodeFailed = false
        if status != noErr {
            ServerLogger.warn("H264Encoder", "VTCompressionSessionEncodeFrame failed: OSStatus \(status) (\(evenW)x\(evenH), isRoi=\(isRoi))")
            // Recreate session on next frame if encoder errored (e.g. sleep/wake)
            invalidateLocked()
            encodeFailed = true
        }
        sessionLock.unlock()

        if encodeFailed {
            onFrameLost?()
        }
    }

    private func ensureSessionLocked(width: Int, height: Int, fps: Int, bitrate: Int) -> VTCompressionSession? {
        if let existing = session,
           configuredWidth == width,
           configuredHeight == height {
            // Update bitrate/fps dynamically without recreating session if only those changed
            let bitrateDelta = abs(bitrate - configuredBitrate)
            if bitrateDelta > max(configuredBitrate / 8, 40_000) || fps != configuredFPS {
                configuredBitrate = bitrate
                configuredFPS = fps
                applyDynamicRateProperties(to: existing, bitrate: bitrate, fps: fps)
            }
            return existing
        }

        if let oldSession = session {
            session = nil
            VTCompressionSessionInvalidate(oldSession)
        }

        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]

        var newSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &newSession
        )

        guard status == noErr, let created = newSession else {
            ServerLogger.error("H264Encoder", "VTCompressionSessionCreate failed: OSStatus \(status) (\(width)x\(height))")
            return nil
        }

        // Low-latency remote desktop configuration (no B-frames, real-time, High profile for sharp text, long GOP)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 600))
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 60.0))
        // Lock H.264 VUI color tags (SDR sRGB + BT.709) so AVSampleBufferDisplayLayer never shifts gamma/brightness
        // when WindowServer switches between hardware overlay and GPU compositing or across ROI resolutions.
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_sRGB)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        applyDynamicRateProperties(to: created, bitrate: bitrate, fps: fps)

        VTCompressionSessionPrepareToEncodeFrames(created)

        session = created
        configuredWidth = width
        configuredHeight = height
        configuredBitrate = bitrate
        configuredFPS = fps
        stateLock.withLock {
            forceKeyFrameNext = true
        }
        ServerLogger.info("H264Encoder", "Created session \(width)x\(height) @ \(fps)fps, bitrate=\(bitrate / 1000)kbps")

        return created
    }

    private func applyDynamicRateProperties(to session: VTCompressionSession, bitrate: Int, fps: Int) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: max(fps, 1)))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        // Allow enough 1-second burst headroom so the initial IDR keyframe renders razor-sharp text
        // (subsequent static/scrolling P-frames still stay very small)
        let maxBytesPerSec = max(bitrate / 8 * 3, 220_000)
        let limits: [NSNumber] = [NSNumber(value: maxBytesPerSec), NSNumber(value: 1.0)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }

    private func handleEncodedSampleBuffer(_ sampleBuffer: CMSampleBuffer, isRoi: Bool, roiRect: CGRect) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
        let width = Int(dims.width)
        let height = Int(dims.height)

        var isKeyFrame = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyFrame = !notSync
        }

        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var annexB = Data()

        // Prepend SPS and PPS on every IDR keyframe so decoder can recover at any point
        var nalHeaderLength: Int32 = 4
        var paramSetCount: Int = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDesc,
            parameterSetIndex: 0,
            parameterSetPointerOut: nil,
            parameterSetSizeOut: nil,
            parameterSetCountOut: &paramSetCount,
            nalUnitHeaderLengthOut: &nalHeaderLength
        )

        if isKeyFrame && paramSetCount > 0 {
            for idx in 0..<paramSetCount {
                var ptr: UnsafePointer<UInt8>?
                var size: Int = 0
                let res = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                if res == noErr, let ptr, size > 0 {
                    annexB.append(contentsOf: startCode)
                    annexB.append(ptr, count: size)
                }
            }
        }

        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var totalLength: Int = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let blockStatus = CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard blockStatus == kCMBlockBufferNoErr, let basePtr = dataPointer, totalLength > 0 else {
            return
        }

        let headerLen = max(Int(nalHeaderLength), 1)
        var offset = 0
        while offset + headerLen <= totalLength {
            var naluLength: Int = 0
            for i in 0..<headerLen {
                naluLength = (naluLength << 8) | Int(UInt8(bitPattern: basePtr[offset + i]))
            }
            offset += headerLen
            guard naluLength > 0, offset + naluLength <= totalLength else {
                break
            }
            annexB.append(contentsOf: startCode)
            let naluPtr = UnsafeRawPointer(basePtr.advanced(by: offset)).assumingMemoryBound(to: UInt8.self)
            annexB.append(naluPtr, count: naluLength)
            offset += naluLength
        }

        guard !annexB.isEmpty else { return }
        onEncodedFrame?(EncodedFrame(
            data: annexB,
            isKeyFrame: isKeyFrame,
            width: width,
            height: height,
            isRoi: isRoi,
            roiRect: roiRect
        ))
    }
}
