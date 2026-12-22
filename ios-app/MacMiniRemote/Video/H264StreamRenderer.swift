// Mirrors mac-client/Sources/MacMiniClient/H264StreamRenderer.swift (protocol v2). Keep both in sync when changing the wire format.
import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Metal
import QuartzCore
import VideoToolbox

/// Converts Annex-B H.264 packets into AVCC CMSampleBuffers and CMVideoFormatDescriptions
/// for hardware-accelerated VideoToolbox decoding.
final class H264SampleBufferBuilder {
    struct BuiltSample {
        let sampleBuffer: CMSampleBuffer
        let formatDescription: CMVideoFormatDescription
        let isKeyFrame: Bool
    }

    private var sps: Data?
    private var pps: Data?
    private var formatDescription: CMVideoFormatDescription?
    private(set) var needsKeyFrame: Bool = true
    private var frameIndex: Int64 = 0

    func reset() {
        sps = nil
        pps = nil
        formatDescription = nil
        needsKeyFrame = true
        frameIndex = 0
    }

    func buildSample(from annexBData: Data, isKeyFrame: Bool) -> BuiltSample? {
        let nalus = Self.extractNALUs(from: annexBData)
        guard !nalus.isEmpty else { return nil }

        var spsUpdated = false
        var ppsUpdated = false
        var vclNalus: [Data] = []
        var foundIDR = isKeyFrame

        for nalu in nalus {
            guard let firstByte = nalu.first else { continue }
            let nalType = firstByte & 0x1F
            switch nalType {
            case 7: // SPS
                if sps != nalu {
                    sps = nalu
                    spsUpdated = true
                }
            case 8: // PPS
                if pps != nalu {
                    pps = nalu
                    ppsUpdated = true
                }
            case 9: // AUD - skip
                break
            default:
                if nalType == 5 {
                    foundIDR = true
                }
                vclNalus.append(nalu)
            }
        }

        if spsUpdated || ppsUpdated || formatDescription == nil {
            guard let spsData = sps, let ppsData = pps else {
                return nil
            }
            formatDescription = Self.createFormatDescription(sps: spsData, pps: ppsData)
        }

        guard let fmtDesc = formatDescription, !vclNalus.isEmpty else {
            return nil
        }

        if needsKeyFrame {
            guard foundIDR else { return nil }
            needsKeyFrame = false
        }

        // Pack VCL NALUs into 4-byte big-endian length-prefixed AVCC buffer
        let totalLength = vclNalus.reduce(0) { $0 + 4 + $1.count }
        var avccData = Data(capacity: totalLength)
        for nalu in vclNalus {
            var lengthBE = UInt32(nalu.count).bigEndian
            withUnsafeBytes(of: &lengthBE) { avccData.append(contentsOf: $0) }
            avccData.append(nalu)
        }

        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalLength,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalLength,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let block = blockBuffer else {
            return nil
        }

        let replaceStatus = avccData.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: totalLength
            )
        }
        guard replaceStatus == kCMBlockBufferNoErr else {
            return nil
        }

        frameIndex += 1
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 60),
            presentationTimeStamp: CMTime(value: frameIndex, timescale: 60),
            decodeTimeStamp: .invalid
        )
        var sampleSize = totalLength
        var sampleBuffer: CMSampleBuffer?

        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: fmtDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sb = sampleBuffer else {
            return nil
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
            if !foundIDR {
                CFDictionarySetValue(
                    dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
                )
            }
        }

        return BuiltSample(sampleBuffer: sb, formatDescription: fmtDesc, isKeyFrame: foundIDR)
    }

    private static func createFormatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var formatDesc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsPtr = spsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let ppsPtr = ppsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return -1
                }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [sps.count, pps.count]
                return pointers.withUnsafeBufferPointer { ptrBuf in
                    sizes.withUnsafeBufferPointer { sizeBuf in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrBuf.baseAddress!,
                            parameterSetSizes: sizeBuf.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &formatDesc
                        )
                    }
                }
            }
        }
        return status == noErr ? formatDesc : nil
    }

    /// Extracts raw NALU payloads (without start codes) from an Annex-B byte stream.
    private static func extractNALUs(from data: Data) -> [Data] {
        var nalus: [Data] = []
        let count = data.count
        guard count >= 4 else { return nalus }

        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }

            var i = 0
            var naluStart = -1

            while i < count {
                var startCodeLen = 0
                if i + 3 < count && ptr[i] == 0 && ptr[i + 1] == 0 && ptr[i + 2] == 0 && ptr[i + 3] == 1 {
                    startCodeLen = 4
                } else if i + 2 < count && ptr[i] == 0 && ptr[i + 1] == 0 && ptr[i + 2] == 1 {
                    startCodeLen = 3
                }

                if startCodeLen > 0 {
                    if naluStart >= 0 && i > naluStart {
                        nalus.append(Data(bytes: ptr.advanced(by: naluStart), count: i - naluStart))
                    }
                    naluStart = i + startCodeLen
                    i += startCodeLen
                } else {
                    i += 1
                }
            }

            if naluStart >= 0 && count > naluStart {
                nalus.append(Data(bytes: ptr.advanced(by: naluStart), count: count - naluStart))
            }
        }

        return nalus
    }
}

