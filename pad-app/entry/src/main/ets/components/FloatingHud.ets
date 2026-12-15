import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { FloatingKeys } from './FloatingKeys';

const HUD_SIZE: number = 144;
const HUD_COMPACT_SIZE: number = 48;
const HUD_INSET: number = (HUD_SIZE - HUD_COMPACT_SIZE) / 2;
const KEY_PANEL_WIDTH: number = 600;
const DOCK_ROW_HEIGHT: number = 42 + 2 * (8 + 1);

@Component
export struct FloatingHud {
  @Link activePopover: string;
  @Link keyboardFocused: boolean;
  @Prop downloadRate: string;
  @Prop isConnected: boolean;
  @Prop statusText: string;
  @Prop screenScale: number;
  @Prop screenViewWidth: number;
  @Prop screenViewHeight: number;
  @Prop micLockedOn: boolean;
  @Prop pttPressed: boolean;
  @Prop downlinkAudioOn: boolean;
  @Prop privacyCurtainOn: boolean;
  @Require getWindowRect: () => window.Rect | undefined = () => undefined;
  @Require togglePopover: (name: string) => void = () => {};
  @Require toggleDownlinkAudio: () => void = () => {};
  @Require togglePrivacyCurtain: () => void = () => {};
  @Require lockRemoteScreen: () => void = () => {};
  @Require dismissKeyboard: () => void = () => {};
  @Require focusScreenCanvas: () => void = () => {};
  @Require sendText: (text: string) => void = () => {};
  @Require sendKey: (code: string, modifiers: string[]) => void = () => {};
  @Require rightClick: () => void = () => {};

  @State hudExpanded: boolean = false;
  @State hudX: number = -1;
  @State hudY: number = 8;
  private hudStartX: number = 0;
  private hudStartY: number = 0;
  private hudStore: preferences.Preferences | null = null;
  private hudPositionKey: string = '';
  @State showCommandDock: boolean = false;
  @State showCmdShortcuts: boolean = false;
  @State textInput: string = '';
  private windowWidth: number = 0;
  private windowHeight: number = 0;

  private toggleCommandDock(): void {
    this.showCommandDock = !this.showCommandDock;
    if (this.showCommandDock) {
      this.activePopover = '';
    } else {
      this.showCmdShortcuts = false;
      this.dismissKeyboard();
      setTimeout(() => {
        this.focusScreenCanvas();
      }, 50);
    }
  }

  private sendTypedText(withEnter: boolean, closeFloating: boolean = false): void {
    const val = this.textInput;
    if (val.length > 0) {
      this.sendText(val);
      this.textInput = '';
    }
    if (withEnter) {
      this.sendKey('enter', []);
    }
    if (closeFloating) {
      this.showCommandDock = false;
      this.showCmdShortcuts = false;
      this.dismissKeyboard();
      setTimeout(() => {
        this.focusScreenCanvas();
      }, 60);
    }
  }

  @Styles
  hudButtonStyle() {
    .width(42)
    .height(42)
    .padding(0)
    .borderRadius(10)
  }

  private restoreHudPosition(): void {
    // Keyboard avoidance resizes the content, not the actual window.
    const rect = this.getWindowRect();
    const landscape = rect ? rect.width > rect.height : this.windowWidth > this.windowHeight;
    const key = landscape ? 'landscape' : 'portrait';
    if (key === this.hudPositionKey) {
      return;
    }
    this.hudPositionKey = key;
    this.hudX = Math.max(0, (this.windowWidth - HUD_COMPACT_SIZE) / 2);
    this.hudY = 8;
    try {
      if (!this.hudStore) {
        this.hudStore = preferences.getPreferencesSync(this.getUIContext().getHostContext() as common.UIAbilityContext, { name: 'floating_hud' });
      }
      const point = this.hudStore.getSync(key, []) as number[];
      if (Array.isArray(point) && point.length === 2 && Number.isFinite(point[0]) && Number.isFinite(point[1])) {
        this.hudX = point[0];
        this.hudY = point[1];
      }
    } catch (_e) {
      hilog.warn(0x0001, 'FloatingHud', 'Failed to load HUD position');
    }
  }

  private async saveHudPosition(): Promise<void> {
    if (!this.hudStore || !this.hudPositionKey) {
      return;
    }
    try {
      this.hudStore.putSync(this.hudPositionKey, [this.hudX, this.hudY]);
      await this.hudStore.flush();
    } catch (_e) {
      hilog.warn(0x0001, 'FloatingHud', 'Failed to save HUD position');
    }
  }

