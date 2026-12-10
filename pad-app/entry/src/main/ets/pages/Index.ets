import { common } from '@kit.AbilityKit';
import { KeyboardAvoidMode } from '@kit.ArkUI';
import { image } from '@kit.ImageKit';
import { inputMethod } from '@kit.IMEKit';
import { AudioBridge } from '../services/AudioBridge';
import {
  APP_VERSION,
  isVersionAtLeast,
  parseMajorVersion,
  PROTOCOL_MAJOR,
  RemoteDisplayInfo,
  ServerHelloMessage
} from '../services/Protocol';
import { RemoteClient } from '../services/RemoteClient';

interface ShortcutItem {
  label: string;
  code: string;
  modifiers: string[];
  accent?: boolean;
}

interface QuickHostItem {
  label: string;
  address: string;
}

const QUICK_HOSTS: QuickHostItem[] = [
  { label: '办公室', address: '192.168.31.30:8765' },
  { label: '外出', address: '192.168.0.158:8765' }
];

const VIBE_SHORTCUTS: ShortcutItem[] = [
  { label: 'Esc', code: 'escape', modifiers: [] },
  { label: 'Tab', code: 'tab', modifiers: [] },
  { label: '⌃C 中断', code: 'c', modifiers: ['ctrl'], accent: true },
  { label: '⌘K', code: 'k', modifiers: ['cmd'], accent: true },
  { label: '⌘L', code: 'l', modifiers: ['cmd'], accent: true },
  { label: '⌘C 复制', code: 'c', modifiers: ['cmd'] },
  { label: '⌘V 粘贴', code: 'v', modifiers: ['cmd'] },
  { label: '⌘Z 撤销', code: 'z', modifiers: ['cmd'] },
  { label: '⌘S 保存', code: 's', modifiers: ['cmd'] },
  { label: '⌘A 全选', code: 'a', modifiers: ['cmd'] },
  { label: '⌘Space', code: 'space', modifiers: ['cmd'] },
  { label: 'Enter ↵', code: 'enter', modifiers: [], accent: true }
];

@Entry
@Component
struct Index {
  @State serverAddress: string = QUICK_HOSTS[0].address;
  @State isConnected: boolean = false;
  @State statusText: string = '未连接 Mac mini';
  @State hostSummary: string = '';

  // Mode: 'remote' | 'screen'
  @State activeMode: string = 'remote';

  // Voice & Audio states
  @State micLockedOn: boolean = false;
  @State pttPressed: boolean = false;
  @State downlinkAudioOn: boolean = false;

  // Screen mirroring states
  @State screenPixelMap: image.PixelMap | undefined = undefined;
  @State screenViewWidth: number = 1;
  @State screenViewHeight: number = 1;
  @State remoteScreenWidth: number = 1920;
  @State remoteScreenHeight: number = 1080;
  @State displays: RemoteDisplayInfo[] = [];
  @State activeDisplayIndex: number = 0;
  @State screenScale: number = 1.0;
  @State screenOffsetX: number = 0;
  @State screenOffsetY: number = 0;
  @State screenPanMode: boolean = true;
  @State isCropped: boolean = false;
  @State cropX: number = 0;
  @State cropY: number = 0;
  @State cropW: number = 1;
  @State cropH: number = 1;
  @State serverSupportsCrop: boolean = false;

  // Touchpad & input states
  @State dragLocked: boolean = false;
  @State textInput: string = '';
  @State keyboardFocused: boolean = false;

  private client: RemoteClient | null = null;
  private audioBridge: AudioBridge = new AudioBridge();
  private lastTouchX: number = 0;
  private lastTouchY: number = 0;
  private touchMoved: boolean = false;
  private touchDownTime: number = 0;
  private lastTapTime: number = 0;
  private isTwoFinger: boolean = false;
  private decodingFrame: boolean = false;
  private pinchStartScale: number = 1.0;
  private pinchStartOffsetX: number = 0;
  private pinchStartOffsetY: number = 0;
  private pinchStartCenterX: number = 0;
  private pinchStartCenterY: number = 0;
  private lastMouseMoveSent: number = 0;
  private lastPadMouseX: number = -1;
  private lastPadMouseY: number = -1;

