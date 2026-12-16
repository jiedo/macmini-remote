import { webSocket } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import {
  APP_VERSION,
  ApplyDisplayProfileMessage,
  ClientHelloMessage,
  KeyEventMessage,
  KeyMessage,
  LockScreenMessage,
  MouseAbsMessage,
  MouseButtonMessage,
  MouseClickMessage,
  MouseMoveMessage,
  packBinaryMessage,
  PROTOCOL_MAJOR,
  ReleaseAllMessage,
  RequestKeyFrameMessage,
  ScrollMessage,
  SelectDisplayMessage,
  ServerHelloMessage,
  SetPrivacyCurtainMessage,
  SetRoiMessage,
  StreamConfigMessage,
  TAG_DOWNLINK_AUDIO_ADPCM,
  TAG_SCREEN_H264_FRAME,
  TAG_SCREEN_H264_ROI_FRAME,
  TAG_UPLINK_AUDIO_ADPCM,
  TextMessage
} from './Protocol';

const DOMAIN = 0x0001;
const LOG_TAG = 'RemoteClient';

export interface TrafficStats {
  rxBytesPerSec: number;
  txBytesPerSec: number;
  totalBytesPerSec: number;
  totalRxBytes: number;
  totalTxBytes: number;
  totalBytes: number;
}

export interface RemoteClientCallbacks {
  onConnected: () => void;
  onDisconnected: (reason: string) => void;
  onHello: (info: ServerHelloMessage) => void;
  onPrivacyCurtainChange?: (enabled: boolean) => void;
  onDisplayProfileState?: (ok: boolean, message: string) => void;
  onVersionMismatch?: (message: string) => void;
  onDownlinkAudioAdpcm: (adpcm: ArrayBuffer) => void;
  onScreenH264Frame: (displayIndex: number, annexB: ArrayBuffer, isKeyFrame: boolean, width: number, height: number) => void;
  onScreenH264RoiFrame: (
    displayIndex: number,
    x: number,
    y: number,
    w: number,
    h: number,
    annexB: ArrayBuffer,
    isKeyFrame: boolean,
    width: number,
    height: number
  ) => void;
  onTrafficStats?: (stats: TrafficStats) => void;
}

export class RemoteClient {
  private ws: webSocket.WebSocket | null = null;
  private connected: boolean = false;
  private callbacks: RemoteClientCallbacks;
  private totalRxBytes: number = 0;
  private totalTxBytes: number = 0;
  private intervalRxBytes: number = 0;
  private intervalTxBytes: number = 0;
  private lastStatsTime: number = 0;
  private statsTimer: number = -1;

  constructor(callbacks: RemoteClientCallbacks) {
    this.callbacks = callbacks;
  }

  public isConnected(): boolean {
    return this.connected;
  }

