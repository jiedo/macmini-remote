import { audio } from '@kit.AudioKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0002;
const TAG = 'AtvvAudio';

const STEP_TABLE: number[] = [
  7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31,
  34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130,
  143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449,
  494, 544, 598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411,
  1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026,
  4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442,
  11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623,
  27086, 29794, 32767,
];

const INDEX_TABLE: number[] = [-1, -1, -1, -1, 2, 4, 6, 8];

export interface DecodedChunkResult {
  pcmBytes: Uint8Array;
  sampleCount: number;
  levelPercent: number;
  peakSample: number;
}

/**
 * ATVV 16kHz Mono High-Nibble-First IMA-ADPCM Decoder
 * Matches remote-buddy ATVVProtocol.swift (IMAADPCMDecoder + PCMPostprocessor + FrameAccumulator).
 */
export class AtvvImaAdpcmDecoder {
  private predictor: number = 0;
  private stepIndex: number = 0;
  private previousSample: number | null = null;
  private precedingSample: number | null = null;
  private pendingBytes: Uint8Array = new Uint8Array(0);
  private hasPendingSync: boolean = false;
  private hasReceivedSync: boolean = false;
  private pendingSyncPredictor: number = 0;
  private pendingSyncStepIndex: number = 0;
  private framesBeforeSync: number = 0;
  private frameSize: number = 134;

  public reset(frameSize: number = 134): void {
    this.predictor = 0;
    this.stepIndex = 0;
    this.previousSample = null;
    this.precedingSample = null;
    this.pendingBytes = new Uint8Array(0);
    this.hasPendingSync = false;
    this.hasReceivedSync = false;
    this.framesBeforeSync = 0;
    if (frameSize >= 1 && frameSize <= 512) {
      this.frameSize = frameSize;
    }
  }

  public setFrameSize(frameSize: number): void {
    if (frameSize >= 1 && frameSize <= 512) {
      this.frameSize = frameSize;
    }
  }

  public synchronize(predictor: number, stepIndex: number, ignoreZeroAfterFirstSync: boolean = false): void {
    // G9N9N firmware 26.2 sends zero state every 16 frames even during speech.
    if (ignoreZeroAfterFirstSync && this.hasReceivedSync && predictor === 0 && stepIndex === 0) {
      return;
    }
    this.hasReceivedSync = true;
    this.pendingSyncPredictor = Math.min(32767, Math.max(-32768, predictor));
    this.pendingSyncStepIndex = Math.min(88, Math.max(0, stepIndex));
    this.hasPendingSync = true;
    this.framesBeforeSync = this.pendingBytes.length === 0 ? 0 : 1;
  }

  public append(chunk: Uint8Array, gainDb: number = 6.0): DecodedChunkResult | null {
    if (chunk.length === 0) {
      return null;
    }
    const merged = new Uint8Array(this.pendingBytes.length + chunk.length);
    merged.set(this.pendingBytes, 0);
    merged.set(chunk, this.pendingBytes.length);

    const frameSize = this.frameSize;
    const frameCount = Math.floor(merged.length / frameSize);
    if (frameCount === 0) {
      this.pendingBytes = merged;
      return null;
    }

    const consumed = frameCount * frameSize;
    const remainder = merged.length - consumed;
    this.pendingBytes = remainder > 0 ? merged.slice(consumed) : new Uint8Array(0);

    const totalSamples = consumed * 2;
    const pcmBytes = new Uint8Array(totalSamples * 2);
    let outSampleIdx = 0;
    let peak = 0;
    let sumSq = 0;
    const gain = Math.pow(10.0, Math.min(24.0, Math.max(-24.0, gainDb)) / 20.0);

    for (let f = 0; f < frameCount; f++) {
      if (this.hasPendingSync && this.framesBeforeSync === 0) {
        this.predictor = this.pendingSyncPredictor;
        this.stepIndex = this.pendingSyncStepIndex;
        this.hasPendingSync = false;
      }
      if (this.framesBeforeSync > 0) {
        this.framesBeforeSync -= 1;
      }

      const start = f * frameSize;
      for (let i = 0; i < frameSize; i++) {
        const b = merged[start + i];
        const s1 = this.postprocessSample(this.decodeNibble((b >> 4) & 0x0F), gain);
        const s2 = this.postprocessSample(this.decodeNibble(b & 0x0F), gain);

        pcmBytes[outSampleIdx * 2] = s1 & 0xFF;
        pcmBytes[outSampleIdx * 2 + 1] = (s1 >> 8) & 0xFF;
        outSampleIdx++;

        pcmBytes[outSampleIdx * 2] = s2 & 0xFF;
        pcmBytes[outSampleIdx * 2 + 1] = (s2 >> 8) & 0xFF;
        outSampleIdx++;

        const a1 = Math.abs(s1);
        const a2 = Math.abs(s2);
        if (a1 > peak) {
          peak = a1;
        }
        if (a2 > peak) {
          peak = a2;
        }
        sumSq += s1 * s1 + s2 * s2;
      }
    }

    const rms = Math.sqrt(sumSq / Math.max(1, totalSamples));
    const levelPercent = Math.min(100, Math.round((rms / 8000.0) * 100));
    return {
      pcmBytes,
      sampleCount: totalSamples,
      levelPercent,
      peakSample: peak,
    };
  }

