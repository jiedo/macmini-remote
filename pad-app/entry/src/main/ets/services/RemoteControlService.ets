import { KeyCode } from '@kit.InputKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0002;
const LOG_TAG = 'RemoteControl';

// Clean remote buttons not intercepted by HarmonyOS system UI
export type RemoteActionButtonId =
  'up' | 'down' | 'left' | 'right' | 'ok' | 'back' | 'youtube' | 'netflix';

export type RemoteButtonKey = RemoteActionButtonId | 'input';

export interface RemoteButtonMeta {
  id: RemoteActionButtonId;
  label: string;
  shortLabel: string;
}

export const REMOTE_MAPPABLE_BUTTONS: RemoteButtonMeta[] = [
  { id: 'up', label: '方向 上 (↑)', shortLabel: '↑' },
  { id: 'down', label: '方向 下 (↓)', shortLabel: '↓' },
  { id: 'left', label: '方向 左 (←)', shortLabel: '←' },
  { id: 'right', label: '方向 右 (→)', shortLabel: '→' },
  { id: 'ok', label: '确认 (OK)', shortLabel: 'OK' },
  { id: 'back', label: '返回 (Back)', shortLabel: '返回' },
  { id: 'youtube', label: 'YouTube 键', shortLabel: 'YT' },
  { id: 'netflix', label: 'Netflix 键', shortLabel: 'NF' },
];

export type RemoteActionKind = 'key' | 'scroll' | 'privacy_curtain' | 'lock_screen' | 'toggle_resolution' | 'none';

export interface RemoteActionSpec {
  id: string;
  label: string;
  shortLabel: string;
  kind: RemoteActionKind;
  keyCode?: string;
  modifiers?: string[];
  scrollDx?: number;
  scrollDy?: number;
  repeatable?: boolean;
}