/// Hardware-accelerated synchronous H.264 decoder backed by VideoToolbox (`VTDecompressionSession`).
/// Outputs Metal-compatible NV12 (`420v`) IOSurface CVPixelBuffers for zero-copy GPU rendering.
private final class H264HardwareDecoder {
    private let builder = H264SampleBufferBuilder()
    private var session: VTDecompressionSession?

    deinit {
        invalidateSession()
    }

    func reset() {
        builder.reset()
        invalidateSession()
    }

    func decode(annexBData: Data, isKeyFrame: Bool) -> (pixelBuffer: CVPixelBuffer?, needsKeyFrame: Bool) {
        guard let sample = builder.buildSample(from: annexBData, isKeyFrame: isKeyFrame) else {
            // Delta frames are unusable until the next IDR: keep asking instead of stalling silently.
            return (nil, builder.needsKeyFrame)
        }
        guard let activeSession = ensureSession(formatDescription: sample.formatDescription) else {
            reset()
            return (nil, true)
        }

        var decodedBuffer: CVPixelBuffer?
        var callbackStatus: OSStatus = noErr
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            activeSession,
            sampleBuffer: sample.sampleBuffer,
            flags: [],
            infoFlagsOut: nil
        ) { status, _, imageBuffer, _, _ in
            callbackStatus = status
            if status == noErr, let imageBuffer {
                decodedBuffer = imageBuffer
            }
        }

        if decodeStatus != noErr || callbackStatus != noErr {
            reset()
            return (nil, true)
        }
        return (decodedBuffer, false)
    }

    private func ensureSession(formatDescription: CMVideoFormatDescription) -> VTDecompressionSession? {
        if let existing = session,
           VTDecompressionSessionCanAcceptFormatDescription(existing, formatDescription: formatDescription) {
            return existing
        }
        invalidateSession()

        let decoderSpec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true
        ]
        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]

        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: decoderSpec as CFDictionary,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &created
        )
        guard status == noErr, let created else {
            return nil
        }
        session = created
        return created
    }

    private func invalidateSession() {
        if let existing = session {
            VTDecompressionSessionInvalidate(existing)
            session = nil
        }
    }
}

/// Rate-limits keyframe requests for one display. A request inside the quiet period is deferred, not dropped:
/// on a static screen no later frame would arrive to trigger it again. The period doubles while requests go
/// unanswered so a decoder that keeps failing cannot flood the link with IDR frames. Main thread only.
final class KeyFrameRequester {
    private static let minInterval: TimeInterval = 0.5
    private static let maxInterval: TimeInterval = 4.0

    private let send: () -> Void
    private var lastSentAt: TimeInterval?
    private var interval = KeyFrameRequester.minInterval
    private var pending: DispatchWorkItem?

    init(send: @escaping () -> Void) {
        self.send = send
    }