  aboutToAppear(): void {
    try {
      this.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.RESIZE);
    } catch (_e) {
      // ignore
    }
    this.client = new RemoteClient({
      onConnected: () => {
        this.isConnected = true;
        this.statusText = '已连接';
        this.syncStreamConfig();
      },
      onDisconnected: (reason: string) => {
        this.isConnected = false;
        this.statusText = reason;
        this.hostSummary = '';
        this.cropX = 0;
        this.cropY = 0;
        this.cropW = 1;
        this.cropH = 1;
        this.isCropped = false;
        this.serverSupportsCrop = false;
        this.resetZoom();
        this.stopAllAudio();
      },
      onHello: (info: ServerHelloMessage) => {
        const serverVer = info.serverVersion ?? '1.0.0';
        const serverMajor = parseMajorVersion(serverVer, info.protocolMajor);
        if (serverMajor !== PROTOCOL_MAJOR) {
          this.statusText = `版本不兼容：Pad v${APP_VERSION} 与 Server v${serverVer} 大版本不一致，请升级`;
          this.hostSummary = '';
          this.isConnected = false;
          this.stopAllAudio();
          this.client?.disconnect();
          return;
        }
        this.serverSupportsCrop = isVersionAtLeast(serverVer, 1, 2);
        const host = info.host ?? 'Mac mini';
        const bh = info.blackholeFound ? (info.blackholeName ?? 'BlackHole 2ch') : '未检测到 BlackHole';
        this.remoteScreenWidth = info.screenWidth ?? 1920;
        this.remoteScreenHeight = info.screenHeight ?? 1080;
        if (info.displays !== undefined && info.displays.length > 0) {
          this.displays = info.displays;
        }
        if (info.activeDisplayIndex !== undefined) {
          this.activeDisplayIndex = info.activeDisplayIndex;
        }
        let warn = '';
        if (info.accessibilityGranted === false) {
          warn += ' · 需授辅助功能';
        }
        if (info.screenRecordingGranted === false) {
          warn += ' · 需授屏幕录制';
        }
        const screenCountText = this.displays.length > 1 ? ` · ${this.displays.length}块屏幕` : '';
        this.hostSummary = `v${APP_VERSION}↔v${serverVer} · ${host}${screenCountText} · ${bh}${warn}`;
      },
      onVersionMismatch: (message: string) => {
        this.statusText = message;
        this.hostSummary = '';
        this.isConnected = false;
        this.stopAllAudio();
        this.client?.disconnect();
      },
      onDownlinkAudio: (pcm: ArrayBuffer) => {
        this.audioBridge.enqueueDownlinkPCM(pcm);
      },
      onScreenFrame: (jpeg: ArrayBuffer) => {
        this.decodeScreenFrame(jpeg);
      }
    });
  }

  aboutToDisappear(): void {
    this.stopAllAudio();
    this.client?.disconnect();
    this.releasePixelMap();
  }

  private getAbilityContext(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private dismissKeyboard(): void {
    this.keyboardFocused = false;
    try {
      this.getUIContext().getFocusController().clearFocus();
    } catch (_e) {
      // ignore
    }
    try {
      inputMethod.getController().stopInputSession();
    } catch (_e) {
      // ignore
    }
  }

  private toggleConnect(): void {
    this.dismissKeyboard();
    if (this.isConnected) {
      this.stopAllAudio();
      this.client?.disconnect();
      this.isConnected = false;
      this.statusText = '已手动断开';
    } else {
      this.statusText = '正在连接...';
      this.client?.connect(this.serverAddress);
    }
  }

  private selectQuickHost(address: string): void {
    this.dismissKeyboard();
    const target = address.trim();
    if (this.isConnected && this.serverAddress.trim() === target) {
      return;
    }
    this.serverAddress = target;
    if (this.isConnected) {
      this.stopAllAudio();
      this.client?.disconnect();
      this.isConnected = false;
      this.hostSummary = '';
    }
    this.statusText = '正在连接...';
    this.client?.connect(this.serverAddress);
  }

  private syncStreamConfig(): void {
    if (!this.isConnected) {
      return;
    }
    const wantScreen = this.activeMode === 'screen';
    this.client?.sendStreamConfig(wantScreen, this.downlinkAudioOn, 15, 0.55, 1280);
  }

  private switchMode(mode: string): void {
    this.dismissKeyboard();
    if (this.activeMode === mode) {
      return;
    }
    this.activeMode = mode;
    this.syncStreamConfig();
  }

  private async setMicActive(enable: boolean): Promise<void> {
    if (enable) {
      if (!this.isConnected) {
        this.statusText = '请先连接 Mac mini';
        this.micLockedOn = false;
        this.pttPressed = false;
        return;
      }
      const ok = await this.audioBridge.startCapture(this.getAbilityContext(), (pcm: ArrayBuffer) => {
        this.client?.sendUplinkAudio(pcm);
      });
      if (!ok) {
        this.statusText = '麦克风权限未授予';
        this.micLockedOn = false;
        this.pttPressed = false;
      }
    } else {
      if (!this.micLockedOn && !this.pttPressed) {
        await this.audioBridge.stopCapture();
      }
    }
  }

  private async toggleMicLock(): Promise<void> {
    this.micLockedOn = !this.micLockedOn;
    await this.setMicActive(this.micLockedOn || this.pttPressed);
  }

  private async toggleDownlinkAudio(): Promise<void> {
    if (!this.isConnected) {
      this.statusText = '请先连接 Mac mini';
      return;
    }
    this.downlinkAudioOn = !this.downlinkAudioOn;
    if (this.downlinkAudioOn) {
      const ok = await this.audioBridge.startRenderer();
      if (!ok) {
        this.downlinkAudioOn = false;
        this.statusText = '音频播放初始化失败';
        return;
      }
    } else {
      await this.audioBridge.stopRenderer();
    }
    this.syncStreamConfig();
  }

  private stopAllAudio(): void {
    this.micLockedOn = false;
    this.pttPressed = false;
    this.downlinkAudioOn = false;
    this.audioBridge.releaseAll();
  }

  private decodeScreenFrame(jpeg: ArrayBuffer): void {
    if (this.decodingFrame || this.activeMode !== 'screen') {
      return;
    }
    this.decodingFrame = true;
    const source = image.createImageSource(jpeg);
    source.createPixelMap().then((pm: image.PixelMap) => {
      const old = this.screenPixelMap;
      this.screenPixelMap = pm;
      if (old !== undefined) {
        old.release();
      }
      source.release();
      this.decodingFrame = false;
    }).catch(() => {
      source.release();
      this.decodingFrame = false;
    });
  }

  private releasePixelMap(): void {
    if (this.screenPixelMap !== undefined) {
      this.screenPixelMap.release();
      this.screenPixelMap = undefined;
    }
  }

  private sendTypedText(withEnter: boolean): void {
    const val = this.textInput;
    if (val.length > 0) {
      this.client?.sendText(val);
      this.textInput = '';
    }
    if (withEnter) {
      this.client?.sendKey('enter', []);
    }
  }

  private handleTouchpadEvent(event: TouchEvent): void {
    if (event.type === TouchType.Down && this.keyboardFocused) {
      this.dismissKeyboard();
    }
    if (!this.isConnected || event.touches.length === 0 || event.source === SourceType.Mouse) {
      return;
    }
    const t = event.touches[0];
    if (event.type === TouchType.Down) {
      this.lastTouchX = t.x;
      this.lastTouchY = t.y;
      this.touchMoved = false;
      this.touchDownTime = Date.now();
      this.isTwoFinger = event.touches.length >= 2;
    } else if (event.type === TouchType.Move) {
      if (event.touches.length >= 2) {
        this.isTwoFinger = true;
      }
      const dx = t.x - this.lastTouchX;
      const dy = t.y - this.lastTouchY;
      this.lastTouchX = t.x;
      this.lastTouchY = t.y;
      if (Math.abs(dx) > 1.2 || Math.abs(dy) > 1.2) {
        this.touchMoved = true;
      }
      if (this.isTwoFinger) {
        this.client?.sendScroll(dx * 2.5, dy * 3.0);
      } else {
        this.client?.sendMouseMove(dx * 1.9, dy * 1.9);
      }
    } else if (event.type === TouchType.Up) {
      const elapsed = Date.now() - this.touchDownTime;
      if (!this.touchMoved && elapsed < 260) {
        if (this.isTwoFinger) {
          this.client?.sendClick('right', 1);
        } else {
          const now = Date.now();
          if (now - this.lastTapTime < 300) {
            this.client?.sendClick('left', 2);
            this.lastTapTime = 0;
          } else {
            this.client?.sendClick('left', 1);
            this.lastTapTime = now;
          }
        }
      }
      this.isTwoFinger = false;
    }
  }

  private clampScreenOffset(ox: number, oy: number, scale: number): void {
    if (scale <= 1.01) {
      this.screenOffsetX = 0;
      this.screenOffsetY = 0;
      return;
    }
    const maxX = (this.screenViewWidth * (scale - 1)) / 2;
    const maxY = (this.screenViewHeight * (scale - 1)) / 2;
    this.screenOffsetX = Math.min(Math.max(ox, -maxX), maxX);
    this.screenOffsetY = Math.min(Math.max(oy, -maxY), maxY);
  }

  private adjustZoom(delta: number): void {
    const next = Math.min(Math.max(Math.round((this.screenScale + delta) * 10) / 10, 1.0), 6.0);
    this.screenScale = next;
    this.clampScreenOffset(this.screenOffsetX, this.screenOffsetY, next);
  }

  private resetZoom(): void {
    this.screenScale = 1.0;
    this.screenOffsetX = 0;
    this.screenOffsetY = 0;
  }

  private resetAllZoomAndCrop(): void {
    this.resetZoom();
    if (this.isCropped) {
      this.cropX = 0;
      this.cropY = 0;
      this.cropW = 1;
      this.cropH = 1;
      this.isCropped = false;
      this.client?.sendSetCrop(0, 0, 1, 1);
    }
  }

  private zoomAtPoint(px: number, py: number, targetScale: number): void {
    const cx = this.screenViewWidth / 2;
    const cy = this.screenViewHeight / 2;
    const nextOx = -(px - cx) * (targetScale - 1);
    const nextOy = -(py - cy) * (targetScale - 1);
    this.screenScale = targetScale;
    this.clampScreenOffset(nextOx, nextOy, targetScale);
  }

  private mapScreenPoint(px: number, py: number): number[] {
    const viewW = Math.max(this.screenViewWidth, 1);
    const viewH = Math.max(this.screenViewHeight, 1);
    const effectiveW = Math.max(this.remoteScreenWidth * this.cropW, 1);
    const effectiveH = Math.max(this.remoteScreenHeight * this.cropH, 1);
    const remoteAspect = effectiveW / effectiveH;
    const viewAspect = viewW / viewH;

    let drawW = viewW;
    let drawH = viewH;
    let offsetX = 0;
    let offsetY = 0;
    if (viewAspect > remoteAspect) {
      drawW = viewH * remoteAspect;
      offsetX = (viewW - drawW) / 2;
    } else {
      drawH = viewW / remoteAspect;
      offsetY = (viewH - drawH) / 2;
    }

    // Invert scale (around container center) and translate
    const cx = viewW / 2;
    const cy = viewH / 2;
    const ux = (px - cx - this.screenOffsetX) / Math.max(this.screenScale, 0.1) + cx;
    const uy = (py - cy - this.screenOffsetY) / Math.max(this.screenScale, 0.1) + cy;

    const localNx = Math.min(Math.max((ux - offsetX) / Math.max(drawW, 1), 0), 1);
    const localNy = Math.min(Math.max((uy - offsetY) / Math.max(drawH, 1), 0), 1);
    const nx = Math.min(Math.max(this.cropX + localNx * this.cropW, 0), 1);
    const ny = Math.min(Math.max(this.cropY + localNy * this.cropH, 0), 1);
    return [nx, ny];
  }

  private applyCropToVisibleRegion(): void {
    const topLeft = this.mapScreenPoint(0, 0);
    const bottomRight = this.mapScreenPoint(this.screenViewWidth, this.screenViewHeight);
    let x = Math.min(Math.max(topLeft[0], 0), 0.92);
    let y = Math.min(Math.max(topLeft[1], 0), 0.92);
    let w = Math.min(Math.max(bottomRight[0] - x, 0.08), 1 - x);
    let h = Math.min(Math.max(bottomRight[1] - y, 0.08), 1 - y);
    if (w >= 0.98 && h >= 0.98) {
      this.resetAllZoomAndCrop();
      return;
    }
    this.cropX = x;
    this.cropY = y;
    this.cropW = w;
    this.cropH = h;
    this.isCropped = true;
    this.resetZoom();
    this.client?.sendSetCrop(x, y, w, h);
  }

  private handleScreenTouch(event: TouchEvent): void {
    if (event.type === TouchType.Down && this.keyboardFocused) {
      this.dismissKeyboard();
    }
    if (!this.isConnected || event.touches.length === 0 || event.source === SourceType.Mouse) {
      return;
    }
    const t = event.touches[0];

    // Two-finger pan handled smoothly with PinchGesture
    if (event.touches.length >= 2) {
      this.isTwoFinger = true;
      this.touchMoved = true;
      return;
    }

    if (this.isTwoFinger) {
      if (event.type === TouchType.Up) {
        this.isTwoFinger = false;
      }
      return;
    }

    // Photo-viewer mode: 1-finger drag pans the zoomed image; double-tap toggles 2.5x zoom
    if (this.screenPanMode) {
      if (event.type === TouchType.Down) {
        this.lastTouchX = t.x;
        this.lastTouchY = t.y;
        this.touchMoved = false;
        this.touchDownTime = Date.now();
      } else if (event.type === TouchType.Move) {
        const dx = t.x - this.lastTouchX;
        const dy = t.y - this.lastTouchY;
        this.lastTouchX = t.x;
        this.lastTouchY = t.y;
        if (Math.abs(dx) > 1.5 || Math.abs(dy) > 1.5) {
          this.touchMoved = true;
        }
        if (this.screenScale > 1.01) {
          this.clampScreenOffset(this.screenOffsetX + dx, this.screenOffsetY + dy, this.screenScale);
        }
      } else if (event.type === TouchType.Up) {
        const elapsed = Date.now() - this.touchDownTime;
        if (!this.touchMoved && elapsed < 260) {
          const now = Date.now();
          if (now - this.lastTapTime < 300) {
            if (this.screenScale > 1.05) {
              this.resetZoom();
            } else {
              this.zoomAtPoint(t.x, t.y, 2.5);
            }
            this.lastTapTime = 0;
          } else {
            this.lastTapTime = now;
          }
        }
      }
      return;
    }

    const mapped = this.mapScreenPoint(t.x, t.y);
    const nx = mapped[0];
    const ny = mapped[1];

    if (event.type === TouchType.Down) {
      this.lastTouchX = t.x;
      this.lastTouchY = t.y;
      this.touchMoved = false;
      this.touchDownTime = Date.now();
      this.client?.sendMouseAbs(nx, ny);
    } else if (event.type === TouchType.Move) {
      if (Math.abs(t.x - this.lastTouchX) > 4 || Math.abs(t.y - this.lastTouchY) > 4) {
        this.touchMoved = true;
      }
      this.client?.sendMouseAbs(nx, ny);
    } else if (event.type === TouchType.Up) {
      const elapsed = Date.now() - this.touchDownTime;
      if (!this.touchMoved && elapsed < 280) {
        const now = Date.now();
        if (now - this.lastTapTime < 300) {
          this.client?.sendClick('left', 2);
          this.lastTapTime = 0;
        } else {
          this.client?.sendClick('left', 1);
          this.lastTapTime = now;
        }
      }
    }
  }

  private handleScreenMouse(event: MouseEvent): void {
    if (event.action === MouseAction.Press && this.keyboardFocused) {
      this.dismissKeyboard();
    }
    if (!this.isConnected) {
      return;
    }
    const mapped = this.mapScreenPoint(event.x, event.y);
    const nx = mapped[0];
    const ny = mapped[1];

    if (event.action === MouseAction.Move) {
      const now = Date.now();
      if (now - this.lastMouseMoveSent >= 12) {
        this.lastMouseMoveSent = now;
        this.client?.sendMouseAbs(nx, ny);
      }
    } else if (event.action === MouseAction.Press) {
      this.client?.sendMouseAbs(nx, ny);
      if (event.button === MouseButton.Right) {
        this.client?.sendMouseDown('right');
      } else if (event.button === MouseButton.Left) {
        this.client?.sendMouseDown('left');
      }
    } else if (event.action === MouseAction.Release) {
      if (event.button === MouseButton.Right) {
        this.client?.sendMouseUp('right');
      } else if (event.button === MouseButton.Left) {
        this.client?.sendMouseUp('left');
      }
    }
  }

  private handleTouchpadMouse(event: MouseEvent): void {
    if (event.action === MouseAction.Press && this.keyboardFocused) {
      this.dismissKeyboard();
    }
    if (!this.isConnected) {
      return;
    }
    if (event.action === MouseAction.Move) {
      if (this.lastPadMouseX >= 0 && this.lastPadMouseY >= 0) {
        const dx = event.x - this.lastPadMouseX;
        const dy = event.y - this.lastPadMouseY;
        if (Math.abs(dx) < 200 && Math.abs(dy) < 200 && (dx !== 0 || dy !== 0)) {
          this.client?.sendMouseMove(dx * 1.6, dy * 1.6);
        }
      }
      this.lastPadMouseX = event.x;
      this.lastPadMouseY = event.y;
    } else if (event.action === MouseAction.Press) {
      if (event.button === MouseButton.Right) {
        this.client?.sendMouseDown('right');
      } else if (event.button === MouseButton.Left) {
        this.client?.sendMouseDown('left');
      }
    } else if (event.action === MouseAction.Release) {
      if (event.button === MouseButton.Right) {
        this.client?.sendMouseUp('right');
      } else if (event.button === MouseButton.Left) {
        this.client?.sendMouseUp('left');
      }
    }
  }

  private handleMouseWheel(event: AxisEvent): void {
    if (!this.isConnected) {
      return;
    }
    const v = event.getVerticalAxisValue();
    const h = event.getHorizontalAxisValue();
    if (v !== 0 || h !== 0) {
      this.client?.sendScroll(-h * 4.0, -v * 4.0);
    }
  }

  @Builder
  TopBar() {
    Row({ space: 10 }) {
      // Connection dot
      Circle({ width: 10, height: 10 })
        .fill(this.isConnected ? '#22C55E' : '#F59E0B')

      TextInput({ text: this.serverAddress, placeholder: 'Mac mini IP:8765' })
        .layoutWeight(1)
        .height(38)
        .fontSize(14)
        .fontColor('#F8FAFC')
        .placeholderColor('#64748B')
        .backgroundColor('#1E293B')
        .borderRadius(8)
        .padding({ left: 10, right: 10 })
        .onFocus(() => {
          this.keyboardFocused = true;
        })
        .onBlur(() => {
          this.keyboardFocused = false;
        })
        .onChange((val: string) => {
          this.serverAddress = val;
        })
        .onSubmit(() => {
          this.dismissKeyboard();
          if (!this.isConnected) {
            this.toggleConnect();
          }
        })

      ForEach(QUICK_HOSTS, (item: QuickHostItem) => {
        Button(item.label)
          .height(38)
          .fontSize(13)
          .backgroundColor(this.serverAddress.trim() === item.address ? '#0284C7' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(8)
          .onClick(() => this.selectQuickHost(item.address))
      }, (item: QuickHostItem) => item.address)

      Button(this.isConnected ? '断开' : '连接')
        .height(38)
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .backgroundColor(this.isConnected ? '#DC2626' : '#2563EB')
        .fontColor('#FFFFFF')
        .borderRadius(8)
        .onClick(() => this.toggleConnect())

      Button('收起键盘')
        .height(34)
        .fontSize(12)
        .backgroundColor(this.keyboardFocused ? '#D97706' : '#1E293B')
        .fontColor('#F8FAFC')
        .borderRadius(8)
        .onClick(() => this.dismissKeyboard())

      // Mode Switcher
      Row({ space: 4 }) {
        Button('遥控器')
          .height(34)
          .fontSize(13)
          .backgroundColor(this.activeMode === 'remote' ? '#3B82F6' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(7)
          .onClick(() => this.switchMode('remote'))

        Button('实时投屏')
          .height(34)
          .fontSize(13)
          .backgroundColor(this.activeMode === 'screen' ? '#3B82F6' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(7)
          .onClick(() => this.switchMode('screen'))
      }
      .padding(2)
      .backgroundColor('#0F172A')
      .borderRadius(9)
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 10, bottom: 6 })
  }

  @Builder
  RemoteModeBody() {
    Row({ space: 12 }) {
      // Left: Large Touchpad + Mouse Buttons
      Column({ space: 10 }) {
        Stack({ alignContent: Alignment.Center }) {
          Column({ space: 6 }) {
            Text('触控板')
              .fontSize(18)
              .fontWeight(FontWeight.Medium)
              .fontColor('#475569')
            Text('单指移动 · 轻点左键 · 双指滚动 / 轻点右键')
              .fontSize(12)
              .fontColor('#334155')
          }
        }
        .width('100%')
        .layoutWeight(1)
        .backgroundColor('#111827')
        .border({ width: 1, color: '#1F2937' })
        .borderRadius(16)
        .onTouch((event: TouchEvent) => this.handleTouchpadEvent(event))
        .onMouse((event: MouseEvent) => this.handleTouchpadMouse(event))
        .onAxisEvent((event: AxisEvent) => this.handleMouseWheel(event))

        Row({ space: 10 }) {
          Button('左键')
            .layoutWeight(1)
            .height(44)
            .backgroundColor('#1E293B')
            .fontColor('#E2E8F0')
            .borderRadius(10)
            .onClick(() => this.client?.sendClick('left', 1))

          Button(this.dragLocked ? '释放拖拽' : '拖拽锁定')
            .layoutWeight(1)
            .height(44)
            .backgroundColor(this.dragLocked ? '#D97706' : '#1E293B')
            .fontColor('#E2E8F0')
            .borderRadius(10)
            .onClick(() => {
              this.dragLocked = !this.dragLocked;
              if (this.dragLocked) {
                this.client?.sendMouseDown('left');
              } else {
                this.client?.sendMouseUp('left');
              }
            })

          Button('右键')
            .layoutWeight(1)
            .height(44)
            .backgroundColor('#1E293B')
            .fontColor('#E2E8F0')
            .borderRadius(10)
            .onClick(() => this.client?.sendClick('right', 1))
        }
        .width('100%')
      }
      .layoutWeight(3)
      .height('100%')

      // Right: Vibe Coding Shortcut Deck + Arrow Pad
      Column({ space: 10 }) {
        Text('Vibe Coding 快捷键')
          .fontSize(13)
          .fontColor('#94A3B8')
          .width('100%')

        Grid() {
          ForEach(VIBE_SHORTCUTS, (item: ShortcutItem) => {
            GridItem() {
              Button(item.label)
                .width('100%')
                .height(42)
                .fontSize(13)
                .backgroundColor(item.accent ? '#1D4ED8' : '#1E293B')
                .fontColor('#F8FAFC')
                .borderRadius(10)
                .onClick(() => this.client?.sendKey(item.code, item.modifiers))
            }
          }, (item: ShortcutItem) => item.label)
        }
        .columnsTemplate('1fr 1fr 1fr')
        .columnsGap(8)
        .rowsGap(8)
        .width('100%')
        .layoutWeight(1)

        // Arrow keys + Backspace
        Row({ space: 8 }) {
          Button('←')
            .layoutWeight(1)
            .height(42)
            .backgroundColor('#1E293B')
            .fontColor('#F8FAFC')
            .borderRadius(10)
            .onClick(() => this.client?.sendKey('left', []))
          Button('↑')
            .layoutWeight(1)
            .height(42)
            .backgroundColor('#1E293B')
            .fontColor('#F8FAFC')
            .borderRadius(10)
            .onClick(() => this.client?.sendKey('up', []))
          Button('↓')
            .layoutWeight(1)
            .height(42)
            .backgroundColor('#1E293B')
            .fontColor('#F8FAFC')
            .borderRadius(10)
            .onClick(() => this.client?.sendKey('down', []))
          Button('→')
            .layoutWeight(1)
            .height(42)
            .backgroundColor('#1E293B')
            .fontColor('#F8FAFC')
            .borderRadius(10)
            .onClick(() => this.client?.sendKey('right', []))
          Button('⌫')
            .layoutWeight(1)
            .height(42)
            .backgroundColor('#334155')
            .fontColor('#F8FAFC')
            .borderRadius(10)
            .onClick(() => this.client?.sendKey('backspace', []))
        }
        .width('100%')
      }
      .layoutWeight(2)
      .height('100%')
    }
    .width('100%')
    .layoutWeight(1)
    .padding({ left: 14, right: 14, top: 4, bottom: 8 })
  }

  @Builder
  ScreenModeBody() {
    Column({ space: 8 }) {
      Stack({ alignContent: Alignment.Center }) {
        if (this.screenPixelMap !== undefined) {
          Image(this.screenPixelMap)
            .width('100%')
            .height('100%')
            .objectFit(ImageFit.Contain)
            .scale({ x: this.screenScale, y: this.screenScale })
            .translate({ x: this.screenOffsetX, y: this.screenOffsetY })
        } else {
          Column({ space: 6 }) {
            Text(this.isConnected ? '正在等待 Mac mini 屏幕画面...' : '连接 Mac mini 后可实时查看并操作屏幕')
              .fontSize(15)
              .fontColor('#64748B')
            Text('支持外接鼠标穿透（移动/左右键/拖拽/滚轮）与双指缩放画面')
              .fontSize(12)
              .fontColor('#475569')
          }
        }
      }
      .width('100%')
      .layoutWeight(1)
      .backgroundColor('#020617')
      .border({ width: 1, color: '#1E293B' })
      .borderRadius(14)
      .clip(true)
      .onAreaChange((_oldVal: Area, newVal: Area) => {
        this.screenViewWidth = Number(newVal.width);
        this.screenViewHeight = Number(newVal.height);
      })
      .onTouch((event: TouchEvent) => this.handleScreenTouch(event))
      .onMouse((event: MouseEvent) => this.handleScreenMouse(event))
      .onAxisEvent((event: AxisEvent) => this.handleMouseWheel(event))
      .gesture(
        PinchGesture({ fingers: 2 })
          .onActionStart((event: GestureEvent) => {
            this.pinchStartScale = this.screenScale;
            this.pinchStartOffsetX = this.screenOffsetX;
            this.pinchStartOffsetY = this.screenOffsetY;
            this.pinchStartCenterX = event.pinchCenterX;
            this.pinchStartCenterY = event.pinchCenterY;
          })
          .onActionUpdate((event: GestureEvent) => {
            const next = Math.min(Math.max(this.pinchStartScale * event.scale, 1.0), 6.0);
            const ratio = next / Math.max(this.pinchStartScale, 0.1);
            const cx = this.screenViewWidth / 2;
            const cy = this.screenViewHeight / 2;
            const nextOx = (event.pinchCenterX - cx) - ((this.pinchStartCenterX - cx) - this.pinchStartOffsetX) * ratio;
            const nextOy = (event.pinchCenterY - cy) - ((this.pinchStartCenterY - cy) - this.pinchStartOffsetY) * ratio;
            this.screenScale = next;
            this.clampScreenOffset(nextOx, nextOy, next);
          })
      )

      Row({ space: 6 }) {
        if (this.displays.length > 1) {
          ForEach(this.displays, (disp: RemoteDisplayInfo) => {
            Button(disp.name)
              .height(34)
              .fontSize(12)
              .backgroundColor(this.activeDisplayIndex === disp.index ? '#2563EB' : '#1E293B')
              .fontColor('#F8FAFC')
              .borderRadius(8)
              .onClick(() => {
                this.activeDisplayIndex = disp.index;
                this.remoteScreenWidth = disp.width;
                this.remoteScreenHeight = disp.height;
                this.resetAllZoomAndCrop();
                this.client?.sendSelectDisplay(disp.index);
              })
          }, (disp: RemoteDisplayInfo) => `${disp.index}_${disp.name}`)
        }

        // Photo-viewer pan mode vs touch-control mode
        Button(this.screenPanMode ? '看图缩放' : '触屏点控')
          .height(34)
          .fontSize(12)
          .backgroundColor(this.screenPanMode ? '#D97706' : '#0284C7')
          .fontColor('#F8FAFC')
          .borderRadius(8)
          .onClick(() => {
            this.screenPanMode = !this.screenPanMode;
          })

        // Zoom controls
        Button('−')
          .height(34)
          .fontSize(15)
          .backgroundColor('#1E293B')
          .fontColor('#E2E8F0')
          .borderRadius(8)
          .onClick(() => this.adjustZoom(-0.5))
        Button(this.isCropped ? '还原全屏' : `${Math.round(this.screenScale * 100)}%`)
          .height(34)
          .fontSize(12)
          .backgroundColor((this.screenScale > 1.01 || this.isCropped) ? '#0284C7' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(8)
          .onClick(() => this.resetAllZoomAndCrop())
        Button('+')
          .height(34)
          .fontSize(15)
          .backgroundColor('#1E293B')
          .fontColor('#E2E8F0')
          .borderRadius(8)
          .onClick(() => this.adjustZoom(0.5))

        if (this.screenScale > 1.05 && this.serverSupportsCrop) {
          Button('高清此区')
            .height(34)
            .fontSize(12)
            .backgroundColor('#16A34A')
            .fontColor('#FFFFFF')
            .borderRadius(8)
            .onClick(() => this.applyCropToVisibleRegion())
        }

        Button('右键')
          .height(34)
          .fontSize(12)
          .backgroundColor('#1E293B')
          .fontColor('#E2E8F0')
          .borderRadius(8)
          .onClick(() => this.client?.sendClick('right', 1))
        Button('Esc')
          .height(34)
          .fontSize(12)
          .backgroundColor('#1E293B')
          .fontColor('#E2E8F0')
          .borderRadius(8)
          .onClick(() => this.client?.sendKey('escape', []))
        Button('Enter')
          .height(34)
          .fontSize(12)
          .backgroundColor('#1D4ED8')
          .fontColor('#F8FAFC')
          .borderRadius(8)
          .onClick(() => this.client?.sendKey('enter', []))
      }
      .width('100%')
      .justifyContent(FlexAlign.Center)
    }
    .width('100%')
    .layoutWeight(1)
    .padding({ left: 14, right: 14, top: 4, bottom: 8 })
  }

  @Builder
  BottomControlBar() {
    Column({ space: 8 }) {
      // Bidirectional Voice Bar
      Row({ space: 10 }) {
        // Push-to-Talk -> Mac BlackHole 2ch
        Button(this.pttPressed ? '● 正在转发语音到 BlackHole...' : '按住说话 (→ BlackHole 2ch)')
          .layoutWeight(2)
          .height(46)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .backgroundColor(this.pttPressed ? '#16A34A' : '#1E293B')
          .fontColor('#FFFFFF')
          .borderRadius(12)
          .onTouch((event: TouchEvent) => {
            if (event.type === TouchType.Down) {
              this.pttPressed = true;
              this.setMicActive(true);
            } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
              this.pttPressed = false;
              this.setMicActive(this.micLockedOn);
            }
          })

        // Continuous Mic Lock
        Button(this.micLockedOn ? '麦克风常开: 开' : '麦克风常开: 关')
          .layoutWeight(1)
          .height(46)
          .fontSize(13)
          .backgroundColor(this.micLockedOn ? '#15803D' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(12)
          .onClick(() => {
            this.toggleMicLock();
          })

        // Downlink Mac System Audio -> Pad Speaker
        Button(this.downlinkAudioOn ? 'Mac 声音: 开' : 'Mac 声音: 关')
          .layoutWeight(1)
          .height(46)
          .fontSize(13)
          .backgroundColor(this.downlinkAudioOn ? '#0284C7' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(12)
          .onClick(() => {
            this.toggleDownlinkAudio();
          })
      }
      .width('100%')

      // Text input injection bar
      Row({ space: 8 }) {
        TextInput({ text: this.textInput, placeholder: '输入文字发送到 Mac mini（支持中文与平板语音键盘）' })
          .layoutWeight(1)
          .height(40)
          .fontSize(14)
          .fontColor('#F8FAFC')
          .placeholderColor('#64748B')
          .backgroundColor('#1E293B')
          .borderRadius(10)
          .padding({ left: 12, right: 12 })
          .onFocus(() => {
            this.keyboardFocused = true;
          })
          .onBlur(() => {
            this.keyboardFocused = false;
          })
          .onChange((val: string) => {
            this.textInput = val;
          })
          .onSubmit(() => this.sendTypedText(true))

        Button('发送')
          .height(40)
          .fontSize(14)
          .backgroundColor('#334155')
          .fontColor('#F8FAFC')
          .borderRadius(10)
          .onClick(() => this.sendTypedText(false))

        Button('发送+回车')
          .height(40)
          .fontSize(14)
          .backgroundColor('#2563EB')
          .fontColor('#FFFFFF')
          .borderRadius(10)
          .onClick(() => this.sendTypedText(true))
      }
      .width('100%')
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 4, bottom: 12 })
    .backgroundColor('#0B1120')
  }

  build() {
    Column() {
      this.TopBar()

      // Status strip
      Row() {
        Text(this.hostSummary.length > 0 ? `${this.statusText} · ${this.hostSummary}` : `Pad v${APP_VERSION} · ${this.statusText}`)
          .fontSize(12)
          .fontColor('#94A3B8')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .padding({ left: 16, right: 16, bottom: 4 })

      if (this.activeMode === 'remote') {
        this.RemoteModeBody()
      } else {
        this.ScreenModeBody()
      }

      this.BottomControlBar()
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0F172A')
  }
}