export const REMOTE_ACTION_CATALOG: RemoteActionSpec[] = [
  // Smooth scroll (uses Mac 120Hz smooth-scroll interpolator)
  { id: 'scroll_up', label: '向上滚动', shortLabel: '上滚', kind: 'scroll', scrollDx: 0, scrollDy: 160, repeatable: true },
  { id: 'scroll_down', label: '向下滚动', shortLabel: '下滚', kind: 'scroll', scrollDx: 0, scrollDy: -160, repeatable: true },

  // Navigation & basic keys
  { id: 'key_up', label: '方向键 ↑', shortLabel: '↑', kind: 'key', keyCode: 'up', modifiers: [], repeatable: true },
  { id: 'key_down', label: '方向键 ↓', shortLabel: '↓', kind: 'key', keyCode: 'down', modifiers: [], repeatable: true },
  { id: 'key_left', label: '方向键 ←', shortLabel: '←', kind: 'key', keyCode: 'left', modifiers: [], repeatable: true },
  { id: 'key_right', label: '方向键 →', shortLabel: '→', kind: 'key', keyCode: 'right', modifiers: [], repeatable: true },
  { id: 'key_enter', label: '回车 (Enter)', shortLabel: '回车', kind: 'key', keyCode: 'enter', modifiers: [] },
  { id: 'key_space', label: '空格 (Space)', shortLabel: '空格', kind: 'key', keyCode: 'space', modifiers: [] },
  { id: 'key_escape', label: '取消 (Esc)', shortLabel: 'Esc', kind: 'key', keyCode: 'escape', modifiers: [] },
  { id: 'key_tab', label: 'Tab 键', shortLabel: 'Tab', kind: 'key', keyCode: 'tab', modifiers: [], repeatable: true },
  { id: 'key_backspace', label: '退格 (Backspace)', shortLabel: '退格', kind: 'key', keyCode: 'backspace', modifiers: [], repeatable: true },
  { id: 'key_page_up', label: '上一页 (PageUp)', shortLabel: '上页', kind: 'key', keyCode: 'pageup', modifiers: [], repeatable: true },
  { id: 'key_page_down', label: '下一页 (PageDown)', shortLabel: '下页', kind: 'key', keyCode: 'pagedown', modifiers: [], repeatable: true },

  // Browser & document shortcuts
  { id: 'mac_back', label: '后退 (⌘[)', shortLabel: '后退', kind: 'key', keyCode: '[', modifiers: ['cmd'] },
  { id: 'mac_forward', label: '前进 (⌘])', shortLabel: '前进', kind: 'key', keyCode: ']', modifiers: ['cmd'] },
  { id: 'mac_prev_tab', label: '上一标签 (⌘⇧[)', shortLabel: '上标签', kind: 'key', keyCode: '[', modifiers: ['cmd', 'shift'] },
  { id: 'mac_next_tab', label: '下一标签 (⌘⇧])', shortLabel: '下标签', kind: 'key', keyCode: ']', modifiers: ['cmd', 'shift'] },
  { id: 'mac_close_tab', label: '关闭标签 (⌘W)', shortLabel: '关标签', kind: 'key', keyCode: 'w', modifiers: ['cmd'] },
  { id: 'mac_refresh', label: '刷新页面 (⌘R)', shortLabel: '刷新', kind: 'key', keyCode: 'r', modifiers: ['cmd'] },

  // Terminal / IDE / Editing shortcuts
  { id: 'mac_ctrl_c', label: '中断命令 (Ctrl+C)', shortLabel: 'Ctrl+C', kind: 'key', keyCode: 'c', modifiers: ['ctrl'] },
  { id: 'mac_ctrl_d', label: '结束输入 (Ctrl+D)', shortLabel: '⌃D', kind: 'key', keyCode: 'd', modifiers: ['ctrl'] },
  { id: 'key_f14', label: 'F14', shortLabel: 'F14', kind: 'key', keyCode: 'f14', modifiers: [] },
  { id: 'key_f15', label: 'F15', shortLabel: 'F15', kind: 'key', keyCode: 'f15', modifiers: [] },
  { id: 'mac_cmd_z', label: '撤销 (⌘Z)', shortLabel: '撤销', kind: 'key', keyCode: 'z', modifiers: ['cmd'] },
  { id: 'mac_cmd_c', label: '复制 (⌘C)', shortLabel: '复制', kind: 'key', keyCode: 'c', modifiers: ['cmd'] },
  { id: 'mac_cmd_v', label: '粘贴 (⌘V)', shortLabel: '粘贴', kind: 'key', keyCode: 'v', modifiers: ['cmd'] },

  // macOS Desktop & Window shortcuts
  { id: 'mac_mission_control', label: '调度中心 (Ctrl+↑)', shortLabel: '调度', kind: 'key', keyCode: 'up', modifiers: ['ctrl'] },
  { id: 'mac_app_expose', label: '应用窗口 (Ctrl+↓)', shortLabel: '应用窗', kind: 'key', keyCode: 'down', modifiers: ['ctrl'] },
  { id: 'mac_space_left', label: '左桌面 (Ctrl+←)', shortLabel: '左桌面', kind: 'key', keyCode: 'left', modifiers: ['ctrl'] },
  { id: 'mac_space_right', label: '右桌面 (Ctrl+→)', shortLabel: '右桌面', kind: 'key', keyCode: 'right', modifiers: ['ctrl'] },
  { id: 'mac_cmd_tab', label: '切换应用 (⌘Tab)', shortLabel: '切应用', kind: 'key', keyCode: 'tab', modifiers: ['cmd'] },
  { id: 'mac_spotlight', label: '聚焦搜索 (⌘Space)', shortLabel: '搜索', kind: 'key', keyCode: 'space', modifiers: ['cmd'] },
  { id: 'mac_fullscreen', label: '切换全屏 (⌃⌘F)', shortLabel: '全屏', kind: 'key', keyCode: 'f', modifiers: ['ctrl', 'cmd'] },

  // Remote host system actions
  { id: 'mac_privacy_curtain', label: '隐私幕布开关', shortLabel: '幕布', kind: 'privacy_curtain' },
  { id: 'mac_lock_screen', label: '锁定 Mac 屏幕', shortLabel: '锁屏', kind: 'lock_screen' },
  { id: 'toggle_resolution', label: '切换竖屏清晰度', shortLabel: '清晰度', kind: 'toggle_resolution' },
  { id: 'none', label: '无动作', shortLabel: '无', kind: 'none' },
];

