import { common } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { preferences } from '@kit.ArkData';
import { KeyboardAvoidMode, window } from '@kit.ArkUI';
import { inputMethod } from '@kit.IMEKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import h264Decoder from 'libh264decoder.so';
import { AudioBridge } from '../services/AudioBridge';
import { KeyFrameRequester } from '../services/KeyFrameRequester';
import { mapCharToMacKey } from '../services/KeyMapper';
import { PadVoiceController, PadVoiceHost, PadVoiceState } from '../services/PadVoiceController';
import {
  buildProfileHintSummary,
  createDefaultRemoteConfig,
  HUD_CUSTOM_KEY_DEFAULTS,
  normalizeHudCustomKeys,
  normalizeRemoteConfig,
  RemoteControlConfig,
  RemoteControlHost,
  RemoteControlProfile,
  RemoteControlService
} from '../services/RemoteControlService';
import { ReconnectScheduler } from '../services/ReconnectScheduler';
import {
  createInitialRemoteVoiceStatus,
  RemoteVoiceService,
  RemoteVoiceStatus
} from '../services/RemoteVoiceService';
import { ScreenInputController } from '../services/ScreenInputController';
import {
  APP_VERSION,
  parseMajorVersion,
  PROTOCOL_MAJOR,
  RemoteDisplayInfo,
  ServerHelloMessage
} from '../services/Protocol';
import { RemoteClient, TrafficStats } from '../services/RemoteClient';
import {
  DEFAULT_REMOTE_PORT,
  DEFAULT_SSH_PORT,
  SshProfile,
  SshProfileStore
} from '../services/SshProfileStore';
import { sshPublicKeyOf } from '../services/SshKey';
import { SshTunnelService } from '../services/SshTunnelService';

import { AudioSettings } from '../components/AudioSettings';
import {
  BANDWIDTH_BUCKET_SECONDS,
  BANDWIDTH_HISTORY_MAX_POINTS,
  BandwidthSample
} from '../components/BandwidthChart';
import { ConnectionSettings, QUICK_HOSTS, QuickHostItem } from '../components/ConnectionSettings';
import { FloatingHud, PORTRAIT_HUD_RESERVED_WIDTH } from '../components/FloatingHud';
import { InputSettings } from '../components/InputSettings';
import {
  HD_STREAM_PRESET,
  isAdaptivePreset,
  StreamQualityPreset,
  StreamSettings
} from '../components/StreamSettings';
import { VoicePill } from '../components/VoicePill';

interface RoiRect {
  displayIndex: number;
  x: number;
  y: number;
  w: number;
  h: number;
}

interface ConnectionPrefs {
  mode: string;
  address: string;
}

interface StreamPrefs {
  id: string;
  width: number;
  fps: number;
  quality: number;
  adaptive: boolean;
}

/** State the server forgets when a link drops, restored once the session is back. */
interface SessionResume {
  privacyCurtain: boolean;
  downlinkAudio: boolean;
  windowPortrait: boolean | null;
}

interface OperationPrefs {
  showRemoteCursor: boolean;
  invertScroll: boolean;
  swapCtrlCmd: boolean;
  autoHdEnabled: boolean;
}

const MAX_DISPLAY_SLOTS: number = 4;
const ROI_SLOT_A: number = 4;
const ROI_SLOT_B: number = 5;

const SCREEN_CANVAS_ID: string = 'macScreenCanvas';
const LANDSCAPE_TOP_LETTERBOX_RATIO: number = 0.85;
// In portrait mode, allow a slight vertical overscan (~1.2%) into macOS menu bar top edge & bottom Dock padding
// so the remote desktop maximizes usable size while keeping menu bar text and Dock icons intact at logical scale 1.0.
const PORTRAIT_MAX_VERTICAL_OVERSCAN: number = 1.012;
// Allocate ~30% to top menu bar edge (~0.36%) and ~70% to bottom Dock padding (~0.84%).
const PORTRAIT_OVERSCAN_TOP_SHARE: number = 0.30;
const APP_PREFERENCES_NAME: string = 'macmini_app_settings';
const AUTO_PRIVACY_CURTAIN_KEY: string = 'auto_privacy_curtain_on_connect';
const AUTO_DISPLAY_PROFILE_KEY: string = 'auto_display_profile_on_connect';
const UNLOCK_PASSWORD_KEY: string = 'lock_screen_unlock_password';
const REMOTE_CONTROL_CONFIG_KEY: string = 'remote_control_config_v1';
const REMOTE_VOICE_ENABLED_KEY: string = 'remote_voice_enabled_v1';
const REMOTE_VOICE_GAIN_DB_KEY: string = 'remote_voice_gain_db_v1';
const OPERATION_PREFS_KEY: string = 'operation_prefs_v1';
const STREAM_PREFS_KEY: string = 'stream_prefs_v1';
const CONNECTION_PREFS_KEY: string = 'connection_prefs_v1';
const RESUME_PROBE_TIMEOUT_MS: number = 3000;
const HUD_CUSTOM_KEYS_KEY: string = 'hud_custom_keys_v1';
const HUD_POSITION_KEY_PREFIX: string = 'hud_position_v1_';
const TOUCH_CUE_SIZE: number = 64;

@Entry
@Component
struct Index {
  // Connection states
  @State serverAddress: string = QUICK_HOSTS[0].address;
  @State connectionMode: string = 'direct'; // 'direct' | 'ssh'
  @State sshHost: string = '';
  @State sshPortText: string = `${DEFAULT_SSH_PORT}`;
  @State sshUsername: string = '';
  @State sshPrivateKey: string = '';
  @State sshPassphrase: string = '';
  @State sshRemotePortText: string = `${DEFAULT_REMOTE_PORT}`;
  @State sshHostFingerprint: string = '';
  @State sshRequestsAuthorization: boolean = false;
  @State sshErrorText: string = '';
  // The link is up right now
  @State isConnected: boolean = false;
  // The user wants a session: connecting, connected, or retrying after a drop
  @State sessionWanted: boolean = false;
  // A session was established and its canvas (with the last frame) stays on screen until the session ends
  @State sessionActive: boolean = false;
  @State reconnectAttempt: number = 0;
  @State statusText: string = '未连接';
  @State hostName: string = 'Mac mini';
  @State hostSummary: string = '';
  @State hasPermissionWarn: boolean = false;

  // Navigation & overlay states
  // Active popover: '' | 'connection' | 'settings' | 'input' | 'audio'
  @State activePopover: string = '';

  // Voice & Audio states
  @State micLockedOn: boolean = false;
  @State pttPressed: boolean = false;
  @State downlinkAudioOn: boolean = false;
  @State privacyCurtainOn: boolean = false;
  @State autoPrivacyCurtainOnConnect: boolean = true;
  @State autoDisplayProfileOnConnect: boolean = true;
  @State activeDisplayProfile: string = 'remote_mirrored_720p_portrait';

  // Screen mirroring states (multi-display unified canvas + ping-pong double-buffered ROI)
  @State @Watch('onOperationPrefChanged') autoHdEnabled: boolean = true;
  @State roiActive: boolean = false;
  @State h264HasFrame: boolean = false;
  @State displayTransitioning: boolean = false;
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
  private initialDesktopPending: boolean = false;
  @State screenViewHeight: number = 1;
  @State desktopX: number = 0;
  @State desktopY: number = 0;
  @State desktopWidth: number = 1920;
  @State desktopHeight: number = 1080;
  @State displays: RemoteDisplayInfo[] = [];
  @State screenScale: number = 1.0;
  @State screenOffsetX: number = 0;
  @State screenOffsetY: number = 0;
  @State portraitCutoutSide: string = 'right'; // 'right' | 'left'

  // Input & cursor preferences
  @State @Watch('onOperationPrefChanged') showRemoteCursor: boolean = false;
  @State @Watch('onOperationPrefChanged') invertScroll: boolean = false;
  @State @Watch('onOperationPrefChanged') swapCtrlCmd: boolean = false;
  @State hudCustomKeys: string[] = HUD_CUSTOM_KEY_DEFAULTS;
  private operationPrefsLoaded: boolean = false;
  // Ring shown under the finger once a long press is armed (release = right click, move = drag)
  @State touchCueVisible: boolean = false;
  @State touchCueX: number = 0;
  @State touchCueY: number = 0;
  @State unlockPassword: string = '';
  @State unlockingScreen: boolean = false;
  private unlockToken: number = 0;

  // Remote control (pure short-press profiles + BLE ATVV voice -> Fn)
  @State remoteConfig: RemoteControlConfig = createDefaultRemoteConfig();
  @State remoteLearnedDeviceId: number = -1;
  @State remoteHudVisible: boolean = false;
  @State remoteHudTitle: string = '';
  @State remoteHudHint: string = '';
  private remoteHudTimer: number = -1;
  @State remoteVoiceEnabled: boolean = true;
  @State remoteVoiceGainDb: number = 6;
  @State remoteVoiceStatus: RemoteVoiceStatus = createInitialRemoteVoiceStatus();
  private remoteVoiceFnHeld: boolean = false;

  // On-screen voice key (Fn + pad microphone)
  @State padVoiceState: PadVoiceState = 'idle';
  @State padVoiceLevel: number = 0;
  @State padVoiceSeconds: number = 0;
  private padVoiceStartMs: number = 0;
  private padVoice: PadVoiceController = this.createPadVoice();

  // Pad-controlled stream quality & bandwidth states (default to office LAN HD preset)
  @State streamMode: string = HD_STREAM_PRESET.id;
  @State streamWidth: number = HD_STREAM_PRESET.width;
  @State streamFps: number = HD_STREAM_PRESET.fps;
  @State streamQuality: number = HD_STREAM_PRESET.quality;
  @State streamAdaptive: boolean = true;

  // Text input states
  @State keyboardFocused: boolean = false;

  // Traffic stats
  @State rxBandwidthBps: number = 0;
  @State txBandwidthBps: number = 0;
  @State totalTrafficBytes: number = 0;
  @State bandwidthHistory: BandwidthSample[] = [];
  @State bandwidthHistoryVersion: number = 0;
  private bwBucketRxSum: number = 0;
  private bwBucketRxPeak: number = 0;
  private bwBucketTxSum: number = 0;
  private bwBucketTicks: number = 0;
  private bwBucketActive: boolean = false;