  public connect(hostPort: string): void {
    this.disconnect();
    const trimmed = hostPort.trim();
    if (trimmed.length === 0) {
      this.callbacks.onDisconnected('请输入 Mac mini 地址');
      return;
    }
    const url = trimmed.startsWith('ws://') || trimmed.startsWith('wss://')
      ? trimmed
      : `ws://${trimmed}`;

    const socket = webSocket.createWebSocket();
    this.ws = socket;

    socket.on('open', () => {
      if (this.ws !== socket) {
        return;
      }
      hilog.info(DOMAIN, LOG_TAG, 'WebSocket opened: %{public}s', url);
      this.connected = true;
      this.startStatsTimer();
      const clientHello: ClientHelloMessage = {
        type: 'client_hello',
        clientVersion: APP_VERSION,
        protocolMajor: PROTOCOL_MAJOR
      };
      this.sendJson(clientHello);
      this.callbacks.onConnected();
    });

    socket.on('message', (err: BusinessError, value: string | ArrayBuffer) => {
      if (this.ws !== socket) {
        return;
      }
      if (err) {
        hilog.error(DOMAIN, LOG_TAG, 'Receive error: %{public}s', JSON.stringify(err));
        return;
      }
      if (typeof value === 'string') {
        this.recordRx(this.utf8ByteLength(value));
        this.handleText(value);
      } else {
        this.recordRx(value.byteLength);
        this.handleBinary(value);
      }
    });

    socket.on('close', (_err: BusinessError, result: webSocket.CloseResult) => {
      if (this.ws !== socket) {
        return;
      }
      hilog.info(DOMAIN, LOG_TAG, 'WebSocket closed: %{public}d %{public}s', result.code, result.reason);
      this.connected = false;
      this.ws = null;
      this.stopStatsTimer();
      this.callbacks.onDisconnected(result.reason.length > 0 ? result.reason : '连接已断开');
    });

    socket.on('error', (err: BusinessError) => {
      if (this.ws !== socket) {
        return;
      }
      hilog.error(DOMAIN, LOG_TAG, 'WebSocket error: %{public}s', JSON.stringify(err));
      this.connected = false;
      this.stopStatsTimer();
      this.callbacks.onDisconnected(`连接失败 (${err.code})`);
    });

    socket.connect(url, (err: BusinessError, _ok: boolean) => {
      if (this.ws !== socket) {
        return;
      }
      if (err) {
        hilog.error(DOMAIN, LOG_TAG, 'Connect failed: %{public}s', JSON.stringify(err));
        this.connected = false;
        this.stopStatsTimer();
        this.callbacks.onDisconnected(`无法连接: ${err.message}`);
      }
    });
  }

  public disconnect(): void {
    this.connected = false;
    this.stopStatsTimer();
    if (this.ws !== null) {
      try {
        this.ws.close();
      } catch (_e) {
        // ignore
      }
      this.ws = null;
    }
  }

  public resetTrafficStats(): void {
    this.totalRxBytes = 0;
    this.totalTxBytes = 0;
    this.intervalRxBytes = 0;
    this.intervalTxBytes = 0;
    this.lastStatsTime = Date.now();
    this.emitTrafficStats(0, 0);
  }

  private utf8ByteLength(str: string): number {
    let bytes = 0;
    for (let i = 0; i < str.length; i++) {
      const code = str.charCodeAt(i);
      if (code < 0x80) {
        bytes += 1;
      } else if (code < 0x800) {
        bytes += 2;
      } else if (code >= 0xD800 && code <= 0xDBFF) {
        bytes += 4;
        i++;
      } else {
        bytes += 3;
      }
    }
    return bytes;
  }

  private recordRx(bytes: number): void {
    if (bytes <= 0) {
      return;
    }
    this.totalRxBytes += bytes;
    this.intervalRxBytes += bytes;
  }

  private recordTx(bytes: number): void {
    if (bytes <= 0) {
      return;
    }
    this.totalTxBytes += bytes;
    this.intervalTxBytes += bytes;
  }

  private emitTrafficStats(rxBps: number, txBps: number): void {
    if (this.callbacks.onTrafficStats === undefined) {
      return;
    }
    const stats: TrafficStats = {
      rxBytesPerSec: rxBps,
      txBytesPerSec: txBps,
      totalBytesPerSec: rxBps + txBps,
      totalRxBytes: this.totalRxBytes,
      totalTxBytes: this.totalTxBytes,
      totalBytes: this.totalRxBytes + this.totalTxBytes
    };
    this.callbacks.onTrafficStats(stats);
  }

  private startStatsTimer(): void {
    this.clearStatsTimer();
    this.intervalRxBytes = 0;
    this.intervalTxBytes = 0;
    this.lastStatsTime = Date.now();
    this.statsTimer = setInterval(() => {
      const now = Date.now();
      const elapsedSec = Math.max((now - this.lastStatsTime) / 1000, 0.001);
      const rxBps = this.intervalRxBytes / elapsedSec;
      const txBps = this.intervalTxBytes / elapsedSec;
      this.intervalRxBytes = 0;
      this.intervalTxBytes = 0;
      this.lastStatsTime = now;
      this.emitTrafficStats(rxBps, txBps);
    }, 1000);
  }