export const HUD_CUSTOM_KEY_DEFAULTS: string[] = ['mac_ctrl_d', 'key_f15', 'key_f14'];

/** Parse the comma separated HUD key list, falling back per slot for unknown actions. */
export function normalizeHudCustomKeys(raw: string): string[] {
  const parts = raw.split(',');
  return HUD_CUSTOM_KEY_DEFAULTS.map((fallback: string, index: number) => {
    const id = index < parts.length ? parts[index] : '';
    return REMOTE_ACTION_CATALOG.some((act: RemoteActionSpec) => act.id === id) ? id : fallback;
  });
}

export interface RemoteProfileBindings {
  up: string;
  down: string;
  left: string;
  right: string;
  ok: string;
  back: string;
  youtube: string;
  netflix: string;
}

export interface RemoteControlProfile {
  id: string;
  name: string;
  shortName: string;
  bindings: RemoteProfileBindings;
}

export interface RemoteControlConfig {
  enabled: boolean;
  activeProfileId: string;
  profiles: RemoteControlProfile[];
}

export function createDefaultRemoteProfiles(): RemoteControlProfile[] {
  return [
    {
      id: 'browse',
      name: '浏览 / 阅读',
      shortName: '浏览',
      bindings: {
        up: 'scroll_up',
        down: 'scroll_down',
        left: 'mac_back',
        right: 'mac_forward',
        ok: 'key_space',
        back: 'key_escape',
        youtube: 'mac_prev_tab',
        netflix: 'mac_next_tab',
      }
    },
    {
      id: 'terminal',
      name: '终端 / AI / IDE',
      shortName: '终端',
      bindings: {
        up: 'key_up',
        down: 'key_down',
        left: 'key_left',
        right: 'key_right',
        ok: 'key_enter',
        back: 'key_escape',
        youtube: 'key_tab',
        netflix: 'mac_ctrl_c',
      }
    },
    {
      id: 'window',
      name: '桌面 / 窗口',
      shortName: '窗口',
      bindings: {
        up: 'mac_mission_control',
        down: 'mac_app_expose',
        left: 'mac_space_left',
        right: 'mac_space_right',
        ok: 'mac_spotlight',
        back: 'key_escape',
        youtube: 'mac_cmd_tab',
        netflix: 'mac_privacy_curtain',
      }
    }
  ];
}

export function createDefaultRemoteConfig(): RemoteControlConfig {
  return {
    enabled: true,
    activeProfileId: 'browse',
    profiles: createDefaultRemoteProfiles(),
  };
}

export function getRemoteActionById(actionId: string): RemoteActionSpec {
  for (let i = 0; i < REMOTE_ACTION_CATALOG.length; i++) {
    if (REMOTE_ACTION_CATALOG[i].id === actionId) {
      return REMOTE_ACTION_CATALOG[i];
    }
  }
  return REMOTE_ACTION_CATALOG[REMOTE_ACTION_CATALOG.length - 1];
}

export function getBindingActionId(bindings: RemoteProfileBindings, button: RemoteActionButtonId): string {
  switch (button) {
    case 'up': return bindings.up;
    case 'down': return bindings.down;
    case 'left': return bindings.left;
    case 'right': return bindings.right;
    case 'ok': return bindings.ok;
    case 'back': return bindings.back;
    case 'youtube': return bindings.youtube;
    case 'netflix': return bindings.netflix;
  }
}

export function cloneBindingsWithUpdate(
  bindings: RemoteProfileBindings,
  button: RemoteActionButtonId,
  actionId: string
): RemoteProfileBindings {
  return {
    up: button === 'up' ? actionId : bindings.up,
    down: button === 'down' ? actionId : bindings.down,
    left: button === 'left' ? actionId : bindings.left,
    right: button === 'right' ? actionId : bindings.right,
    ok: button === 'ok' ? actionId : bindings.ok,
    back: button === 'back' ? actionId : bindings.back,
    youtube: button === 'youtube' ? actionId : bindings.youtube,
    netflix: button === 'netflix' ? actionId : bindings.netflix,
  };
}

