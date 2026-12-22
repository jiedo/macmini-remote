import { window } from '@kit.ArkUI';
import { hapticFirm, hapticTap } from '../services/Haptics';
import { PadVoiceState } from '../services/PadVoiceController';
import { getRemoteActionById } from '../services/RemoteControlService';

const HUD_KEY_LONG_VOICE: number = 96;
const HUD_KEY_LONG_ENTER: number = 72;
const HUD_KEY_LONG_STATUS: number = 52;
const HUD_KEY_SIZE: number = 44;
const HUD_KEY_COLLAPSE: number = 32;
const HUD_GAP: number = 4;
// voice + backspace + enter + 3 custom + more + status + collapse + 2 dividers + 10 gaps + 2*5 padding
const HUD_EXPANDED_LONG: number = HUD_KEY_LONG_VOICE + HUD_KEY_LONG_ENTER + HUD_KEY_LONG_STATUS
  + HUD_KEY_SIZE * 5 + HUD_KEY_COLLAPSE + 2 + HUD_GAP * 10 + 10;
const HUD_EXPANDED_SHORT: number = 52;
const HUD_COMPACT_SIZE: number = 48;
const HUD_EDGE_MARGIN: number = 4;
const HUD_PORTRAIT_EDGE_MARGIN: number = 3;
const HUD_SNAP_DISTANCE: number = 24;
export const PORTRAIT_HUD_RESERVED_WIDTH: number = HUD_EXPANDED_SHORT + HUD_PORTRAIT_EDGE_MARGIN;

const MORE_PANEL_WIDTH: number = 248;
const MORE_PANEL_HEIGHT: number = 264;
const MORE_PANEL_GAP: number = 8;

const REPEAT_DELAY_MS: number = 400;
const REPEAT_INTERVAL_MS: number = 55;

interface HudPoint {
  x: number;
  y: number;
}

/** User-assignable key: tap runs the action, long press opens the key editor. */
@Component
struct HudCustomKey {
  @Prop actionId: string;
  onRun: () => void = () => {};
  onEdit: () => void = () => {};

  build() {
    Text(getRemoteActionById(this.actionId).shortLabel)
      .width(HUD_KEY_SIZE)
      .height(HUD_KEY_SIZE)
      .textAlign(TextAlign.Center)
      .maxLines(1)
      .minFontSize(9)
      .maxFontSize(14)
      .fontWeight(FontWeight.Medium)
      .fontColor('#F8FAFC')
      .backgroundColor('#1E293B')
      .borderRadius(10)
      .clickEffect({ level: ClickEffectLevel.MIDDLE })
      .accessibilityText(getRemoteActionById(this.actionId).label)
      .gesture(
        GestureGroup(GestureMode.Exclusive,
          LongPressGesture({ repeat: false, duration: 550 })
            .onAction(() => {
              hapticFirm();
              this.onEdit();
            }),
          TapGesture()
            .onAction(() => {
              hapticTap();
              this.onRun();
            })
        )
      )
  }
}

@Component
struct HudMoreItem {
  icon: Resource = $r('sys.symbol.gearshape');
  @Prop label: string;
  @Prop active: boolean = false;
  @Prop dimmed: boolean = false;
  onRun: () => void = () => {};

  build() {
    Row({ space: 8 }) {
      SymbolGlyph(this.icon)
        .fontSize(20)
        .fontColor(['#F8FAFC'])
      Text(this.label)
        .layoutWeight(1)
        .fontSize(13)
        .fontColor('#F8FAFC')
        .maxLines(1)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 12, right: 8 })
    .backgroundColor(this.active ? '#0284C7' : '#1E293B')
    .borderRadius(10)
    .opacity(this.dimmed ? 0.5 : 1)
    .clickEffect({ level: ClickEffectLevel.MIDDLE })
    .onClick(() => {
      hapticTap();
      this.onRun();
    })
  }
}

