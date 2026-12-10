import { audio } from '@kit.AudioKit';
import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { analyzePcm16LeEnergy, decodeImaAdpcmToPcm16Le, ImaAdpcmEncoder } from './ImaAdpcmCodec';

const DOMAIN = 0x0002;
const LOG_TAG = 'AudioBridge';

/**
 * Bidirectional 16kHz mono PCM16LE audio bridge:
 * - Uplink: MatePad Microphone -> callback (sent over WebSocket to Mac mini BlackHole 2ch)
 * - Downlink: Incoming PCM from Mac mini -> MatePad Speaker
 */
export class AudioBridge {
  private capturer: audio.AudioCapturer | null = null;
  private renderer: audio.AudioRenderer | null = null;
  private isCapturing: boolean = false;
  private isRendering: boolean = false;
  private downlinkQueue: Uint8Array[] = [];
  private downlinkOffset: number = 0;
  private readonly maxQueuedChunks: number = 25;

  // Low-power voice-recognition uplink codec & silence gate (VAD)
  private uplinkAdpcmEnabled: boolean = true;
  private adpcmEncoder: ImaAdpcmEncoder = new ImaAdpcmEncoder();
  private preRollPcm: ArrayBuffer | null = null;
  private vadHangoverSamples: number = 0;
  private readonly vadPeakThreshold: number = 360;
  private readonly vadMeanThreshold: number = 110;
  private readonly vadHangoverDurationSamples: number = 6400; // 400ms @ 16kHz

  public setUplinkAdpcmEnabled(enabled: boolean): void {
    this.uplinkAdpcmEnabled = enabled;
    this.adpcmEncoder.reset();
  }

  public async ensureMicPermission(context: common.UIAbilityContext): Promise<boolean> {
    const atManager = abilityAccessCtrl.createAtManager();
    const permissions: Permissions[] = ['ohos.permission.MICROPHONE'];
    try {
      const result = await atManager.requestPermissionsFromUser(context, permissions);
      return result.authResults.length > 0 && result.authResults[0] === 0;
    } catch (err) {
      hilog.error(DOMAIN, LOG_TAG, 'Mic permission request failed: %{public}s', JSON.stringify(err));
      return false;
    }
  }

  public async startCapture(
    context: common.UIAbilityContext,
    onAudioPacket: (payload: ArrayBuffer, isAdpcm: boolean) => void
  ): Promise<boolean> {
    if (this.isCapturing) {
      return true;
    }
    const granted = await this.ensureMicPermission(context);
    if (!granted) {
      return false;
    }
    this.adpcmEncoder.reset();
    this.preRollPcm = null;
    this.vadHangoverSamples = 0;

    const streamInfo: audio.AudioStreamInfo = {
      samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
      channels: audio.AudioChannel.CHANNEL_1,
      sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
      encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
    };

    const capturerInfo: audio.AudioCapturerInfo = {
      source: audio.SourceType.SOURCE_TYPE_VOICE_COMMUNICATION,
      capturerFlags: 0
    };

    const options: audio.AudioCapturerOptions = {
      streamInfo,
      capturerInfo
    };

    try {
      const cap = await audio.createAudioCapturer(options);
      this.capturer = cap;
      cap.on('readData', (buffer: ArrayBuffer) => {
        if (this.isCapturing && buffer.byteLength > 0) {
          this.handleCapturedPcm(buffer.slice(0), onAudioPacket);
        }
      });
      await cap.start();
      this.isCapturing = true;
      hilog.info(DOMAIN, LOG_TAG, 'Mic capture started (16kHz mono, adpcm=%{public}s, VAD on)',
        this.uplinkAdpcmEnabled ? 'true' : 'false');
      return true;
    } catch (err) {
      hilog.error(DOMAIN, LOG_TAG, 'Failed to start AudioCapturer: %{public}s', JSON.stringify(err));
      await this.stopCapture();
      return false;
    }
  }

  private handleCapturedPcm(
    pcm: ArrayBuffer,
    onAudioPacket: (payload: ArrayBuffer, isAdpcm: boolean) => void
  ): void {
    const stats = analyzePcm16LeEnergy(pcm);
    if (stats.sampleCount <= 0) {
      return;
    }
    const isVoice = stats.peakAbs >= this.vadPeakThreshold || stats.meanAbs >= this.vadMeanThreshold;
    if (isVoice) {
      const wasSilent = this.vadHangoverSamples <= 0;
      this.vadHangoverSamples = this.vadHangoverDurationSamples;
      if (wasSilent && this.preRollPcm !== null) {
        this.emitUplinkChunk(this.preRollPcm, onAudioPacket);
        this.preRollPcm = null;
      }
      this.emitUplinkChunk(pcm, onAudioPacket);
    } else if (this.vadHangoverSamples > 0) {
      this.vadHangoverSamples = Math.max(0, this.vadHangoverSamples - stats.sampleCount);
      this.emitUplinkChunk(pcm, onAudioPacket);
    } else {
      // Silent: keep 1-frame pre-roll to preserve initial consonants when speech starts, send nothing (0 KB/s)
      this.preRollPcm = pcm;
      this.adpcmEncoder.reset();
    }
  }

