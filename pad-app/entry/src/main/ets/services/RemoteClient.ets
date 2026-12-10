import { webSocket } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import {
  APP_VERSION,
  ClientHelloMessage,
  KeyMessage,
  MouseAbsMessage,
  MouseButtonMessage,
  MouseClickMessage,
  MouseMoveMessage,
  packBinaryMessage,
  PROTOCOL_MAJOR,
  ScrollMessage,
  SelectDisplayMessage,
  ServerHelloMessage,
  SetCropMessage,
  SetRoiMessage,
  StreamConfigMessage,
  TAG_DOWNLINK_AUDIO,
  TAG_SCREEN_FRAME,
  TAG_SCREEN_ROI_FRAME,
  TAG_UPLINK_AUDIO,
  TextMessage
} from './Protocol';

const DOMAIN = 0x0001;
const LOG_TAG = 'RemoteClient';

export interface RemoteClientCallbacks {
  onConnected: () => void;
  onDisconnected: (reason: string) => void;
  onHello: (info: ServerHelloMessage) => void;
  onVersionMismatch?: (message: string) => void;
  onDownlinkAudio: (pcm: ArrayBuffer) => void;
  onScreenFrame: (jpeg: ArrayBuffer) => void;
  onScreenRoiFrame?: (x: number, y: number, w: number, h: number, jpeg: ArrayBuffer) => void;
}

export class RemoteClient {
  private ws: webSocket.WebSocket | null = null;
  private connected: boolean = false;
  private callbacks: RemoteClientCallbacks;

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
        this.handleText(value);
      } else {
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
      this.callbacks.onDisconnected(result.reason.length > 0 ? result.reason : '连接已断开');
    });

    socket.on('error', (err: BusinessError) => {
      if (this.ws !== socket) {
        return;
      }
      hilog.error(DOMAIN, LOG_TAG, 'WebSocket error: %{public}s', JSON.stringify(err));
      this.connected = false;
      this.callbacks.onDisconnected(`连接失败 (${err.code})`);
    });

    socket.connect(url, (err: BusinessError, _ok: boolean) => {
      if (this.ws !== socket) {
        return;
      }
      if (err) {
        hilog.error(DOMAIN, LOG_TAG, 'Connect failed: %{public}s', JSON.stringify(err));
        this.connected = false;
        this.callbacks.onDisconnected(`无法连接: ${err.message}`);
      }
    });
  }

  public disconnect(): void {
    this.connected = false;
    if (this.ws !== null) {
      try {
        this.ws.close();
      } catch (_e) {
        // ignore
      }
      this.ws = null;
    }
  }

  private handleText(raw: string): void {
    try {
      const msg = JSON.parse(raw) as ServerHelloMessage;
      if (msg.type === 'hello') {
        this.callbacks.onHello(msg);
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
    if (tag === TAG_DOWNLINK_AUDIO) {
      this.callbacks.onDownlinkAudio(buf.slice(1));
    } else if (tag === TAG_SCREEN_FRAME) {
      this.callbacks.onScreenFrame(buf.slice(1));
    } else if (tag === TAG_SCREEN_ROI_FRAME) {
      if (buf.byteLength <= 17) {
        return;
      }
      const view = new DataView(buf, 1, 16);
      const x = view.getFloat32(0, true);
      const y = view.getFloat32(4, true);
      const w = view.getFloat32(8, true);
      const h = view.getFloat32(12, true);
      this.callbacks.onScreenRoiFrame?.(x, y, w, h, buf.slice(17));
    }
  }

  private sendJson(payload: object): void {
    if (!this.connected || this.ws === null) {
      return;
    }
    const text = JSON.stringify(payload);
    this.ws.send(text, (err: BusinessError) => {
      if (err) {
        hilog.warn(DOMAIN, LOG_TAG, 'Send JSON failed: %{public}d', err.code);
      }
    });
  }

  public sendUplinkAudio(pcm: ArrayBuffer): void {
    if (!this.connected || this.ws === null) {
      return;
    }
    const packet = packBinaryMessage(TAG_UPLINK_AUDIO, pcm);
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

  public sendStreamConfig(screen: boolean, downlinkAudio: boolean, fps: number = 15, quality: number = 0.55, width: number = 1280): void {
    const msg: StreamConfigMessage = {
      type: 'stream_config',
      screen,
      downlinkAudio,
      fps,
      quality,
      width
    };
    this.sendJson(msg);
  }

  public sendSelectDisplay(index: number): void {
    const msg: SelectDisplayMessage = {
      type: 'select_display',
      index
    };
    this.sendJson(msg);
  }

  public sendSetCrop(x: number, y: number, w: number, h: number): void {
    const msg: SetCropMessage = {
      type: 'set_crop',
      x,
      y,
      w,
      h
    };
    this.sendJson(msg);
  }

  public sendSetRoi(active: boolean, x: number, y: number, w: number, h: number): void {
    const msg: SetRoiMessage = {
      type: 'set_roi',
      active,
      x,
      y,
      w,
      h
    };
    this.sendJson(msg);
  }
}