@Component
export struct FloatingHud {
  @Prop activePopover: string;
  @Prop downloadRate: string;
  @Prop @Watch('onConnectionChange') isConnected: boolean;
  @Prop statusText: string;
  @Prop screenViewWidth: number;
  @Prop screenViewHeight: number;
  @Prop @Watch('onBlackBarSideChange') portraitBlackBarSide: string;
  @Prop voiceState: PadVoiceState;
  @Prop micLockedOn: boolean;
  @Prop downlinkAudioOn: boolean;
  @Prop privacyCurtainOn: boolean;
  @Prop activeDisplayProfile: string;
  @Prop hasUnlockPassword: boolean;
  @Prop unlockingScreen: boolean;
  @Prop customKeys: string[];
  @Require getWindowRect: () => window.Rect | undefined = () => undefined;
  @Require togglePopover: (name: string) => void = () => {};
  @Require voicePress: () => void = () => {};
  @Require voiceRelease: () => void = () => {};
  @Require voiceCancel: () => void = () => {};
  @Require toggleMicLock: () => void = () => {};
  @Require toggleDownlinkAudio: () => void = () => {};
  @Require togglePrivacyCurtain: () => void = () => {};
  @Require togglePortraitResolution: () => void = () => {};
  @Require lockRemoteScreen: () => void = () => {};
  @Require unlockRemoteScreen: () => void = () => {};
  @Require sendKey: (code: string, modifiers: string[]) => void = () => {};
  @Require runAction: (actionId: string) => void = () => {};
  @Require loadPosition: (orientation: string) => string = () => '';
  @Require savePosition: (orientation: string, value: string) => void = () => {};

  @State hudExpanded: boolean = true;
  @State moreOpen: boolean = false;
  @State isPortrait: boolean = false;
  @State hudX: number = -1;
  @State hudY: number = 8;
  private hudStartX: number = 0;
  private hudStartY: number = 0;
  private hudPositionKey: string = '';
  private windowWidth: number = 0;
  private windowHeight: number = 0;
  private repeatTimer: number = -1;
  // Hold-style keys own the touch, so finger drift must not drag the HUD away.
  private holdKeyDown: boolean = false;

  aboutToDisappear(): void {
    this.stopBackspace();
  }

  private onConnectionChange(): void {
    if (!this.isConnected) {
      this.stopBackspace();
      this.moreOpen = false;
    }
  }

  private onBlackBarSideChange(): void {
    if (this.isPortrait && this.windowWidth > 0 && this.windowHeight > 0) {
      this.applyStoredOrDockPosition('portrait');
    }
  }

  // ==================== Position ====================

  private dockPoint(): HudPoint {
    if (!this.isPortrait) {
      return {
        x: Math.max(0, (this.windowWidth - HUD_COMPACT_SIZE) / 2),
        y: HUD_EDGE_MARGIN + this.insetY()
      };
    }
    return {
      x: this.portraitBlackBarSide === 'left'
        ? HUD_PORTRAIT_EDGE_MARGIN + this.insetX()
        : Math.max(0, this.windowWidth - HUD_COMPACT_SIZE - HUD_PORTRAIT_EDGE_MARGIN - this.insetX()),
      y: Math.max(0, (this.windowHeight - HUD_COMPACT_SIZE) / 2)
    };
  }

  private applyStoredOrDockPosition(key: string): void {
    const parts = this.loadPosition(key).split(',');
    const rx = Number.parseFloat(parts[0]);
    const ry = parts.length > 1 ? Number.parseFloat(parts[1]) : Number.NaN;
    if (Number.isFinite(rx) && Number.isFinite(ry)) {
      this.moveHud(rx * this.windowWidth, ry * this.windowHeight);
      return;
    }
    const dock = this.dockPoint();
    this.hudX = dock.x;
    this.hudY = dock.y;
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
    this.isPortrait = !landscape;
    this.hudExpanded = true;
    this.moreOpen = false;
    this.applyStoredOrDockPosition(key);
  }