export function normalizeRemoteConfig(rawJson: string): RemoteControlConfig {
  const fallback = createDefaultRemoteConfig();
  if (rawJson.trim().length === 0) {
    return fallback;
  }
  try {
    const parsed = JSON.parse(rawJson) as Partial<RemoteControlConfig>;
    const enabled = typeof parsed.enabled === 'boolean' ? parsed.enabled : true;
    const defaults = createDefaultRemoteProfiles();
    const mergedProfiles: RemoteControlProfile[] = [];
    const parsedProfiles = Array.isArray(parsed.profiles) ? parsed.profiles : [];

    for (let i = 0; i < defaults.length; i++) {
      const def = defaults[i];
      let matched: Partial<RemoteControlProfile> | null = null;
      for (let j = 0; j < parsedProfiles.length; j++) {
        if (parsedProfiles[j] && parsedProfiles[j].id === def.id) {
          matched = parsedProfiles[j];
          break;
        }
      }
      if (matched && matched.bindings) {
        const b = matched.bindings as Partial<RemoteProfileBindings>;
        mergedProfiles.push({
          id: def.id,
          name: def.name,
          shortName: def.shortName,
          bindings: {
            up: typeof b.up === 'string' ? b.up : def.bindings.up,
            down: typeof b.down === 'string' ? b.down : def.bindings.down,
            left: typeof b.left === 'string' ? b.left : def.bindings.left,
            right: typeof b.right === 'string' ? b.right : def.bindings.right,
            ok: typeof b.ok === 'string' ? b.ok : def.bindings.ok,
            back: typeof b.back === 'string' ? b.back : def.bindings.back,
            youtube: typeof b.youtube === 'string' ? b.youtube : def.bindings.youtube,
            netflix: typeof b.netflix === 'string' ? b.netflix : def.bindings.netflix,
          }
        });
      } else {
        mergedProfiles.push(def);
      }
    }

    let activeId = typeof parsed.activeProfileId === 'string' ? parsed.activeProfileId : fallback.activeProfileId;
    const exists = mergedProfiles.some((p: RemoteControlProfile) => p.id === activeId);
    if (!exists) {
      activeId = mergedProfiles[0].id;
    }

    return {
      enabled,
      activeProfileId: activeId,
      profiles: mergedProfiles,
    };
  } catch (_e) {
    return fallback;
  }
}

export function buildProfileHintSummary(profile: RemoteControlProfile): string {
  const b = profile.bindings;
  const up = getRemoteActionById(b.up).shortLabel;
  const down = getRemoteActionById(b.down).shortLabel;
  const ok = getRemoteActionById(b.ok).shortLabel;
  const yt = getRemoteActionById(b.youtube).shortLabel;
  const nf = getRemoteActionById(b.netflix).shortLabel;
  return `↑↓:${up}/${down} · OK:${ok} · YT:${yt} · NF:${nf}`;
}

export interface RemoteControlHost {
  isConnected: () => boolean;
  sendKey: (code: string, modifiers: string[]) => void;
  sendScroll: (dx: number, dy: number) => void;
  togglePrivacyCurtain: () => void;
  lockRemoteScreen: () => void;
  togglePortraitResolution: () => void;
  onProfileChanged: (profile: RemoteControlProfile, showHud: boolean) => void;
  onRemoteDeviceLearned: (deviceId: number) => void;
}

const KEYCODE_G9N9N_INPUT = 2672;
const KEYCODE_G9N9N_YOUTUBE = 10588;
const KEYCODE_G9N9N_NETFLIX = 10589;

export class RemoteControlService {
  private host: RemoteControlHost;
  private config: RemoteControlConfig = createDefaultRemoteConfig();
  private learnedRemoteDeviceId: number = -1;
  private knownKeyboardDeviceIds: Set<number> = new Set<number>();
  private heldButtons: Set<RemoteButtonKey> = new Set<RemoteButtonKey>();

  constructor(host: RemoteControlHost) {
    this.host = host;
  }

