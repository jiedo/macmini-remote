/**
 * Self-contained 4-bit IMA-ADPCM codec + lightweight integer VAD energy helper
 * for low-latency, low-power 16kHz mono voice transmission.
 *
 * Packet layout (matches mac-server/Sources/MacMiniRemote/ImaAdpcmCodec.swift):
 * - Byte 0..1: Int16LE initial predictor (equals sample[0])
 * - Byte 2:    UInt8 initial stepIndex (0..88)
 * - Byte 3:    UInt8 flags (bit 0 = 1 if last byte only contains the low nibble)
 * - Byte 4..N: Packed 4-bit nibbles (low nibble first, then high nibble) for sample[1..N-1]
 */

const HEADER_SIZE: number = 4;

const INDEX_TABLE: Int32Array = new Int32Array([
  -1, -1, -1, -1, 2, 4, 6, 8,
  -1, -1, -1, -1, 2, 4, 6, 8
]);

const STEP_TABLE: Int32Array = new Int32Array([
  7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
  19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
  50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
  130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
  337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
  876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
  2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358,
  5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
  15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
]);

export interface PcmEnergyStats {
  sampleCount: number;
  peakAbs: number;
  meanAbs: number;
}

export function analyzePcm16LeEnergy(pcm: ArrayBuffer): PcmEnergyStats {
  const sampleCount = pcm.byteLength >> 1;
  if (sampleCount <= 0) {
    return { sampleCount: 0, peakAbs: 0, meanAbs: 0 };
  }
  const view = new DataView(pcm);
  let peak = 0;
  let sum = 0;
  for (let i = 0; i < sampleCount; i++) {
    const s = view.getInt16(i << 1, true);
    const absVal = s < 0 ? -s : s;
    if (absVal > peak) {
      peak = absVal;
    }
    sum += absVal;
  }
  return {
    sampleCount,
    peakAbs: peak,
    meanAbs: Math.floor(sum / sampleCount)
  };
}

export class ImaAdpcmEncoder {
  private stepIndex: number = 0;

  public reset(): void {
    this.stepIndex = 0;
  }

  public encodePcm16Le(pcm: ArrayBuffer): ArrayBuffer {
    const sampleCount = pcm.byteLength >> 1;
    if (sampleCount <= 0) {
      return new ArrayBuffer(0);
    }

    const src = new DataView(pcm);
    let predictor = src.getInt16(0, true);
    let idx = this.stepIndex;
    if (idx < 0) {
      idx = 0;
    } else if (idx > 88) {
      idx = 88;
    }

    const remaining = sampleCount - 1;
    const payloadBytes = (remaining + 1) >> 1;
    const hasOddTrailing = (remaining & 1) !== 0;

    const outBuf = new ArrayBuffer(HEADER_SIZE + payloadBytes);
    const outBytes = new Uint8Array(outBuf);
    outBytes[0] = predictor & 0xFF;
    outBytes[1] = (predictor >> 8) & 0xFF;
    outBytes[2] = idx & 0xFF;
    outBytes[3] = hasOddTrailing ? 1 : 0;

    let outPos = HEADER_SIZE;
    let lowNibble = 0;
    let writingHigh = false;

    for (let i = 1; i < sampleCount; i++) {
      const sample = src.getInt16(i << 1, true);
      let diff = sample - predictor;
      let code = 0;
      if (diff < 0) {
        code = 8;
        diff = -diff;
      }

      const step = STEP_TABLE[idx];
      let vpdiff = step >> 3;
      if (diff >= step) {
        code |= 4;
        diff -= step;
        vpdiff += step;
      }
      const step2 = step >> 1;
      if (diff >= step2) {
        code |= 2;
        diff -= step2;
        vpdiff += step2;
      }
      const step4 = step >> 2;
      if (diff >= step4) {
        code |= 1;
        vpdiff += step4;
      }

      if ((code & 8) !== 0) {
        predictor -= vpdiff;
      } else {
        predictor += vpdiff;
      }
      if (predictor > 32767) {
        predictor = 32767;
      } else if (predictor < -32768) {
        predictor = -32768;
      }

      idx += INDEX_TABLE[code];
      if (idx < 0) {
        idx = 0;
      } else if (idx > 88) {
        idx = 88;
      }

      if (writingHigh) {
        outBytes[outPos] = lowNibble | (code << 4);
        outPos++;
        writingHigh = false;
      } else {
        lowNibble = code;
        writingHigh = true;
      }
    }

    if (writingHigh) {
      outBytes[outPos] = lowNibble;
    }

    this.stepIndex = idx;
    return outBuf;
  }
}

