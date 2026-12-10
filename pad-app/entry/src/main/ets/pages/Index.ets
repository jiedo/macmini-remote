import { common } from '@kit.AbilityKit';
import { KeyboardAvoidMode } from '@kit.ArkUI';
import { inputMethod } from '@kit.IMEKit';
import { KeyCode } from '@kit.InputKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import h264Decoder from 'libh264decoder.so';
import { AudioBridge } from '../services/AudioBridge';
import { isModifierKeyCode, mapKeyCodeToMac } from '../services/KeyMapper';
import {
  APP_VERSION,
  parseMajorVersion,
  PROTOCOL_MAJOR,
  RemoteDisplayInfo,
  ServerHelloMessage
} from '../services/Protocol';
import { RemoteClient, TrafficStats } from '../services/RemoteClient';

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

interface RoiRect {
  displayIndex: number;
  x: number;
  y: number;
  w: number;
  h: number;
}

const MAX_DISPLAY_SLOTS: number = 4;
const ROI_SLOT_A: number = 4;
const ROI_SLOT_B: number = 5;

interface StreamQualityPreset {
  id: string;
  label: string;
  width: number;
  fps: number;
  quality: number;
}

const STREAM_PRESETS: StreamQualityPreset[] = [
  { id: 'saver', label: '极省流', width: 640, fps: 1, quality: 0.35 },
  { id: 'clear1fps', label: '1F清晰', width: 1280, fps: 1, quality: 0.45 },
  { id: 'balanced', label: '均衡', width: 1280, fps: 4, quality: 0.50 },
  { id: 'smooth', label: '流畅', width: 1280, fps: 15, quality: 0.55 },
  { id: 'hd', label: '高清流畅', width: 1600, fps: 15, quality: 0.60 }
];

const STREAM_WIDTH_OPTIONS: number[] = [640, 960, 1280, 1600, 1920];
const STREAM_FPS_OPTIONS: number[] = [1, 2, 4, 8, 15];
const STREAM_QUALITY_OPTIONS: number[] = [0.30, 0.45, 0.60, 0.75];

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

const SCREEN_CANVAS_ID: string = 'macScreenCanvas';

@Entry
@Component
struct Index {
  // Connection states
  @State serverAddress: string = QUICK_HOSTS[0].address;
  @State isConnected: boolean = false;
  @State statusText: string = '未连接';
  @State hostName: string = 'Mac mini';
  @State hostSummary: string = '';
  @State hasPermissionWarn: boolean = false;

  // Navigation & overlay states
  // Mode: 'remote' | 'screen'
  @State activeMode: string = 'remote';
  // Active popover: '' | 'connection' | 'audio' | 'settings'
  @State activePopover: string = '';
  @State isImmersive: boolean = false;
  @State hudExpanded: boolean = true;
  @State showFloatingInput: boolean = false;

  // Voice & Audio states
  @State micLockedOn: boolean = false;
  @State pttPressed: boolean = false;
  @State downlinkAudioOn: boolean = false;

  // Screen mirroring states (multi-display unified canvas + ping-pong double-buffered ROI)
  @State autoHdEnabled: boolean = true;
  @State roiActive: boolean = false;
  @State h264HasFrame: boolean = false;
  // 0 = none visible (show base), ROI_SLOT_A (4) = ROI buffer A visible, ROI_SLOT_B (5) = ROI buffer B visible
  @State activeRoiSlot: number = 0;
  @State roiADisplayIndex: number = 0;
  @State roiAX: number = 0;
  @State roiAY: number = 0;
  @State roiAW: number = 1;
  @State roiAH: number = 1;
  @State roiBDisplayIndex: number = 0;
  @State roiBX: number = 0;
  @State roiBY: number = 0;
  @State roiBW: number = 1;
  @State roiBH: number = 1;
  @State screenViewWidth: number = 1;
  @State screenViewHeight: number = 1;
  @State desktopX: number = 0;
  @State desktopY: number = 0;
  @State desktopWidth: number = 1920;
  @State desktopHeight: number = 1080;
  @State displays: RemoteDisplayInfo[] = [];
  @State focusedDisplayIndex: number = -1;
  @State screenScale: number = 1.0;
  @State screenOffsetX: number = 0;
  @State screenOffsetY: number = 0;

  // Input & cursor preferences
  @State showRemoteCursor: boolean = true;
  @State invertScroll: boolean = false;
  @State swapCtrlCmd: boolean = false;

  // Pad-controlled stream quality & bandwidth states
  @State streamMode: string = 'balanced';
  @State streamWidth: number = 1280;
  @State streamFps: number = 4;
  @State streamQuality: number = 0.50;

  // Touchpad & input states
  @State dragLocked: boolean = false;
  @State textInput: string = '';
  @State keyboardFocused: boolean = false;

  // Traffic stats
  @State rxBandwidthBps: number = 0;
  @State txBandwidthBps: number = 0;
  @State totalTrafficBytes: number = 0;

  private client: RemoteClient | null = null;
  private audioBridge: AudioBridge = new AudioBridge();
  private displayControllers: XComponentController[] = [
    new XComponentController(),
    new XComponentController(),
    new XComponentController(),
    new XComponentController()
  ];
  private h264RoiAXComponentController: XComponentController = new XComponentController();
  private h264RoiBXComponentController: XComponentController = new XComponentController();
  private displaySurfaceReady: boolean[] = [false, false, false, false];
  private h264RoiASurfaceReady: boolean = false;
  private h264RoiBSurfaceReady: boolean = false;
  private h264RoiGen: number = 0;
  private pendingRoiSlot: number = 0;
  private lastTouchX: number = -1;
  private lastTouchY: number = -1;
  private touchDownX: number = 0;
  private touchDownY: number = 0;
  private touchMoved: boolean = false;
  private touchDownTime: number = 0;
  private lastTapTime: number = 0;
  private lastTapX: number = 0;
  private lastTapY: number = 0;
  private longPressTimer: number = -1;
  private longPressTriggered: boolean = false;
  private isTwoFinger: boolean = false;
  private twoFingerMode: string = 'none'; // 'none' | 'undecided' | 'pinch' | 'scroll'
  private twoFingerStartDist: number = 1;
  private twoFingerStartMidX: number = 0;
  private twoFingerStartMidY: number = 0;
  private twoFingerPrevMidX: number = 0;
  private twoFingerPrevMidY: number = 0;
  private lastRequestedRoi: RoiRect | null = null;
  private roiDebounceTimer: number = -1;
  private hudHideTimer: number = -1;
  private pinchStartScale: number = 1.0;
  private pinchStartOffsetX: number = 0;
  private pinchStartOffsetY: number = 0;
  private lastMouseMoveSent: number = 0;
  private lastPadMouseX: number = -1;
  private lastPadMouseY: number = -1;
  private heldMacModifiers: Set<string> = new Set<string>();
  private rawCtrlHeld: boolean = false;
  private rawAltHeld: boolean = false;
  private activeMouseButton: string | null = null;
  private touchMouseDragging: boolean = false;
  private touchWheelActive: boolean = false;
  private lastHoverX: number = -9999;
  private lastHoverY: number = -9999;
  private lastWheelPanX: number = 0;
  private lastWheelPanY: number = 0;
  private lastAxisEventTime: number = 0;
  private lastKeyEventSig: string = '';