  client: RemoteClient | null = null;
  private sshTunnel: SshTunnelService | null = null;
  private sshProfileStore: SshProfileStore | null = null;
  private appPrefsStore: preferences.Preferences | null = null;
  private hasAppliedAutoPrivacyCurtainForSession: boolean = false;
  private hasAppliedAutoDisplayProfileForSession: boolean = false;
  private activeViaSsh: boolean = false;
  // Auto-started sessions keep retrying even before the first success (e.g. network not up yet at launch)
  private autoStarted: boolean = false;
  private inForeground: boolean = true;
  private sessionResume: SessionResume | null = null;
  private reconnect: ReconnectScheduler = new ReconnectScheduler(() => this.openLink());
  private keyFrames: KeyFrameRequester = new KeyFrameRequester((displayIndex: number) => {
    this.client?.sendRequestKeyFrame(displayIndex);
  });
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
  private displaySurfaceIds: string[] = ['', '', '', ''];
  private h264RoiASurfaceReady: boolean = false;
  private h264RoiBSurfaceReady: boolean = false;
  private h264RoiGen: number = 0;
  private baseFrameGen: number = 0;
  private awaitingProfileAck: boolean = false;
  private displayTransitionTimer: number = -1;
  private pendingRoiSlot: number = 0;
  private lastRequestedRoi: RoiRect | null = null;
  private roiDebounceTimer: number = -1;
  private cursorWindow: window.Window | null = null;
  private lastWindowPortrait: boolean | null = null;
  private input: ScreenInputController = new ScreenInputController(this);
  private remoteControl: RemoteControlService | null = null;
  private remoteVoice: RemoteVoiceService | null = null;

  private initRemoteControl(): void {
    const host: RemoteControlHost = {
      isConnected: (): boolean => this.isConnected,
      sendKey: (code: string, modifiers: string[]): void => {
        this.client?.sendKey(code, modifiers);
      },
      sendScroll: (dx: number, dy: number): void => {
        this.client?.sendScroll(dx, dy);
      },
      togglePrivacyCurtain: (): void => {
        this.togglePrivacyCurtain();
      },
      lockRemoteScreen: (): void => {
        this.lockRemoteScreen();
      },
      togglePortraitResolution: (): void => {
        this.togglePortraitResolution();
      },
      onProfileChanged: (profile: RemoteControlProfile, showHud: boolean): void => {
        if (this.remoteControl !== null) {
          this.remoteConfig = this.remoteControl.getConfig();
          this.persistRemoteConfig(this.remoteConfig);
        }
        if (showHud) {
          this.showRemoteModeHud(profile);
        }
      },
      onRemoteDeviceLearned: (deviceId: number): void => {
        this.remoteLearnedDeviceId = deviceId;
      }
    };
    this.remoteControl = new RemoteControlService(host);
  }

  private initRemoteVoice(): void {
    this.remoteVoice = new RemoteVoiceService({
      onStatusChange: (status: RemoteVoiceStatus) => {
        this.remoteVoiceStatus = status;
      },
      onVoiceStart: () => {
        if (!this.isConnected) {
          return;
        }
        this.padVoice.abort();
        this.remoteVoiceFnHeld = true;
        this.client?.sendKeyEvent('fn', true);
      },
      onAudioPacket: (adpcmPayload: ArrayBuffer) => {
        if (!this.isConnected) {
          return;
        }
        this.client?.sendUplinkAudio(adpcmPayload);
      },
      onVoiceStop: () => {
        if (this.remoteVoiceFnHeld) {
          this.remoteVoiceFnHeld = false;
          if (this.isConnected) {
            this.client?.sendKeyEvent('fn', false);
          }
        }
      },
    });
  }

