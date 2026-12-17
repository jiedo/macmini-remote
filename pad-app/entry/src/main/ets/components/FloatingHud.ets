import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';

const HUD_EXPANDED_LONG: number = 650;
const HUD_EXPANDED_SHORT: number = 52;
const HUD_COMPACT_SIZE: number = 48;

@Component
export struct FloatingHud {
  @Prop activePopover: string;
  @Prop downloadRate: string;
  @Prop isConnected: boolean;
  @Prop statusText: string;
  @Prop screenViewWidth: number;
  @Prop screenViewHeight: number;
  @Prop micLockedOn: boolean;
  @Prop pttPressed: boolean;
  @Prop downlinkAudioOn: boolean;
  @Prop privacyCurtainOn: boolean;
  @Prop hasUnlockPassword: boolean;
  @Prop unlockingScreen: boolean;
  @Require getWindowRect: () => window.Rect | undefined = () => undefined;
  @Require togglePopover: (name: string) => void = () => {};
  @Require toggleMicLock: () => void = () => {};
  @Require toggleDownlinkAudio: () => void = () => {};
  @Require togglePrivacyCurtain: () => void = () => {};
  @Require lockRemoteScreen: () => void = () => {};
  @Require unlockRemoteScreen: () => void = () => {};
  @Require sendKey: (code: string, modifiers: string[]) => void = () => {};

  @State hudExpanded: boolean = false;
  @State isPortrait: boolean = false;
  @State hudX: number = -1;
  @State hudY: number = 8;
  private hudStartX: number = 0;
  private hudStartY: number = 0;
  private hudStore: preferences.Preferences | null = null;
  private hudPositionKey: string = '';
  private windowWidth: number = 0;
  private windowHeight: number = 0;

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
    this.isPortrait = !landscape;
    const key = landscape ? 'landscape' : 'portrait';
    if (key === this.hudPositionKey) {
      return;
    }
    this.hudPositionKey = key;
    if (landscape) {
      this.hudX = Math.max(0, (this.windowWidth - HUD_COMPACT_SIZE) / 2);
      this.hudY = 8;
    } else {
      this.hudX = Math.max(0, this.windowWidth - HUD_COMPACT_SIZE - 4);
      this.hudY = Math.max(0, (this.windowHeight - HUD_COMPACT_SIZE) / 2);
    }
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

  private expandedWidth(): number {
    return this.isPortrait ? HUD_EXPANDED_SHORT : HUD_EXPANDED_LONG;
  }

  private expandedHeight(): number {
    return this.isPortrait ? HUD_EXPANDED_LONG : HUD_EXPANDED_SHORT;
  }

  private insetX(): number {
    return (this.expandedWidth() - HUD_COMPACT_SIZE) / 2;
  }

  private insetY(): number {
    return (this.expandedHeight() - HUD_COMPACT_SIZE) / 2;
  }

  // Keep the compact anchor when expansion near an edge shifts the grid inward.
  private hudPosition(anchor: number, extent: number, expandedSize: number, inset: number): number {
    const size = this.hudExpanded ? expandedSize : HUD_COMPACT_SIZE;
    return Math.max(0, Math.min(anchor - (this.hudExpanded ? inset : 0), extent - size));
  }

  private hudLeft(width: number): number {
    return this.hudPosition(this.hudX, width, this.expandedWidth(), this.insetX());
  }

  private hudTop(height: number): number {
    return this.hudPosition(this.hudY, height, this.expandedHeight(), this.insetY());
  }

  @Builder
  HudFunctionKeyButton(label: string, code: string, modifiers: string[] = []) {
    Button(label, { type: ButtonType.Normal })
      .hudButtonStyle()
      .fontSize(13)
      .fontWeight(FontWeight.Medium)
      .fontColor('#F8FAFC')
      .backgroundColor('#1E293B')
      .onClick(() => this.sendKey(code, modifiers))
  }