    func request() {
        guard pending == nil else { return }
        let wait = lastSentAt.map { $0 + interval - Self.now } ?? 0
        guard wait > 0 else {
            sendNow()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.pending = nil
            self?.sendNow()
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    /// A keyframe was decoded: the pending request, if any, is satisfied.
    func satisfied() {
        cancelPending()
        // Keep the backoff if decoding breaks again right after this keyframe; relax it once it has held.
        if let last = lastSentAt, Self.now - last > Self.maxInterval {
            interval = Self.minInterval
        }
    }

    func reset() {
        cancelPending()
        lastSentAt = nil
        interval = Self.minInterval
    }

    private func sendNow() {
        let now = Self.now
        if let last = lastSentAt, now - last <= Self.maxInterval * 2 {
            interval = min(interval * 2, Self.maxInterval)
        } else {
            interval = Self.minInterval
        }
        lastSentAt = now
        send()
    }

    private func cancelPending() {
        pending?.cancel()
        pending = nil
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
}

/// Shared Metal device, command queue, and BT.709 NV12 -> sRGB render pipeline.
/// Rendering decoded frames through a standard SDR sRGB CAMetalLayer completely avoids macOS
/// AVSampleBufferDisplayLayer hardware-overlay <-> GPU-compositor transitions that cause
/// sporadic brightness and gamma shifts.
private final class MetalVideoContext {
    static let shared: MetalVideoContext? = MetalVideoContext()

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let pipelineState: MTLRenderPipelineState

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VideoVertex {
        float2 position;
        float2 texCoord;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    vertex VertexOut videoVertexShader(
        const device VideoVertex* vertices [[buffer(0)]],
        uint vid [[vertex_id]]
    ) {
        VertexOut out;
        out.position = float4(vertices[vid].position, 0.0, 1.0);
        out.texCoord = vertices[vid].texCoord;
        return out;
    }

    fragment float4 videoNV12BT709Fragment(
        VertexOut in [[stage_in]],
        texture2d<float, access::sample> texY [[texture(0)]],
        texture2d<float, access::sample> texCbCr [[texture(1)]]
    ) {
        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float y = (texY.sample(s, in.texCoord).r - (16.0 / 255.0)) * (255.0 / 219.0);
        float2 cbcr = (texCbCr.sample(s, in.texCoord).rg - (128.0 / 255.0)) * (255.0 / 224.0);
        float cb = cbcr.x;
        float cr = cbcr.y;

        // Exact ITU-R BT.709 video-range Y'CbCr -> sRGB R'G'B'
        float r = y + 1.5748 * cr;
        float g = y - 0.187324 * cb - 0.468124 * cr;
        float b = y + 1.8556 * cb;
        return float4(saturate(float3(r, g, b)), 1.0);
    }
    """

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue() else {
            return nil
        }
        guard let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let vertexFn = library.makeFunction(name: "videoVertexShader"),
              let fragmentFn = library.makeFunction(name: "videoNV12BT709Fragment") else {
            return nil
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertexFn
        desc.fragmentFunction = fragmentFn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm

        guard let pipelineState = try? device.makeRenderPipelineState(descriptor: desc) else {
            return nil
        }

        self.device = device
        self.commandQueue = commandQueue
        self.pipelineState = pipelineState
    }
}

private struct MetalVideoVertex {
    var position: SIMD2<Float>
    var texCoord: SIMD2<Float>
}

/// Manages hardware H.264 decoding (`VTDecompressionSession`) and zero-copy Metal rendering
/// (`CAMetalLayer`) for one remote display, compositing both full-screen and 1:1 Retina ROI
/// frames in a single deterministic SDR sRGB render pass without brightness/gamma flicker.
final class DisplayVideoLayerController {
    let containerLayer: CALayer
    private let metalLayer = CAMetalLayer()
    private let metalContext = MetalVideoContext.shared
    private var textureCache: CVMetalTextureCache?

    private let fullDecoder = H264HardwareDecoder()
    private let roiDecoder = H264HardwareDecoder()

    private var fullPixelBuffer: CVPixelBuffer?
    private var roiPixelBuffer: CVPixelBuffer?
    private var activeRoiRect: CGRect = .zero
    private var pendingRoiRect: CGRect = .zero
    private var roiVisible: Bool = false

    private var currentVideoRect: CGRect = .zero
    private var currentClippedRect: CGRect = .zero
    private var backingScale: CGFloat = 2.0

    /// Already rate-limited; safe to forward straight to the server.
    var onRequestKeyFrame: (() -> Void)?
    private lazy var keyFrameRequester = KeyFrameRequester { [weak self] in
        self?.onRequestKeyFrame?()
    }

    var hasFrame: Bool { fullPixelBuffer != nil }

    init() {
        containerLayer = CALayer()
        containerLayer.masksToBounds = true
        containerLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "hidden": NSNull(),
            "opacity": NSNull()
        ]

        if let ctx = metalContext {
            metalLayer.device = ctx.device
            var cache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, ctx.device, nil, &cache)
            textureCache = cache
        }
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.wantsExtendedDynamicRangeContent = false
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.presentsWithTransaction = false
        metalLayer.maximumDrawableCount = 2
        metalLayer.isHidden = true
        metalLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "hidden": NSNull(),
            "opacity": NSNull(),
            "drawableSize": NSNull(),
            "contentsScale": NSNull()
        ]

        containerLayer.addSublayer(metalLayer)
    }

    func updateBackingScale(_ scale: CGFloat) {
        let s = max(scale, 1.0)
        backingScale = s
        containerLayer.contentsScale = s
        metalLayer.contentsScale = s
        updateMetalLayerGeometry()
        render()
    }

    /// Updates the full-screen video frame rect in containerLayer coordinates (origin top-left, flipped).
    func layout(videoRect: CGRect) {
        currentVideoRect = videoRect
        updateMetalLayerGeometry()
        render()
    }

    func enqueue(_ packet: H264VideoPacket) {
        if packet.isRoi {
            enqueueRoi(packet)
        } else {
            enqueueFull(packet)
        }
    }

    func hideRoi() {
        roiVisible = false
        roiPixelBuffer = nil
        activeRoiRect = .zero
        pendingRoiRect = .zero
        roiDecoder.reset()
        render()
    }

    func reset() {
        fullPixelBuffer = nil
        roiPixelBuffer = nil
        roiVisible = false
        activeRoiRect = .zero
        pendingRoiRect = .zero
        resetDecoders()
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.isHidden = true
        CATransaction.commit()
    }

    /// Drops decoder state but keeps the last picture on screen (link lost, waiting to reconnect).
    func resetDecoders() {
        fullDecoder.reset()
        roiDecoder.reset()
        keyFrameRequester.reset()
    }

    private func enqueueFull(_ packet: H264VideoPacket) {
        let result = fullDecoder.decode(annexBData: packet.annexBData, isKeyFrame: packet.isKeyFrame)
        if result.needsKeyFrame {
            keyFrameRequester.request()
            return
        }
        guard let pixelBuffer = result.pixelBuffer else {
            return
        }
        if packet.isKeyFrame {
            keyFrameRequester.satisfied()
        }
        fullPixelBuffer = pixelBuffer
        // The server streams either the full screen or one ROI per display, so a full frame outdates the ROI.
        roiVisible = false
        render()
    }

    private func enqueueRoi(_ packet: H264VideoPacket) {
        if !rectsNearlyEqual(pendingRoiRect, packet.roiRect) {
            // Reset decoder for the new ROI rect while keeping the previous roiPixelBuffer visible
            // until the new ROI keyframe decodes cleanly.
            roiDecoder.reset()
            pendingRoiRect = packet.roiRect
        }

        let result = roiDecoder.decode(annexBData: packet.annexBData, isKeyFrame: packet.isKeyFrame)
        if result.needsKeyFrame {
            keyFrameRequester.request()
            return
        }
        guard let pixelBuffer = result.pixelBuffer else {
            return
        }
        if packet.isKeyFrame {
            keyFrameRequester.satisfied()
        }

        roiPixelBuffer = pixelBuffer
        activeRoiRect = packet.roiRect
        roiVisible = true
        render()
    }

    private func updateMetalLayerGeometry() {
        let bounds = containerLayer.bounds
        let clipped = currentVideoRect.intersection(bounds)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if clipped.isNull || clipped.isEmpty || clipped.width < 1 || clipped.height < 1 {
            currentClippedRect = .zero
            metalLayer.isHidden = true
            CATransaction.commit()
            return
        }

        // Snap the Metal layer frame to integer physical pixels to eliminate sub-pixel shimmering
        let s = max(backingScale, 1.0)
        let minX = floor(clipped.minX * s) / s
        let minY = floor(clipped.minY * s) / s
        let maxX = ceil(clipped.maxX * s) / s
        let maxY = ceil(clipped.maxY * s) / s
        let snapped = CGRect(x: minX, y: minY, width: max(1.0 / s, maxX - minX), height: max(1.0 / s, maxY - minY))

        currentClippedRect = snapped
        metalLayer.frame = snapped
        let targetW = max(1, Int(round(snapped.width * s)))
        let targetH = max(1, Int(round(snapped.height * s)))
        let targetSize = CGSize(width: targetW, height: targetH)
        if metalLayer.drawableSize != targetSize {
            metalLayer.drawableSize = targetSize
        }
        if fullPixelBuffer != nil {
            metalLayer.isHidden = false
        }

        CATransaction.commit()
    }

    private func render() {
        guard let fullBuffer = fullPixelBuffer,
              let ctx = metalContext,
              let cache = textureCache,
              !currentClippedRect.isEmpty,
              currentClippedRect.width >= 1,
              currentClippedRect.height >= 1 else {
            return
        }

        if metalLayer.isHidden {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            metalLayer.isHidden = false
            CATransaction.commit()
        }

        autoreleasepool {
            guard let drawable = metalLayer.nextDrawable(),
                  let commandBuffer = ctx.commandQueue.makeCommandBuffer() else {
                return
            }

            let passDesc = MTLRenderPassDescriptor()
            passDesc.colorAttachments[0].texture = drawable.texture
            passDesc.colorAttachments[0].loadAction = .clear
            passDesc.colorAttachments[0].storeAction = .store
            passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
                return
            }
            encoder.setRenderPipelineState(ctx.pipelineState)

            draw(pixelBuffer: fullBuffer, inRect: currentVideoRect, encoder: encoder, cache: cache)

            if roiVisible, let roiBuffer = roiPixelBuffer, !activeRoiRect.isEmpty {
                let roiViewRect = pixelRect(for: activeRoiRect, in: currentVideoRect)
                draw(pixelBuffer: roiBuffer, inRect: roiViewRect, encoder: encoder, cache: cache)
            }

            encoder.endEncoding()
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }

    private func draw(
        pixelBuffer: CVPixelBuffer,
        inRect targetRect: CGRect,
        encoder: MTLRenderCommandEncoder,
        cache: CVMetalTextureCache
    ) {
        let yWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let yHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let cbcrWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let cbcrHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
        guard yWidth > 0, yHeight > 0, cbcrWidth > 0, cbcrHeight > 0 else { return }

        var cvTexY: CVMetalTexture?
        let statusY = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
            .r8Unorm,
            yWidth,
            yHeight,
            0,
            &cvTexY
        )

        var cvTexCbCr: CVMetalTexture?
        let statusCbCr = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
            .rg8Unorm,
            cbcrWidth,
            cbcrHeight,
            1,
            &cvTexCbCr
        )

        guard statusY == kCVReturnSuccess,
              statusCbCr == kCVReturnSuccess,
              let cvTexY,
              let cvTexCbCr,
              let texY = CVMetalTextureGetTexture(cvTexY),
              let texCbCr = CVMetalTextureGetTexture(cvTexCbCr) else {
            return
        }

        let clipW = currentClippedRect.width
        let clipH = currentClippedRect.height
        let normX0 = Float((targetRect.minX - currentClippedRect.minX) / clipW)
        let normY0 = Float((targetRect.minY - currentClippedRect.minY) / clipH)
        let normX1 = Float((targetRect.maxX - currentClippedRect.minX) / clipW)
        let normY1 = Float((targetRect.maxY - currentClippedRect.minY) / clipH)

        // Convert top-left normalized [0, 1] coordinates into Metal NDC (x: -1..1, y: +1..-1)
        let left = normX0 * 2.0 - 1.0
        let right = normX1 * 2.0 - 1.0
        let top = 1.0 - normY0 * 2.0
        let bottom = 1.0 - normY1 * 2.0

        var vertices: [MetalVideoVertex] = [
            MetalVideoVertex(position: SIMD2<Float>(left, top), texCoord: SIMD2<Float>(0, 0)),
            MetalVideoVertex(position: SIMD2<Float>(right, top), texCoord: SIMD2<Float>(1, 0)),
            MetalVideoVertex(position: SIMD2<Float>(left, bottom), texCoord: SIMD2<Float>(0, 1)),
            MetalVideoVertex(position: SIMD2<Float>(right, bottom), texCoord: SIMD2<Float>(1, 1))
        ]

        encoder.setVertexBytes(&vertices, length: MemoryLayout<MetalVideoVertex>.stride * vertices.count, index: 0)
        encoder.setFragmentTexture(texY, index: 0)
        encoder.setFragmentTexture(texCbCr, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func pixelRect(for normalizedRect: CGRect, in videoRect: CGRect) -> CGRect {
        CGRect(
            x: videoRect.origin.x + normalizedRect.origin.x * videoRect.width,
            y: videoRect.origin.y + normalizedRect.origin.y * videoRect.height,
            width: normalizedRect.width * videoRect.width,
            height: normalizedRect.height * videoRect.height
        )
    }

    private func rectsNearlyEqual(_ a: CGRect, _ b: CGRect) -> Bool {
        let eps: CGFloat = 0.002
        return abs(a.origin.x - b.origin.x) < eps
            && abs(a.origin.y - b.origin.y) < eps
            && abs(a.size.width - b.size.width) < eps
            && abs(a.size.height - b.size.height) < eps
    }
}
