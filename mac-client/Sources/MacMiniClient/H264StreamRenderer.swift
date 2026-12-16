import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import QuartzCore

/// Converts Annex-B H.264 packets into AVCC CMSampleBuffers ready for hardware-accelerated
/// zero-copy rendering in AVSampleBufferDisplayLayer.
final class H264SampleBufferBuilder {
    private var sps: Data?
    private var pps: Data?
    private var formatDescription: CMVideoFormatDescription?
    private var needsKeyFrame: Bool = true
    private var frameIndex: Int64 = 0

    func reset() {
        sps = nil
        pps = nil
        formatDescription = nil
        needsKeyFrame = true
        frameIndex = 0
    }

    func buildSampleBuffer(from annexBData: Data, isKeyFrame: Bool) -> CMSampleBuffer? {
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

        return sb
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

/// Manages one full-screen AVSampleBufferDisplayLayer + two ping-pong ROI layers
/// for artifact-free, flicker-free 1:1 Retina H.264 hardware decoding.
final class DisplayVideoLayerController {
    let containerLayer: CALayer
    private let fullLayer = AVSampleBufferDisplayLayer()
    private let roiLayers: [AVSampleBufferDisplayLayer] = [
        AVSampleBufferDisplayLayer(),
        AVSampleBufferDisplayLayer()
    ]

    private let fullBuilder = H264SampleBufferBuilder()
    private let roiBuilders: [H264SampleBufferBuilder] = [
        H264SampleBufferBuilder(),
        H264SampleBufferBuilder()
    ]

    private var activeRoiSlot: Int = -1 // -1 means hidden
    private var slotRoiRects: [CGRect] = [.zero, .zero]
    private var currentVideoRect: CGRect = .zero

    var onRequestKeyFrame: (() -> Void)?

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

        configure(layer: fullLayer)
        containerLayer.addSublayer(fullLayer)

        for layer in roiLayers {
            configure(layer: layer)
            layer.isHidden = true
            containerLayer.addSublayer(layer)
        }
    }

    private func configure(layer: AVSampleBufferDisplayLayer) {
        layer.videoGravity = .resize
        layer.backgroundColor = CGColor.clear
        // Keep remote desktop video strictly SDR so macOS XDR/EDR headroom adjustments
        // never dim and slowly fade-back the remote viewport brightness.
        layer.wantsExtendedDynamicRangeContent = false
        layer.preventsDisplaySleepDuringVideoPlayback = false
        layer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "hidden": NSNull(),
            "opacity": NSNull()
        ]
    }

    func updateBackingScale(_ scale: CGFloat) {
        let s = max(scale, 1.0)
        containerLayer.contentsScale = s
        fullLayer.contentsScale = s
        for layer in roiLayers {
            layer.contentsScale = s
        }
    }

    /// Updates the full-screen video frame rect in containerLayer coordinates (origin top-left or bottom-left matching CALayer).
    /// Note: The host NSView is flipped (isFlipped = true), so y=0 is at the top.
    func layout(videoRect: CGRect) {
        currentVideoRect = videoRect
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fullLayer.frame = videoRect
        for idx in 0..<roiLayers.count {
            if !slotRoiRects[idx].isEmpty {
                roiLayers[idx].frame = pixelRect(for: slotRoiRects[idx], in: videoRect)
            }
        }
        CATransaction.commit()
    }

    func enqueue(_ packet: H264VideoPacket) {
        if packet.isRoi {
            enqueueRoi(packet)
        } else {
            enqueueFull(packet)
        }
    }

    func hideRoi() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        activeRoiSlot = -1
        for idx in 0..<roiLayers.count {
            roiLayers[idx].isHidden = true
            roiLayers[idx].flushAndRemoveImage()
            roiBuilders[idx].reset()
            slotRoiRects[idx] = .zero
        }
        CATransaction.commit()
    }

    func reset() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fullLayer.flushAndRemoveImage()
        fullBuilder.reset()
        activeRoiSlot = -1
        for idx in 0..<roiLayers.count {
            roiLayers[idx].isHidden = true
            roiLayers[idx].flushAndRemoveImage()
            roiBuilders[idx].reset()
            slotRoiRects[idx] = .zero
        }
        CATransaction.commit()
    }

    private func enqueueFull(_ packet: H264VideoPacket) {
        if fullLayer.status == .failed {
            fullLayer.flush()
            fullBuilder.reset()
            onRequestKeyFrame?()
            return
        }
        guard let sb = fullBuilder.buildSampleBuffer(from: packet.annexBData, isKeyFrame: packet.isKeyFrame) else {
            return
        }
        fullLayer.enqueue(sb)
    }

    private func enqueueRoi(_ packet: H264VideoPacket) {
        let targetSlot: Int
        let switchingSlot: Bool

        if activeRoiSlot >= 0 && rectsNearlyEqual(slotRoiRects[activeRoiSlot], packet.roiRect) {
            targetSlot = activeRoiSlot
            switchingSlot = false
        } else {
            targetSlot = (activeRoiSlot == 0) ? 1 : 0
            switchingSlot = true
            if !rectsNearlyEqual(slotRoiRects[targetSlot], packet.roiRect) {
                roiLayers[targetSlot].flushAndRemoveImage()
                roiBuilders[targetSlot].reset()
                slotRoiRects[targetSlot] = packet.roiRect
            }
        }

        let layer = roiLayers[targetSlot]
        let builder = roiBuilders[targetSlot]

        if layer.status == .failed {
            layer.flush()
            builder.reset()
            onRequestKeyFrame?()
            return
        }

        guard let sb = builder.buildSampleBuffer(from: packet.annexBData, isKeyFrame: packet.isKeyFrame) else {
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = pixelRect(for: packet.roiRect, in: currentVideoRect)
        layer.enqueue(sb)

        if switchingSlot {
            let previousSlot = activeRoiSlot
            activeRoiSlot = targetSlot
            layer.isHidden = false
            if previousSlot >= 0 && previousSlot != targetSlot {
                roiLayers[previousSlot].isHidden = true
            }
        } else if layer.isHidden {
            layer.isHidden = false
        }
        CATransaction.commit()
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