  private clearStatsTimer(): void {
    if (this.statsTimer >= 0) {
      clearInterval(this.statsTimer);
      this.statsTimer = -1;
    }
  }

  private stopStatsTimer(): void {
    this.clearStatsTimer();
    this.intervalRxBytes = 0;
    this.intervalTxBytes = 0;
    this.emitTrafficStats(0, 0);
  }

  private handleText(raw: string): void {
    try {
      const msg = JSON.parse(raw) as ServerHelloMessage;
      if (msg.type === 'hello') {
        this.callbacks.onHello(msg);
      } else if (msg.type === 'privacy_curtain_state') {
        if (this.callbacks.onPrivacyCurtainChange !== undefined) {
          this.callbacks.onPrivacyCurtainChange(msg.enabled === true);
        }
      } else if (msg.type === 'display_profile_state') {
        if (this.callbacks.onDisplayProfileState !== undefined) {
          this.callbacks.onDisplayProfileState(msg.ok === true, msg.message ?? '');
        }
      } else if (msg.type === 'version_mismatch') {
        const reason = msg.message ?? `版本不兼容（Server v${msg.serverVersion ?? '?'}）`;
        if (this.callbacks.onVersionMismatch !== undefined) {
          this.callbacks.onVersionMismatch(reason);
        } else {
          this.callbacks.onDisconnected(reason);
        }
      }
    } catch (_e) {
      // ignore malformed JSON
    }
  }

  private handleBinary(buf: ArrayBuffer): void {
    if (buf.byteLength <= 1) {
      return;
    }
    const bytes = new Uint8Array(buf);
    const tag = bytes[0];
    if (tag === TAG_DOWNLINK_AUDIO_ADPCM) {
      this.callbacks.onDownlinkAudioAdpcm(buf.slice(1));
    } else if (tag === TAG_SCREEN_H264_FRAME) {
      if (buf.byteLength <= 6) {
        return;
      }
      const flags = bytes[1];
      const isKeyFrame = (flags & 0x01) !== 0;
      const displayIndex = (flags >> 4) & 0x0F;
      const view = new DataView(buf, 2, 4);
      const width = view.getUint16(0, true);
      const height = view.getUint16(2, true);
      this.callbacks.onScreenH264Frame(displayIndex, buf.slice(6), isKeyFrame, width, height);
    } else if (tag === TAG_SCREEN_H264_ROI_FRAME) {
      if (buf.byteLength <= 22) {
        return;
      }
      const flags = bytes[1];
      const isKeyFrame = (flags & 0x01) !== 0;
      const displayIndex = (flags >> 4) & 0x0F;
      const view = new DataView(buf, 2, 20);
      const width = view.getUint16(0, true);
      const height = view.getUint16(2, true);
      const x = view.getFloat32(4, true);
      const y = view.getFloat32(8, true);
      const w = view.getFloat32(12, true);
      const h = view.getFloat32(16, true);
      this.callbacks.onScreenH264RoiFrame(displayIndex, x, y, w, h, buf.slice(22), isKeyFrame, width, height);
    }
  }

  private sendJson(payload: object): void {
    if (!this.connected || this.ws === null) {
      return;
    }
    const text = JSON.stringify(payload);
    this.recordTx(this.utf8ByteLength(text));
    this.ws.send(text, (err: BusinessError) => {
      if (err) {
        hilog.warn(DOMAIN, LOG_TAG, 'Send JSON failed: %{public}d', err.code);
      }
    });
  }