  @Builder
  ExpandedHudItems() {
    Button('🎤', { type: ButtonType.Normal })
      .hudButtonStyle()
      .fontSize(17)
      .fontColor('#F8FAFC')
      .backgroundColor(this.micLockedOn || this.pttPressed ? '#15803D' : '#1E293B')
      .onClick(() => this.toggleMicLock())
    Button(this.downlinkAudioOn ? '🔊' : '🔇', { type: ButtonType.Normal })
      .hudButtonStyle()
      .fontSize(17)
      .fontColor('#F8FAFC')
      .backgroundColor(this.downlinkAudioOn ? '#0284C7' : '#1E293B')
      .onClick(() => this.toggleDownlinkAudio())
    Button('🕶', { type: ButtonType.Normal })
      .hudButtonStyle()
      .fontSize(17)
      .fontColor('#F8FAFC')
      .backgroundColor(this.privacyCurtainOn ? '#7C3AED' : '#1E293B')
      .onClick(() => this.togglePrivacyCurtain())
    Button('🔒', { type: ButtonType.Normal })
      .hudButtonStyle()
      .fontSize(17)
      .fontColor('#F8FAFC')
      .backgroundColor('#1E293B')
      .accessibilityText('锁屏')
      .onClick(() => this.lockRemoteScreen())
    Button('🔓', { type: ButtonType.Normal })
      .hudButtonStyle()
      .fontSize(17)
      .fontColor('#F8FAFC')
      .backgroundColor(this.unlockingScreen ? '#0F766E' : '#1E293B')
      .opacity(this.hasUnlockPassword ? 1 : 0.65)
      .accessibilityText('输入解锁密码')
      .onClick(() => this.unlockRemoteScreen())
    Button('⚙', { type: ButtonType.Normal })
      .hudButtonStyle()
      .fontSize(17)
      .fontColor('#F8FAFC')
      .backgroundColor(this.activePopover === 'settings' || this.activePopover === 'input' || this.activePopover === 'audio' ? '#2563EB' : '#1E293B')
      .onClick(() => this.togglePopover('settings'))
    Button('⌃D', { type: ButtonType.Normal })
      .hudButtonStyle()
      .fontSize(13)
      .fontWeight(FontWeight.Medium)
      .fontColor('#F8FAFC')
      .backgroundColor('#1E293B')
      .accessibilityText('Ctrl+D')
      .onClick(() => this.sendKey('d', ['ctrl']))
    this.HudFunctionKeyButton('Fn', 'fn')
    this.HudFunctionKeyButton('F14', 'f14')
    Button('⌫', { type: ButtonType.Normal })
      .hudButtonStyle()
      .fontSize(16)
      .fontColor('#F8FAFC')
      .backgroundColor('#1E293B')
      .accessibilityText('删除')
      .onClick(() => this.sendKey('backspace', []))
    Button('↵', { type: ButtonType.Normal })
      .width(this.isPortrait ? 42 : 88)
      .height(this.isPortrait ? 88 : 42)
      .padding(0)
      .borderRadius(10)
      .fontSize(17)
      .fontWeight(FontWeight.Medium)
      .fontColor('#FFFFFF')
      .backgroundColor('#1D4ED8')
      .accessibilityText('回车')
      .onClick(() => this.sendKey('enter', []))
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
    Text('−')
      .width(42)
      .height(42)
      .textAlign(TextAlign.Center)
      .fontSize(24)
      .fontColor('#94A3B8')
      .accessibilityText('收起浮窗')
      .onClick(() => { this.hudExpanded = false; })
  }

  @Builder
  ExpandedHud() {
    if (this.isPortrait) {
      Column({ space: 4 }) {
        this.ExpandedHudItems()
      }
      .width(HUD_EXPANDED_SHORT)
      .height(HUD_EXPANDED_LONG)
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
      .backgroundColor('#0F172A')
      .border({ width: 1, color: '#334155' })
      .borderRadius(15)
      .shadow({ radius: 18, color: '#00000088', offsetX: 0, offsetY: 6 })
    } else {
      Row({ space: 4 }) {
        this.ExpandedHudItems()
      }
      .width(HUD_EXPANDED_LONG)
      .height(HUD_EXPANDED_SHORT)
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .backgroundColor('#0F172A')
      .border({ width: 1, color: '#334155' })
      .borderRadius(15)
      .shadow({ radius: 18, color: '#00000088', offsetX: 0, offsetY: 6 })
    }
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
          .border({ width: 1.5, color: '#FFFFFF' })
          .borderRadius(10)
          .accessibilityText('展开浮窗')
          .onClick(() => { this.hudExpanded = true; })
      }
    }
    .width(this.hudExpanded ? this.expandedWidth() : HUD_COMPACT_SIZE)
    .height(this.hudExpanded ? this.expandedHeight() : HUD_COMPACT_SIZE)
    .position({
      x: this.hudLeft(this.screenViewWidth),
      y: this.hudTop(this.screenViewHeight)
    })
    .hitTestBehavior(HitTestMode.Default)
    .onTouch((event: TouchEvent) => event.stopPropagation())
    .onMouse((event: MouseEvent) => event.stopPropagation())
    .priorityGesture(
      PanGesture({ fingers: 1, direction: PanDirection.All, distance: 5 })
        .onActionStart(() => {
          const insetX = this.hudExpanded ? this.insetX() : 0;
          const insetY = this.hudExpanded ? this.insetY() : 0;
          this.hudStartX = this.hudLeft(this.windowWidth) + insetX;
          this.hudStartY = this.hudTop(this.windowHeight) + insetY;
        })
        .onActionUpdate((event: GestureEvent) => {
          this.moveHud(this.hudStartX + event.offsetX, this.hudStartY + event.offsetY);
        })
        .onActionEnd(() => {
          this.saveHudPosition();
        })
    )
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      this.ImmersiveFloatingHud()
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