  public setConfig(config: RemoteControlConfig): void {
    this.config = config;
  }

  public getConfig(): RemoteControlConfig {
    return this.config;
  }

  public getLearnedDeviceId(): number {
    return this.learnedRemoteDeviceId;
  }

  public resetLearnedDevice(): void {
    this.learnedRemoteDeviceId = -1;
    this.knownKeyboardDeviceIds.clear();
    this.heldButtons.clear();
  }

  public getActiveProfile(): RemoteControlProfile {
    for (let i = 0; i < this.config.profiles.length; i++) {
      if (this.config.profiles[i].id === this.config.activeProfileId) {
        return this.config.profiles[i];
      }
    }
    return this.config.profiles[0];
  }

  public selectProfile(profileId: string, showHud: boolean = true): RemoteControlProfile {
    const exists = this.config.profiles.some((p: RemoteControlProfile) => p.id === profileId);
    if (exists) {
      this.config = {
        enabled: this.config.enabled,
        activeProfileId: profileId,
        profiles: this.config.profiles,
      };
    }
    const active = this.getActiveProfile();
    this.host.onProfileChanged(active, showHud);
    return active;
  }

  public cycleProfile(): RemoteControlProfile {
    const profiles = this.config.profiles;
    if (profiles.length === 0) {
      return this.getActiveProfile();
    }
    let idx = 0;
    for (let i = 0; i < profiles.length; i++) {
      if (profiles[i].id === this.config.activeProfileId) {
        idx = i;
        break;
      }
    }
    const next = profiles[(idx + 1) % profiles.length];
    return this.selectProfile(next.id, true);
  }

  public clearHeldState(): void {
    this.heldButtons.clear();
  }

  /**
   * Handle Back press from Page.onBackPress() when remote control is active and connected.
   * Returns true if consumed (prevents exiting the Pad app).
   */
  public handleBackPress(): boolean {
    if (!this.config.enabled || !this.host.isConnected()) {
      return false;
    }
    // Only intercept system back when we have seen a remote device or user is actively connected
    if (this.learnedRemoteDeviceId < 0) {
      return false;
    }
    this.executeButtonAction('back');
    return true;
  }

  /**
   * Returns true if this KeyEvent was consumed as a remote control event.
   * External hardware keyboards are automatically distinguished by deviceId and left untouched.
   */
  public handleKeyEvent(event: KeyEvent): boolean {
    if (!this.config.enabled) {
      return false;
    }

    const keyCode = event.keyCode;
    const deviceId = event.deviceId;
    const isDown = event.type === KeyType.Down;

    // Track definite hardware keyboard devices (alphanumeric keys) so we never hijack them
    if (this.isKeyboardOnlyKeyCode(keyCode) && deviceId >= 0) {
      this.knownKeyboardDeviceIds.add(deviceId);
      if (this.learnedRemoteDeviceId === deviceId) {
        this.learnedRemoteDeviceId = -1;
      }
      return false;
    }

    const button = this.mapKeyCodeToRemoteButton(keyCode);
    if (button === null) {
      return false;
    }

    const isExclusive = this.isExclusiveRemoteKeyCode(keyCode);
    if (isExclusive && deviceId >= 0) {
      if (this.learnedRemoteDeviceId !== deviceId) {
        this.learnedRemoteDeviceId = deviceId;
        this.knownKeyboardDeviceIds.delete(deviceId);
        hilog.info(DOMAIN, LOG_TAG, 'Auto-learned remote deviceId=%{public}d from keyCode=%{public}d', deviceId, keyCode);
        this.host.onRemoteDeviceLearned(deviceId);
      }
    }

    // Decide whether this key event belongs to the remote or a physical keyboard
    if (!isExclusive) {
      if (deviceId >= 0 && this.knownKeyboardDeviceIds.has(deviceId)) {
        return false;
      }
      if (this.learnedRemoteDeviceId >= 0) {
        if (deviceId !== this.learnedRemoteDeviceId) {
          return false;
        }
      } else {
        // Before any exclusive remote key has been pressed, don't hijack shared keys (arrows/Enter/Esc)
        // from an external keyboard; wait for first Input/OK(DPAD_CENTER)/YouTube/Netflix press.
        return false;
      }
    }

    // Always consume remote events to prevent ArkUI focus jumping on toolbar
    event.stopPropagation();

    if (!isDown) {
      this.heldButtons.delete(button);
      return true;
    }

    const isRepeat = this.heldButtons.has(button);
    this.heldButtons.add(button);

    if (button === 'input') {
      if (!isRepeat) {
        this.cycleProfile();
      }
      return true;
    }

    if (!this.host.isConnected()) {
      return true;
    }

    const profile = this.getActiveProfile();
    const actionId = getBindingActionId(profile.bindings, button);
    const spec = getRemoteActionById(actionId);
    if (isRepeat && spec.repeatable !== true) {
      return true;
    }

    this.executeActionSpec(spec);
    return true;
  }