  private moveHud(x: number, y: number): void {
    this.hudX = Math.max(0, Math.min(x, this.windowWidth - HUD_COMPACT_SIZE));
    this.hudY = Math.max(0, Math.min(y, this.windowHeight - HUD_COMPACT_SIZE));
  }

  // Keep the compact anchor when expansion near an edge shifts the grid inward.
  private hudPosition(anchor: number, extent: number): number {
    const size = this.hudExpanded ? HUD_SIZE : HUD_COMPACT_SIZE;
    return Math.max(0, Math.min(anchor - (this.hudExpanded ? HUD_INSET : 0), extent - size));
  }

  private hudTop(height: number): number {
    if (this.showCommandDock) {
      // Reserve the input bar, its bottom margin and a gap.
      height -= DOCK_ROW_HEIGHT + 8 + 8;
      if (this.hudExpanded) {
        height -= 8 + DOCK_ROW_HEIGHT + (this.showCmdShortcuts ? 38 + 8 : 0);
      }
    }
    return this.hudPosition(this.hudY, height);
  }

  @Builder
  ExpandedHud() {
    Column({ space: 4 }) {
      Row({ space: 4 }) {
        Column({ space: 3 }) {
          Circle({ width: 7, height: 7 })
            .fill(this.isConnected ? '#22C55E' : '#F59E0B')
          Text(this.isConnected ? `↓${this.downloadRate}` : this.statusText)
            .fontSize(10)
            .fontColor('#E2E8F0')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width(42)
        .height(42)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.activePopover === 'connection' ? '#2563EB' : '#1E293B')
        .borderRadius(10)
        .onClick(() => this.togglePopover('connection'))

        Text(this.isConnected ? `${Math.round(this.screenScale * 100)}%` : '—')
          .width(42)
          .height(42)
          .textAlign(TextAlign.Center)
          .fontSize(12)
          .fontColor('#E2E8F0')
        Button('⚙', { type: ButtonType.Normal })
          .hudButtonStyle()
          .fontSize(17)
          .fontColor('#F8FAFC')
          .backgroundColor(this.activePopover === 'settings' ? '#2563EB' : '#1E293B')
          .onClick(() => this.togglePopover('settings'))
      }
      Row({ space: 4 }) {
        Button('🎤', { type: ButtonType.Normal })
          .hudButtonStyle()
          .fontSize(17)
          .fontColor('#F8FAFC')
          .backgroundColor(this.micLockedOn || this.pttPressed ? '#15803D' : '#1E293B')
          .onClick(() => this.togglePopover('audio'))
        Text('−')
          .width(42)
          .height(42)
          .textAlign(TextAlign.Center)
          .fontSize(24)
          .fontColor('#94A3B8')
          .accessibilityText('收起浮窗')
          .onClick(() => { this.hudExpanded = false; })
        Button(this.downlinkAudioOn ? '🔊' : '🔇', { type: ButtonType.Normal })
          .hudButtonStyle()
          .fontSize(17)
          .fontColor('#F8FAFC')
          .backgroundColor(this.downlinkAudioOn ? '#0284C7' : '#1E293B')
          .onClick(() => this.toggleDownlinkAudio())
      }
      Row({ space: 4 }) {
        Button('🕶', { type: ButtonType.Normal })
          .hudButtonStyle()
          .fontSize(17)
          .fontColor('#F8FAFC')
          .backgroundColor(this.privacyCurtainOn ? '#7C3AED' : '#1E293B')
          .onClick(() => this.togglePrivacyCurtain())
        Button('⌨', { type: ButtonType.Normal })
          .hudButtonStyle()
          .fontSize(17)
          .fontColor('#F8FAFC')
          .backgroundColor(this.showCommandDock ? '#2563EB' : '#1E293B')
          .onClick(() => this.toggleCommandDock())
        Button('🔒', { type: ButtonType.Normal })
          .hudButtonStyle()
          .fontSize(17)
          .fontColor('#F8FAFC')
          .backgroundColor('#1E293B')
          .onClick(() => this.lockRemoteScreen())
      }
    }
    .width(HUD_SIZE)
    .height(HUD_SIZE)
    .justifyContent(FlexAlign.Center)
    .backgroundColor('#0F172A')
    .border({ width: 1, color: '#334155' })
    .borderRadius(15)
    .shadow({ radius: 18, color: '#00000088', offsetX: 0, offsetY: 6 })
  }