  private emitUplinkChunk(
    pcm: ArrayBuffer,
    onAudioPacket: (payload: ArrayBuffer, isAdpcm: boolean) => void
  ): void {
    if (this.uplinkAdpcmEnabled) {
      const encoded = this.adpcmEncoder.encodePcm16Le(pcm);
      if (encoded.byteLength > 0) {
        onAudioPacket(encoded, true);
      }
    } else {
      onAudioPacket(pcm, false);
    }
  }

  public async stopCapture(): Promise<void> {
    this.isCapturing = false;
    this.preRollPcm = null;
    this.vadHangoverSamples = 0;
    this.adpcmEncoder.reset();
    const cap = this.capturer;
    this.capturer = null;
    if (cap !== null) {
      try {
        cap.off('readData');
        await cap.stop();
      } catch (_e) {
        // ignore
      }
      try {
        await cap.release();
      } catch (_e) {
        // ignore
      }
    }
  }

  public async startRenderer(): Promise<boolean> {
    if (this.isRendering) {
      return true;
    }
    this.downlinkQueue = [];
    this.downlinkOffset = 0;

    const streamInfo: audio.AudioStreamInfo = {
      samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
      channels: audio.AudioChannel.CHANNEL_1,
      sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
      encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
    };

    const rendererInfo: audio.AudioRendererInfo = {
      usage: audio.StreamUsage.STREAM_USAGE_MUSIC,
      rendererFlags: 0
    };

    const options: audio.AudioRendererOptions = {
      streamInfo,
      rendererInfo
    };

    try {
      const ren = await audio.createAudioRenderer(options);
      this.renderer = ren;
      ren.on('writeData', (buffer: ArrayBuffer): audio.AudioDataCallbackResult => {
        this.fillPlaybackBuffer(new Uint8Array(buffer));
        return audio.AudioDataCallbackResult.VALID;
      });
      await ren.start();
      this.isRendering = true;
      hilog.info(DOMAIN, LOG_TAG, 'Downlink AudioRenderer started');
      return true;
    } catch (err) {
      hilog.error(DOMAIN, LOG_TAG, 'Failed to start AudioRenderer: %{public}s', JSON.stringify(err));
      await this.stopRenderer();
      return false;
    }
  }

  public enqueueDownlinkPCM(pcm: ArrayBuffer): void {
    if (!this.isRendering || pcm.byteLength === 0) {
      return;
    }
    if (this.downlinkQueue.length >= this.maxQueuedChunks) {
      this.downlinkQueue.shift();
      this.downlinkOffset = 0;
    }
    this.downlinkQueue.push(new Uint8Array(pcm));
  }

  public enqueueDownlinkAdpcm(adpcm: ArrayBuffer): void {
    if (!this.isRendering || adpcm.byteLength === 0) {
      return;
    }
    const pcm = decodeImaAdpcmToPcm16Le(adpcm);
    if (pcm.byteLength > 0) {
      this.enqueueDownlinkPCM(pcm);
    }
  }

  private fillPlaybackBuffer(dest: Uint8Array): void {
    dest.fill(0);
    let written = 0;
    while (written < dest.byteLength && this.downlinkQueue.length > 0) {
      const head = this.downlinkQueue[0];
      const available = head.byteLength - this.downlinkOffset;
      const needed = dest.byteLength - written;
      const take = Math.min(available, needed);
      dest.set(head.subarray(this.downlinkOffset, this.downlinkOffset + take), written);
      written += take;
      this.downlinkOffset += take;
      if (this.downlinkOffset >= head.byteLength) {
        this.downlinkQueue.shift();
        this.downlinkOffset = 0;
      }
    }
  }

  public async stopRenderer(): Promise<void> {
    this.isRendering = false;
    this.downlinkQueue = [];
    this.downlinkOffset = 0;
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

  public async releaseAll(): Promise<void> {
    await this.stopCapture();
    await this.stopRenderer();
  }
}