  public sendUplinkAudio(adpcmPayload: ArrayBuffer): void {
    if (!this.connected || this.ws === null) {
      return;
    }
    const packet = packBinaryMessage(TAG_UPLINK_AUDIO_ADPCM, adpcmPayload);
    this.recordTx(packet.byteLength);
    this.ws.send(packet, (err: BusinessError) => {
      if (err) {
        hilog.warn(DOMAIN, LOG_TAG, 'Send audio failed: %{public}d', err.code);
      }
    });
  }

  public sendMouseMove(dx: number, dy: number): void {
    const msg: MouseMoveMessage = { type: 'mouse_move', dx, dy };
    this.sendJson(msg);
  }

  public sendMouseAbs(nx: number, ny: number): void {
    const msg: MouseAbsMessage = { type: 'mouse_abs', nx, ny };
    this.sendJson(msg);
  }

  public sendClick(button: string, count: number = 1): void {
    const msg: MouseClickMessage = { type: 'mouse_click', button, count };
    this.sendJson(msg);
  }

  public sendMouseDown(button: string): void {
    const msg: MouseButtonMessage = { type: 'mouse_down', button };
    this.sendJson(msg);
  }

  public sendMouseUp(button: string): void {
    const msg: MouseButtonMessage = { type: 'mouse_up', button };
    this.sendJson(msg);
  }

  public sendScroll(dx: number, dy: number): void {
    const msg: ScrollMessage = { type: 'scroll', dx, dy };
    this.sendJson(msg);
  }

  public sendText(value: string): void {
    if (value.length === 0) {
      return;
    }
    const msg: TextMessage = { type: 'text', value };
    this.sendJson(msg);
  }

  public sendKey(code: string, modifiers: string[] = []): void {
    const msg: KeyMessage = { type: 'key', code, modifiers };
    this.sendJson(msg);
  }

  public sendKeyEvent(code: string, down: boolean, modifiers?: string[]): void {
    const msg: KeyEventMessage = modifiers !== undefined
      ? { type: 'key_event', code, down, modifiers }
      : { type: 'key_event', code, down };
    this.sendJson(msg);
  }

  public sendReleaseAll(): void {
    const msg: ReleaseAllMessage = { type: 'release_all' };
    this.sendJson(msg);
  }

  public sendStreamConfig(
    screen: boolean,
    downlinkAudio: boolean,
    fps: number = 15,
    quality: number = 0.50,
    width: number = 1280,
    showsCursor: boolean = false
  ): void {
    const msg: StreamConfigMessage = {
      type: 'stream_config',
      screen,
      downlinkAudio,
      fps,
      quality,
      width,
      showsCursor
    };
    this.sendJson(msg);
  }

  public sendRequestKeyFrame(displayIndex?: number): void {
    const msg: RequestKeyFrameMessage = displayIndex !== undefined
      ? { type: 'request_keyframe', displayIndex }
      : { type: 'request_keyframe' };
    this.sendJson(msg);
  }

  public sendSelectDisplay(index: number): void {
    const msg: SelectDisplayMessage = {
      type: 'select_display',
      index
    };
    this.sendJson(msg);
  }

  public sendSetRoi(active: boolean, displayIndex: number, x: number, y: number, w: number, h: number): void {
    const msg: SetRoiMessage = {
      type: 'set_roi',
      active,
      displayIndex,
      x,
      y,
      w,
      h
    };
    this.sendJson(msg);
  }

  public sendSetPrivacyCurtain(enabled: boolean): void {
    const msg: SetPrivacyCurtainMessage = {
      type: 'set_privacy_curtain',
      enabled
    };
    this.sendJson(msg);
  }

  public sendApplyDisplayProfile(profile: string): void {
    const msg: ApplyDisplayProfileMessage = {
      type: 'apply_display_profile',
      profile
    };
    this.sendJson(msg);
  }

  public sendLockScreen(): void {
    const msg: LockScreenMessage = {
      type: 'lock_screen'
    };
    this.sendJson(msg);
  }
}