export function decodeImaAdpcmToPcm16Le(adpcm: ArrayBuffer): ArrayBuffer {
  if (adpcm.byteLength < HEADER_SIZE) {
    return new ArrayBuffer(0);
  }
  const src = new Uint8Array(adpcm);
  const payloadBytes = adpcm.byteLength - HEADER_SIZE;
  const hasOddTrailing = (src[3] & 1) !== 0;
  const sampleCount = payloadBytes === 0 ? 1 : (1 + (payloadBytes << 1) - (hasOddTrailing ? 1 : 0));
  if (sampleCount <= 0) {
    return new ArrayBuffer(0);
  }

  let predictor = (src[0] | (src[1] << 8));
  if ((predictor & 0x8000) !== 0) {
    predictor -= 0x10000;
  }
  let idx = src[2];
  if (idx < 0) {
    idx = 0;
  } else if (idx > 88) {
    idx = 88;
  }

  const outBuf = new ArrayBuffer(sampleCount << 1);
  const outBytes = new Uint8Array(outBuf);
  outBytes[0] = predictor & 0xFF;
  outBytes[1] = (predictor >> 8) & 0xFF;

  let written = 1;
  let bytePos = HEADER_SIZE;
  const endPos = adpcm.byteLength;

  while (written < sampleCount && bytePos < endPos) {
    const packed = src[bytePos];
    bytePos++;

    // Low nibble
    const lowCode = packed & 0x0F;
    let step = STEP_TABLE[idx];
    let vpdiff = step >> 3;
    if ((lowCode & 4) !== 0) {
      vpdiff += step;
    }
    if ((lowCode & 2) !== 0) {
      vpdiff += step >> 1;
    }
    if ((lowCode & 1) !== 0) {
      vpdiff += step >> 2;
    }
    predictor = (lowCode & 8) !== 0 ? (predictor - vpdiff) : (predictor + vpdiff);
    if (predictor > 32767) {
      predictor = 32767;
    } else if (predictor < -32768) {
      predictor = -32768;
    }
    idx += INDEX_TABLE[lowCode];
    if (idx < 0) {
      idx = 0;
    } else if (idx > 88) {
      idx = 88;
    }
    const outOff1 = written << 1;
    outBytes[outOff1] = predictor & 0xFF;
    outBytes[outOff1 + 1] = (predictor >> 8) & 0xFF;
    written++;

    // High nibble
    if (written < sampleCount) {
      const highCode = (packed >> 4) & 0x0F;
      step = STEP_TABLE[idx];
      vpdiff = step >> 3;
      if ((highCode & 4) !== 0) {
        vpdiff += step;
      }
      if ((highCode & 2) !== 0) {
        vpdiff += step >> 1;
      }
      if ((highCode & 1) !== 0) {
        vpdiff += step >> 2;
      }
      predictor = (highCode & 8) !== 0 ? (predictor - vpdiff) : (predictor + vpdiff);
      if (predictor > 32767) {
        predictor = 32767;
      } else if (predictor < -32768) {
        predictor = -32768;
      }
      idx += INDEX_TABLE[highCode];
      if (idx < 0) {
        idx = 0;
      } else if (idx > 88) {
        idx = 88;
      }
      const outOff2 = written << 1;
      outBytes[outOff2] = predictor & 0xFF;
      outBytes[outOff2 + 1] = (predictor >> 8) & 0xFF;
      written++;
    }
  }

  return outBuf;
}
