import Foundation

/// Self-contained 4-bit IMA-ADPCM codec for low-latency, low-power 16kHz mono voice streaming.
///
/// Packet layout:
/// - Byte 0..1: Int16LE initial predictor (equals sample[0])
/// - Byte 2:    UInt8 initial stepIndex (0...88)
/// - Byte 3:    UInt8 flags (bit 0 = 1 if the last payload byte contains only the low nibble)
/// - Byte 4..N: Packed 4-bit nibbles (low nibble first, then high nibble) for sample[1..<count]
enum ImaAdpcmCodec {
    static let headerSize = 4

    private static let indexTable: [Int] = [
        -1, -1, -1, -1, 2, 4, 6, 8,
        -1, -1, -1, -1, 2, 4, 6, 8
    ]

    private static let stepTable: [Int] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
        19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
        50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
        130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
        337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
        876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
        2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358,
        5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    ]

    /// Encodes host-endian Int16 PCM samples into a self-contained IMA-ADPCM packet.
    /// `stepIndex` is carried across contiguous frames and clamped to 0...88.
    static func encode(_ samples: [Int16], stepIndex: inout Int) -> Data {
        guard !samples.isEmpty else { return Data() }

        var predictor = Int(samples[0])
        var idx = min(max(stepIndex, 0), 88)
        let remaining = samples.count - 1
        let payloadBytes = (remaining + 1) / 2
        let hasOddTrailing = (remaining & 1) != 0

        var out = Data(count: headerSize + payloadBytes)
        out.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let p16 = Int16(clamping: predictor).littleEndian
            ptr[0] = UInt8(truncatingIfNeeded: p16)
            ptr[1] = UInt8(truncatingIfNeeded: p16 >> 8)
            ptr[2] = UInt8(idx)
            ptr[3] = hasOddTrailing ? 1 : 0

            var outPos = headerSize
            var lowNibble: UInt8 = 0
            var writingHigh = false

            if remaining > 0 {
                for i in 1..<samples.count {
                    let sample = Int(samples[i])
                    var diff = sample - predictor
                    var code = 0
                    if diff < 0 {
                        code = 8
                        diff = -diff
                    }

                    let step = stepTable[idx]
                    var vpdiff = step >> 3
                    if diff >= step {
                        code |= 4
                        diff -= step
                        vpdiff += step
                    }
                    let step2 = step >> 1
                    if diff >= step2 {
                        code |= 2
                        diff -= step2
                        vpdiff += step2
                    }
                    let step4 = step >> 2
                    if diff >= step4 {
                        code |= 1
                        vpdiff += step4
                    }

                    if (code & 8) != 0 {
                        predictor -= vpdiff
                    } else {
                        predictor += vpdiff
                    }
                    if predictor > 32767 {
                        predictor = 32767
                    } else if predictor < -32768 {
                        predictor = -32768
                    }

                    idx += indexTable[code]
                    if idx < 0 {
                        idx = 0
                    } else if idx > 88 {
                        idx = 88
                    }

                    if writingHigh {
                        ptr[outPos] = lowNibble | (UInt8(code) << 4)
                        outPos += 1
                        writingHigh = false
                    } else {
                        lowNibble = UInt8(code)
                        writingHigh = true
                    }
                }
                if writingHigh {
                    ptr[outPos] = lowNibble
                }
            }
        }

        stepIndex = idx
        return out
    }

    /// Returns exact number of PCM samples contained in an IMA-ADPCM packet.
    static func decodedSampleCount(_ data: Data) -> Int {
        guard data.count >= headerSize else { return 0 }
        let payloadBytes = data.count - headerSize
        let flags = data[data.startIndex + 3]
        let hasOddTrailing = (flags & 1) != 0
        if payloadBytes == 0 {
            return 1
        }
        return 1 + payloadBytes * 2 - (hasOddTrailing ? 1 : 0)
    }

    /// Decodes an IMA-ADPCM packet directly into Float32 [-1.0, 1.0] samples to avoid intermediate copies.
    @discardableResult
    static func decodeToFloat32(_ data: Data, into dest: UnsafeMutablePointer<Float>, maxSamples: Int) -> Int {
        let totalSamples = decodedSampleCount(data)
        guard totalSamples > 0, maxSamples > 0 else { return 0 }
        let targetCount = min(totalSamples, maxSamples)

        return data.withUnsafeBytes { raw -> Int in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            let lo = UInt16(ptr[0])
            let hi = UInt16(ptr[1]) << 8
            var predictor = Int(Int16(bitPattern: lo | hi))
            var idx = min(max(Int(ptr[2]), 0), 88)
            let scale: Float = 1.0 / 32768.0

            dest[0] = Float(predictor) * scale
            if targetCount == 1 {
                return 1
            }

            var written = 1
            var bytePos = headerSize
            let endPos = data.count

            while written < targetCount && bytePos < endPos {
                let packed = ptr[bytePos]
                bytePos += 1

                let lowCode = Int(packed & 0x0F)
                predictor = decodeNibble(lowCode, predictor: predictor, stepIndex: &idx)
                dest[written] = Float(predictor) * scale
                written += 1

                if written < targetCount {
                    let highCode = Int((packed >> 4) & 0x0F)
                    predictor = decodeNibble(highCode, predictor: predictor, stepIndex: &idx)
                    dest[written] = Float(predictor) * scale
                    written += 1
                }
            }
            return written
        }
    }

    @inline(__always)
    private static func decodeNibble(_ code: Int, predictor: Int, stepIndex: inout Int) -> Int {
        let step = stepTable[stepIndex]
        var vpdiff = step >> 3
        if (code & 4) != 0 { vpdiff += step }
        if (code & 2) != 0 { vpdiff += step >> 1 }
        if (code & 1) != 0 { vpdiff += step >> 2 }

        var nextPredictor = (code & 8) != 0 ? (predictor - vpdiff) : (predictor + vpdiff)
        if nextPredictor > 32767 {
            nextPredictor = 32767
        } else if nextPredictor < -32768 {
            nextPredictor = -32768
        }

        var nextIdx = stepIndex + indexTable[code]
        if nextIdx < 0 {
            nextIdx = 0
        } else if nextIdx > 88 {
            nextIdx = 88
        }
        stepIndex = nextIdx
        return nextPredictor
    }
}