  private commitHudPosition(): void {
    if (this.hudPositionKey.length === 0 || this.windowWidth <= 0 || this.windowHeight <= 0) {
      return;
    }
    const dock = this.dockPoint();
    if (Math.hypot(this.hudX - dock.x, this.hudY - dock.y) <= HUD_SNAP_DISTANCE) {
      // Dropping near the dock snaps back and forgets the custom position.
      this.hudX = dock.x;
      this.hudY = dock.y;
      this.savePosition(this.hudPositionKey, '');
      return;
    }
    this.savePosition(this.hudPositionKey,
      `${(this.hudX / this.windowWidth).toFixed(4)},${(this.hudY / this.windowHeight).toFixed(4)}`);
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

  // Keep the compact anchor when expansion near an edge shifts the bar inward.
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

  private clampPanel(value: number, extent: number, size: number): number {
    return Math.max(MORE_PANEL_GAP, Math.min(value, extent - size - MORE_PANEL_GAP));
  }

  private morePanelLeft(): number {
    const left = this.hudLeft(this.screenViewWidth);
    if (this.isPortrait) {
      return left > this.screenViewWidth / 2
        ? left - MORE_PANEL_GAP - MORE_PANEL_WIDTH
        : left + HUD_EXPANDED_SHORT + MORE_PANEL_GAP;
    }
    return this.clampPanel(left + HUD_EXPANDED_LONG - MORE_PANEL_WIDTH, this.screenViewWidth, MORE_PANEL_WIDTH);
  }

  private morePanelTop(): number {
    const top = this.hudTop(this.screenViewHeight);
    if (this.isPortrait) {
      return this.clampPanel(top + HUD_EXPANDED_LONG - MORE_PANEL_HEIGHT, this.screenViewHeight, MORE_PANEL_HEIGHT);
    }
    return top > this.screenViewHeight / 2
      ? top - MORE_PANEL_GAP - MORE_PANEL_HEIGHT
      : top + HUD_EXPANDED_SHORT + MORE_PANEL_GAP;
  }

  // ==================== Key behaviour ====================

  private startBackspace(): void {
    this.stopBackspace();
    this.holdKeyDown = true;
    hapticTap();
    this.sendKey('backspace', []);
    this.repeatTimer = setTimeout(() => {
      this.repeatTimer = setInterval(() => this.sendKey('backspace', []), REPEAT_INTERVAL_MS);
    }, REPEAT_DELAY_MS);
  }

  private stopBackspace(): void {
    this.holdKeyDown = false;
    if (this.repeatTimer >= 0) {
      // Timeout and interval ids share one id space, so clearing both is safe.
      clearTimeout(this.repeatTimer);
      clearInterval(this.repeatTimer);
      this.repeatTimer = -1;
    }
  }

  private runMore(action: () => void): void {
    this.moreOpen = false;
    action();
  }

  private voiceColor(): string {
    return this.voiceState !== 'idle' ? '#DC2626' : '#15803D';
  }

  // ==================== UI ====================

  @Builder
  HudDivider() {
    Row()
      .width(this.isPortrait ? 24 : 1)
      .height(this.isPortrait ? 1 : 24)
      .backgroundColor('#334155')
  }

  @Builder
  ExpandedHudItems() {
    Column({ space: 1 }) {
      SymbolGlyph($r('sys.symbol.mic_fill'))
        .fontSize(20)
        .fontColor(['#FFFFFF'])
      Text(this.voiceState === 'idle' ? '语音' : (this.voiceState === 'latched' ? '结束' : '松开'))
        .fontSize(10)
        .fontColor('#FFFFFF')
    }
    .width(this.isPortrait ? HUD_KEY_SIZE : HUD_KEY_LONG_VOICE)
    .height(this.isPortrait ? HUD_KEY_LONG_VOICE : HUD_KEY_SIZE)
    .justifyContent(FlexAlign.Center)
    .backgroundColor(this.voiceColor())
    .borderRadius(10)
    .opacity(this.isConnected ? 1 : 0.55)
    .animation({ duration: 120 })
    .accessibilityText('语音输入，按住说话，轻点锁定')
    .onTouch((event: TouchEvent) => {
      if (event.type === TouchType.Down) {
        this.holdKeyDown = true;
        hapticFirm();
        this.voicePress();
      } else if (event.type === TouchType.Up) {
        this.holdKeyDown = false;
        this.voiceRelease();
      } else if (event.type === TouchType.Cancel) {
        this.holdKeyDown = false;
        this.voiceCancel();
      }
    })

    Row() {
      SymbolGlyph($r('sys.symbol.delete_left'))
        .fontSize(21)
        .fontColor(['#F8FAFC'])
    }
    .width(HUD_KEY_SIZE)
    .height(HUD_KEY_SIZE)
    .justifyContent(FlexAlign.Center)
    .backgroundColor('#1E293B')
    .borderRadius(10)
    .clickEffect({ level: ClickEffectLevel.MIDDLE })
    .accessibilityText('删除，长按连续删除')
    .onTouch((event: TouchEvent) => {
      if (event.type === TouchType.Down) {
        this.startBackspace();
      } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        this.stopBackspace();
      }
    })

    Text('↵')
      .width(this.isPortrait ? HUD_KEY_SIZE : HUD_KEY_LONG_ENTER)
      .height(this.isPortrait ? HUD_KEY_LONG_ENTER : HUD_KEY_SIZE)
      .textAlign(TextAlign.Center)
      .fontSize(20)
      .fontWeight(FontWeight.Medium)
      .fontColor('#FFFFFF')
      .backgroundColor('#1D4ED8')
      .borderRadius(10)
      .clickEffect({ level: ClickEffectLevel.MIDDLE })
      .accessibilityText('回车')
      .onClick(() => {
        hapticTap();
        this.sendKey('enter', []);
      })

    this.HudDivider()

    ForEach(this.customKeys, (actionId: string) => {
      HudCustomKey({
        actionId: actionId,
        onRun: () => this.runAction(actionId),
        onEdit: () => {
          this.moreOpen = false;
          if (this.activePopover !== 'input') {
            this.togglePopover('input');
          }
        }
      })
    }, (actionId: string, index: number) => `${index}_${actionId}`)

    this.HudDivider()

    Row() {
      SymbolGlyph($r('sys.symbol.dot_grid_2x2'))
        .fontSize(21)
        .fontColor(['#F8FAFC'])
    }
    .width(HUD_KEY_SIZE)
    .height(HUD_KEY_SIZE)
    .justifyContent(FlexAlign.Center)
    .backgroundColor(this.moreOpen ? '#2563EB' : '#1E293B')
    .borderRadius(10)
    .clickEffect({ level: ClickEffectLevel.MIDDLE })
    .accessibilityText('更多功能')
    .onClick(() => {
      hapticTap();
      this.moreOpen = !this.moreOpen;
    })

    Column({ space: 3 }) {
      Circle({ width: 7, height: 7 })
        .fill(this.isConnected ? '#22C55E' : '#F59E0B')
      Text(this.isConnected ? `↓${this.downloadRate}` : this.statusText)
        .fontSize(10)
        .fontColor('#E2E8F0')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width(this.isPortrait ? HUD_KEY_SIZE : HUD_KEY_LONG_STATUS)
    .height(this.isPortrait ? HUD_KEY_LONG_STATUS : HUD_KEY_SIZE)
    .justifyContent(FlexAlign.Center)
    .backgroundColor(this.activePopover === 'connection' ? '#2563EB' : '#1E293B')
    .borderRadius(10)
    .clickEffect({ level: ClickEffectLevel.MIDDLE })
    .accessibilityText('连接设置')
    .onClick(() => {
      hapticTap();
      this.moreOpen = false;
      this.togglePopover('connection');
    })

    Text('−')
      .width(this.isPortrait ? HUD_KEY_SIZE : HUD_KEY_COLLAPSE)
      .height(this.isPortrait ? HUD_KEY_COLLAPSE : HUD_KEY_SIZE)
      .textAlign(TextAlign.Center)
      .fontSize(22)
      .fontColor('#94A3B8')
      .accessibilityText('收起浮窗')
      .onClick(() => {
        hapticTap();
        this.moreOpen = false;
        this.hudExpanded = false;
      })
  }

  @Builder
  ExpandedHud() {
    Flex({
      direction: this.isPortrait ? FlexDirection.Column : FlexDirection.Row,
      justifyContent: FlexAlign.SpaceBetween,
      alignItems: ItemAlign.Center
    }) {
      this.ExpandedHudItems()
    }
    .width(this.expandedWidth())
    .height(this.expandedHeight())
    .padding(this.isPortrait ? { top: 5, bottom: 5 } : { left: 5, right: 5 })
    .backgroundColor('#0F172A')
    .border({ width: 1, color: '#334155' })
    .borderRadius(14)
    .shadow({ radius: 18, color: '#00000088', offsetX: 0, offsetY: 6 })
  }

  @Builder
  MorePanel() {
    Grid() {
      GridItem() {
        HudMoreItem({
          icon: $r('sys.symbol.speaker_wave_2'),
          label: 'Mac 声音',
          active: this.downlinkAudioOn,
          dimmed: !this.isConnected,
          onRun: () => this.toggleDownlinkAudio()
        })
      }

      GridItem() {
        HudMoreItem({
          icon: $r('sys.symbol.mic'),
          label: '麦克风常开',
          active: this.micLockedOn,
          dimmed: !this.isConnected,
          onRun: () => this.toggleMicLock()
        })
      }

      GridItem() {
        HudMoreItem({
          icon: $r('sys.symbol.eye_slash'),
          label: '隐私遮罩',
          active: this.privacyCurtainOn,
          dimmed: !this.isConnected,
          onRun: () => this.togglePrivacyCurtain()
        })
      }

      GridItem() {
        HudMoreItem({
          icon: $r('sys.symbol.rectangle_on_rectangle'),
          label: this.activeDisplayProfile === 'remote_mirrored_1080p_portrait' ? '竖屏 1080' : '竖屏 720',
          active: this.activeDisplayProfile === 'remote_mirrored_1080p_portrait',
          dimmed: !this.isConnected,
          onRun: () => this.togglePortraitResolution()
        })
      }

      GridItem() {
        HudMoreItem({
          icon: $r('sys.symbol.lock'),
          label: '锁屏',
          dimmed: !this.isConnected,
          onRun: () => this.runMore(() => this.lockRemoteScreen())
        })
      }

      GridItem() {
        HudMoreItem({
          icon: $r('sys.symbol.lock_open'),
          label: '解锁',
          active: this.unlockingScreen,
          dimmed: !this.isConnected || !this.hasUnlockPassword,
          onRun: () => this.runMore(() => this.unlockRemoteScreen())
        })
      }

      GridItem() {
        HudMoreItem({
          icon: $r('sys.symbol.keyboard'),
          label: 'Fn 单击',
          dimmed: !this.isConnected,
          onRun: () => this.sendKey('fn', [])
        })
      }

      GridItem() {
        HudMoreItem({
          icon: $r('sys.symbol.gearshape'),
          label: '设置',
          onRun: () => this.runMore(() => this.togglePopover('settings'))
        })
      }
    }
    .columnsTemplate('1fr 1fr')
    .rowsTemplate('1fr 1fr 1fr 1fr')
    .columnsGap(8)
    .rowsGap(8)
    .width(MORE_PANEL_WIDTH)
    .height(MORE_PANEL_HEIGHT)
    .padding(10)
    .backgroundColor('#0F172A')
    .border({ width: 1, color: '#334155' })
    .borderRadius(14)
    .shadow({ radius: 18, color: '#00000088', offsetX: 0, offsetY: 6 })
    .position({ x: this.morePanelLeft(), y: this.morePanelTop() })
    .transition(TransitionEffect.OPACITY.combine(TransitionEffect.scale({ x: 0.94, y: 0.94 }))
      .animation({ duration: 140, curve: Curve.EaseOut }))
    .onTouch((event: TouchEvent) => event.stopPropagation())
    .onMouse((event: MouseEvent) => event.stopPropagation())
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
          .border({ width: 1.5, color: this.voiceState !== 'idle' ? '#EF4444' : '#FFFFFF' })
          .borderRadius(10)
          .accessibilityText('展开浮窗')
          .onClick(() => {
            hapticTap();
            this.hudExpanded = true;
          })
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
      PanGesture({ fingers: 1, direction: PanDirection.All, distance: 8 })
        .onActionStart(() => {
          this.moreOpen = false;
          const insetX = this.hudExpanded ? this.insetX() : 0;
          const insetY = this.hudExpanded ? this.insetY() : 0;
          this.hudStartX = this.hudLeft(this.windowWidth) + insetX;
          this.hudStartY = this.hudTop(this.windowHeight) + insetY;
        })
        .onActionUpdate((event: GestureEvent) => {
          this.moveHud(this.hudStartX + event.offsetX, this.hudStartY + event.offsetY);
        })
        .onActionEnd(() => this.commitHudPosition())
        .onActionCancel(() => this.commitHudPosition())
    )
    .onGestureJudgeBegin((gestureInfo: GestureInfo, _event: BaseGestureEvent): GestureJudgeResult => {
      if (this.holdKeyDown && gestureInfo.type === GestureControl.GestureType.PAN_GESTURE) {
        return GestureJudgeResult.REJECT;
      }
      return GestureJudgeResult.CONTINUE;
    })
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      if (this.moreOpen) {
        // Tap anywhere outside the panel to dismiss it.
        Column()
          .width('100%')
          .height('100%')
          .onTouch((event: TouchEvent) => event.stopPropagation())
          .onMouse((event: MouseEvent) => event.stopPropagation())
          .onClick(() => {
            this.moreOpen = false;
          })
        this.MorePanel()
      }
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