  aboutToAppear(): void {
    try {
      this.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.RESIZE);
    } catch (_e) {
      // ignore
    }
    h264Decoder.setFrameRenderedCallback((slot: number, generation: number) => {
      if (slot >= 0 && slot < MAX_DISPLAY_SLOTS) {
        if (!this.h264HasFrame) {
          this.h264HasFrame = true;
        }
      } else if (slot === ROI_SLOT_A || slot === ROI_SLOT_B) {
        if (slot === this.pendingRoiSlot && generation === this.h264RoiGen
          && this.roiActive && this.screenScale > 1.05 && this.activeMode === 'screen') {
          // Atomic ping-pong swap: back-buffer is already rendered, promote it without hiding front-buffer first
          this.activeRoiSlot = slot;
        }
      }
    });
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
        this.hasPermissionWarn = false;
        this.h264HasFrame = false;
        this.activeRoiSlot = 0;
        this.pendingRoiSlot = 0;
        this.h264RoiGen += 1;
        this.roiADisplayIndex = 0;
        this.roiAX = 0;
        this.roiAY = 0;
        this.roiAW = 1;
        this.roiAH = 1;
        this.roiBDisplayIndex = 0;
        this.roiBX = 0;
        this.roiBY = 0;
        this.roiBW = 1;
        this.roiBH = 1;
        this.roiActive = false;
        this.lastRequestedRoi = null;
        this.clearLongPressTimer();
        this.clearHeldInputState();
        this.clearRoiDebounce();
        this.resetZoom();
        this.stopAllAudio();
        if (this.isImmersive) {
          this.hudExpanded = true;
          this.clearHudHideTimer();
        }
      },
      onHello: (info: ServerHelloMessage) => {
        const serverVer = info.serverVersion ?? '1.0.0';
        const serverMajor = parseMajorVersion(serverVer, info.protocolMajor);
        if (serverMajor !== PROTOCOL_MAJOR) {
          this.statusText = `版本不兼容：Pad v${APP_VERSION} ↔ Server v${serverVer}`;
          this.hostSummary = '';
          this.isConnected = false;
          this.stopAllAudio();
          this.client?.disconnect();
          return;
        }
        this.hostName = info.host ?? 'Mac mini';
        const bh = info.blackholeFound ? (info.blackholeName ?? 'BlackHole 2ch') : '未检测到 BlackHole';
        this.desktopX = info.desktopX ?? 0;
        this.desktopY = info.desktopY ?? 0;
        this.desktopWidth = Math.max(info.desktopWidth ?? info.screenWidth ?? 1920, 1);
        this.desktopHeight = Math.max(info.desktopHeight ?? info.screenHeight ?? 1080, 1);
        if (info.displays !== undefined && info.displays.length > 0) {
          this.displays = info.displays;
        } else {
          this.displays = [{
            index: 0,
            name: '主屏',
            x: this.desktopX,
            y: this.desktopY,
            width: this.desktopWidth,
            height: this.desktopHeight
          }];
        }
        let warn = '';
        this.hasPermissionWarn = false;
        if (info.accessibilityGranted === false) {
          warn += ' · 需授辅助功能';
          this.hasPermissionWarn = true;
        }
        if (info.screenRecordingGranted === false) {
          warn += ' · 需授屏幕录制';
          this.hasPermissionWarn = true;
        }
        const screenCountText = this.displays.length > 1 ? ` · ${this.displays.length}块屏幕` : '';
        this.hostSummary = `v${APP_VERSION}↔v${serverVer} · ${this.hostName}${screenCountText} · ${bh}${warn}`;
        if (this.activeMode === 'screen') {
          this.syncStreamConfig();
        }
      },
      onVersionMismatch: (message: string) => {
        this.statusText = message;
        this.hostSummary = '';
        this.isConnected = false;
        this.stopAllAudio();
        this.client?.disconnect();
      },
      onDownlinkAudioAdpcm: (adpcm: ArrayBuffer) => {
        this.audioBridge.enqueueDownlinkAdpcm(adpcm);
      },
      onScreenH264Frame: (displayIndex: number, annexB: ArrayBuffer, isKeyFrame: boolean, width: number, height: number) => {
        if (displayIndex < 0 || displayIndex >= MAX_DISPLAY_SLOTS || !this.displaySurfaceReady[displayIndex]) {
          return;
        }
        const decoded = h264Decoder.decodeFrame(displayIndex, annexB, isKeyFrame, width, height, 0);
        if (decoded) {
          if (!this.roiActive && this.activeRoiSlot !== 0) {
            this.activeRoiSlot = 0;
          }
          if (!this.h264HasFrame) {
            this.h264HasFrame = true;
          }
        } else if (!isKeyFrame) {
          // Waiting for an IDR keyframe to initialize/recover the hardware decoder
          this.client?.sendRequestKeyFrame(displayIndex);
        }
      },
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
      ) => {
        if (!this.roiActive || this.screenScale <= 1.05 || this.activeMode !== 'screen') {
          return;
        }
        const curSlot = this.activeRoiSlot;
        const curDisp = curSlot === ROI_SLOT_A ? this.roiADisplayIndex : (curSlot === ROI_SLOT_B ? this.roiBDisplayIndex : -1);
        const curX = curSlot === ROI_SLOT_A ? this.roiAX : (curSlot === ROI_SLOT_B ? this.roiBX : -1);
        const curY = curSlot === ROI_SLOT_A ? this.roiAY : (curSlot === ROI_SLOT_B ? this.roiBY : -1);
        const curW = curSlot === ROI_SLOT_A ? this.roiAW : (curSlot === ROI_SLOT_B ? this.roiBW : 0);
        const curH = curSlot === ROI_SLOT_A ? this.roiAH : (curSlot === ROI_SLOT_B ? this.roiBH : 0);
        const rectChanged = curSlot === 0
          || displayIndex !== curDisp
          || Math.abs(x - curX) > 0.002
          || Math.abs(y - curY) > 0.002
          || Math.abs(w - curW) > 0.002
          || Math.abs(h - curH) > 0.002;
        if (rectChanged) {
          if (!isKeyFrame) {
            this.client?.sendRequestKeyFrame(displayIndex);
            return;
          }
          // Decode new ROI into the hidden back-buffer while keeping the current ROI visible (zero flicker)
          let targetSlot = curSlot === ROI_SLOT_A ? ROI_SLOT_B : ROI_SLOT_A;
          if (targetSlot === ROI_SLOT_A && !this.h264RoiASurfaceReady) {
            targetSlot = this.h264RoiBSurfaceReady ? ROI_SLOT_B : 0;
          } else if (targetSlot === ROI_SLOT_B && !this.h264RoiBSurfaceReady) {
            targetSlot = this.h264RoiASurfaceReady ? ROI_SLOT_A : 0;
          }
          if (targetSlot === 0) {
            return;
          }
          if (targetSlot === ROI_SLOT_A) {
            this.roiADisplayIndex = displayIndex;
            this.roiAX = x;
            this.roiAY = y;
            this.roiAW = w;
            this.roiAH = h;
          } else {
            this.roiBDisplayIndex = displayIndex;
            this.roiBX = x;
            this.roiBY = y;
            this.roiBW = w;
            this.roiBH = h;
          }
          this.h264RoiGen += 1;
          this.pendingRoiSlot = targetSlot;
          h264Decoder.decodeFrame(targetSlot, annexB, isKeyFrame, width, height, this.h264RoiGen);
        } else {
          const decoded = h264Decoder.decodeFrame(curSlot, annexB, isKeyFrame, width, height, this.h264RoiGen);
          if (!decoded && !isKeyFrame) {
            this.client?.sendRequestKeyFrame(displayIndex);
          }
        }
      },
      onTrafficStats: (stats: TrafficStats) => {
        this.rxBandwidthBps = stats.rxBytesPerSec;
        this.txBandwidthBps = stats.txBytesPerSec;
        this.totalTrafficBytes = stats.totalBytes;
      }
    });
  }

  onPageHide(): void {
    this.releaseAllRemoteInputs();
  }

  aboutToDisappear(): void {
    this.releaseAllRemoteInputs();
    this.clearLongPressTimer();
    this.clearHudHideTimer();
    this.clearRoiDebounce();
    this.stopAllAudio();
    this.client?.disconnect();
    h264Decoder.release();
    for (let i = 0; i < MAX_DISPLAY_SLOTS; i++) {
      this.displaySurfaceReady[i] = false;
    }
    this.h264RoiASurfaceReady = false;
    this.h264RoiBSurfaceReady = false;
    this.h264HasFrame = false;
    this.activeRoiSlot = 0;
    this.pendingRoiSlot = 0;
    this.h264RoiGen += 1;
  }

  private clearHeldInputState(): void {
    this.heldMacModifiers.clear();
    this.rawCtrlHeld = false;
    this.rawAltHeld = false;
    this.activeMouseButton = null;
    this.touchMouseDragging = false;
    this.touchWheelActive = false;
  }

  private releaseAllRemoteInputs(): void {
    this.clearHeldInputState();
    if (this.isConnected) {
      this.client?.sendReleaseAll();
    }
  }

  private focusScreenCanvas(): void {
    if (this.activeMode !== 'screen' || this.activePopover.length > 0 || this.showFloatingInput) {
      return;
    }
    try {
      this.getUIContext().getFocusController().requestFocus(SCREEN_CANVAS_ID);
    } catch (_e) {
      // ignore
    }
  }

  private clearHudHideTimer(): void {
    if (this.hudHideTimer >= 0) {
      clearTimeout(this.hudHideTimer);
      this.hudHideTimer = -1;
    }
  }

  private scheduleHudAutoHide(delayMs: number = 3500): void {
    this.clearHudHideTimer();
    if (!this.isImmersive || !this.isConnected || this.activePopover.length > 0 || this.showFloatingInput) {
      return;
    }
    this.hudHideTimer = setTimeout(() => {
      this.hudHideTimer = -1;
      if (this.isImmersive && this.activePopover.length === 0 && !this.showFloatingInput && this.isConnected) {
        this.hudExpanded = false;
      }
    }, delayMs);
  }

  private showImmersiveHud(): void {
    this.hudExpanded = true;
    this.scheduleHudAutoHide(3500);
  }

  private enterImmersive(): void {
    this.dismissKeyboard();
    this.activePopover = '';
    this.showFloatingInput = false;
    this.activeMode = 'screen';
    this.isImmersive = true;
    this.hudExpanded = true;
    this.syncStreamConfig();
    this.scheduleHudAutoHide(2600);
    setTimeout(() => {
      this.focusScreenCanvas();
    }, 60);
  }

  private exitImmersive(): void {
    this.releaseAllRemoteInputs();
    this.clearHudHideTimer();
    this.isImmersive = false;
    this.hudExpanded = true;
    this.showFloatingInput = false;
    this.activePopover = '';
  }

  private togglePopover(name: string): void {
    if (this.activePopover === name) {
      this.closeOverlays();
      return;
    }
    if (name !== 'connection') {
      this.dismissKeyboard();
    }
    this.activePopover = name;
    this.clearHudHideTimer();
  }

  private closeOverlays(): void {
    this.dismissKeyboard();
    this.activePopover = '';
    if (this.isImmersive) {
      this.scheduleHudAutoHide(2500);
      setTimeout(() => {
        this.focusScreenCanvas();
      }, 40);
    }
  }

  private formatBytes(bytes: number): string {
    if (bytes < 1024) {
      return `${Math.round(bytes)} B`;
    }
    if (bytes < 1024 * 1024) {
      return `${(bytes / 1024).toFixed(1)} KB`;
    }
    if (bytes < 1024 * 1024 * 1024) {
      return `${(bytes / (1024 * 1024)).toFixed(2)} MB`;
    }
    return `${(bytes / (1024 * 1024 * 1024)).toFixed(2)} GB`;
  }

  private formatBandwidth(bytesPerSec: number): string {
    if (bytesPerSec < 1024) {
      return `${Math.round(bytesPerSec)}B/s`;
    }
    if (bytesPerSec < 1024 * 1024) {
      return `${(bytesPerSec / 1024).toFixed(0)}K/s`;
    }
    return `${(bytesPerSec / (1024 * 1024)).toFixed(1)}M/s`;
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
      this.releaseAllRemoteInputs();
      this.stopAllAudio();
      this.client?.disconnect();
      this.isConnected = false;
      this.statusText = '已断开';
    } else {
      this.statusText = '连接中...';
      this.client?.connect(this.serverAddress);
    }
  }

  private selectQuickHost(address: string): void {
    this.dismissKeyboard();
    const target = address.trim();
    if (this.isConnected && this.serverAddress.trim() === target) {
      this.closeOverlays();
      return;
    }
    this.serverAddress = target;
    if (this.isConnected) {
      this.releaseAllRemoteInputs();
      this.stopAllAudio();
      this.client?.disconnect();
      this.isConnected = false;
      this.hostSummary = '';
    }
    this.statusText = '连接中...';
    this.client?.connect(this.serverAddress);
  }

  private syncStreamConfig(): void {
    if (!this.isConnected) {
      return;
    }
    const wantScreen = this.activeMode === 'screen';
    this.client?.sendStreamConfig(
      wantScreen,
      this.downlinkAudioOn,
      this.streamFps,
      this.streamQuality,
      this.streamWidth,
      this.showRemoteCursor
    );
  }

  private getStreamModeLabel(): string {
    for (let i = 0; i < STREAM_PRESETS.length; i++) {
      if (STREAM_PRESETS[i].id === this.streamMode) {
        return STREAM_PRESETS[i].label;
      }
    }
    return `${this.streamWidth}·${this.streamFps}F`;
  }

  private selectStreamPreset(preset: StreamQualityPreset): void {
    this.streamMode = preset.id;
    this.streamWidth = preset.width;
    this.streamFps = preset.fps;
    this.streamQuality = preset.quality;
    this.syncStreamConfig();
  }

  private applyCustomStreamSettings(width: number, fps: number, quality: number): void {
    this.streamMode = 'custom';
    this.streamWidth = width;
    this.streamFps = fps;
    this.streamQuality = quality;
    this.syncStreamConfig();
  }

  private switchMode(mode: string): void {
    this.dismissKeyboard();
    this.activePopover = '';
    this.showFloatingInput = false;
    if (this.activeMode === mode) {
      return;
    }
    this.releaseAllRemoteInputs();
    this.activeMode = mode;
    if (mode !== 'screen') {
      this.isImmersive = false;
      this.clearHudHideTimer();
      this.disableRoiOverlay();
    }
    this.syncStreamConfig();
    if (mode === 'screen') {
      if (this.screenScale > 1.15) {
        this.scheduleRoiUpdate(120);
      }
      setTimeout(() => {
        this.focusScreenCanvas();
      }, 60);
    }
  }

  private async setMicActive(enable: boolean): Promise<void> {
    if (enable) {
      if (!this.isConnected) {
        this.statusText = '请先连接 Mac mini';
        this.micLockedOn = false;
        this.pttPressed = false;
        return;
      }
      const ok = await this.audioBridge.startCapture(this.getAbilityContext(), (adpcmPayload: ArrayBuffer) => {
        this.client?.sendUplinkAudio(adpcmPayload);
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

  private clearRoiDebounce(): void {
    if (this.roiDebounceTimer >= 0) {
      clearTimeout(this.roiDebounceTimer);
      this.roiDebounceTimer = -1;
    }
  }

  private clearLongPressTimer(): void {
    if (this.longPressTimer >= 0) {
      clearTimeout(this.longPressTimer);
      this.longPressTimer = -1;
    }
  }

  private disableRoiOverlay(): void {
    this.clearRoiDebounce();
    this.h264RoiGen += 1;
    this.pendingRoiSlot = 0;
    this.activeRoiSlot = 0;
    if (this.roiActive) {
      this.roiActive = false;
      this.lastRequestedRoi = null;
      this.client?.sendSetRoi(false, 0, 0, 0, 1, 1);
    }
  }

  private scheduleRoiUpdate(delayMs: number = 220): void {
    this.clearRoiDebounce();
    if (!this.isConnected || this.activeMode !== 'screen' || !this.autoHdEnabled || this.screenScale <= 1.15) {
      this.disableRoiOverlay();
      return;
    }
    if (delayMs <= 0) {
      this.sendVisibleRoiIfNeeded();
      return;
    }
    this.roiDebounceTimer = setTimeout(() => {
      this.roiDebounceTimer = -1;
      this.sendVisibleRoiIfNeeded();
    }, delayMs);
  }

  private sendVisibleRoiIfNeeded(): void {
    if (!this.isConnected || this.activeMode !== 'screen' || !this.autoHdEnabled || this.screenScale <= 1.15) {
      this.disableRoiOverlay();
      return;
    }
    const topLeft = this.mapScreenPoint(0, 0);
    const bottomRight = this.mapScreenPoint(this.screenViewWidth, this.screenViewHeight);
    const deskVisLeft = this.desktopX + topLeft[0] * this.desktopWidth;
    const deskVisTop = this.desktopY + topLeft[1] * this.desktopHeight;
    const deskVisRight = this.desktopX + bottomRight[0] * this.desktopWidth;
    const deskVisBottom = this.desktopY + bottomRight[1] * this.desktopHeight;

    // Pick the display with the largest visible intersection area in the current viewport
    const candidates = this.getRenderDisplays();
    let bestDisp: RemoteDisplayInfo = candidates[0];
    let bestArea = -1;
    let bestInterLeft = 0;
    let bestInterTop = 0;
    let bestInterRight = 0;
    let bestInterBottom = 0;
    for (let i = 0; i < candidates.length; i++) {
      const d = candidates[i];
      const il = Math.max(deskVisLeft, d.x);
      const it = Math.max(deskVisTop, d.y);
      const ir = Math.min(deskVisRight, d.x + d.width);
      const ib = Math.min(deskVisBottom, d.y + d.height);
      const area = Math.max(0, ir - il) * Math.max(0, ib - it);
      if (area > bestArea) {
        bestArea = area;
        bestDisp = d;
        bestInterLeft = il;
        bestInterTop = it;
        bestInterRight = ir;
        bestInterBottom = ib;
      }
    }
    if (bestArea <= 0) {
      this.disableRoiOverlay();
      return;
    }

    const dispW = Math.max(bestDisp.width, 1);
    const dispH = Math.max(bestDisp.height, 1);
    const visX = (bestInterLeft - bestDisp.x) / dispW;
    const visY = (bestInterTop - bestDisp.y) / dispH;
    const visW = Math.max((bestInterRight - bestInterLeft) / dispW, 0.05);
    const visH = Math.max((bestInterBottom - bestInterTop) / dispH, 0.05);

    const padX = visW * 0.10;
    const padY = visH * 0.10;
    const x = Math.min(Math.max(visX - padX, 0), 0.94);
    const y = Math.min(Math.max(visY - padY, 0), 0.94);
    const right = Math.min(Math.max(visX + visW + padX, x + 0.06), 1.0);
    const bottom = Math.min(Math.max(visY + visH + padY, y + 0.06), 1.0);
    const w = right - x;
    const h = bottom - y;

    if (w >= 0.95 && h >= 0.95) {
      this.disableRoiOverlay();
      return;
    }

    const prev = this.lastRequestedRoi;
    if (this.roiActive && prev !== null && prev.displayIndex === bestDisp.index) {
      const dx = Math.abs(x - prev.x);
      const dy = Math.abs(y - prev.y);
      const dw = Math.abs(w - prev.w);
      const dh = Math.abs(h - prev.h);
      if (dx < w * 0.03 && dy < h * 0.03 && dw < w * 0.05 && dh < h * 0.05) {
        return;
      }
    }

    this.roiActive = true;
    this.lastRequestedRoi = { displayIndex: bestDisp.index, x, y, w, h };
    this.client?.sendSetRoi(true, bestDisp.index, x, y, w, h);
  }

  private sendTypedText(withEnter: boolean, closeFloating: boolean = false): void {
    const val = this.textInput;
    if (val.length > 0) {
      this.client?.sendText(val);
      this.textInput = '';
    }
    if (withEnter) {
      this.client?.sendKey('enter', []);
    }
    if (closeFloating) {
      this.showFloatingInput = false;
      this.dismissKeyboard();
      if (this.isImmersive) {
        this.scheduleHudAutoHide(2000);
      }
      setTimeout(() => {
        this.focusScreenCanvas();
      }, 60);
    }
  }

  private handleHardwareKeyEvent(event: KeyEvent): boolean {
    if (this.activeMode !== 'screen' || this.keyboardFocused || this.showFloatingInput || this.activePopover === 'connection') {
      return false;
    }

    // Deduplicate when both onKeyPreIme and onKeyEventDispatch/onKeyEvent see the same event
    const sig = `${event.timestamp}_${event.keyCode}_${event.type}`;
    if (sig === this.lastKeyEventSig) {
      event.stopPropagation();
      return true;
    }
    this.lastKeyEventSig = sig;

    const isDown = event.type === KeyType.Down;
    const keyCode = event.keyCode;
    hilog.info(0x0002, 'KeyInput', 'keyCode=%{public}d type=%{public}d connected=%{public}s', keyCode, event.type, `${this.isConnected}`);

    // Track raw Ctrl & Alt for local escape hotkey (Ctrl + Alt + Esc)
    if (keyCode === KeyCode.KEYCODE_CTRL_LEFT || keyCode === KeyCode.KEYCODE_CTRL_RIGHT) {
      this.rawCtrlHeld = isDown;
    } else if (keyCode === KeyCode.KEYCODE_ALT_LEFT || keyCode === KeyCode.KEYCODE_ALT_RIGHT) {
      this.rawAltHeld = isDown;
    }

    if (isDown && keyCode === KeyCode.KEYCODE_ESCAPE && this.rawCtrlHeld && this.rawAltHeld) {
      event.stopPropagation();
      if (this.isImmersive) {
        this.exitImmersive();
      } else {
        this.enterImmersive();
      }
      return true;
    }

    if (!this.isConnected) {
      return false;
    }

    const macKey = mapKeyCodeToMac(keyCode, this.swapCtrlCmd);
    if (macKey === null) {
      return false;
    }

    event.stopPropagation();

    if (isModifierKeyCode(keyCode)) {
      if (isDown) {
        this.heldMacModifiers.add(macKey);
      } else {
        this.heldMacModifiers.delete(macKey);
      }
      this.client?.sendKeyEvent(macKey, isDown);
      return true;
    }

    const mods: string[] = Array.from(this.heldMacModifiers);
    this.client?.sendKeyEvent(macKey, isDown, mods);
    return true;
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
        const dir = this.invertScroll ? -1 : 1;
        this.client?.sendScroll(dx * 2.5 * dir, dy * 3.0 * dir);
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

  private getRenderDisplays(): RemoteDisplayInfo[] {
    if (this.displays.length > 0) {
      return this.displays;
    }
    return [{
      index: 0,
      name: '主屏',
      x: this.desktopX,
      y: this.desktopY,
      width: this.desktopWidth,
      height: this.desktopHeight
    }];
  }

  private getDisplayByIndex(idx: number): RemoteDisplayInfo {
    const list = this.getRenderDisplays();
    for (let i = 0; i < list.length; i++) {
      if (list[i].index === idx) {
        return list[i];
      }
    }
    return list[0];
  }

  private getRoiDesktopX(dispIdx: number, rx: number): number {
    const d = this.getDisplayByIndex(dispIdx);
    return (d.x - this.desktopX + rx * d.width) / Math.max(this.desktopWidth, 1);
  }

  private getRoiDesktopY(dispIdx: number, ry: number): number {
    const d = this.getDisplayByIndex(dispIdx);
    return (d.y - this.desktopY + ry * d.height) / Math.max(this.desktopHeight, 1);
  }

  private getRoiDesktopW(dispIdx: number, rw: number): number {
    const d = this.getDisplayByIndex(dispIdx);
    return (rw * d.width) / Math.max(this.desktopWidth, 1);
  }

  private getRoiDesktopH(dispIdx: number, rh: number): number {
    const d = this.getDisplayByIndex(dispIdx);
    return (rh * d.height) / Math.max(this.desktopHeight, 1);
  }

  private getDrawWidth(): number {
    const viewW = Math.max(this.screenViewWidth, 1);
    const viewH = Math.max(this.screenViewHeight, 1);
    const remoteAspect = Math.max(this.desktopWidth, 1) / Math.max(this.desktopHeight, 1);
    const viewAspect = viewW / viewH;
    return viewAspect > remoteAspect ? viewH * remoteAspect : viewW;
  }

  private getDrawHeight(): number {
    const viewW = Math.max(this.screenViewWidth, 1);
    const viewH = Math.max(this.screenViewHeight, 1);
    const remoteAspect = Math.max(this.desktopWidth, 1) / Math.max(this.desktopHeight, 1);
    const viewAspect = viewW / viewH;
    return viewAspect > remoteAspect ? viewH : viewW / remoteAspect;
  }

  private clampScreenOffset(ox: number, oy: number, scale: number): void {
    if (scale <= 1.01) {
      this.screenOffsetX = 0;
      this.screenOffsetY = 0;
      return;
    }
    const maxX = Math.max(0, (this.getDrawWidth() * scale - this.screenViewWidth) / 2);
    const maxY = Math.max(0, (this.getDrawHeight() * scale - this.screenViewHeight) / 2);
    this.screenOffsetX = Math.min(Math.max(ox, -maxX), maxX);
    this.screenOffsetY = Math.min(Math.max(oy, -maxY), maxY);
  }

  private resetZoom(): void {
    this.focusedDisplayIndex = -1;
    this.screenScale = 1.0;
    this.screenOffsetX = 0;
    this.screenOffsetY = 0;
    this.disableRoiOverlay();
  }

  private focusDisplay(disp: RemoteDisplayInfo): void {
    const drawW = this.getDrawWidth();
    const drawH = this.getDrawHeight();
    const dw = Math.max(this.desktopWidth, 1);
    const dh = Math.max(this.desktopHeight, 1);
    const dispDrawW = Math.max((disp.width / dw) * drawW, 1);
    const dispDrawH = Math.max((disp.height / dh) * drawH, 1);
    const dispCenterNormX = (disp.x - this.desktopX + disp.width / 2) / dw;
    const dispCenterNormY = (disp.y - this.desktopY + disp.height / 2) / dh;

    const fitScale = Math.min(this.screenViewWidth / dispDrawW, this.screenViewHeight / dispDrawH);
    const targetScale = Math.min(Math.max(fitScale, 1.0), 6.0);
    const targetOx = -(dispCenterNormX - 0.5) * drawW * targetScale;
    const targetOy = -(dispCenterNormY - 0.5) * drawH * targetScale;

    this.focusedDisplayIndex = disp.index;
    this.screenScale = targetScale;
    this.clampScreenOffset(targetOx, targetOy, targetScale);
    this.scheduleRoiUpdate(80);
  }

  private isPointInsideVideoRect(px: number, py: number): boolean {
    const viewW = Math.max(this.screenViewWidth, 1);
    const viewH = Math.max(this.screenViewHeight, 1);
    const drawW = this.getDrawWidth();
    const drawH = this.getDrawHeight();
    const offsetX = (viewW - drawW) / 2;
    const offsetY = (viewH - drawH) / 2;
    const cx = viewW / 2;
    const cy = viewH / 2;
    const ux = (px - cx - this.screenOffsetX) / Math.max(this.screenScale, 0.1) + cx;
    const uy = (py - cy - this.screenOffsetY) / Math.max(this.screenScale, 0.1) + cy;
    return ux >= offsetX && ux <= offsetX + drawW && uy >= offsetY && uy <= offsetY + drawH;
  }

  private mapScreenPoint(px: number, py: number): number[] {
    const viewW = Math.max(this.screenViewWidth, 1);
    const viewH = Math.max(this.screenViewHeight, 1);
    const drawW = this.getDrawWidth();
    const drawH = this.getDrawHeight();
    const offsetX = (viewW - drawW) / 2;
    const offsetY = (viewH - drawH) / 2;

    const cx = viewW / 2;
    const cy = viewH / 2;
    const ux = (px - cx - this.screenOffsetX) / Math.max(this.screenScale, 0.1) + cx;
    const uy = (py - cy - this.screenOffsetY) / Math.max(this.screenScale, 0.1) + cy;

    const nx = Math.min(Math.max((ux - offsetX) / Math.max(drawW, 1), 0), 1);
    const ny = Math.min(Math.max((uy - offsetY) / Math.max(drawH, 1), 0), 1);
    return [nx, ny];
  }

  private handleScreenTouch(event: TouchEvent): void {
    if (event.type === TouchType.Down && this.keyboardFocused) {
      this.dismissKeyboard();
    }
    if (!this.isConnected || event.touches.length === 0) {
      return;
    }

    // If HarmonyOS routes mouse wheel axis events into onTouch, forward as scroll instead of moving cursor
    const axisV = event.axisVertical ?? 0;
    const axisH = event.axisHorizontal ?? 0;
    if (axisV !== 0 || axisH !== 0) {
      this.lastAxisEventTime = Date.now();
      const dir = this.invertScroll ? 1 : -1;
      const scaleV = Math.abs(axisV) <= 2 ? 32.0 : 4.0;
      const scaleH = Math.abs(axisH) <= 2 ? 32.0 : 4.0;
      hilog.info(0x0001, 'MouseInput', 'TouchAxis v=%{public}s h=%{public}s', axisV.toFixed(2), axisH.toFixed(2));
      this.client?.sendScroll(axisH * scaleH * dir, axisV * scaleV * dir);
      return;
    }

    const t = event.touches[0];

    // On HarmonyOS tablets, external mouse left-click & drag is delivered to onTouch with
    // source=TouchScreen(2) and sourceTool=MOUSE(7 or SourceTool.MOUSE), bypassing onMouse Press/Release.
    const isMouseTool = event.source === SourceType.Mouse ||
      event.sourceTool === SourceTool.MOUSE ||
      event.sourceTool === 7;
    if (isMouseTool) {
      if (this.activeMouseButton !== null) {
        return;
      }
      const mappedMouse = this.mapScreenPoint(t.x, t.y);
      const mnx = mappedMouse[0];
      const mny = mappedMouse[1];
      this.lastHoverX = t.x;
      this.lastHoverY = t.y;
      if (event.type === TouchType.Down) {
        if (!this.isPointInsideVideoRect(t.x, t.y)) {
          return;
        }
        this.touchMouseDragging = true;
        this.lastMouseMoveSent = Date.now();
        hilog.info(0x0001, 'MouseInput', 'TouchMouseDown nx=%{public}s ny=%{public}s', mnx.toFixed(3), mny.toFixed(3));
        this.client?.sendMouseAbs(mnx, mny);
        this.client?.sendMouseDown('left');
      } else if (event.type === TouchType.Move) {
        if (this.touchMouseDragging) {
          const now = Date.now();
          if (now - this.lastMouseMoveSent >= 8) {
            this.lastMouseMoveSent = now;
            this.client?.sendMouseAbs(mnx, mny);
          }
        }
      } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        if (this.touchMouseDragging) {
          this.touchMouseDragging = false;
          hilog.info(0x0001, 'MouseInput', 'TouchMouseUp nx=%{public}s ny=%{public}s', mnx.toFixed(3), mny.toFixed(3));
          this.client?.sendMouseAbs(mnx, mny);
          this.client?.sendMouseUp('left');
        }
      }
      return;
    }

    // On HarmonyOS tablets, external mouse scroll wheel (axis-begin/update/end) is converted into
    // a synthetic single-finger TouchEvent (src=2, tool=1) starting at the exact mouse cursor position
    // (or with synthetic finger id >= 10000).
    if (event.touches.length === 1 && event.type === TouchType.Down) {
      const nearMouseCursor = Math.abs(t.x - this.lastHoverX) <= 6 && Math.abs(t.y - this.lastHoverY) <= 6;
      if (t.id >= 10000 || nearMouseCursor) {
        this.touchWheelActive = true;
        this.lastTouchX = t.x;
        this.lastTouchY = t.y;
        hilog.info(0x0001, 'MouseInput', 'TouchWheelBegin id=%{public}d x=%{public}s y=%{public}s',
          t.id, t.x.toFixed(1), t.y.toFixed(1));
        return;
      }
    }
    if (this.touchWheelActive) {
      if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        this.touchWheelActive = false;
      }
      // PanGesture handles the continuous 60Hz wheel deltas losslessly (avoiding onTouch dropouts & double-sends)
      return;
    }

    if (event.touches.length >= 2) {
      this.clearLongPressTimer();
      const t0 = event.touches[0];
      const t1 = event.touches[1];
      const midX = (t0.x + t1.x) / 2;
      const midY = (t0.y + t1.y) / 2;
      const dist = Math.hypot(t1.x - t0.x, t1.y - t0.y);

      if (!this.isTwoFinger) {
        this.isTwoFinger = true;
        this.twoFingerMode = 'undecided';
        this.touchMoved = true;
        this.lastTouchX = -1;
        this.lastTouchY = -1;
        this.twoFingerStartDist = Math.max(dist, 1);
        this.twoFingerStartMidX = midX;
        this.twoFingerStartMidY = midY;
        this.twoFingerPrevMidX = midX;
        this.twoFingerPrevMidY = midY;
        this.pinchStartScale = this.screenScale;
        this.pinchStartOffsetX = this.screenOffsetX;
        this.pinchStartOffsetY = this.screenOffsetY;
      } else if (event.type === TouchType.Move) {
        if (this.twoFingerMode === 'undecided') {
          const distDelta = Math.abs(dist - this.twoFingerStartDist);
          const scaleRatio = dist / this.twoFingerStartDist;
          const midMove = Math.hypot(midX - this.twoFingerStartMidX, midY - this.twoFingerStartMidY);
          if (distDelta > 16 || scaleRatio > 1.14 || scaleRatio < 0.87) {
            this.twoFingerMode = 'pinch';
            this.clearRoiDebounce();
          } else if (midMove > 10) {
            this.twoFingerMode = 'scroll';
            if (this.isPointInsideVideoRect(midX, midY)) {
              const scrollTarget = this.mapScreenPoint(midX, midY);
              this.client?.sendMouseAbs(scrollTarget[0], scrollTarget[1]);
            }
          }
        }
        if (this.twoFingerMode === 'pinch') {
          const rawScale = dist / this.twoFingerStartDist;
          const next = Math.min(Math.max(this.pinchStartScale * rawScale, 1.0), 6.0);
          const ratio = next / Math.max(this.pinchStartScale, 0.1);
          const cx = this.screenViewWidth / 2;
          const cy = this.screenViewHeight / 2;
          const nextOx = (midX - cx) - ((this.twoFingerStartMidX - cx) - this.pinchStartOffsetX) * ratio;
          const nextOy = (midY - cy) - ((this.twoFingerStartMidY - cy) - this.pinchStartOffsetY) * ratio;
          this.focusedDisplayIndex = -1;
          this.screenScale = next;
          this.clampScreenOffset(nextOx, nextOy, next);
        } else if (this.twoFingerMode === 'scroll') {
          const dx = midX - this.twoFingerPrevMidX;
          const dy = midY - this.twoFingerPrevMidY;
          if (dx !== 0 || dy !== 0) {
            const dir = this.invertScroll ? -1 : 1;
            this.client?.sendScroll(dx * 2.2 * dir, dy * 2.2 * dir);
          }
        }
        this.twoFingerPrevMidX = midX;
        this.twoFingerPrevMidY = midY;
      } else if (event.type === TouchType.Cancel) {
        const wasPinch = this.twoFingerMode === 'pinch';
        this.isTwoFinger = false;
        this.twoFingerMode = 'none';
        this.lastTouchX = -1;
        this.lastTouchY = -1;
        if (wasPinch) {
          this.scheduleRoiUpdate(80);
        }
      }
      return;
    }

    if (this.isTwoFinger) {
      if ((event.type === TouchType.Up && event.touches.length <= 1) || event.type === TouchType.Cancel) {
        const wasPinch = this.twoFingerMode === 'pinch';
        this.isTwoFinger = false;
        this.twoFingerMode = 'none';
        this.lastTouchX = -1;
        this.lastTouchY = -1;
        if (wasPinch) {
          this.scheduleRoiUpdate(80);
        }
      }
      return;
    }

    // Unified single-finger touch:
    // - Tap / Double-tap -> Mac left click / double-click
    // - Long press (450ms) -> Mac right click
    // - Drag (when zoomed) -> Pan unified canvas across displays
    if (event.type === TouchType.Down) {
      this.clearLongPressTimer();
      this.clearRoiDebounce();
      this.lastTouchX = t.x;
      this.lastTouchY = t.y;
      this.touchDownX = t.x;
      this.touchDownY = t.y;
      this.touchMoved = false;
      this.longPressTriggered = false;
      this.touchDownTime = Date.now();
      const pressX = t.x;
      const pressY = t.y;
      this.longPressTimer = setTimeout(() => {
        this.longPressTimer = -1;
        if (!this.touchMoved && !this.isTwoFinger && this.isConnected && this.isPointInsideVideoRect(pressX, pressY)) {
          this.longPressTriggered = true;
          const mapped = this.mapScreenPoint(pressX, pressY);
          this.client?.sendMouseAbs(mapped[0], mapped[1]);
          this.client?.sendClick('right', 1);
        }
      }, 450);
    } else if (event.type === TouchType.Move) {
      if (this.longPressTriggered) {
        return;
      }
      if (this.lastTouchX < 0 || this.lastTouchY < 0) {
        this.lastTouchX = t.x;
        this.lastTouchY = t.y;
        return;
      }
      const dx = t.x - this.lastTouchX;
      const dy = t.y - this.lastTouchY;
      this.lastTouchX = t.x;
      this.lastTouchY = t.y;
      if (!this.touchMoved && Math.hypot(t.x - this.touchDownX, t.y - this.touchDownY) > 6) {
        this.touchMoved = true;
        this.clearLongPressTimer();
      }
      if (this.touchMoved && this.screenScale > 1.01) {
        this.focusedDisplayIndex = -1;
        this.clampScreenOffset(this.screenOffsetX + dx, this.screenOffsetY + dy, this.screenScale);
      }
    } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
      this.clearLongPressTimer();
      if (this.longPressTriggered || event.type === TouchType.Cancel) {
        this.longPressTriggered = false;
        return;
      }
      const elapsed = Date.now() - this.touchDownTime;
      if (this.touchMoved) {
        if (this.screenScale > 1.15) {
          this.scheduleRoiUpdate(80);
        }
      } else if (elapsed < 300 && this.isPointInsideVideoRect(t.x, t.y)) {
        const mapped = this.mapScreenPoint(t.x, t.y);
        this.client?.sendMouseAbs(mapped[0], mapped[1]);
        const now = Date.now();
        const nearLastTap = Math.hypot(t.x - this.lastTapX, t.y - this.lastTapY) < 28;
        if (now - this.lastTapTime < 300 && nearLastTap) {
          this.client?.sendClick('left', 2);
          this.lastTapTime = 0;
        } else {
          this.client?.sendClick('left', 1);
          this.lastTapTime = now;
          this.lastTapX = t.x;
          this.lastTapY = t.y;
        }
      }
    }
  }

  private mapMouseButton(button: MouseButton): string | null {
    if (button === MouseButton.Left) {
      return 'left';
    }
    if (button === MouseButton.Right) {
      return 'right';
    }
    if (button === MouseButton.Middle) {
      return 'middle';
    }
    return null;
  }

  private handleScreenMouse(event: MouseEvent): void {
    // Record latest external mouse cursor coordinates for detecting wheel-to-touch events
    this.lastHoverX = event.x;
    this.lastHoverY = event.y;

    // Top-edge hover reveals floating HUD in immersive fullscreen
    if (this.isImmersive && event.action === MouseAction.Move && event.y <= 6 && !this.hudExpanded) {
      this.showImmersiveHud();
    }

    if (event.action === MouseAction.Press && this.keyboardFocused) {
      this.dismissKeyboard();
    }

    if (!this.isConnected) {
      return;
    }

    event.stopPropagation();

    const mapped = this.mapScreenPoint(event.x, event.y);
    const nx = mapped[0];
    const ny = mapped[1];

    if (event.action === MouseAction.Move) {
      const now = Date.now();
      const minInterval = this.activeMouseButton !== null ? 8 : 12;
      if (now - this.lastMouseMoveSent >= minInterval) {
        this.lastMouseMoveSent = now;
        this.client?.sendMouseAbs(nx, ny);
      }
    } else if (event.action === MouseAction.Press) {
      // Ignore clicks on letterbox black bars
      if (!this.isPointInsideVideoRect(event.x, event.y)) {
        return;
      }
      const btn = this.mapMouseButton(event.button);
      if (btn !== null) {
        this.activeMouseButton = btn;
        this.lastMouseMoveSent = Date.now();
        hilog.info(0x0002, 'MouseInput', 'Press btn=%{public}s nx=%{public}s ny=%{public}s', btn, nx.toFixed(3), ny.toFixed(3));
        this.client?.sendMouseAbs(nx, ny);
        this.client?.sendMouseDown(btn);
      }
    } else if (event.action === MouseAction.Release) {
      const btn = this.mapMouseButton(event.button) ?? this.activeMouseButton;
      if (btn !== null) {
        this.activeMouseButton = null;
        hilog.info(0x0002, 'MouseInput', 'Release btn=%{public}s nx=%{public}s ny=%{public}s', btn, nx.toFixed(3), ny.toFixed(3));
        this.client?.sendMouseAbs(nx, ny);
        this.client?.sendMouseUp(btn);
      }
      this.focusScreenCanvas();
    } else if (event.action === MouseAction.CANCEL) {
      hilog.info(0x0002, 'MouseInput', 'Cancel activeBtn=%{public}s', this.activeMouseButton ?? 'none');
      if (this.activeMouseButton !== null) {
        const btn = this.activeMouseButton;
        this.activeMouseButton = null;
        this.client?.sendMouseUp(btn);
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
      const btn = this.mapMouseButton(event.button);
      if (btn !== null) {
        this.client?.sendMouseDown(btn);
      }
    } else if (event.action === MouseAction.Release) {
      const btn = this.mapMouseButton(event.button);
      if (btn !== null) {
        this.client?.sendMouseUp(btn);
      }
    }
  }

  private handleMouseWheel(event: AxisEvent): void {
    const v = event.getVerticalAxisValue();
    const h = event.getHorizontalAxisValue();
    hilog.info(0x0001, 'MouseInput', 'Axis action=%{public}d v=%{public}s h=%{public}s step=%{public}s',
      event.action, v.toFixed(2), h.toFixed(2), `${event.scrollStep ?? 0}`);
    if (!this.isConnected || event.action === AxisAction.END) {
      return;
    }
    if (v !== 0 || h !== 0) {
      this.lastAxisEventTime = Date.now();
      const dir = this.invertScroll ? 1 : -1;
      const scaleV = Math.abs(v) <= 2 ? 32.0 : 4.0;
      const scaleH = Math.abs(h) <= 2 ? 32.0 : 4.0;
      this.client?.sendScroll(h * scaleH * dir, v * scaleV * dir);
    }
  }

  private handleMouseWheelPanStart(event: GestureEvent): void {
    this.lastWheelPanX = event.offsetX;
    this.lastWheelPanY = event.offsetY;
    if (!this.isConnected) {
      return;
    }
    // Even if mouse moved slightly right before scrolling (missing TouchDown cursor check),
    // a HarmonyOS wheel pan always has exact 0 horizontal offset with non-zero vertical offset.
    if (!this.touchWheelActive && this.activeMouseButton === null && !this.touchMouseDragging &&
      event.offsetX === 0 && Math.abs(event.offsetY) >= 2) {
      this.touchWheelActive = true;
    }
    if (this.touchWheelActive && (event.offsetX !== 0 || event.offsetY !== 0)) {
      const dir = this.invertScroll ? -1 : 1;
      hilog.info(0x0001, 'MouseInput', 'PanWheelStart ox=%{public}s oy=%{public}s',
        event.offsetX.toFixed(1), event.offsetY.toFixed(1));
      this.client?.sendScroll(event.offsetX * 2.2 * dir, event.offsetY * 2.2 * dir);
    }
  }

  private handleMouseWheelPanUpdate(event: GestureEvent): void {
    if (!this.isConnected) {
      return;
    }
    // Skip if onAxisEvent already handled this wheel event
    if (Date.now() - this.lastAxisEventTime < 40) {
      this.lastWheelPanX = event.offsetX;
      this.lastWheelPanY = event.offsetY;
      return;
    }
    if (!this.touchWheelActive && this.activeMouseButton === null && !this.touchMouseDragging &&
      event.offsetX === 0 && Math.abs(event.offsetY) >= 2) {
      this.touchWheelActive = true;
    }
    const axisV = event.axisVertical ?? 0;
    const axisH = event.axisHorizontal ?? 0;
    const isWheelSource = this.touchWheelActive ||
      (axisV !== 0 || axisH !== 0) ||
      (event.source === SourceType.Mouse && this.activeMouseButton === null && !this.touchMouseDragging);
    if (!isWheelSource) {
      this.lastWheelPanX = event.offsetX;
      this.lastWheelPanY = event.offsetY;
      return;
    }
    const dx = event.offsetX - this.lastWheelPanX;
    const dy = event.offsetY - this.lastWheelPanY;
    this.lastWheelPanX = event.offsetX;
    this.lastWheelPanY = event.offsetY;
    const scrollX = axisH !== 0 ? axisH * (Math.abs(axisH) <= 2 ? 32.0 : 4.0) : dx * 2.2;
    const scrollY = axisV !== 0 ? axisV * (Math.abs(axisV) <= 2 ? 32.0 : 4.0) : dy * 2.2;
    if (scrollX !== 0 || scrollY !== 0) {
      const dir = this.touchWheelActive ? (this.invertScroll ? -1 : 1) : (this.invertScroll ? 1 : -1);
      this.client?.sendScroll(scrollX * dir, scrollY * dir);
    }
  }

  private handleMouseWheelPanEnd(): void {
    this.touchWheelActive = false;
  }

  // ==================== Top Navigation Bar ====================

  @Builder
  TopNavBar() {
    Row({ space: 10 }) {
      // Left: Compact Connection Status Pill
      Row({ space: 8 }) {
        Circle({ width: 8, height: 8 })
          .fill(this.isConnected ? (this.hasPermissionWarn ? '#F59E0B' : '#22C55E') : '#64748B')

        Text(this.isConnected ? this.hostName : this.statusText)
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor('#F8FAFC')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: 140 })

        if (this.isConnected) {
          Text(`↓${this.formatBandwidth(this.rxBandwidthBps)}`)
            .fontSize(11)
            .fontColor('#38BDF8')
        }

        Text('▾')
          .fontSize(11)
          .fontColor('#94A3B8')
      }
      .height(32)
      .padding({ left: 10, right: 10 })
      .backgroundColor(this.activePopover === 'connection' ? '#1E293B' : '#111827')
      .border({ width: 1, color: this.activePopover === 'connection' ? '#3B82F6' : '#1E293B' })
      .borderRadius(16)
      .onClick(() => this.togglePopover('connection'))

      Blank()

      // Center: Segmented Mode Switcher
      Row({ space: 2 }) {
        Button('触控遥控')
          .height(30)
          .fontSize(12)
          .fontWeight(this.activeMode === 'remote' ? FontWeight.Medium : FontWeight.Normal)
          .backgroundColor(this.activeMode === 'remote' ? '#2563EB' : Color.Transparent)
          .fontColor(this.activeMode === 'remote' ? '#FFFFFF' : '#94A3B8')
          .borderRadius(14)
          .padding({ left: 14, right: 14 })
          .onClick(() => this.switchMode('remote'))

        Button('实时投屏')
          .height(30)
          .fontSize(12)
          .fontWeight(this.activeMode === 'screen' ? FontWeight.Medium : FontWeight.Normal)
          .backgroundColor(this.activeMode === 'screen' ? '#2563EB' : Color.Transparent)
          .fontColor(this.activeMode === 'screen' ? '#FFFFFF' : '#94A3B8')
          .borderRadius(14)
          .padding({ left: 14, right: 14 })
          .onClick(() => this.switchMode('screen'))
      }
      .padding(2)
      .backgroundColor('#111827')
      .border({ width: 1, color: '#1E293B' })
      .borderRadius(16)

      Blank()

      // Right: Compact Action Controls
      Row({ space: 6 }) {
        if (this.keyboardFocused) {
          Button('收起键盘')
            .height(32)
            .fontSize(12)
            .backgroundColor('#D97706')
            .fontColor('#FFFFFF')
            .borderRadius(8)
            .padding({ left: 10, right: 10 })
            .onClick(() => this.dismissKeyboard())
        }

        // Voice / Mic Popover Trigger
        Button(this.micLockedOn || this.pttPressed ? '🎤 开' : '🎤')
          .height(32)
          .fontSize(12)
          .backgroundColor(this.micLockedOn || this.pttPressed ? '#15803D' : (this.activePopover === 'audio' ? '#1E293B' : '#111827'))
          .fontColor('#F8FAFC')
          .border({ width: 1, color: this.micLockedOn || this.pttPressed ? '#22C55E' : '#1E293B' })
          .borderRadius(8)
          .padding({ left: 10, right: 10 })
          .onClick(() => this.togglePopover('audio'))

        // Quick Mac Speaker Toggle
        Button(this.downlinkAudioOn ? '🔊' : '🔇')
          .height(32)
          .fontSize(12)
          .backgroundColor(this.downlinkAudioOn ? '#0284C7' : '#111827')
          .fontColor('#F8FAFC')
          .border({ width: 1, color: this.downlinkAudioOn ? '#38BDF8' : '#1E293B' })
          .borderRadius(8)
          .padding({ left: 10, right: 10 })
          .onClick(() => {
            this.toggleDownlinkAudio();
          })

        // Quality & Input Settings Popover Trigger
        Button(`⚙ ${this.getStreamModeLabel()}`)
          .height(32)
          .fontSize(12)
          .backgroundColor(this.activePopover === 'settings' ? '#1E293B' : '#111827')
          .fontColor('#E2E8F0')
          .border({ width: 1, color: this.activePopover === 'settings' ? '#3B82F6' : '#1E293B' })
          .borderRadius(8)
          .padding({ left: 10, right: 10 })
          .onClick(() => this.togglePopover('settings'))

        // Immersive Fullscreen Trigger (in Screen mode)
        if (this.activeMode === 'screen') {
          Button('⛶ 全屏')
            .height(32)
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .backgroundColor('#2563EB')
            .fontColor('#FFFFFF')
            .borderRadius(8)
            .padding({ left: 12, right: 12 })
            .onClick(() => this.enterImmersive())
        }
      }
    }
    .width('100%')
    .height(46)
    .padding({ left: 14, right: 14 })
    .backgroundColor('#0B1120')
    .border({ width: { bottom: 1 }, color: '#1E293B' })
    .alignItems(VerticalAlign.Center)
  }

  // ==================== Remote Mode ====================

  @Builder
  RemoteModeBody() {
    Column({ space: 10 }) {
      Row({ space: 12 }) {
        // Left: Large Touchpad + Mouse Buttons
        Column({ space: 8 }) {
          Stack({ alignContent: Alignment.Center }) {
            Column({ space: 6 }) {
              Text('触控板')
                .fontSize(17)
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
          .border({ width: 1, color: '#1E293B' })
          .borderRadius(14)
          .onTouch((event: TouchEvent) => this.handleTouchpadEvent(event))
          .onMouse((event: MouseEvent) => this.handleTouchpadMouse(event))
          .onAxisEvent((event: AxisEvent) => this.handleMouseWheel(event))

          Row({ space: 8 }) {
            Button('左键')
              .layoutWeight(1)
              .height(40)
              .fontSize(13)
              .backgroundColor('#111827')
              .fontColor('#E2E8F0')
              .border({ width: 1, color: '#1E293B' })
              .borderRadius(10)
              .onClick(() => this.client?.sendClick('left', 1))

            Button(this.dragLocked ? '释放拖拽' : '拖拽锁定')
              .layoutWeight(1)
              .height(40)
              .fontSize(13)
              .backgroundColor(this.dragLocked ? '#D97706' : '#111827')
              .fontColor(this.dragLocked ? '#FFFFFF' : '#E2E8F0')
              .border({ width: 1, color: this.dragLocked ? '#F59E0B' : '#1E293B' })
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
              .height(40)
              .fontSize(13)
              .backgroundColor('#111827')
              .fontColor('#E2E8F0')
              .border({ width: 1, color: '#1E293B' })
              .borderRadius(10)
              .onClick(() => this.client?.sendClick('right', 1))
          }
          .width('100%')
        }
        .layoutWeight(3)
        .height('100%')

        // Right: Vibe Coding Shortcut Deck + Nav Cluster
        Column({ space: 8 }) {
          Row() {
            Text('快捷指令')
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor('#94A3B8')
            Blank()
            if (!this.isConnected) {
              Text('未连接')
                .fontSize(11)
                .fontColor('#64748B')
            }
          }
          .width('100%')

          Grid() {
            ForEach(VIBE_SHORTCUTS, (item: ShortcutItem) => {
              GridItem() {
                Button(item.label)
                  .width('100%')
                  .height(42)
                  .fontSize(13)
                  .fontWeight(item.accent ? FontWeight.Medium : FontWeight.Normal)
                  .backgroundColor(item.accent ? '#1D4ED8' : '#111827')
                  .fontColor('#F8FAFC')
                  .border({ width: 1, color: item.accent ? '#3B82F6' : '#1E293B' })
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

          Row({ space: 6 }) {
            Button('←')
              .layoutWeight(1)
              .height(40)
              .backgroundColor('#111827')
              .fontColor('#F8FAFC')
              .border({ width: 1, color: '#1E293B' })
              .borderRadius(10)
              .onClick(() => this.client?.sendKey('left', []))
            Button('↑')
              .layoutWeight(1)
              .height(40)
              .backgroundColor('#111827')
              .fontColor('#F8FAFC')
              .border({ width: 1, color: '#1E293B' })
              .borderRadius(10)
              .onClick(() => this.client?.sendKey('up', []))
            Button('↓')
              .layoutWeight(1)
              .height(40)
              .backgroundColor('#111827')
              .fontColor('#F8FAFC')
              .border({ width: 1, color: '#1E293B' })
              .borderRadius(10)
              .onClick(() => this.client?.sendKey('down', []))
            Button('→')
              .layoutWeight(1)
              .height(40)
              .backgroundColor('#111827')
              .fontColor('#F8FAFC')
              .border({ width: 1, color: '#1E293B' })
              .borderRadius(10)
              .onClick(() => this.client?.sendKey('right', []))
            Button('⌫')
              .layoutWeight(1)
              .height(40)
              .backgroundColor('#1E293B')
              .fontColor('#F8FAFC')
              .border({ width: 1, color: '#334155' })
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

      // Slim single-row text injection bar (Remote mode only)
      Row({ space: 8 }) {
        TextInput({ text: this.textInput, placeholder: '输入文字发送到 Mac mini（支持中文与语音键盘）' })
          .layoutWeight(1)
          .height(38)
          .fontSize(13)
          .fontColor('#F8FAFC')
          .placeholderColor('#64748B')
          .backgroundColor('#111827')
          .border({ width: 1, color: '#1E293B' })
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
          .onSubmit(() => this.sendTypedText(true, false))

        Button('发送')
          .height(38)
          .fontSize(13)
          .backgroundColor('#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(10)
          .padding({ left: 14, right: 14 })
          .onClick(() => this.sendTypedText(false, false))

        Button('发送 ↵')
          .height(38)
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .backgroundColor('#2563EB')
          .fontColor('#FFFFFF')
          .borderRadius(10)
          .padding({ left: 14, right: 14 })
          .onClick(() => this.sendTypedText(true, false))
      }
      .width('100%')
    }
    .width('100%')
    .layoutWeight(1)
    .padding({ left: 14, right: 14, top: 10, bottom: 10 })
  }

  // ==================== Screen Mode (Normal + Immersive) ====================

  @Builder
  ScreenCanvas() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.isConnected) {
        Stack({ alignContent: Alignment.TopStart }) {
          ForEach(this.getRenderDisplays(), (disp: RemoteDisplayInfo) => {
            XComponent({
              id: `h264ScreenSurface_${disp.index}`,
              type: XComponentType.TEXTURE,
              controller: this.displayControllers[disp.index]
            })
              .width((disp.width / Math.max(this.desktopWidth, 1)) * this.getDrawWidth())
              .height((disp.height / Math.max(this.desktopHeight, 1)) * this.getDrawHeight())
              .position({
                x: ((disp.x - this.desktopX) / Math.max(this.desktopWidth, 1)) * this.getDrawWidth(),
                y: ((disp.y - this.desktopY) / Math.max(this.desktopHeight, 1)) * this.getDrawHeight()
              })
              .zIndex(0)
              .hitTestBehavior(HitTestMode.None)
              .onLoad(() => {
                const slot = disp.index;
                if (slot >= 0 && slot < MAX_DISPLAY_SLOTS) {
                  const sid = this.displayControllers[slot].getXComponentSurfaceId();
                  if (h264Decoder.attachSurface(slot, sid)) {
                    this.displaySurfaceReady[slot] = true;
                    this.client?.sendRequestKeyFrame(slot);
                  }
                }
              })
              .onDestroy(() => {
                const slot = disp.index;
                if (slot >= 0 && slot < MAX_DISPLAY_SLOTS) {
                  this.displaySurfaceReady[slot] = false;
                  h264Decoder.detachSurface(slot);
                }
              })
          }, (disp: RemoteDisplayInfo) => `disp_${disp.index}`)
        }
        .width(this.getDrawWidth())
        .height(this.getDrawHeight())
        .hitTestBehavior(HitTestMode.None)
        .scale({ x: this.screenScale, y: this.screenScale })
        .translate({ x: this.screenOffsetX, y: this.screenOffsetY })

        // Ping-pong double-buffered ROI surfaces at 1:1 on-screen size (outside .scale()):
        // New ROI decodes into the hidden back-buffer while the front-buffer stays visible, then swaps atomically.
        XComponent({
          id: 'h264RoiSurfaceA',
          type: XComponentType.TEXTURE,
          controller: this.h264RoiAXComponentController
        })
          .width(this.getDrawWidth() * this.getRoiDesktopW(this.roiADisplayIndex, this.roiAW) * this.screenScale)
          .height(this.getDrawHeight() * this.getRoiDesktopH(this.roiADisplayIndex, this.roiAH) * this.screenScale)
          .position({
            x: this.screenViewWidth / 2 + this.screenOffsetX
              + (this.getRoiDesktopX(this.roiADisplayIndex, this.roiAX) - 0.5) * this.getDrawWidth() * this.screenScale,
            y: this.screenViewHeight / 2 + this.screenOffsetY
              + (this.getRoiDesktopY(this.roiADisplayIndex, this.roiAY) - 0.5) * this.getDrawHeight() * this.screenScale
          })
          .opacity(this.activeRoiSlot === ROI_SLOT_A ? 1 : 0)
          .zIndex(this.activeRoiSlot === ROI_SLOT_A ? 2 : 1)
          .hitTestBehavior(HitTestMode.None)
          .onLoad(() => {
            const sid = this.h264RoiAXComponentController.getXComponentSurfaceId();
            if (h264Decoder.attachSurface(ROI_SLOT_A, sid)) {
              this.h264RoiASurfaceReady = true;
            }
          })
          .onDestroy(() => {
            this.h264RoiASurfaceReady = false;
            if (this.activeRoiSlot === ROI_SLOT_A) {
              this.activeRoiSlot = 0;
            }
            this.h264RoiGen += 1;
            h264Decoder.detachSurface(ROI_SLOT_A);
          })

        XComponent({
          id: 'h264RoiSurfaceB',
          type: XComponentType.TEXTURE,
          controller: this.h264RoiBXComponentController
        })
          .width(this.getDrawWidth() * this.getRoiDesktopW(this.roiBDisplayIndex, this.roiBW) * this.screenScale)
          .height(this.getDrawHeight() * this.getRoiDesktopH(this.roiBDisplayIndex, this.roiBH) * this.screenScale)
          .position({
            x: this.screenViewWidth / 2 + this.screenOffsetX
              + (this.getRoiDesktopX(this.roiBDisplayIndex, this.roiBX) - 0.5) * this.getDrawWidth() * this.screenScale,
            y: this.screenViewHeight / 2 + this.screenOffsetY
              + (this.getRoiDesktopY(this.roiBDisplayIndex, this.roiBY) - 0.5) * this.getDrawHeight() * this.screenScale
          })
          .opacity(this.activeRoiSlot === ROI_SLOT_B ? 1 : 0)
          .zIndex(this.activeRoiSlot === ROI_SLOT_B ? 2 : 1)
          .hitTestBehavior(HitTestMode.None)
          .onLoad(() => {
            const sid = this.h264RoiBXComponentController.getXComponentSurfaceId();
            if (h264Decoder.attachSurface(ROI_SLOT_B, sid)) {
              this.h264RoiBSurfaceReady = true;
            }
          })
          .onDestroy(() => {
            this.h264RoiBSurfaceReady = false;
            if (this.activeRoiSlot === ROI_SLOT_B) {
              this.activeRoiSlot = 0;
            }
            this.h264RoiGen += 1;
            h264Decoder.detachSurface(ROI_SLOT_B);
          })

        if (!this.h264HasFrame) {
          Column({ space: 8 }) {
            Text('正在等待 Mac mini H.264 硬件画面...')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor('#94A3B8')
            Text('低延迟硬件解码 · 静止零流量')
              .fontSize(12)
              .fontColor('#475569')
          }
          .hitTestBehavior(HitTestMode.None)
        }
      } else {
        Column({ space: 8 }) {
          Text('尚未连接 Mac mini')
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor('#94A3B8')
          Text('支持外接鼠标绝对定位、物理键盘直通与双指局部高清缩放')
            .fontSize(12)
            .fontColor('#475569')
          Button('打开连接面板')
            .height(34)
            .fontSize(13)
            .backgroundColor('#2563EB')
            .fontColor('#FFFFFF')
            .borderRadius(8)
            .margin({ top: 6 })
            .onClick(() => this.togglePopover('connection'))
        }
      }
    }
    .id(SCREEN_CANVAS_ID)
    .focusable(true)
    .focusOnTouch(true)
    .defaultFocus(true)
    .width('100%')
    .layoutWeight(1)
    .backgroundColor(this.isImmersive ? '#000000' : '#020617')
    .border({ width: this.isImmersive ? 0 : 1, color: '#1E293B' })
    .borderRadius(this.isImmersive ? 0 : 12)
    .clip(true)
    .onAreaChange((_oldVal: Area, newVal: Area) => {
      this.screenViewWidth = Number(newVal.width);
      this.screenViewHeight = Number(newVal.height);
      this.clampScreenOffset(this.screenOffsetX, this.screenOffsetY, this.screenScale);
      if (this.screenScale > 1.15) {
        this.scheduleRoiUpdate(220);
      }
    })
    .onKeyPreIme((event: KeyEvent): boolean => this.handleHardwareKeyEvent(event))
    .onKeyEvent((event: KeyEvent) => {
      this.handleHardwareKeyEvent(event);
    })
    .onTouch((event: TouchEvent) => this.handleScreenTouch(event))
    .onMouse((event: MouseEvent) => this.handleScreenMouse(event))
    .onAxisEvent((event: AxisEvent) => this.handleMouseWheel(event))
    .gesture(
      PanGesture({ fingers: 1, direction: PanDirection.All, distance: 1 })
        .onActionStart((event: GestureEvent) => this.handleMouseWheelPanStart(event))
        .onActionUpdate((event: GestureEvent) => this.handleMouseWheelPanUpdate(event))
        .onActionEnd(() => this.handleMouseWheelPanEnd())
        .onActionCancel(() => this.handleMouseWheelPanEnd())
    )
  }

  @Builder
  ScreenModeBody() {
    Column({ space: this.isImmersive ? 0 : 8 }) {
      this.ScreenCanvas()

      if (!this.isImmersive) {
        Row({ space: 8 }) {
          // Left: Instant viewport focus (全览 / 屏1 / 屏2) + zoom reset pill when zoomed
          Row({ space: 4 }) {
            if (this.displays.length > 1) {
              Button('全览')
                .height(30)
                .fontSize(11)
                .backgroundColor(this.focusedDisplayIndex === -1 && this.screenScale <= 1.05 ? '#2563EB' : '#111827')
                .fontColor('#F8FAFC')
                .border({ width: 1, color: this.focusedDisplayIndex === -1 && this.screenScale <= 1.05 ? '#3B82F6' : '#1E293B' })
                .borderRadius(7)
                .padding({ left: 10, right: 10 })
                .onClick(() => this.resetZoom())

              ForEach(this.displays, (disp: RemoteDisplayInfo) => {
                Button(`屏${disp.index + 1}`)
                  .height(30)
                  .fontSize(11)
                  .backgroundColor(this.focusedDisplayIndex === disp.index ? '#2563EB' : '#111827')
                  .fontColor('#F8FAFC')
                  .border({ width: 1, color: this.focusedDisplayIndex === disp.index ? '#3B82F6' : '#1E293B' })
                  .borderRadius(7)
                  .padding({ left: 10, right: 10 })
                  .onClick(() => this.focusDisplay(disp))
              }, (disp: RemoteDisplayInfo) => `bar_${disp.index}`)
            }

            if (this.screenScale > 1.05) {
              Button(`${Math.round(this.screenScale * 100)}% ↺`)
                .height(30)
                .fontSize(11)
                .backgroundColor('#0284C7')
                .fontColor('#F8FAFC')
                .border({ width: 1, color: '#38BDF8' })
                .borderRadius(7)
                .padding({ left: 9, right: 9 })
                .onClick(() => this.resetZoom())
            }
          }

          Blank()

          // Center: ROI status badge
          Row({ space: 6 }) {
            if (this.roiActive) {
              Text('ROI H.264 ●')
                .fontSize(11)
                .fontColor('#4ADE80')
                .padding({ left: 8, right: 8, top: 5, bottom: 5 })
                .backgroundColor('#052E16')
                .border({ width: 1, color: '#166534' })
                .borderRadius(7)
            }
          }

          Blank()

          // Right: Quick actions & text injection
          Row({ space: 6 }) {
            Button('⌨ 文本')
              .height(30)
              .fontSize(11)
              .backgroundColor(this.showFloatingInput ? '#2563EB' : '#111827')
              .fontColor('#E2E8F0')
              .border({ width: 1, color: '#1E293B' })
              .borderRadius(7)
              .padding({ left: 10, right: 10 })
              .onClick(() => {
                this.showFloatingInput = !this.showFloatingInput;
              })

            Button('右键')
              .height(30)
              .fontSize(11)
              .backgroundColor('#111827')
              .fontColor('#CBD5E1')
              .border({ width: 1, color: '#1E293B' })
              .borderRadius(7)
              .padding({ left: 10, right: 10 })
              .onClick(() => this.client?.sendClick('right', 1))

            Button('Esc')
              .height(30)
              .fontSize(11)
              .backgroundColor('#111827')
              .fontColor('#CBD5E1')
              .border({ width: 1, color: '#1E293B' })
              .borderRadius(7)
              .padding({ left: 10, right: 10 })
              .onClick(() => this.client?.sendKey('escape', []))

            Button('Enter')
              .height(30)
              .fontSize(11)
              .backgroundColor('#1E293B')
              .fontColor('#F8FAFC')
              .border({ width: 1, color: '#334155' })
              .borderRadius(7)
              .padding({ left: 10, right: 10 })
              .onClick(() => this.client?.sendKey('enter', []))
          }
        }
        .width('100%')
        .height(34)
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .layoutWeight(1)
    .padding(this.isImmersive ? 0 : { left: 10, right: 10, top: 8, bottom: 8 })
  }

  // ==================== Immersive Floating HUD ====================

  @Builder
  ImmersiveFloatingHud() {
    if (!this.hudExpanded) {
      // Minimal translucent top handle
      Row({ space: 6 }) {
        Circle({ width: 6, height: 6 })
          .fill(this.isConnected ? '#22C55E' : '#F59E0B')
        Row()
          .width(36)
          .height(4)
          .backgroundColor('#CBD5E1')
          .borderRadius(2)
      }
      .padding({ left: 12, right: 12, top: 6, bottom: 8 })
      .backgroundColor('#0F172A66')
      .borderRadius({ bottomLeft: 12, bottomRight: 12 })
      .opacity(0.65)
      .onClick(() => this.showImmersiveHud())
    } else {
      // Expanded translucent glass capsule
      Row({ space: 8 }) {
        Row({ space: 6 }) {
          Circle({ width: 7, height: 7 })
            .fill(this.isConnected ? '#22C55E' : '#F59E0B')
          Text(this.isConnected ? `↓${this.formatBandwidth(this.rxBandwidthBps)}` : this.statusText)
            .fontSize(11)
            .fontColor('#E2E8F0')
        }
        .padding({ left: 6, right: 4 })
        .onClick(() => this.togglePopover('connection'))

        if (this.displays.length > 1) {
          Button('全览')
            .height(26)
            .fontSize(11)
            .backgroundColor(this.focusedDisplayIndex === -1 && this.screenScale <= 1.05 ? '#2563EB' : '#1E293B')
            .fontColor('#F8FAFC')
            .borderRadius(13)
            .padding({ left: 9, right: 9 })
            .onClick(() => {
              this.resetZoom();
              this.scheduleHudAutoHide(3000);
            })

          ForEach(this.displays, (disp: RemoteDisplayInfo) => {
            Button(`屏${disp.index + 1}`)
              .height(26)
              .fontSize(11)
              .backgroundColor(this.focusedDisplayIndex === disp.index ? '#2563EB' : '#1E293B')
              .fontColor('#F8FAFC')
              .borderRadius(13)
              .padding({ left: 9, right: 9 })
              .onClick(() => {
                this.focusDisplay(disp);
                this.scheduleHudAutoHide(3000);
              })
          }, (disp: RemoteDisplayInfo) => `hud_${disp.index}`)
        }

        if (this.screenScale > 1.05) {
          Button(`${Math.round(this.screenScale * 100)}% ↺`)
            .height(26)
            .fontSize(11)
            .backgroundColor('#0284C7')
            .fontColor('#FFFFFF')
            .borderRadius(13)
            .padding({ left: 9, right: 9 })
            .onClick(() => {
              this.resetZoom();
              this.scheduleHudAutoHide(2500);
            })
        }

        Button(this.micLockedOn || this.pttPressed ? '🎤 开' : '🎤')
          .height(26)
          .fontSize(11)
          .backgroundColor(this.micLockedOn || this.pttPressed ? '#15803D' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(13)
          .padding({ left: 9, right: 9 })
          .onClick(() => this.togglePopover('audio'))

        Button(this.downlinkAudioOn ? '🔊' : '🔇')
          .height(26)
          .fontSize(11)
          .backgroundColor(this.downlinkAudioOn ? '#0284C7' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(13)
          .padding({ left: 9, right: 9 })
          .onClick(() => {
            this.toggleDownlinkAudio();
            this.scheduleHudAutoHide(3000);
          })

        Button('⌨')
          .height(26)
          .fontSize(11)
          .backgroundColor(this.showFloatingInput ? '#2563EB' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(13)
          .padding({ left: 9, right: 9 })
          .onClick(() => {
            this.showFloatingInput = !this.showFloatingInput;
            if (this.showFloatingInput) {
              this.clearHudHideTimer();
            } else {
              this.scheduleHudAutoHide(2500);
            }
          })

        Button('⚙')
          .height(26)
          .fontSize(11)
          .backgroundColor(this.activePopover === 'settings' ? '#2563EB' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(13)
          .padding({ left: 9, right: 9 })
          .onClick(() => this.togglePopover('settings'))

        Button('退出全屏')
          .height(26)
          .fontSize(11)
          .fontWeight(FontWeight.Medium)
          .backgroundColor('#334155')
          .fontColor('#F8FAFC')
          .borderRadius(13)
          .padding({ left: 10, right: 10 })
          .onClick(() => this.exitImmersive())
      }
      .height(36)
      .padding({ left: 8, right: 8 })
      .margin({ top: 8 })
      .backgroundColor('#0F172AE6')
      .border({ width: 1, color: '#334155' })
      .borderRadius(18)
      .shadow({ radius: 18, color: '#00000088', offsetX: 0, offsetY: 6 })
      .onMouse((event: MouseEvent) => {
        if (event.action === MouseAction.Move) {
          this.scheduleHudAutoHide(4000);
        }
      })
    }
  }

  // ==================== Floating Text Input (Screen / Immersive) ====================

  @Builder
  FloatingTextInputBar() {
    Row({ space: 8 }) {
      TextInput({ text: this.textInput, placeholder: '输入文字发送到 Mac（支持平板语音输入法）' })
        .layoutWeight(1)
        .height(36)
        .fontSize(13)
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
        .onSubmit(() => this.sendTypedText(true, true))

      Button('发送')
        .height(36)
        .fontSize(12)
        .backgroundColor('#334155')
        .fontColor('#F8FAFC')
        .borderRadius(10)
        .padding({ left: 12, right: 12 })
        .onClick(() => this.sendTypedText(false, true))

      Button('发送 ↵')
        .height(36)
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .backgroundColor('#2563EB')
        .fontColor('#FFFFFF')
        .borderRadius(10)
        .padding({ left: 12, right: 12 })
        .onClick(() => this.sendTypedText(true, true))

      Button('✕')
        .height(36)
        .fontSize(13)
        .backgroundColor('#1E293B')
        .fontColor('#94A3B8')
        .borderRadius(10)
        .padding({ left: 10, right: 10 })
        .onClick(() => {
          this.showFloatingInput = false;
          this.dismissKeyboard();
          if (this.isImmersive) {
            this.scheduleHudAutoHide(2000);
          }
          setTimeout(() => {
            this.focusScreenCanvas();
          }, 50);
        })
    }
    .width('78%')
    .constraintSize({ maxWidth: 660 })
    .padding(8)
    .margin({ bottom: this.isImmersive ? 16 : 48 })
    .backgroundColor('#0F172AF0')
    .border({ width: 1, color: '#334155' })
    .borderRadius(14)
    .shadow({ radius: 20, color: '#00000099', offsetX: 0, offsetY: 6 })
  }

  // ==================== Popover Panels ====================

  @Builder
  ConnectionPopover() {
    Column({ space: 12 }) {
      Row() {
        Row({ space: 8 }) {
          Circle({ width: 9, height: 9 })
            .fill(this.isConnected ? '#22C55E' : '#F59E0B')
          Text('连接与诊断')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor('#F8FAFC')
        }
        Blank()
        Text(`Pad v${APP_VERSION}`)
          .fontSize(11)
          .fontColor('#64748B')
          .margin({ right: 8 })
        Button('✕')
          .height(24)
          .fontSize(11)
          .backgroundColor('#1E293B')
          .fontColor('#94A3B8')
          .borderRadius(6)
          .padding({ left: 7, right: 7 })
          .onClick(() => this.closeOverlays())
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Row({ space: 8 }) {
        TextInput({ text: this.serverAddress, placeholder: 'Mac mini IP:8765' })
          .layoutWeight(1)
          .height(36)
          .fontSize(13)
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

        Button(this.isConnected ? '断开' : '连接')
          .height(36)
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .backgroundColor(this.isConnected ? '#DC2626' : '#2563EB')
          .fontColor('#FFFFFF')
          .borderRadius(8)
          .padding({ left: 14, right: 14 })
          .onClick(() => this.toggleConnect())
      }
      .width('100%')

      Row({ space: 8 }) {
        Text('常用主机')
          .fontSize(12)
          .fontColor('#94A3B8')
        ForEach(QUICK_HOSTS, (item: QuickHostItem) => {
          Button(item.label)
            .height(28)
            .fontSize(12)
            .backgroundColor(this.serverAddress.trim() === item.address ? '#0284C7' : '#1E293B')
            .fontColor('#F8FAFC')
            .borderRadius(7)
            .padding({ left: 12, right: 12 })
            .onClick(() => this.selectQuickHost(item.address))
        }, (item: QuickHostItem) => item.address)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.hostSummary.length > 0) {
        Text(this.hostSummary)
          .fontSize(11)
          .fontColor(this.hasPermissionWarn ? '#FBBF24' : '#94A3B8')
          .width('100%')
          .padding(8)
          .backgroundColor('#0B1120')
          .borderRadius(8)
      }

      Row({ space: 10 }) {
        Text(`↓ ${this.formatBandwidth(this.rxBandwidthBps)}`)
          .fontSize(12)
          .fontColor('#38BDF8')
        Text(`↑ ${this.formatBandwidth(this.txBandwidthBps)}`)
          .fontSize(12)
          .fontColor('#4ADE80')
        Text(`总计 ${this.formatBytes(this.totalTrafficBytes)}`)
          .fontSize(12)
          .fontColor('#CBD5E1')
        Blank()
        if (this.totalTrafficBytes > 0) {
          Button('清零')
            .height(24)
            .fontSize(11)
            .backgroundColor('#1E293B')
            .fontColor('#94A3B8')
            .borderRadius(6)
            .padding({ left: 8, right: 8 })
            .onClick(() => this.client?.resetTrafficStats())
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
    .width(380)
    .padding(14)
    .backgroundColor('#0F172AF2')
    .border({ width: 1, color: '#334155' })
    .borderRadius(14)
    .shadow({ radius: 24, color: '#000000AA', offsetX: 0, offsetY: 8 })
    .margin({ top: this.isImmersive ? 52 : 52, left: 14 })
  }

  @Builder
  AudioPopover() {
    Column({ space: 10 }) {
      Row() {
        Text('语音与音频转发')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor('#F8FAFC')
        Blank()
        Button('✕')
          .height(24)
          .fontSize(11)
          .backgroundColor('#1E293B')
          .fontColor('#94A3B8')
          .borderRadius(6)
          .padding({ left: 7, right: 7 })
          .onClick(() => this.closeOverlays())
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Button(this.pttPressed ? '● 正在转发到 BlackHole...' : '按住说话 (PTT → BlackHole)')
        .width('100%')
        .height(44)
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .backgroundColor(this.pttPressed ? '#16A34A' : '#1E293B')
        .fontColor('#FFFFFF')
        .border({ width: 1, color: this.pttPressed ? '#4ADE80' : '#334155' })
        .borderRadius(10)
        .onTouch((event: TouchEvent) => {
          if (event.type === TouchType.Down) {
            this.pttPressed = true;
            this.setMicActive(true);
          } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
            this.pttPressed = false;
            this.setMicActive(this.micLockedOn);
          }
        })

      Row({ space: 8 }) {
        Button(this.micLockedOn ? '麦克风常开: 开' : '麦克风常开: 关')
          .layoutWeight(1)
          .height(36)
          .fontSize(12)
          .backgroundColor(this.micLockedOn ? '#15803D' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(8)
          .onClick(() => {
            this.toggleMicLock();
          })

        Button(this.downlinkAudioOn ? 'Mac 声音: 开' : 'Mac 声音: 关')
          .layoutWeight(1)
          .height(36)
          .fontSize(12)
          .backgroundColor(this.downlinkAudioOn ? '#0284C7' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(8)
          .onClick(() => {
            this.toggleDownlinkAudio();
          })
      }
      .width('100%')
    }
    .width(300)
    .padding(14)
    .backgroundColor('#0F172AF2')
    .border({ width: 1, color: '#334155' })
    .borderRadius(14)
    .shadow({ radius: 24, color: '#000000AA', offsetX: 0, offsetY: 8 })
    .margin({ top: 52, right: 14 })
  }

  @Builder
  SettingsPopover() {
    Column({ space: 12 }) {
      // Section 1: Stream quality
      Column({ space: 8 }) {
        Row() {
          Text('画质与带宽')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor('#F8FAFC')
          Blank()
          Text(`${this.streamWidth}px · ${this.streamFps}F · ${Math.round(this.streamQuality * 100)}%`)
            .fontSize(11)
            .fontColor('#38BDF8')
            .margin({ right: 8 })
          Button('✕')
            .height(24)
            .fontSize(11)
            .backgroundColor('#1E293B')
            .fontColor('#94A3B8')
            .borderRadius(6)
            .padding({ left: 7, right: 7 })
            .onClick(() => this.closeOverlays())
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Row({ space: 5 }) {
          ForEach(STREAM_PRESETS, (preset: StreamQualityPreset) => {
            Button(preset.label)
              .height(28)
              .fontSize(11)
              .backgroundColor(this.streamMode === preset.id ? '#0284C7' : '#1E293B')
              .fontColor('#F8FAFC')
              .borderRadius(6)
              .padding({ left: 8, right: 8 })
              .onClick(() => this.selectStreamPreset(preset))
          }, (preset: StreamQualityPreset) => preset.id)
        }
        .width('100%')

        Row({ space: 6 }) {
          Text('宽度')
            .fontSize(11)
            .fontColor('#94A3B8')
            .width(30)
          ForEach(STREAM_WIDTH_OPTIONS, (w: number) => {
            Button(`${w}`)
              .height(26)
              .fontSize(11)
              .backgroundColor(this.streamWidth === w ? '#334155' : '#0B1120')
              .fontColor(this.streamWidth === w ? '#38BDF8' : '#CBD5E1')
              .borderRadius(6)
              .padding({ left: 8, right: 8 })
              .onClick(() => this.applyCustomStreamSettings(w, this.streamFps, this.streamQuality))
          }, (w: number) => `w_${w}`)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Row({ space: 6 }) {
          Text('FPS')
            .fontSize(11)
            .fontColor('#94A3B8')
            .width(30)
          ForEach(STREAM_FPS_OPTIONS, (f: number) => {
            Button(`${f}`)
              .height(26)
              .fontSize(11)
              .backgroundColor(this.streamFps === f ? '#334155' : '#0B1120')
              .fontColor(this.streamFps === f ? '#4ADE80' : '#CBD5E1')
              .borderRadius(6)
              .padding({ left: 10, right: 10 })
              .onClick(() => this.applyCustomStreamSettings(this.streamWidth, f, this.streamQuality))
          }, (f: number) => `f_${f}`)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Row({ space: 6 }) {
          Text('质量')
            .fontSize(11)
            .fontColor('#94A3B8')
            .width(30)
          ForEach(STREAM_QUALITY_OPTIONS, (q: number) => {
            Button(`${Math.round(q * 100)}%`)
              .height(26)
              .fontSize(11)
              .backgroundColor(Math.abs(this.streamQuality - q) < 0.03 ? '#334155' : '#0B1120')
              .fontColor(Math.abs(this.streamQuality - q) < 0.03 ? '#FBBF24' : '#CBD5E1')
              .borderRadius(6)
              .padding({ left: 10, right: 10 })
              .onClick(() => this.applyCustomStreamSettings(this.streamWidth, this.streamFps, q))
          }, (q: number) => `q_${q}`)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')

      Divider().color('#1E293B')

      // Section 2: Mouse, Keyboard & Display preferences
      Column({ space: 8 }) {
        Text('外接键鼠与光标')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor('#F8FAFC')
          .width('100%')

        Row({ space: 8 }) {
          Button(this.autoHdEnabled ? '局部高清 ROI: 开' : '局部高清 ROI: 关')
            .layoutWeight(1)
            .height(32)
            .fontSize(11)
            .backgroundColor(this.autoHdEnabled ? '#15803D' : '#1E293B')
            .fontColor('#F8FAFC')
            .borderRadius(8)
            .onClick(() => {
              this.autoHdEnabled = !this.autoHdEnabled;
              this.scheduleRoiUpdate(0);
            })

          Button(this.showRemoteCursor ? '远程光标: 显示' : '远程光标: 隐藏')
            .layoutWeight(1)
            .height(32)
            .fontSize(11)
            .backgroundColor(!this.showRemoteCursor ? '#0284C7' : '#1E293B')
            .fontColor('#F8FAFC')
            .borderRadius(8)
            .onClick(() => {
              this.showRemoteCursor = !this.showRemoteCursor;
              this.syncStreamConfig();
            })
        }
        .width('100%')

        Row({ space: 8 }) {
          Button(this.invertScroll ? '滚轮: 反转' : '滚轮: 默认')
            .layoutWeight(1)
            .height(32)
            .fontSize(11)
            .backgroundColor(this.invertScroll ? '#0284C7' : '#1E293B')
            .fontColor('#F8FAFC')
            .borderRadius(8)
            .onClick(() => {
              this.invertScroll = !this.invertScroll;
            })
          Button(this.swapCtrlCmd ? '键位: Ctrl→⌘' : '键位: 标准 Meta→⌘')
            .layoutWeight(1)
            .height(32)
            .fontSize(11)
            .backgroundColor(this.swapCtrlCmd ? '#0284C7' : '#1E293B')
            .fontColor('#F8FAFC')
            .borderRadius(8)
            .onClick(() => {
              this.swapCtrlCmd = !this.swapCtrlCmd;
            })
        }
        .width('100%')

        Text('提示：全屏下按 Ctrl + Alt + Esc 可快速切换/退出全屏')
          .fontSize(10)
          .fontColor('#64748B')
          .width('100%')
      }
      .width('100%')
    }
    .width(420)
    .padding(14)
    .backgroundColor('#0F172AF2')
    .border({ width: 1, color: '#334155' })
    .borderRadius(14)
    .shadow({ radius: 24, color: '#000000AA', offsetX: 0, offsetY: 8 })
    .margin({ top: 52, right: 14 })
  }

  // ==================== Root Build ====================

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // Main workspace
      Column() {
        if (!this.isImmersive) {
          this.TopNavBar()
        }

        if (this.activeMode === 'remote') {
          this.RemoteModeBody()
        } else {
          this.ScreenModeBody()
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor(this.isImmersive ? '#000000' : '#090D16')

      // Immersive Top Floating HUD
      if (this.isImmersive) {
        Row() {
          this.ImmersiveFloatingHud()
        }
        .width('100%')
        .justifyContent(FlexAlign.Center)
        .hitTestBehavior(HitTestMode.Transparent)
      }

      // Floating Text Input Bar (Screen / Immersive mode)
      if (this.activeMode === 'screen' && this.showFloatingInput) {
        Column() {
          Blank()
          this.FloatingTextInputBar()
        }
        .width('100%')
        .height('100%')
        .alignItems(HorizontalAlign.Center)
        .hitTestBehavior(HitTestMode.Transparent)
      }

      // Active Popover (non-blocking: no full-screen backdrop)
      if (this.activePopover.length > 0) {
        Stack({
          alignContent: this.activePopover === 'connection' ? Alignment.TopStart : Alignment.TopEnd
        }) {
          if (this.activePopover === 'connection') {
            this.ConnectionPopover()
          } else if (this.activePopover === 'audio') {
            this.AudioPopover()
          } else if (this.activePopover === 'settings') {
            this.SettingsPopover()
          }
        }
        .width('100%')
        .height('100%')
        .hitTestBehavior(HitTestMode.Transparent)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.isImmersive ? '#000000' : '#090D16')
    .focusable(true)
    .onKeyEventDispatch((event: KeyEvent): boolean => this.handleHardwareKeyEvent(event))
    .onKeyEvent((event: KeyEvent) => {
      this.handleHardwareKeyEvent(event);
    })
  }
}