  aboutToAppear(): void {
    try {
      this.cursorWindow = this.getAbilityContext().windowStage.getMainWindowSync();
      this.cursorWindow.on('windowEvent', this.onCursorWindowEvent);
      this.cursorWindow.on('windowSizeChange', this.onWindowSizeChange);
      this.cursorWindow.on('avoidAreaChange', this.onAvoidAreaChange);
      const initRect = this.getWindowRect();
      if (initRect && initRect.width > 0 && initRect.height > 0) {
        this.lastWindowPortrait = initRect.height > initRect.width;
      }
      this.refreshPortraitCutoutSide();
    } catch (_e) {
      hilog.warn(0x0001, 'MouseInput', 'Failed to observe window focus');
    }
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
        if (this.displayTransitioning && !this.awaitingProfileAck && generation === this.baseFrameGen) {
          this.finishDisplayTransition();
        }
      } else if (slot === ROI_SLOT_A || slot === ROI_SLOT_B) {
        if (slot === this.pendingRoiSlot && generation === this.h264RoiGen
          && this.roiActive && this.screenScale > 1.05) {
          // Atomic ping-pong swap: back-buffer is already rendered, promote it without hiding front-buffer first
          this.activeRoiSlot = slot;
        }
      }
    });
    h264Decoder.setKeyFrameNeededCallback((slot: number) => {
      if (slot >= 0 && slot < MAX_DISPLAY_SLOTS) {
        this.keyFrames.request(slot);
      } else if (this.roiActive && (slot === this.activeRoiSlot || slot === this.pendingRoiSlot)) {
        this.keyFrames.request(slot === ROI_SLOT_A ? this.roiADisplayIndex : this.roiBDisplayIndex);
      }
    });
    this.initRemoteControl();
    this.initRemoteVoice();
    this.loadAppPreferences();
    this.loadOperationPrefs();
    this.remoteVoice?.setGainDb(this.remoteVoiceGainDb);
    this.remoteVoice?.setEnabled(this.remoteVoiceEnabled, this.getAbilityContext());
    this.sshProfileStore = new SshProfileStore(this.getAbilityContext());
    this.sshProfileStore.load().then((profile: SshProfile) => {
      this.sshHost = profile.host;
      this.sshPortText = `${profile.port}`;
      this.sshUsername = profile.username;
      this.sshPrivateKey = profile.privateKey;
      this.sshPassphrase = profile.passphrase;
      this.sshRemotePortText = `${profile.remotePort}`;
      this.sshHostFingerprint = profile.hostFingerprint;
      this.sshRequestsAuthorization = profile.requestsAuthorization;
      this.autoConnectSsh();
    });
    this.sshTunnel = new SshTunnelService({
      onReady: (localPort: number) => {
        if (!this.activeViaSsh) {
          return;
        }
        this.statusText = 'SSH 隧道就绪，连接服务...';
        this.client?.connect(`127.0.0.1:${localPort}`);
      },
      onHostFingerprint: (fingerprint: string) => {
        if (this.sshHostFingerprint.trim().length === 0 && fingerprint.length > 0) {
          this.sshHostFingerprint = fingerprint;
          this.persistSshProfile();
        }
      },
      onError: (message: string) => {
        this.sshErrorText = message;
      },
      onDisconnected: (reason: string, permanent: boolean) => {
        if (!this.activeViaSsh) {
          return;
        }
        this.sshErrorText = reason;
        this.handleLinkLost(reason, permanent);
      }
    });
    this.client = new RemoteClient({
      onConnected: () => {
        if (!this.sessionActive) {
          this.initialDesktopPending = true;
          this.hasAppliedAutoPrivacyCurtainForSession = false;
          this.hasAppliedAutoDisplayProfileForSession = false;
        }
        this.isConnected = true;
        this.sessionActive = true;
        this.reconnect.linkUp();
        this.reconnectAttempt = 0;
        this.keyFrames.reset();
        this.setKeepScreenOn(true);
        this.sshErrorText = '';
        this.statusText = this.activeViaSsh ? '已连接 (SSH)' : '已连接';
        if (this.activePopover === 'connection') {
          this.closeOverlays();
        }
        this.syncStreamConfig();
        if (this.activeViaSsh) {
          // The login just worked, so there is nothing left to ask for.
          this.finishKeyAuthorization();
        } else {
          this.offerSshKey();
        }
      },
      onAuthorizeKeyState: (publicKey: string, state: string, message: string) => {
        if (publicKey !== sshPublicKeyOf(this.sshPrivateKey)) {
          return;
        }
        if (state === 'authorized' || state === 'rejected') {
          this.finishKeyAuthorization();
        }
        this.showToast(message);
      },
      onDisconnected: (reason: string) => {
        this.handleLinkLost(reason, false);
      },
      onPrivacyCurtainChange: (enabled: boolean, verified: boolean) => {
        this.privacyCurtainOn = enabled && verified;
      },
      onDisplayProfileState: (ok: boolean, message: string) => {
        if (!ok) {
          this.finishDisplayTransition();
          if (message.length > 0) {
            this.statusText = message;
          }
        } else if (this.awaitingProfileAck) {
          this.awaitingProfileAck = false;
          this.baseFrameGen += 1;
        }
      },
      onHello: (info: ServerHelloMessage) => {
        const serverVer = info.serverVersion ?? '1.0.0';
        const serverMajor = parseMajorVersion(serverVer, info.protocolMajor);
        if (serverMajor !== PROTOCOL_MAJOR) {
          this.disconnectAll(`版本不兼容：Pad v${APP_VERSION} ↔ Server v${serverVer}`);
          return;
        }
        this.hostName = info.host ?? 'Mac mini';
        const resume = this.sessionResume;
        this.sessionResume = null;
        const serverCurtainVerified = info.privacyCurtain === true && info.privacyCurtainVerified === true;
        const isSshSession = this.connectionMode === 'ssh' || info.isSSHConnection === true;
        this.privacyCurtainOn = serverCurtainVerified;
        if (isSshSession && this.autoPrivacyCurtainOnConnect && !this.hasAppliedAutoPrivacyCurtainForSession) {
          this.hasAppliedAutoPrivacyCurtainForSession = true;
          if (!serverCurtainVerified) {
            this.client?.sendSetPrivacyCurtain(true);
          }
        } else if (resume !== null && resume.privacyCurtain) {
          if (!serverCurtainVerified) {
            this.client?.sendSetPrivacyCurtain(true);
          }
        }
        if (this.autoDisplayProfileOnConnect && !this.hasAppliedAutoDisplayProfileForSession) {
          this.hasAppliedAutoDisplayProfileForSession = true;
          const targetProfile = this.preferredDisplayProfileForViewport();
          this.activeDisplayProfile = targetProfile;
          this.beginDisplayTransition(true, 2500);
          this.client?.sendApplyDisplayProfile(targetProfile);
        }
        const bh = info.blackholeFound ? (info.blackholeName ?? 'BlackHole 2ch') : '未检测到 BlackHole';
        const prevDisplayCount = this.displays.length;
        const prevDesktopW = this.desktopWidth;
        const prevDesktopH = this.desktopHeight;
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
        this.activeDisplayProfile = this.displays.length <= 1
          ? (this.desktopWidth >= this.desktopHeight
            ? 'remote_mirrored_720p'
            : (this.desktopWidth >= 1000 ? 'remote_mirrored_1080p_portrait' : 'remote_mirrored_720p_portrait'))
          : 'local_dual_portrait';
        if (this.initialDesktopPending || prevDisplayCount !== this.displays.length
          || prevDesktopW !== this.desktopWidth
          || prevDesktopH !== this.desktopHeight) {
          const geometryChanged = !this.initialDesktopPending
            && (prevDisplayCount !== this.displays.length
              || prevDesktopW !== this.desktopWidth
              || prevDesktopH !== this.desktopHeight);
          if (geometryChanged) {
            if (!this.displayTransitioning) {
              this.beginDisplayTransition(false, 1500);
            } else if (!this.awaitingProfileAck) {
              this.baseFrameGen += 1;
            }
          }
          this.input.stopPanInertia();
          this.disableRoiOverlay();
          this.screenScale = 1.0;
          this.clampScreenOffset(
            this.defaultScreenOffsetX(this.screenScale),
            this.defaultScreenOffsetY(this.screenScale),
            this.screenScale
          );
          this.initialDesktopPending = false;
          if (!this.awaitingProfileAck) {
            for (let i = 0; i < this.displays.length; i++) {
              const slot = this.displays[i].index;
              if (slot >= 0 && slot < MAX_DISPLAY_SLOTS && this.displaySurfaceReady[slot]) {
                this.client?.sendRequestKeyFrame(slot);
              }
            }
          }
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
        this.syncStreamConfig();
        if (resume !== null) {
          this.restoreSession(resume);
        }
      },
      onVersionMismatch: (message: string) => {
        this.disconnectAll(message);
      },
      onSessionReplaced: (message: string) => {
        this.disconnectAll(message);
      },
      onDownlinkAudioAdpcm: (adpcm: ArrayBuffer) => {
        this.audioBridge.enqueueDownlinkAdpcm(adpcm);
      },
      onScreenH264Frame: (displayIndex: number, annexB: ArrayBuffer, isKeyFrame: boolean, width: number, height: number) => {
        if (displayIndex < 0 || displayIndex >= MAX_DISPLAY_SLOTS || !this.displaySurfaceReady[displayIndex]) {
          return;
        }
        if (this.displayTransitioning) {
          // Drop stale pre-switch frames while waiting for server profile ack or mismatched orientation frames
          if (this.awaitingProfileAck) {
            return;
          }
          const targetDisp = this.getDisplayByIndex(displayIndex);
          if ((targetDisp.width >= targetDisp.height) !== (width >= height)) {
            return;
          }
        }
        const gen = this.baseFrameGen;
        const decoded: boolean = Boolean(h264Decoder.decodeFrame(displayIndex, annexB, isKeyFrame, width, height, gen));
        if (decoded) {
          if (isKeyFrame) {
            this.keyFrames.satisfied(displayIndex);
          }
          if (!this.roiActive && this.activeRoiSlot !== 0) {
            this.activeRoiSlot = 0;
          }
          if (!this.h264HasFrame) {
            this.h264HasFrame = true;
          }
        } else {
          // Waiting for an IDR keyframe to initialize/recover the hardware decoder
          this.keyFrames.request(displayIndex);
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
        if (!this.roiActive || this.screenScale <= 1.05) {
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
            this.keyFrames.request(displayIndex);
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
        }
        const decodeSlot = rectChanged ? this.pendingRoiSlot : curSlot;
        const decoded: boolean = Boolean(
          h264Decoder.decodeFrame(decodeSlot, annexB, isKeyFrame, width, height, this.h264RoiGen));
        if (!decoded) {
          this.keyFrames.request(displayIndex);
        } else if (isKeyFrame) {
          this.keyFrames.satisfied(displayIndex);
        }
      },
      onTrafficStats: (stats: TrafficStats) => {
        this.rxBandwidthBps = stats.rxBytesPerSec;
        this.txBandwidthBps = stats.txBytesPerSec;
        this.totalTrafficBytes = stats.totalBytes;
        this.recordBandwidthSample(stats.rxBytesPerSec, stats.txBytesPerSec);
      }
    });
  }

  onBackPress(): boolean {
    if (this.activePopover.length > 0) {
      this.closeOverlays();
      return true;
    }
    return this.remoteControl !== null ? this.remoteControl.handleBackPress() : false;
  }

  onPageShow(): void {
    this.inForeground = true;
    this.reconnect.retryNow();
    if (this.isConnected) {
      this.syncStreamConfig();
      this.client?.probe(RESUME_PROBE_TIMEOUT_MS);
    }
    this.remoteVoice?.resume(this.getAbilityContext());
  }

  onPageHide(): void {
    this.remoteVoice?.pause();
    this.releaseHeldInputs();
    this.inForeground = false;
    this.syncStreamConfig();
    this.remoteControl?.clearHeldState();
  }

  aboutToDisappear(): void {
    this.cursorWindow?.off('windowEvent', this.onCursorWindowEvent);
    this.cursorWindow?.off('windowSizeChange', this.onWindowSizeChange);
    this.cursorWindow?.off('avoidAreaChange', this.onAvoidAreaChange);
    this.cursorWindow = null;
    this.remoteVoice?.dispose();
    this.remoteVoice = null;
    this.remoteVoiceFnHeld = false;
    this.releaseHeldInputs();
    this.input.clearLongPressTimer();
    this.remoteControl?.clearHeldState();
    this.clearRemoteHudTimer();
    this.unlockToken += 1;
    this.unlockingScreen = false;
    this.clearRoiDebounce();
    this.finishDisplayTransition();
    this.stopAllAudio();
    this.activeViaSsh = false;
    this.sessionWanted = false;
    this.reconnect.reset();
    this.keyFrames.reset();
    this.setKeepScreenOn(false);
    this.client?.disconnect();
    this.sshTunnel?.dispose();
    h264Decoder.release();
    for (let i = 0; i < MAX_DISPLAY_SLOTS; i++) {
      this.displaySurfaceReady[i] = false;
      this.displaySurfaceIds[i] = '';
    }
    this.h264RoiASurfaceReady = false;
    this.h264RoiBSurfaceReady = false;
    this.h264HasFrame = false;
    this.activeRoiSlot = 0;
    this.pendingRoiSlot = 0;
    this.h264RoiGen += 1;
  }

  private onCursorWindowEvent = (type: window.WindowEventType): void => {
    if (type === window.WindowEventType.WINDOW_INACTIVE) {
      this.releaseHeldInputs();
    }
  };

  private onWindowSizeChange = (size: window.Size): void => {
    if (size.width > 0 && size.height > 0) {
      this.handleWindowOrientationUpdate(size.height > size.width);
    }
  };

  private handleWindowOrientationUpdate(windowPortrait: boolean): void {
    const prev = this.lastWindowPortrait;
    this.lastWindowPortrait = windowPortrait;
    if (prev === null || prev === windowPortrait) {
      return;
    }
    this.refreshPortraitCutoutSide();
    if (!this.isConnected) {
      return;
    }
    const targetProfile = this.displayProfileForOrientation(windowPortrait);
    hilog.info(0x0001, 'DisplayProfile', 'Pad rotated -> portrait=%{public}s, applying %{public}s',
      `${windowPortrait}`, targetProfile);
    this.applyDisplayProfile(targetProfile);
  }

  private displayProfileForOrientation(portrait: boolean): string {
    return portrait ? 'remote_mirrored_720p_portrait' : 'remote_mirrored_720p';
  }

  private onAvoidAreaChange = (data: window.AvoidAreaOptions): void => {
    if (data.type !== window.AvoidAreaType.TYPE_CUTOUT) {
      return;
    }
    const nextSide = this.resolvePortraitCutoutSide(data.area);
    if (nextSide !== this.portraitCutoutSide) {
      this.portraitCutoutSide = nextSide;
      if (this.isPortraitViewport()) {
        this.clampScreenOffset(
          this.screenScale <= 1.01 ? this.defaultScreenOffsetX(this.screenScale) : this.screenOffsetX,
          this.screenOffsetY,
          this.screenScale
        );
      }
    }
  };

  private refreshPortraitCutoutSide(): void {
    if (this.cursorWindow === null) {
      return;
    }
    try {
      const area = this.cursorWindow.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
      this.portraitCutoutSide = this.resolvePortraitCutoutSide(area);
    } catch (_e) {
      // Fallback to default right-side camera assumption.
    }
  }

  private resolvePortraitCutoutSide(area: window.AvoidArea): string {
    const leftW = area.leftRect ? area.leftRect.width : 0;
    const rightW = area.rightRect ? area.rightRect.width : 0;
    if (leftW > 0 && rightW === 0) {
      return 'left';
    }
    if (rightW > 0 && leftW === 0) {
      return 'right';
    }
    if (leftW > 0 && rightW > 0) {
      return leftW > rightW ? 'left' : 'right';
    }
    const rect = this.getWindowRect();
    const winW = rect && rect.width > 0 ? rect.width : this.screenViewWidth;
    if (winW > 0) {
      const topRect = area.topRect;
      if (topRect && topRect.width > 0) {
        const centerX = topRect.left + topRect.width / 2;
        if (centerX < winW * 0.45) {
          return 'left';
        }
        if (centerX > winW * 0.55) {
          return 'right';
        }
      }
      const bottomRect = area.bottomRect;
      if (bottomRect && bottomRect.width > 0) {
        const centerX = bottomRect.left + bottomRect.width / 2;
        if (centerX < winW * 0.45) {
          return 'left';
        }
        if (centerX > winW * 0.55) {
          return 'right';
        }
      }
    }
    // Default: assume camera is on the right side in upright portrait (shift screen slightly left).
    return 'right';
  }

  private getWindowRect(): window.Rect | undefined {
    try {
      return this.cursorWindow?.getWindowProperties().windowRect;
    } catch (_e) {
      return undefined;
    }
  }

  private isPortraitWindow(): boolean {
    const rect = this.getWindowRect();
    if (rect && rect.width > 0 && rect.height > 0) {
      return rect.height > rect.width;
    }
    return this.screenViewHeight > this.screenViewWidth;
  }

  private preferredDisplayProfileForViewport(): string {
    return 'remote_mirrored_720p_portrait';
  }

  focusScreenCanvas(): void {
    if (this.activePopover.length > 0 || this.keyboardFocused) {
      return;
    }
    try {
      this.getUIContext().getFocusController().requestFocus(SCREEN_CANVAS_ID);
    } catch (_e) {
      // ignore
    }
  }

  private togglePopover(name: string): void {
    if (this.activePopover === name) {
      this.closeOverlays();
      return;
    }
    if (name !== 'connection' && name !== 'input') {
      this.dismissKeyboard();
    }
    this.activePopover = name;
  }

  private closeOverlays(): void {
    this.dismissKeyboard();
    this.activePopover = '';
    setTimeout(() => {
      this.focusScreenCanvas();
    }, 40);
  }

  private formatBandwidth(bytesPerSec: number): string {
    if (bytesPerSec < 1024 * 1024) {
      return `${Math.round(bytesPerSec / 1024)}K/s`;
    }
    return `${(bytesPerSec / (1024 * 1024)).toFixed(1)}M/s`;
  }

  private getAbilityContext(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  dismissKeyboard(): void {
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

  private parsePortInput(raw: string, fallback: number): number {
    const parsed = Number.parseInt(raw.trim(), 10);
    if (!Number.isFinite(parsed) || parsed < 1 || parsed > 65535) {
      return fallback;
    }
    return parsed;
  }

  private buildSshProfile(): SshProfile {
    return {
      host: this.sshHost.trim(),
      port: this.parsePortInput(this.sshPortText, DEFAULT_SSH_PORT),
      username: this.sshUsername.trim(),
      privateKey: this.sshPrivateKey,
      passphrase: this.sshPassphrase,
      remotePort: this.parsePortInput(this.sshRemotePortText, DEFAULT_REMOTE_PORT),
      hostFingerprint: this.sshHostFingerprint.trim(),
      requestsAuthorization: this.sshRequestsAuthorization
    };
  }

  private persistSshProfile(): void {
    this.sshProfileStore?.save(this.buildSshProfile());
  }

  /** Offers the SSH public key to a Mac reached directly; the user approves it there. */
  private offerSshKey(): void {
    const publicKey = this.sshRequestsAuthorization ? sshPublicKeyOf(this.sshPrivateKey) : '';
    if (publicKey.length > 0) {
      this.client?.sendAuthorizeKey(publicKey, deviceInfo.marketName);
    }
  }

  private finishKeyAuthorization(): void {
    if (this.sshRequestsAuthorization) {
      this.sshRequestsAuthorization = false;
      this.persistSshProfile();
    }
  }

  private requestKeyAuthorization(): void {
    this.sshRequestsAuthorization = true;
    this.persistSshProfile();
    if (this.isConnected && !this.activeViaSsh) {
      this.offerSshKey();
    } else {
      this.showToast('下次直连 Mac 时会请求授权');
    }
  }

  /** Ends the session for good: user action, or a failure that retrying cannot fix. */
  private disconnectAll(statusLabel: string): void {
    this.remoteVoiceFnHeld = false;
    this.releaseHeldInputs();
    this.closeLink();
    this.sessionWanted = false;
    this.sessionActive = false;
    this.autoStarted = false;
    this.activeViaSsh = false;
    this.sessionResume = null;
    this.reconnect.reset();
    this.reconnectAttempt = 0;
    this.statusText = statusLabel;
    this.hostSummary = '';
    this.hasPermissionWarn = false;
    this.h264HasFrame = false;
    this.privacyCurtainOn = false;
    this.hasAppliedAutoPrivacyCurtainForSession = false;
    this.hasAppliedAutoDisplayProfileForSession = false;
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
    this.resetZoom();
  }

  /** Tears down the transport and everything that only makes sense while it is up. */
  private closeLink(): void {
    this.isConnected = false;
    this.client?.disconnect();
    if (this.activeViaSsh) {
      this.sshTunnel?.stop();
    }
    this.keyFrames.reset();
    this.setKeepScreenOn(false);
    this.finishDisplayTransition();
    this.input.clearLongPressTimer();
    this.input.clearHeldInputState();
    this.unlockToken += 1;
    this.unlockingScreen = false;
    this.clearRoiDebounce();
    this.stopAllAudio();
  }

  private handleLinkLost(reason: string, permanent: boolean): void {
    if (!this.sessionWanted) {
      return;
    }
    if (permanent || !(this.sessionActive || this.autoStarted)) {
      this.disconnectAll(reason);
      return;
    }
    if (this.isConnected && this.sessionResume === null) {
      this.sessionResume = {
        privacyCurtain: this.privacyCurtainOn,
        downlinkAudio: this.downlinkAudioOn,
        windowPortrait: this.lastWindowPortrait
      };
    }
    hilog.info(0x0001, 'Index', 'Link lost: %{public}s', reason);
    // The canvas keeps showing the last frame (including the ROI overlay, whose base layer is stale).
    this.closeLink();
    this.statusText = `重连中 · ${reason}`;
    this.reconnect.schedule();
    this.reconnectAttempt = this.reconnect.getAttempt();
  }

  private startSession(viaSsh: boolean, auto: boolean): void {
    this.activeViaSsh = viaSsh;
    this.autoStarted = auto;
    this.sessionWanted = true;
    const prefs: ConnectionPrefs = { mode: viaSsh ? 'ssh' : 'direct', address: this.serverAddress.trim() };
    this.savePref(CONNECTION_PREFS_KEY, JSON.stringify(prefs));
    this.openLink();
  }

  private openLink(): void {
    if (!this.sessionWanted) {
      return;
    }
    this.reconnectAttempt = this.reconnect.getAttempt();
    if (this.activeViaSsh) {
      this.statusText = '建立 SSH 隧道...';
      this.sshTunnel?.start(this.buildSshProfile());
    } else {
      this.statusText = '连接中...';
      this.client?.connect(this.serverAddress);
    }
  }

  private restoreSession(resume: SessionResume): void {
    if (this.lastWindowPortrait !== null && resume.windowPortrait !== null
      && this.lastWindowPortrait !== resume.windowPortrait) {
      this.applyDisplayProfile(this.displayProfileForOrientation(this.lastWindowPortrait));
    }
    if (resume.downlinkAudio && !this.downlinkAudioOn) {
      this.toggleDownlinkAudio();
    }
    this.lastRequestedRoi = null;
    this.scheduleRoiUpdate(0);
  }

  private setKeepScreenOn(on: boolean): void {
    this.cursorWindow?.setWindowKeepScreenOn(on).catch(() => {
      hilog.warn(0x0001, 'Index', 'Failed to change keep-screen-on');
    });
  }

  private autoConnectSsh(): void {
    if (this.connectionMode !== 'ssh' || this.sessionWanted) {
      return;
    }
    const profile = this.buildSshProfile();
    if (profile.host.length > 0 && profile.username.length > 0 && profile.privateKey.trim().length > 0) {
      this.connectViaSsh(true);
    }
  }

  private connectViaSsh(auto: boolean = false): void {
    const profile = this.buildSshProfile();
    if (profile.host.length === 0) {
      this.sshErrorText = '请输入外网 IP 或域名';
      this.statusText = this.sshErrorText;
      return;
    }
    if (profile.username.length === 0) {
      this.sshErrorText = '请输入 SSH 用户名';
      this.statusText = this.sshErrorText;
      return;
    }
    if (profile.privateKey.trim().length === 0) {
      this.sshErrorText = '请输入 SSH 私钥';
      this.statusText = this.sshErrorText;
      return;
    }
    this.sshPortText = `${profile.port}`;
    this.sshRemotePortText = `${profile.remotePort}`;
    this.persistSshProfile();
    this.sshErrorText = '';
    this.startSession(true, auto);
  }

  private recordBandwidthSample(rxBps: number, txBps: number): void {
    if (!this.bwBucketActive) {
      this.bwBucketRxSum = rxBps;
      this.bwBucketRxPeak = rxBps;
      this.bwBucketTxSum = txBps;
      this.bwBucketTicks = 1;
      this.bwBucketActive = true;
      const sample: BandwidthSample = {
        rxAvgBps: rxBps,
        rxPeakBps: rxBps,
        txAvgBps: txBps
      };
      this.bandwidthHistory.push(sample);
      if (this.bandwidthHistory.length > BANDWIDTH_HISTORY_MAX_POINTS) {
        this.bandwidthHistory.splice(0, this.bandwidthHistory.length - BANDWIDTH_HISTORY_MAX_POINTS);
      }
    } else {
      this.bwBucketRxSum += rxBps;
      if (rxBps > this.bwBucketRxPeak) {
        this.bwBucketRxPeak = rxBps;
      }
      this.bwBucketTxSum += txBps;
      this.bwBucketTicks += 1;
      const lastIdx = this.bandwidthHistory.length - 1;
      if (lastIdx >= 0) {
        this.bandwidthHistory[lastIdx] = {
          rxAvgBps: this.bwBucketRxSum / this.bwBucketTicks,
          rxPeakBps: this.bwBucketRxPeak,
          txAvgBps: this.bwBucketTxSum / this.bwBucketTicks
        };
      }
    }
    if (this.bwBucketTicks >= BANDWIDTH_BUCKET_SECONDS) {
      this.bwBucketActive = false;
    }
    this.bandwidthHistoryVersion += 1;
  }

  private resetTrafficStats(): void {
    this.client?.resetTrafficStats();
    this.bandwidthHistory = [];
    this.bwBucketRxSum = 0;
    this.bwBucketRxPeak = 0;
    this.bwBucketTxSum = 0;
    this.bwBucketTicks = 0;
    this.bwBucketActive = false;
    this.bandwidthHistoryVersion += 1;
  }

  private toggleConnect(): void {
    this.dismissKeyboard();
    if (this.sessionWanted) {
      this.disconnectAll('已断开');
      return;
    }
    if (this.connectionMode === 'ssh') {
      this.connectViaSsh();
    } else {
      this.startSession(false, false);
    }
  }

  private selectQuickHost(address: string): void {
    this.dismissKeyboard();
    const target = address.trim();
    this.connectionMode = 'direct';
    this.sshErrorText = '';
    if (this.isConnected && !this.activeViaSsh && this.serverAddress.trim() === target) {
      this.closeOverlays();
      return;
    }
    this.serverAddress = target;
    if (this.sessionWanted) {
      this.disconnectAll('连接中...');
    }
    this.startSession(false, false);
  }

  private selectSshMode(): void {
    this.dismissKeyboard();
    this.connectionMode = 'ssh';
  }

  private syncStreamConfig(): void {
    if (!this.isConnected) {
      return;
    }
    // Nothing can be shown or played in the background, so stop the stream instead of paying for it.
    this.client?.sendStreamConfig(
      this.inForeground,
      this.inForeground && this.downlinkAudioOn,
      this.streamFps,
      this.streamQuality,
      this.streamWidth,
      this.showRemoteCursor,
      this.streamAdaptive
    );
  }

  private selectStreamPreset(preset: StreamQualityPreset): void {
    this.streamMode = preset.id;
    this.streamWidth = preset.width;
    this.streamFps = preset.fps;
    this.streamQuality = preset.quality;
    this.streamAdaptive = isAdaptivePreset(preset.id);
    this.saveStreamPrefs();
    this.syncStreamConfig();
  }

  private applyCustomStreamSettings(width: number, fps: number, quality: number, adaptive: boolean): void {
    this.streamMode = 'custom';
    this.streamWidth = width;
    this.streamFps = fps;
    this.streamQuality = quality;
    this.streamAdaptive = adaptive;
    this.saveStreamPrefs();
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
      const ok = await this.audioBridge.startCapture(this.getAbilityContext(), (adpcmPayload: ArrayBuffer) => {
        if (this.remoteVoice?.isVoiceActive()) {
          return;
        }
        this.client?.sendUplinkAudio(adpcmPayload);
      }, (levelPercent: number) => {
        if (this.padVoiceState !== 'idle') {
          this.padVoiceLevel = levelPercent;
          this.padVoiceSeconds = (Date.now() - this.padVoiceStartMs) / 1000;
        }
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

  private loadAppPreferences(): void {
    try {
      this.appPrefsStore = preferences.getPreferencesSync(this.getAbilityContext(), {
        name: APP_PREFERENCES_NAME
      });
      const saved = this.appPrefsStore.getSync(AUTO_PRIVACY_CURTAIN_KEY, true);
      this.autoPrivacyCurtainOnConnect = typeof saved === 'boolean' ? saved : true;
      const savedDisplayProfile = this.appPrefsStore.getSync(AUTO_DISPLAY_PROFILE_KEY, true);
      this.autoDisplayProfileOnConnect = typeof savedDisplayProfile === 'boolean' ? savedDisplayProfile : true;
      const savedUnlockPassword = this.appPrefsStore.getSync(UNLOCK_PASSWORD_KEY, '');
      this.unlockPassword = typeof savedUnlockPassword === 'string' ? savedUnlockPassword : '';
      const savedRemoteJson = this.appPrefsStore.getSync(REMOTE_CONTROL_CONFIG_KEY, '');
      const normalizedRemote = normalizeRemoteConfig(typeof savedRemoteJson === 'string' ? savedRemoteJson : '');
      this.remoteConfig = normalizedRemote;
      this.remoteControl?.setConfig(normalizedRemote);
      const savedVoiceEnabled = this.appPrefsStore.getSync(REMOTE_VOICE_ENABLED_KEY, true);
      this.remoteVoiceEnabled = typeof savedVoiceEnabled === 'boolean' ? savedVoiceEnabled : true;
      const savedVoiceGain = this.appPrefsStore.getSync(REMOTE_VOICE_GAIN_DB_KEY, 6);
      this.remoteVoiceGainDb = (savedVoiceGain === 0 || savedVoiceGain === 6 || savedVoiceGain === 12)
        ? savedVoiceGain
        : 6;
    } catch (_e) {
      this.autoPrivacyCurtainOnConnect = true;
      this.autoDisplayProfileOnConnect = true;
      this.unlockPassword = '';
      this.remoteConfig = createDefaultRemoteConfig();
      this.remoteControl?.setConfig(this.remoteConfig);
      this.remoteVoiceEnabled = true;
      this.remoteVoiceGainDb = 6;
      hilog.warn(0x0001, 'Index', 'Failed to load app preferences');
    }
  }

  private toggleRemoteVoiceEnabled(): void {
    const next = !this.remoteVoiceEnabled;
    this.remoteVoiceEnabled = next;
    try {
      if (this.appPrefsStore === null) {
        this.appPrefsStore = preferences.getPreferencesSync(this.getAbilityContext(), {
          name: APP_PREFERENCES_NAME
        });
      }
      this.appPrefsStore.putSync(REMOTE_VOICE_ENABLED_KEY, next);
      this.appPrefsStore.flush().catch(() => {
        hilog.warn(0x0001, 'Index', 'Failed to flush remote voice enabled');
      });
    } catch (_e) {
      hilog.warn(0x0001, 'Index', 'Failed to save remote voice enabled');
    }
    this.remoteVoice?.setEnabled(next, this.getAbilityContext());
    if (next && this.remoteVoice !== null && !this.remoteVoice.hasBluetoothPermission()) {
      this.remoteVoice.connectWithPermissionRequest(this.getAbilityContext());
    }
  }

  private connectRemoteVoice(): void {
    if (!this.remoteVoiceEnabled) {
      this.toggleRemoteVoiceEnabled();
      return;
    }
    this.remoteVoice?.connectWithPermissionRequest(this.getAbilityContext());
  }

  private cycleRemoteVoiceGain(): void {
    const next = this.remoteVoiceGainDb === 0 ? 6 : (this.remoteVoiceGainDb === 6 ? 12 : 0);
    this.remoteVoiceGainDb = next;
    this.remoteVoice?.setGainDb(next);
    try {
      if (this.appPrefsStore === null) {
        this.appPrefsStore = preferences.getPreferencesSync(this.getAbilityContext(), {
          name: APP_PREFERENCES_NAME
        });
      }
      this.appPrefsStore.putSync(REMOTE_VOICE_GAIN_DB_KEY, next);
      this.appPrefsStore.flush().catch(() => {
        hilog.warn(0x0001, 'Index', 'Failed to flush remote voice gain');
      });
    } catch (_e) {
      hilog.warn(0x0001, 'Index', 'Failed to save remote voice gain');
    }
  }

  handleRemoteKeyEvent(event: KeyEvent): boolean {
    return this.remoteControl !== null ? this.remoteControl.handleKeyEvent(event) : false;
  }

  private persistRemoteConfig(config: RemoteControlConfig): void {
    try {
      if (this.appPrefsStore === null) {
        this.appPrefsStore = preferences.getPreferencesSync(this.getAbilityContext(), {
          name: APP_PREFERENCES_NAME
        });
      }
      this.appPrefsStore.putSync(REMOTE_CONTROL_CONFIG_KEY, JSON.stringify(config));
      this.appPrefsStore.flush().catch(() => {
        hilog.warn(0x0001, 'Index', 'Failed to flush remote control config');
      });
    } catch (_e) {
      hilog.warn(0x0001, 'Index', 'Failed to save remote control config');
    }
  }

  private updateRemoteConfig(next: RemoteControlConfig, showHud: boolean): void {
    this.remoteConfig = next;
    this.remoteControl?.setConfig(next);
    this.persistRemoteConfig(next);
    if (showHud && this.remoteControl !== null) {
      this.showRemoteModeHud(this.remoteControl.getActiveProfile());
    }
  }

  private resetRemoteConfig(): void {
    const defaults = createDefaultRemoteConfig();
    this.updateRemoteConfig(defaults, true);
    this.showToast('遥控器按键映射已恢复默认');
  }

  private clearRemoteHudTimer(): void {
    if (this.remoteHudTimer >= 0) {
      clearTimeout(this.remoteHudTimer);
      this.remoteHudTimer = -1;
    }
  }

  private showRemoteModeHud(profile: RemoteControlProfile): void {
    this.clearRemoteHudTimer();
    this.remoteHudTitle = `遥控模式: ${profile.name}`;
    this.remoteHudHint = buildProfileHintSummary(profile);
    this.remoteHudVisible = true;
    this.remoteHudTimer = setTimeout(() => {
      this.remoteHudTimer = -1;
      this.remoteHudVisible = false;
    }, 1800);
  }

  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message, duration: 1800 });
    } catch (_e) {
      // ignore
    }
  }

  /** Input held by the on-screen voice key must be dropped together with every other held input. */
  private releaseHeldInputs(): void {
    this.padVoice.abort();
    this.input.releaseAllRemoteInputs();
  }

  private savePref(key: string, value: preferences.ValueType): void {
    if (this.appPrefsStore === null) {
      return;
    }
    try {
      this.appPrefsStore.putSync(key, value);
      this.appPrefsStore.flush().catch(() => {
        hilog.warn(0x0001, 'Index', 'Failed to flush preference %{public}s', key);
      });
    } catch (_e) {
      hilog.warn(0x0001, 'Index', 'Failed to save preference %{public}s', key);
    }
  }

  private loadStringPref(key: string): string {
    try {
      const value = this.appPrefsStore?.getSync(key, '');
      return typeof value === 'string' ? value : '';
    } catch (_e) {
      return '';
    }
  }

  private onOperationPrefChanged(): void {
    if (!this.operationPrefsLoaded) {
      return;
    }
    const prefs: OperationPrefs = {
      showRemoteCursor: this.showRemoteCursor,
      invertScroll: this.invertScroll,
      swapCtrlCmd: this.swapCtrlCmd,
      autoHdEnabled: this.autoHdEnabled
    };
    this.savePref(OPERATION_PREFS_KEY, JSON.stringify(prefs));
  }

  private saveStreamPrefs(): void {
    const prefs: StreamPrefs = {
      id: this.streamMode,
      width: this.streamWidth,
      fps: this.streamFps,
      quality: this.streamQuality,
      adaptive: this.streamAdaptive
    };
    this.savePref(STREAM_PREFS_KEY, JSON.stringify(prefs));
  }

  private loadOperationPrefs(): void {
    try {
      const raw = this.loadStringPref(OPERATION_PREFS_KEY);
      if (raw.length > 0) {
        const saved = JSON.parse(raw) as Partial<OperationPrefs>;
        this.showRemoteCursor = saved.showRemoteCursor === true;
        this.invertScroll = saved.invertScroll === true;
        this.swapCtrlCmd = saved.swapCtrlCmd === true;
        this.autoHdEnabled = saved.autoHdEnabled !== false;
      }
      const rawStream = this.loadStringPref(STREAM_PREFS_KEY);
      if (rawStream.length > 0) {
        const saved = JSON.parse(rawStream) as Partial<StreamPrefs>;
        if (typeof saved.id === 'string' && typeof saved.width === 'number'
          && typeof saved.fps === 'number' && typeof saved.quality === 'number') {
          this.streamMode = saved.id;
          this.streamWidth = saved.width;
          this.streamFps = saved.fps;
          this.streamQuality = saved.quality;
          this.streamAdaptive = typeof saved.adaptive === 'boolean' ? saved.adaptive : isAdaptivePreset(saved.id);
        }
      }
      const rawConnection = this.loadStringPref(CONNECTION_PREFS_KEY);
      if (rawConnection.length > 0) {
        const saved = JSON.parse(rawConnection) as Partial<ConnectionPrefs>;
        this.connectionMode = saved.mode === 'ssh' ? 'ssh' : 'direct';
        if (typeof saved.address === 'string' && saved.address.length > 0) {
          this.serverAddress = saved.address;
        }
      }
    } catch (_e) {
      hilog.warn(0x0001, 'Index', 'Ignoring malformed operation preferences');
    }
    this.hudCustomKeys = normalizeHudCustomKeys(this.loadStringPref(HUD_CUSTOM_KEYS_KEY));
    this.operationPrefsLoaded = true;
  }

  private updateHudCustomKey(slot: number, actionId: string): void {
    this.hudCustomKeys = this.hudCustomKeys.map((id: string, index: number) => index === slot ? actionId : id);
    this.savePref(HUD_CUSTOM_KEYS_KEY, this.hudCustomKeys.join(','));
  }

  private createPadVoice(): PadVoiceController {
    const host: PadVoiceHost = {
      prepareStart: (): boolean => {
        if (!this.isConnected) {
          this.showToast('请先连接 Mac mini');
          return false;
        }
        if (this.remoteVoice?.isVoiceActive()) {
          return false;
        }
        if (!this.audioBridge.hasMicPermission()) {
          // The system dialog steals the touch, so only ask now and talk on the next press.
          this.audioBridge.ensureMicPermission(this.getAbilityContext()).then((granted: boolean) => {
            this.showToast(granted ? '麦克风已授权，再按一次开始说话' : '麦克风权限未授予');
          });
          return false;
        }
        return true;
      },
      setFn: (down: boolean): void => {
        this.client?.sendKeyEvent('fn', down);
      },
      setMic: (on: boolean): void => {
        this.pttPressed = on;
        this.setMicActive(on).then(() => {
          if (on && !this.pttPressed && this.padVoiceState !== 'idle') {
            this.padVoice.abort();
            this.showToast('麦克风启动失败');
          }
        });
      },
      onStateChange: (state: PadVoiceState): void => {
        if (state === 'holding') {
          this.padVoiceStartMs = Date.now();
          this.padVoiceSeconds = 0;
          this.padVoiceLevel = 0;
        }
        this.padVoiceState = state;
      }
    };
    return new PadVoiceController(host);
  }

  showTouchCue(x: number, y: number): void {
    this.touchCueX = x;
    this.touchCueY = y;
    this.touchCueVisible = true;
  }

  hideTouchCue(): void {
    this.touchCueVisible = false;
  }

  private saveUnlockPassword(password: string): void {
    this.unlockPassword = password;
    try {
      if (this.appPrefsStore === null) {
        this.appPrefsStore = preferences.getPreferencesSync(this.getAbilityContext(), {
          name: APP_PREFERENCES_NAME
        });
      }
      this.appPrefsStore.putSync(UNLOCK_PASSWORD_KEY, password);
      this.appPrefsStore.flush().catch(() => {
        hilog.warn(0x0001, 'Index', 'Failed to flush unlock password');
      });
      this.showToast(password.length > 0 ? '解锁密码已保存' : '解锁密码已清除');
    } catch (_e) {
      hilog.warn(0x0001, 'Index', 'Failed to save unlock password');
    }
  }

  private delay(ms: number): Promise<void> {
    return new Promise<void>((resolve) => {
      setTimeout(() => resolve(), ms);
    });
  }

  private async unlockRemoteScreen(): Promise<void> {
    if (!this.isConnected) {
      this.statusText = '请先连接 Mac mini';
      this.showToast('请先连接 Mac mini');
      return;
    }
    if (this.unlockPassword.length === 0) {
      this.activePopover = 'input';
      this.showToast('请先设置锁屏解锁密码');
      return;
    }
    if (this.unlockingScreen) {
      return;
    }
    const token = ++this.unlockToken;
    const pwd = this.unlockPassword;
    this.unlockingScreen = true;
    try {
      this.releaseHeldInputs();
      // Tap Shift to wake a dimmed lock screen without entering any character
      this.client?.sendKey('shift', []);
      await this.delay(120);
      if (token !== this.unlockToken || !this.isConnected) {
        return;
      }
      const chars = Array.from(pwd);
      for (let i = 0; i < chars.length; i++) {
        if (token !== this.unlockToken || !this.isConnected) {
          return;
        }
        const ch = chars[i];
        const mapped = mapCharToMacKey(ch);
        if (mapped !== null) {
          this.client?.sendKey(mapped.code, mapped.modifiers);
        } else {
          this.client?.sendText(ch);
        }
        await this.delay(25);
      }
      await this.delay(45);
      if (token !== this.unlockToken || !this.isConnected) {
        return;
      }
      this.client?.sendKey('enter', []);
    } finally {
      if (token === this.unlockToken) {
        this.unlockingScreen = false;
      }
    }
  }

  private toggleAutoDisplayProfileOnConnect(): void {
    const next = !this.autoDisplayProfileOnConnect;
    this.autoDisplayProfileOnConnect = next;
    try {
      if (this.appPrefsStore === null) {
        this.appPrefsStore = preferences.getPreferencesSync(this.getAbilityContext(), {
          name: APP_PREFERENCES_NAME
        });
      }
      this.appPrefsStore.putSync(AUTO_DISPLAY_PROFILE_KEY, next);
      this.appPrefsStore.flush().catch(() => {
        hilog.warn(0x0001, 'Index', 'Failed to flush app preferences');
      });
    } catch (_e) {
      hilog.warn(0x0001, 'Index', 'Failed to save app preferences');
    }
    if (next && this.isConnected) {
      this.applyDisplayProfile(this.preferredDisplayProfileForViewport());
    }
  }

  private clearDisplayTransitionTimer(): void {
    if (this.displayTransitionTimer >= 0) {
      clearTimeout(this.displayTransitionTimer);
      this.displayTransitionTimer = -1;
    }
  }

  private beginDisplayTransition(awaitProfileAck: boolean, timeoutMs: number = 2500): void {
    this.clearDisplayTransitionTimer();
    this.displayTransitioning = true;
    this.awaitingProfileAck = awaitProfileAck;
    this.baseFrameGen += 1;
    this.displayTransitionTimer = setTimeout(() => {
      this.displayTransitionTimer = -1;
      this.awaitingProfileAck = false;
      this.displayTransitioning = false;
    }, timeoutMs);
  }

  private finishDisplayTransition(): void {
    this.clearDisplayTransitionTimer();
    this.awaitingProfileAck = false;
    this.displayTransitioning = false;
  }

  private applyDisplayProfile(profile: string): void {
    if (!this.isConnected) {
      return;
    }
    this.hasAppliedAutoDisplayProfileForSession = true;
    this.activeDisplayProfile = profile;
    this.beginDisplayTransition(true, 2500);
    this.client?.sendApplyDisplayProfile(profile);
  }

  private togglePortraitResolution(): void {
    if (!this.isConnected) {
      this.statusText = '请先连接 Mac mini';
      return;
    }
    const nextProfile = this.activeDisplayProfile === 'remote_mirrored_1080p_portrait'
      ? 'remote_mirrored_720p_portrait'
      : 'remote_mirrored_1080p_portrait';
    this.applyDisplayProfile(nextProfile);
  }

  private toggleAutoPrivacyCurtainOnConnect(): void {
    const next = !this.autoPrivacyCurtainOnConnect;
    this.autoPrivacyCurtainOnConnect = next;
    try {
      if (this.appPrefsStore === null) {
        this.appPrefsStore = preferences.getPreferencesSync(this.getAbilityContext(), {
          name: APP_PREFERENCES_NAME
        });
      }
      this.appPrefsStore.putSync(AUTO_PRIVACY_CURTAIN_KEY, next);
      this.appPrefsStore.flush().catch(() => {
        hilog.warn(0x0001, 'Index', 'Failed to flush app preferences');
      });
    } catch (_e) {
      hilog.warn(0x0001, 'Index', 'Failed to save app preferences');
    }
  }

  private togglePrivacyCurtain(): void {
    if (!this.isConnected) {
      this.statusText = '请先连接 Mac mini';
      return;
    }
    const next = !this.privacyCurtainOn;
    // Wait for server-verified privacy_curtain_state instead of optimistically claiming the display is masked.
    this.client?.sendSetPrivacyCurtain(next);
  }

  private lockRemoteScreen(): void {
    if (!this.isConnected) {
      this.statusText = '请先连接 Mac mini';
      return;
    }
    this.releaseHeldInputs();
    this.client?.sendLockScreen();
    this.client?.sendKey('q', ['ctrl', 'cmd']);
  }

  private stopAllAudio(): void {
    this.padVoice.abort();
    this.micLockedOn = false;
    this.pttPressed = false;
    this.downlinkAudioOn = false;
    this.audioBridge.releaseAll();
  }

  clearRoiDebounce(): void {
    if (this.roiDebounceTimer >= 0) {
      clearTimeout(this.roiDebounceTimer);
      this.roiDebounceTimer = -1;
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

  scheduleRoiUpdate(delayMs: number = 220): void {
    this.clearRoiDebounce();
    if (!this.isConnected || !this.autoHdEnabled || this.screenScale <= 1.15) {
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
    if (!this.isConnected || !this.autoHdEnabled || this.screenScale <= 1.15) {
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

  private isPortraitViewport(): boolean {
    return this.screenViewHeight > this.screenViewWidth;
  }

  private defaultScreenOffsetX(scale: number): number {
    if (!this.isPortraitViewport()) {
      return 0;
    }
    const spareX = Math.max(0, this.screenViewWidth - this.getDrawWidth() * scale);
    if (spareX <= 0) {
      return 0;
    }
    // Center the remote screen in the usable region beside the vertical FloatingHud
    // (flush to the opposite screen edge when the remote screen fills availableW).
    const desiredShift = Math.min(spareX / 2, PORTRAIT_HUD_RESERVED_WIDTH / 2);
    return this.portraitCutoutSide === 'left' ? desiredShift : -desiredShift;
  }

  private defaultScreenOffsetY(scale: number): number {
    if (this.isPortraitViewport()) {
      const overflowY = Math.max(0, this.getDrawHeight() * scale - this.screenViewHeight);
      if (overflowY <= 0) {
        return 0;
      }
      return overflowY * (0.5 - PORTRAIT_OVERSCAN_TOP_SHARE);
    }
    const spareY = Math.max(0, this.screenViewHeight - this.getDrawHeight() * scale);
    // Bias landscape vertical letterbox space toward the top so the top camera
    // and expanded FloatingHud have room above the remote screen.
    return spareY * (LANDSCAPE_TOP_LETTERBOX_RATIO - 0.5);
  }

  private desktopBaseScale(): number {
    const viewW = Math.max(this.screenViewWidth, 1);
    const viewH = Math.max(this.screenViewHeight, 1);
    const sx = viewW / this.desktopWidth;
    const sy = viewH / this.desktopHeight;
    if (this.isPortraitViewport() && this.desktopHeight > this.desktopWidth && sy < sx) {
      const availableW = Math.max(1, viewW - PORTRAIT_HUD_RESERVED_WIDTH);
      const sxAvailable = availableW / this.desktopWidth;
      if (sxAvailable > sy) {
        return Math.min(sxAvailable, sy * PORTRAIT_MAX_VERTICAL_OVERSCAN);
      }
    }
    // Fit whole desktop inside viewport:
    // - Landscape (16:9 Mac on Pad landscape): left/right edge-to-edge with top/bottom letterbox bars.
    return Math.min(sx, sy);
  }

  private getDisplayDrawWidth(slot: number): number {
    const d = this.getDisplayByIndex(slot);
    return (d.width / Math.max(this.desktopWidth, 1)) * this.getDrawWidth();
  }

  private getDisplayDrawHeight(slot: number): number {
    const d = this.getDisplayByIndex(slot);
    return (d.height / Math.max(this.desktopHeight, 1)) * this.getDrawHeight();
  }

  private getDisplayDrawX(slot: number): number {
    const d = this.getDisplayByIndex(slot);
    return ((d.x - this.desktopX) / Math.max(this.desktopWidth, 1)) * this.getDrawWidth();
  }

  private getDisplayDrawY(slot: number): number {
    const d = this.getDisplayByIndex(slot);
    return ((d.y - this.desktopY) / Math.max(this.desktopHeight, 1)) * this.getDrawHeight();
  }

  getDrawWidth(): number {
    return this.desktopWidth * this.desktopBaseScale();
  }

  getDrawHeight(): number {
    return this.desktopHeight * this.desktopBaseScale();
  }

  clampScreenOffset(ox: number, oy: number, scale: number): void {
    // At logical minimum scale (1.0), lock to default alignment even when portrait vertical overscan is active,
    // so single-finger drag scrolls remote content instead of panning the viewport.
    if (scale <= 1.01) {
      this.screenOffsetX = this.defaultScreenOffsetX(scale);
      this.screenOffsetY = this.defaultScreenOffsetY(scale);
      return;
    }
    const width = this.getDrawWidth() * scale;
    const height = this.getDrawHeight() * scale;
    const limitX = Math.max(0, (width - this.screenViewWidth) / 2);
    const limitY = Math.max(0, (height - this.screenViewHeight) / 2);
    this.screenOffsetX = limitX > 0
      ? Math.min(Math.max(ox, -limitX), limitX)
      : this.defaultScreenOffsetX(scale);
    this.screenOffsetY = limitY > 0
      ? Math.min(Math.max(oy, -limitY), limitY)
      : this.defaultScreenOffsetY(scale);
  }

  private resetZoom(): void {
    this.screenScale = 1.0;
    this.clampScreenOffset(
      this.defaultScreenOffsetX(this.screenScale),
      this.defaultScreenOffsetY(this.screenScale),
      this.screenScale
    );
    this.disableRoiOverlay();
  }

  isPointInsideVideoRect(px: number, py: number): boolean {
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

  mapScreenPoint(px: number, py: number): number[] {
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

  // ==================== Unified Live Screen Canvas ====================

  @Builder
  ScreenCanvas() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.sessionActive) {
        Stack({ alignContent: Alignment.TopStart }) {
          ForEach(this.getRenderDisplays(), (disp: RemoteDisplayInfo) => {
            XComponent({
              id: `h264ScreenSurface_${disp.index}`,
              type: XComponentType.TEXTURE,
              controller: this.displayControllers[disp.index]
            })
              .width(this.getDisplayDrawWidth(disp.index))
              .height(this.getDisplayDrawHeight(disp.index))
              .position({
                x: this.getDisplayDrawX(disp.index),
                y: this.getDisplayDrawY(disp.index)
              })
              .zIndex(0)
              .hitTestBehavior(HitTestMode.None)
              .onLoad(() => {
                const slot = disp.index;
                if (slot >= 0 && slot < MAX_DISPLAY_SLOTS) {
                  const sid = this.displayControllers[slot].getXComponentSurfaceId();
                  if (h264Decoder.attachSurface(slot, sid)) {
                    this.displaySurfaceIds[slot] = sid;
                    this.displaySurfaceReady[slot] = true;
                    this.keyFrames.request(slot);
                  }
                }
              })
              .onDestroy(() => {
                const slot = disp.index;
                if (slot >= 0 && slot < MAX_DISPLAY_SLOTS) {
                  const sid = this.displayControllers[slot].getXComponentSurfaceId();
                  if (this.displaySurfaceIds[slot].length === 0 || this.displaySurfaceIds[slot] === sid) {
                    this.displaySurfaceIds[slot] = '';
                    this.displaySurfaceReady[slot] = false;
                    h264Decoder.detachSurface(slot);
                  }
                }
              })
          }, (disp: RemoteDisplayInfo) => `disp_${disp.index}`)
        }
        .width(this.getDrawWidth())
        .height(this.getDrawHeight())
        .opacity(this.displayTransitioning ? 0 : 1)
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

        if (this.touchCueVisible) {
          Circle({ width: TOUCH_CUE_SIZE, height: TOUCH_CUE_SIZE })
            .fill('#3338BDF8')
            .stroke('#38BDF8')
            .strokeWidth(2)
            .position({ x: this.touchCueX - TOUCH_CUE_SIZE / 2, y: this.touchCueY - TOUCH_CUE_SIZE / 2 })
            .zIndex(3)
            .hitTestBehavior(HitTestMode.None)
            .transition(TransitionEffect.OPACITY.combine(TransitionEffect.scale({ x: 0.5, y: 0.5 }))
              .animation({ duration: 120, curve: Curve.EaseOut }))
        }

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
          Text(this.statusText === '未连接' ? '连接 Mac mini' : this.statusText)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor('#94A3B8')
          Row({ space: 12 }) {
            ForEach(QUICK_HOSTS, (item: QuickHostItem) => {
              Button(item.label)
                .width(96)
                .height(44)
                .fontSize(15)
                .backgroundColor('#2563EB')
                .borderRadius(10)
                .onClick(() => this.selectQuickHost(item.address))
            }, (item: QuickHostItem) => item.address)
            Button(this.sessionWanted ? '取消连接' : 'SSH 隧道')
              .width(96)
              .height(44)
              .fontSize(15)
              .backgroundColor('#2563EB')
              .borderRadius(10)
              .onClick(() => {
                if (!this.sessionWanted) {
                  this.selectSshMode();
                }
                this.toggleConnect();
                if (this.sshErrorText.length > 0) {
                  this.activePopover = 'connection';
                }
              })
          }
          .margin({ top: 8 })
        }
      }
    }
    .id(SCREEN_CANVAS_ID)
    .focusable(true)
    .focusOnTouch(true)
    .defaultFocus(true)
    .width('100%')
    .layoutWeight(1)
    .backgroundColor('#000000')
    .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END])
    .clip(true)
    .onAreaChange((_oldVal: Area, newVal: Area) => {
      this.input.stopPanInertia();
      const prevW = this.screenViewWidth;
      const prevH = this.screenViewHeight;
      const wasPortrait = prevH > prevW;
      const nextW = Number(newVal.width);
      const nextH = Number(newVal.height);
      const isPortrait = nextH > nextW;
      this.screenViewWidth = nextW;
      this.screenViewHeight = nextH;
      this.refreshPortraitCutoutSide();
      const winRect = this.getWindowRect();
      if (winRect && winRect.width > 0 && winRect.height > 0) {
        this.handleWindowOrientationUpdate(winRect.height > winRect.width);
      } else if (!this.keyboardFocused && nextW > 0 && nextH > 0) {
        this.handleWindowOrientationUpdate(isPortrait);
      }
      if ((prevW > 0 && prevH > 0 && wasPortrait !== isPortrait) || (prevW === 0 && prevH === 0)) {
        this.screenScale = 1.0;
        this.disableRoiOverlay();
        this.clampScreenOffset(
          this.defaultScreenOffsetX(this.screenScale),
          this.defaultScreenOffsetY(this.screenScale),
          this.screenScale
        );
      } else {
        this.clampScreenOffset(this.screenOffsetX, this.screenOffsetY, this.screenScale);
      }
      if (this.screenScale > 1.15) {
        this.scheduleRoiUpdate(220);
      }
    })
    .onKeyPreIme((event: KeyEvent): boolean => this.input.handleHardwareKeyEvent(event))
    .onKeyEvent((event: KeyEvent) => {
      this.input.handleHardwareKeyEvent(event);
    })
    .onTouch((event: TouchEvent) => this.input.handleScreenTouch(event))
    .onMouse((event: MouseEvent) => this.input.handleScreenMouse(event))
    .onHover((inside: boolean) => {
      if (!inside) {
        this.input.resetHover();
      }
    })
    .onAxisEvent((event: AxisEvent) => this.input.handleMouseWheel(event))
    .gesture(
      PanGesture({ fingers: 1, direction: PanDirection.All, distance: 1 })
        .onActionStart((event: GestureEvent) => this.input.handleMouseWheelPanStart(event))
        .onActionUpdate((event: GestureEvent) => this.input.handleMouseWheelPanUpdate(event))
        .onActionEnd((event: GestureEvent) => {
          this.input.startPanInertia(event);
          this.input.handleMouseWheelPanEnd();
        })
        .onActionCancel(() => this.input.handleMouseWheelPanEnd())
    )
  }

  @Builder
  ScreenModeBody() {
    Column() {
      this.ScreenCanvas()
    }
    .width('100%')
    .layoutWeight(1)
  }

  // ==================== Popover Panels ====================

  private settingsPanelMaxWidth(): number {
    if (this.screenViewWidth <= 1) {
      return 640;
    }
    const ratio = this.isPortraitViewport() ? 0.84 : 0.62;
    return Math.max(540, Math.min(760, Math.round(this.screenViewWidth * ratio)));
  }

  private settingsPanelMaxHeight(): number {
    if (this.screenViewHeight <= 1) {
      return 680;
    }
    const ratio = this.isPortraitViewport() ? 0.72 : 0.80;
    return Math.max(520, Math.min(880, Math.round(this.screenViewHeight * ratio)));
  }

  @Builder
  SettingsTab(name: string, label: string) {
    Button(label, { type: ButtonType.Normal })
      .layoutWeight(1)
      .height(32)
      .padding({ left: 4, right: 4 })
      .fontSize(13)
      .fontColor(this.activePopover === name ? '#FFFFFF' : '#CBD5E1')
      .backgroundColor(this.activePopover === name ? '#2563EB' : '#1E293B')
      .borderRadius(8)
      .onClick(() => {
        if (this.activePopover !== name) {
          this.togglePopover(name);
        }
      })
  }

  @Builder
  SettingsPanel() {
    Column({ space: 12 }) {
      Row({ space: 6 }) {
        this.SettingsTab('connection', '连接')
        this.SettingsTab('settings', '分辨率')
        this.SettingsTab('input', '键鼠')
        this.SettingsTab('audio', '音频')
        Button('✕')
          .width(32)
          .height(32)
          .padding(0)
          .fontSize(14)
          .backgroundColor('#1E293B')
          .fontColor('#CBD5E1')
          .accessibilityText('关闭设置')
          .onClick(() => this.closeOverlays())
      }
      .width('100%')

      Scroll() {
        if (this.activePopover === 'connection') {
          ConnectionSettings({
            serverAddress: $serverAddress,
            sshHost: $sshHost,
            sshPortText: $sshPortText,
            sshUsername: $sshUsername,
            sshRemotePortText: $sshRemotePortText,
            sshPrivateKey: $sshPrivateKey,
            sshPassphrase: $sshPassphrase,
            sshHostFingerprint: $sshHostFingerprint,
            sshRequestsAuthorization: $sshRequestsAuthorization,
            keyboardFocused: $keyboardFocused,
            downloadRate: this.formatBandwidth(this.rxBandwidthBps),
            uploadRate: this.formatBandwidth(this.txBandwidthBps),
            connectionMode: this.connectionMode,
            isConnected: this.isConnected,
            sessionWanted: this.sessionWanted,
            sshErrorText: this.sshErrorText,
            hostSummary: this.hostSummary,
            hasPermissionWarn: this.hasPermissionWarn,
            totalTrafficBytes: this.totalTrafficBytes,
            autoPrivacyCurtainOnConnect: this.autoPrivacyCurtainOnConnect,
            autoDisplayProfileOnConnect: this.autoDisplayProfileOnConnect,
            activeDisplayProfile: this.activeDisplayProfile,
            bandwidthSamples: this.bandwidthHistory,
            bandwidthHistoryVersion: this.bandwidthHistoryVersion,
            selectQuickHost: (address: string) => this.selectQuickHost(address),
            selectSshMode: () => this.selectSshMode(),
            dismissKeyboard: () => this.dismissKeyboard(),
            toggleConnect: () => this.toggleConnect(),
            persistSshProfile: () => this.persistSshProfile(),
            requestKeyAuthorization: () => this.requestKeyAuthorization(),
            resetTrafficStats: () => this.resetTrafficStats(),
            toggleAutoPrivacyCurtainOnConnect: () => this.toggleAutoPrivacyCurtainOnConnect(),
            toggleAutoDisplayProfileOnConnect: () => this.toggleAutoDisplayProfileOnConnect(),
            applyDisplayProfile: (profile: string) => this.applyDisplayProfile(profile)
          })
        } else if (this.activePopover === 'audio') {
          AudioSettings({
            pttPressed: $pttPressed,
            micLockedOn: this.micLockedOn,
            downlinkAudioOn: this.downlinkAudioOn,
            setMicActive: (enable: boolean) => this.setMicActive(enable),
            toggleMicLock: () => this.toggleMicLock(),
            toggleDownlinkAudio: () => this.toggleDownlinkAudio()
          })
        } else if (this.activePopover === 'input') {
          InputSettings({
            showRemoteCursor: $showRemoteCursor,
            invertScroll: $invertScroll,
            swapCtrlCmd: $swapCtrlCmd,
            keyboardFocused: $keyboardFocused,
            unlockPassword: this.unlockPassword,
            remoteConfig: this.remoteConfig,
            remoteLearnedDeviceId: this.remoteLearnedDeviceId,
            hudCustomKeys: this.hudCustomKeys,
            onUpdateHudKey: (slot: number, actionId: string) => this.updateHudCustomKey(slot, actionId),
            remoteVoiceEnabled: this.remoteVoiceEnabled,
            remoteVoiceGainDb: this.remoteVoiceGainDb,
            remoteVoiceStatus: this.remoteVoiceStatus,
            syncStreamConfig: () => this.syncStreamConfig(),
            closeOverlays: () => this.closeOverlays(),
            dismissKeyboard: () => this.dismissKeyboard(),
            saveUnlockPassword: (password: string) => this.saveUnlockPassword(password),
            onUpdateRemoteConfig: (next: RemoteControlConfig, showHud: boolean) =>
              this.updateRemoteConfig(next, showHud),
            onResetRemoteConfig: () => this.resetRemoteConfig(),
            onToggleRemoteVoice: () => this.toggleRemoteVoiceEnabled(),
            onConnectRemoteVoice: () => this.connectRemoteVoice(),
            onCycleRemoteVoiceGain: () => this.cycleRemoteVoiceGain()
          })
        } else {
          StreamSettings({
            autoHdEnabled: $autoHdEnabled,
            isConnected: this.isConnected,
            activeDisplayProfile: this.activeDisplayProfile,
            streamMode: this.streamMode,
            streamWidth: this.streamWidth,
            streamFps: this.streamFps,
            streamQuality: this.streamQuality,
            streamAdaptive: this.streamAdaptive,
            applyDisplayProfile: (profile: string) => this.applyDisplayProfile(profile),
            selectStreamPreset: (preset: StreamQualityPreset) => this.selectStreamPreset(preset),
            applyCustomStreamSettings: (width: number, fps: number, quality: number, adaptive: boolean) =>
              this.applyCustomStreamSettings(width, fps, quality, adaptive),
            scheduleRoiUpdate: (delayMs: number) => this.scheduleRoiUpdate(delayMs)
          })
        }
      }
      .width('100%')
      .layoutWeight(1)
      .align(Alignment.Top)
    }
    .width('100%')
    .height('100%')
    .constraintSize({
      maxWidth: this.settingsPanelMaxWidth(),
      maxHeight: this.settingsPanelMaxHeight()
    })
    .padding(16)
    .backgroundColor('#0F172A')
    .border({ width: 1, color: '#334155' })
    .borderRadius(14)
    .shadow({ radius: 24, color: '#000000AA', offsetX: 0, offsetY: 8 })
  }

  private voicePillTitle(): string {
    if (!this.isConnected) {
      return '语音 · 未连接 Mac';
    }
    if (this.remoteVoiceStatus.isSpeaking) {
      return '遥控器语音 · 松开上屏';
    }
    return this.padVoiceState === 'latched' ? '正在听 · 再点一次结束' : '正在听 · 松开上屏';
  }

  @Builder
  ReconnectBanner() {
    Stack({ alignContent: Alignment.Center }) {
      Column({ space: 12 }) {
        Row({ space: 10 }) {
          LoadingProgress()
            .width(22)
            .height(22)
            .color('#38BDF8')
          Text(`重连中 · 第 ${this.reconnectAttempt} 次`)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor('#F8FAFC')
        }
        Text(this.statusText)
          .fontSize(12)
          .fontColor('#94A3B8')
          .maxLines(2)
          .textAlign(TextAlign.Center)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Row({ space: 12 }) {
          Button('立即重试')
            .height(44)
            .fontSize(14)
            .backgroundColor('#2563EB')
            .borderRadius(10)
            .onClick(() => this.reconnect.retryNow())
          Button('断开')
            .height(44)
            .fontSize(14)
            .backgroundColor('#334155')
            .borderRadius(10)
            .onClick(() => this.disconnectAll('已断开'))
        }
      }
      .constraintSize({ maxWidth: 360 })
      .padding(18)
      .backgroundColor('#E60F172A')
      .border({ width: 1, color: '#334155' })
      .borderRadius(14)
    }
    .width('100%')
    .height('100%')
    .hitTestBehavior(HitTestMode.Transparent)
  }

  // ==================== Root Build ====================

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // Main workspace (Unified Live Screen Mirroring)
      Column() {
        this.ScreenModeBody()
      }
      .width('100%')
      .height('100%')
      .backgroundColor('#000000')

      FloatingHud({
        activePopover: this.activePopover,
        downloadRate: this.formatBandwidth(this.rxBandwidthBps),
        isConnected: this.isConnected,
        statusText: this.statusText,
        screenViewWidth: this.screenViewWidth,
        screenViewHeight: this.screenViewHeight,
        portraitBlackBarSide: this.portraitCutoutSide,
        micLockedOn: this.micLockedOn,
        voiceState: this.padVoiceState,
        customKeys: this.hudCustomKeys,
        downlinkAudioOn: this.downlinkAudioOn,
        privacyCurtainOn: this.privacyCurtainOn,
        activeDisplayProfile: this.activeDisplayProfile,
        hasUnlockPassword: this.unlockPassword.length > 0,
        unlockingScreen: this.unlockingScreen,
        getWindowRect: () => this.getWindowRect(),
        togglePopover: (name: string) => this.togglePopover(name),
        voicePress: () => this.padVoice.press(),
        voiceRelease: () => this.padVoice.release(),
        voiceCancel: () => this.padVoice.cancel(),
        runAction: (actionId: string) => this.remoteControl?.runAction(actionId),
        loadPosition: (orientation: string) => this.loadStringPref(HUD_POSITION_KEY_PREFIX + orientation),
        savePosition: (orientation: string, value: string) =>
          this.savePref(HUD_POSITION_KEY_PREFIX + orientation, value),
        toggleMicLock: () => this.toggleMicLock(),
        toggleDownlinkAudio: () => this.toggleDownlinkAudio(),
        togglePrivacyCurtain: () => this.togglePrivacyCurtain(),
        togglePortraitResolution: () => this.togglePortraitResolution(),
        lockRemoteScreen: () => this.lockRemoteScreen(),
        unlockRemoteScreen: () => this.unlockRemoteScreen(),
        sendKey: (code: string, modifiers: string[]) => this.client?.sendKey(code, modifiers)
      })

      // Session dropped: the last frame stays visible underneath while the link is re-opened
      if (this.sessionActive && !this.isConnected) {
        this.ReconnectBanner()
      }

      // Voice session pill (non-blocking), shared by the on-screen voice key and the G9N9N remote
      if (this.remoteVoiceStatus.isSpeaking || this.padVoiceState !== 'idle') {
        Stack({ alignContent: Alignment.Top }) {
          VoicePill({
            title: this.voicePillTitle(),
            warning: !this.isConnected,
            levelPercent: this.remoteVoiceStatus.isSpeaking ? this.remoteVoiceStatus.levelPercent : this.padVoiceLevel,
            durationSec: this.remoteVoiceStatus.isSpeaking ? this.remoteVoiceStatus.durationSec : this.padVoiceSeconds
          })
        }
        .padding({ top: this.isPortraitViewport() ? 18 : 64, left: 16, right: 16 })
        .width('100%')
        .hitTestBehavior(HitTestMode.None)
      }

      // Remote mode switch HUD pill (non-blocking, auto-hides after 1.8s)
      if (this.remoteHudVisible && !this.remoteVoiceStatus.isSpeaking) {
        Stack({ alignContent: Alignment.Top }) {
          Column({ space: 3 }) {
            Text(this.remoteHudTitle)
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor('#F8FAFC')
            Text(this.remoteHudHint)
              .fontSize(11)
              .fontColor('#CBD5E1')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .padding({ left: 14, right: 14, top: 8, bottom: 8 })
          .backgroundColor('#E60F172A')
          .border({ width: 1, color: '#38BDF8' })
          .borderRadius(12)
          .shadow({ radius: 16, color: '#00000099', offsetX: 0, offsetY: 4 })
        }
        .padding({ top: 18, left: 16, right: 16 })
        .width('100%')
        .hitTestBehavior(HitTestMode.None)
      }

      // Active Popover (non-blocking: no full-screen backdrop)
      if (this.activePopover.length > 0) {
        Stack({ alignContent: Alignment.Top }) {
          this.SettingsPanel()
        }
        .padding({
          top: this.isPortraitViewport() ? 32 : 64,
          left: 16,
          right: 16,
          bottom: 16
        })
        .width('100%')
        .height('100%')
        .hitTestBehavior(HitTestMode.None)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#000000')
    .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END])
    .focusable(true)
    .onAreaChange((_oldVal: Area, area: Area) => {
      this.input.windowWidth = Number(area.width);
      this.input.windowHeight = Number(area.height);
    })
    .onMouse((event: MouseEvent) => this.input.updateEdgePan(event))
    .onKeyEventDispatch((event: KeyEvent): boolean => this.input.handleHardwareKeyEvent(event))
    .onKeyEvent((event: KeyEvent) => {
      this.input.handleHardwareKeyEvent(event);
    })
  }
}