  public flush(gainDb: number = 6.0): DecodedChunkResult | null {
    if (this.pendingBytes.length === 0) {
      return null;
    }
    const rem = this.pendingBytes;
    this.pendingBytes = new Uint8Array(0);

    if (this.hasPendingSync && this.framesBeforeSync === 0) {
      this.predictor = this.pendingSyncPredictor;
      this.stepIndex = this.pendingSyncStepIndex;
      this.hasPendingSync = false;
    }
    if (this.framesBeforeSync > 0) {
      this.framesBeforeSync -= 1;
    }

    const totalSamples = rem.length * 2;
    const pcmBytes = new Uint8Array(totalSamples * 2);
    let outSampleIdx = 0;
    let peak = 0;
    let sumSq = 0;
    const gain = Math.pow(10.0, Math.min(24.0, Math.max(-24.0, gainDb)) / 20.0);

    for (let i = 0; i < rem.length; i++) {
      const b = rem[i];
      const s1 = this.postprocessSample(this.decodeNibble((b >> 4) & 0x0F), gain);
      const s2 = this.postprocessSample(this.decodeNibble(b & 0x0F), gain);

      pcmBytes[outSampleIdx * 2] = s1 & 0xFF;
      pcmBytes[outSampleIdx * 2 + 1] = (s1 >> 8) & 0xFF;
      outSampleIdx++;

      pcmBytes[outSampleIdx * 2] = s2 & 0xFF;
      pcmBytes[outSampleIdx * 2 + 1] = (s2 >> 8) & 0xFF;
      outSampleIdx++;

      const a1 = Math.abs(s1);
      const a2 = Math.abs(s2);
      if (a1 > peak) {
        peak = a1;
      }
      if (a2 > peak) {
        peak = a2;
      }
      sumSq += s1 * s1 + s2 * s2;
    }

    const rms = Math.sqrt(sumSq / Math.max(1, totalSamples));
    const levelPercent = Math.min(100, Math.round((rms / 8000.0) * 100));
    return {
      pcmBytes,
      sampleCount: totalSamples,
      levelPercent,
      peakSample: peak,
    };
  }

  private decodeNibble(nibble: number): number {
    const step = STEP_TABLE[this.stepIndex];
    let diff = step >> 3;
    if ((nibble & 1) !== 0) {
      diff += step >> 2;
    }
    if ((nibble & 2) !== 0) {
      diff += step >> 1;
    }
    if ((nibble & 4) !== 0) {
      diff += step;
    }
    this.predictor += (nibble & 8) !== 0 ? -diff : diff;
    if (this.predictor > 32767) {
      this.predictor = 32767;
    } else if (this.predictor < -32768) {
      this.predictor = -32768;
    }
    this.stepIndex += INDEX_TABLE[nibble & 7];
    if (this.stepIndex < 0) {
      this.stepIndex = 0;
    } else if (this.stepIndex > 88) {
      this.stepIndex = 88;
    }
    return this.predictor;
  }

  private postprocessSample(sample: number, gain: number): number {
    const last = this.previousSample !== null ? this.previousSample : sample;
    const beforeLast = this.precedingSample !== null ? this.precedingSample : last;
    const filtered = (beforeLast + 2 * last + sample) >> 2;
    this.precedingSample = last;
    this.previousSample = sample;
    const scaled = Math.round(filtered * gain);
    if (scaled > 32767) {
      return 32767;
    }
    if (scaled < -32768) {
      return -32768;
    }
    return scaled;
  }
}

/**
 * Plays a recorded 16kHz mono PCM16LE clip through the MatePad speaker.
 */
export class PcmClipPlayer {
  private renderer: audio.AudioRenderer | null = null;
  private pcmData: Uint8Array = new Uint8Array(0);
  private readOffset: number = 0;
  private isPlaying: boolean = false;
  private finishTimer: number = -1;

  public async play(pcmData: Uint8Array, onStateChange: (playing: boolean) => void): Promise<void> {
    await this.stop();
    if (pcmData.length === 0) {
      onStateChange(false);
      return;
    }

    this.pcmData = pcmData;
    this.readOffset = 0;

    const streamInfo: audio.AudioStreamInfo = {
      samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
      channels: audio.AudioChannel.CHANNEL_1,
      sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
      encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW,
    };
    const rendererInfo: audio.AudioRendererInfo = {
      usage: audio.StreamUsage.STREAM_USAGE_MUSIC,
      rendererFlags: 0,
    };
    const options: audio.AudioRendererOptions = {
      streamInfo,
      rendererInfo,
    };

    try {
      const ren = await audio.createAudioRenderer(options);
      this.renderer = ren;
      this.isPlaying = true;
      onStateChange(true);

      ren.on('writeData', (buffer: ArrayBuffer): audio.AudioDataCallbackResult => {
        const dest = new Uint8Array(buffer);
        dest.fill(0);
        if (!this.isPlaying || this.readOffset >= this.pcmData.length) {
          if (this.finishTimer < 0) {
            this.finishTimer = setTimeout(() => {
              this.finishTimer = -1;
              this.stop().then(() => onStateChange(false));
            }, 120);
          }
          return audio.AudioDataCallbackResult.VALID;
        }
        const remaining = this.pcmData.length - this.readOffset;
        const take = Math.min(dest.length, remaining);
        dest.set(this.pcmData.subarray(this.readOffset, this.readOffset + take), 0);
        this.readOffset += take;
        return audio.AudioDataCallbackResult.VALID;
      });

      await ren.start();
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'PcmClipPlayer start failed: %{public}s', JSON.stringify(err));
      await this.stop();
      onStateChange(false);
    }
  }

  public async stop(): Promise<void> {
    this.isPlaying = false;
    if (this.finishTimer >= 0) {
      clearTimeout(this.finishTimer);
      this.finishTimer = -1;
    }
    const ren = this.renderer;
    this.renderer = null;
    if (ren !== null) {
      try {
        ren.off('writeData');
        await ren.stop();
      } catch (_e) {
        // ignore
      }
      try {
        await ren.release();
      } catch (_e) {
        // ignore
      }
    }
  }
}