  /** Run a catalog action from another surface such as the floating HUD. */
  public runAction(actionId: string): void {
    if (this.host.isConnected()) {
      this.executeActionSpec(getRemoteActionById(actionId));
    }
  }

  private executeButtonAction(button: RemoteActionButtonId): void {
    const profile = this.getActiveProfile();
    const actionId = getBindingActionId(profile.bindings, button);
    const spec = getRemoteActionById(actionId);
    this.executeActionSpec(spec);
  }

  private executeActionSpec(spec: RemoteActionSpec): void {
    switch (spec.kind) {
      case 'key':
        if (spec.keyCode !== undefined) {
          this.host.sendKey(spec.keyCode, spec.modifiers ?? []);
        }
        break;
      case 'scroll':
        this.host.sendScroll(spec.scrollDx ?? 0, spec.scrollDy ?? 0);
        break;
      case 'privacy_curtain':
        this.host.togglePrivacyCurtain();
        break;
      case 'lock_screen':
        this.host.lockRemoteScreen();
        break;
      case 'toggle_resolution':
        this.host.togglePortraitResolution();
        break;
      case 'none':
      default:
        break;
    }
  }

  private isExclusiveRemoteKeyCode(keyCode: number): boolean {
    return keyCode === KeyCode.KEYCODE_DPAD_CENTER ||
      keyCode === KeyCode.KEYCODE_SWITCHVIDEOMODE ||
      keyCode === KEYCODE_G9N9N_INPUT ||
      keyCode === KEYCODE_G9N9N_YOUTUBE ||
      keyCode === KEYCODE_G9N9N_NETFLIX;
  }

  private isKeyboardOnlyKeyCode(keyCode: number): boolean {
    return (keyCode >= KeyCode.KEYCODE_A && keyCode <= KeyCode.KEYCODE_Z) ||
      (keyCode >= KeyCode.KEYCODE_0 && keyCode <= KeyCode.KEYCODE_9) ||
      keyCode === KeyCode.KEYCODE_SPACE ||
      keyCode === KeyCode.KEYCODE_TAB ||
      keyCode === KeyCode.KEYCODE_DEL;
  }

  private mapKeyCodeToRemoteButton(keyCode: number): RemoteButtonKey | null {
    switch (keyCode) {
      case KeyCode.KEYCODE_SWITCHVIDEOMODE:
      case KEYCODE_G9N9N_INPUT:
        return 'input';
      case KeyCode.KEYCODE_DPAD_UP:
        return 'up';
      case KeyCode.KEYCODE_DPAD_DOWN:
        return 'down';
      case KeyCode.KEYCODE_DPAD_LEFT:
        return 'left';
      case KeyCode.KEYCODE_DPAD_RIGHT:
        return 'right';
      case KeyCode.KEYCODE_DPAD_CENTER:
      case KeyCode.KEYCODE_ENTER:
      case KeyCode.KEYCODE_NUMPAD_ENTER:
        return 'ok';
      case KeyCode.KEYCODE_BACK:
      case KeyCode.KEYCODE_ESCAPE:
        return 'back';
      case KEYCODE_G9N9N_YOUTUBE:
        return 'youtube';
      case KEYCODE_G9N9N_NETFLIX:
        return 'netflix';
      default:
        return null;
    }
  }
}