  @Builder
  ImmersiveFloatingHud() {
    Stack() {
      if (this.hudExpanded) {
        this.ExpandedHud()
      } else {
        Text(this.isConnected ? this.downloadRate : '—')
          .width(HUD_COMPACT_SIZE)
          .height(HUD_COMPACT_SIZE)
          .textAlign(TextAlign.Center)
          .maxLines(1)
          .fontSize(11)
          .fontColor('#F8FAFC')
          .backgroundColor('#E60F172A')
          .borderRadius(10)
          .accessibilityText('展开浮窗')
          .onClick(() => { this.hudExpanded = true; })
      }
    }
    .width(this.hudExpanded ? HUD_SIZE : HUD_COMPACT_SIZE)
    .height(this.hudExpanded ? HUD_SIZE : HUD_COMPACT_SIZE)
    .position({
      x: this.hudPosition(this.hudX, this.screenViewWidth),
      y: this.hudTop(this.screenViewHeight)
    })
    .hitTestBehavior(HitTestMode.Default)
    .onTouch((event: TouchEvent) => event.stopPropagation())
    .onMouse((event: MouseEvent) => event.stopPropagation())
    .priorityGesture(
      PanGesture({ fingers: 1, direction: PanDirection.All, distance: 5 })
        .onActionStart(() => {
          const inset = this.hudExpanded ? HUD_INSET : 0;
          this.hudStartX = this.hudPosition(this.hudX, this.windowWidth) + inset;
          this.hudStartY = this.hudTop(this.windowHeight) + inset;
        })
        .onActionUpdate((event: GestureEvent) => {
          this.moveHud(this.hudStartX + event.offsetX, this.hudStartY + event.offsetY);
        })
        .onActionEnd(() => {
          this.saveHudPosition();
        })
    )
  }

  // ==================== Floating Command & Input Dock ====================

  @Builder
  FloatingInputBar() {
    Column() {
      Row({ space: 6 }) {
        TextInput({ text: this.textInput, placeholder: '输入文字发送到 Mac（支持平板语音输入法）' })
          .layoutWeight(1)
          .height(42)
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
          .onSubmit(() => this.sendTypedText(true, true))

        Button('发送')
          .height(42)
          .fontSize(14)
          .backgroundColor('#334155')
          .fontColor('#F8FAFC')
          .borderRadius(10)
          .padding({ left: 12, right: 12 })
          .onClick(() => this.sendTypedText(false, true))

        Button('发送 ↵')
          .height(42)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .backgroundColor('#2563EB')
          .fontColor('#FFFFFF')
          .borderRadius(10)
          .padding({ left: 12, right: 12 })
          .onClick(() => this.sendTypedText(true, true))

        Button('✕')
          .height(42)
          .fontSize(15)
          .backgroundColor('#1E293B')
          .fontColor('#94A3B8')
          .borderRadius(10)
          .padding({ left: 11, right: 11 })
          .onClick(() => this.toggleCommandDock())
      }
      .width('100%')
    }
    .width('97%')
    .constraintSize({ maxWidth: 960 })
    .padding(8)
    .margin({ bottom: 8 })
    .backgroundColor('#0F172A')
    .border({ width: 1, color: '#334155' })
    .borderRadius(12)
    .shadow({ radius: 22, color: '#000000AA', offsetX: 0, offsetY: 6 })
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      this.ImmersiveFloatingHud()

      if (this.showCommandDock) {
        if (this.hudExpanded) {
          FloatingKeys({
            panelWidth: Math.min(KEY_PANEL_WIDTH, this.screenViewWidth),
            showCmdShortcuts: $showCmdShortcuts,
            sendKey: (code: string, modifiers: string[]) => this.sendKey(code, modifiers),
            rightClick: () => this.rightClick()
          })
          .position({
            x: Math.max(0, Math.min(this.hudPosition(this.hudX, this.screenViewWidth) + (HUD_SIZE - KEY_PANEL_WIDTH) / 2,
              this.screenViewWidth - KEY_PANEL_WIDTH)),
            y: this.hudTop(this.screenViewHeight) + HUD_SIZE + 8
          })
        }
        Column() {
          Blank()
            .hitTestBehavior(HitTestMode.None)
          this.FloatingInputBar()
        }
        .width('100%')
        .height('100%')
        .alignItems(HorizontalAlign.Center)
        .hitTestBehavior(HitTestMode.None)
      }
    }
    .width('100%')
    .height('100%')
    .hitTestBehavior(HitTestMode.None)
    .onAreaChange((_oldVal: Area, area: Area) => {
      this.windowWidth = Number(area.width);
      this.windowHeight = Number(area.height);
      if (this.windowWidth > 0 && this.windowHeight > 0) {
        this.restoreHudPosition();
      }
    })
  }
}
