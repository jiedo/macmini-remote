export interface StreamQualityPreset {
  id: string;
  label: string;
  width: number;
  fps: number;
  quality: number;
}

export const BALANCED_STREAM_PRESET: StreamQualityPreset = {
  id: 'balanced',
  label: '均衡',
  width: 1280,
  fps: 4,
  quality: 0.60
};

export const SSH_STREAM_PRESET: StreamQualityPreset = {
  id: 'ssh_hd',
  label: '清晰',
  width: 1600,
  fps: 4,
  quality: 0.60
};

export const HD_STREAM_PRESET: StreamQualityPreset = {
  id: 'hd',
  label: '2560超清',
  width: 2560,
  fps: 4,
  quality: 0.60
};

export const ULTRA_STREAM_PRESET: StreamQualityPreset = {
  id: 'ultra',
  label: '极清',
  width: 2560,
  fps: 4,
  quality: 0.90
};

export const STREAM_PRESETS: StreamQualityPreset[] = [
  { id: 'saver', label: '极省流', width: 640, fps: 1, quality: 0.45 },
  BALANCED_STREAM_PRESET,
  SSH_STREAM_PRESET,
  HD_STREAM_PRESET,
  ULTRA_STREAM_PRESET
];

// Idle rate of the "自动" frame-rate option; the server raises it to 30 while the user is operating.
const AUTO_BASE_FPS: number = 4;

/** Every preset follows user input except the one that exists purely to save traffic. */
export function isAdaptivePreset(id: string): boolean {
  return id !== 'saver' && STREAM_PRESETS.some((preset: StreamQualityPreset) => preset.id === id);
}

const STREAM_WIDTH_OPTIONS: number[] = [640, 960, 1280, 1600, 1920, 2560, 2940];
const STREAM_FPS_OPTIONS: number[] = [1, 2, 4, 8, 15, 30];
const STREAM_QUALITY_OPTIONS: number[] = [0.25, 0.45, 0.60, 0.75, 0.90];

@Component
export struct StreamSettings {
  @Link autoHdEnabled: boolean;
  @Prop isConnected: boolean;
  @Prop activeDisplayProfile: string;
  @Prop streamMode: string;
  @Prop streamWidth: number;
  @Prop streamFps: number;
  @Prop streamQuality: number;
  @Prop streamAdaptive: boolean;
  @Require applyDisplayProfile: (profile: string) => void = () => {};
  @Require selectStreamPreset: (preset: StreamQualityPreset) => void = () => {};
  @Require applyCustomStreamSettings: (width: number, fps: number, quality: number, adaptive: boolean) => void =
    () => {};
  @Require scheduleRoiUpdate: (delayMs: number) => void = () => {};

  build() {
    Column({ space: 10 }) {
      Row() {
        Text('远端屏幕模式')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor('#F8FAFC')
        Blank()
        Text(
          this.activeDisplayProfile === 'remote_mirrored_1080p_portrait'
            ? '1080×1920 竖屏'
            : (this.activeDisplayProfile === 'remote_mirrored_720p_portrait'
              ? '720×1280 竖屏'
              : '1280×720 横屏')
        )
          .fontSize(11)
          .fontColor('#38BDF8')
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Row({ space: 6 }) {
        Button('横屏 720p')
          .layoutWeight(1)
          .height(32)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .backgroundColor(this.activeDisplayProfile === 'remote_mirrored_720p' ? '#0284C7' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(7)
          .opacity(this.isConnected ? 1 : 0.5)
          .enabled(this.isConnected)
          .onClick(() => this.applyDisplayProfile('remote_mirrored_720p'))

        Button('竖屏 720p')
          .layoutWeight(1)
          .height(32)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .backgroundColor(this.activeDisplayProfile === 'remote_mirrored_720p_portrait' ? '#0284C7' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(7)
          .opacity(this.isConnected ? 1 : 0.5)
          .enabled(this.isConnected)
          .onClick(() => this.applyDisplayProfile('remote_mirrored_720p_portrait'))

        Button('竖屏 1080p')
          .layoutWeight(1)
          .height(32)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .backgroundColor(this.activeDisplayProfile === 'remote_mirrored_1080p_portrait' ? '#0284C7' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(7)
          .opacity(this.isConnected ? 1 : 0.5)
          .enabled(this.isConnected)
          .onClick(() => this.applyDisplayProfile('remote_mirrored_1080p_portrait'))
      }
      .width('100%')

      Divider().color('#1E293B')

      Row() {
        Text('分辨率与画质')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor('#F8FAFC')
        Blank()
        Text(`${this.streamWidth}px · ${this.streamAdaptive ? '自动' : `${this.streamFps}`}F · ${Math.round(this.streamQuality * 100)}%`)
          .fontSize(11)
          .fontColor('#38BDF8')
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
        ForEach(STREAM_PRESETS, (preset: StreamQualityPreset) => {
          Button(preset.label)
            .height(28)
            .fontSize(11)
            .backgroundColor(this.streamMode === preset.id ? '#0284C7' : '#1E293B')
            .fontColor('#F8FAFC')
            .borderRadius(6)
            .padding({ left: 8, right: 8 })
            .margin({ right: 5, bottom: 4 })
            .onClick(() => this.selectStreamPreset(preset))
        }, (preset: StreamQualityPreset) => preset.id)
      }
      .width('100%')

      Row({ space: 6 }) {
        Text('宽度')
          .fontSize(11)
          .fontColor('#94A3B8')
          .width(30)
          .margin({ top: 5 })
        Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
          ForEach(STREAM_WIDTH_OPTIONS, (w: number) => {
            Button(`${w}`)
              .height(26)
              .fontSize(11)
              .backgroundColor(this.streamWidth === w ? '#334155' : '#0B1120')
              .fontColor(this.streamWidth === w ? '#38BDF8' : '#CBD5E1')
              .borderRadius(6)
              .padding({ left: 8, right: 8 })
              .margin({ right: 6, bottom: 4 })
              .onClick(() => this.applyCustomStreamSettings(
                w, this.streamFps, this.streamQuality, this.streamAdaptive))
          }, (w: number) => `w_${w}`)
        }
        .layoutWeight(1)
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)

      Row({ space: 6 }) {
        Text('FPS')
          .fontSize(11)
          .fontColor('#94A3B8')
          .width(30)
        Button('自动')
          .height(26)
          .fontSize(11)
          .backgroundColor(this.streamAdaptive ? '#334155' : '#0B1120')
          .fontColor(this.streamAdaptive ? '#4ADE80' : '#CBD5E1')
          .borderRadius(6)
          .padding({ left: 10, right: 10 })
          .onClick(() => this.applyCustomStreamSettings(
            this.streamWidth, AUTO_BASE_FPS, this.streamQuality, true))
        ForEach(STREAM_FPS_OPTIONS, (f: number) => {
          Button(`${f}`)
            .height(26)
            .fontSize(11)
            .backgroundColor(!this.streamAdaptive && this.streamFps === f ? '#334155' : '#0B1120')
            .fontColor(!this.streamAdaptive && this.streamFps === f ? '#4ADE80' : '#CBD5E1')
            .borderRadius(6)
            .padding({ left: 10, right: 10 })
            .onClick(() => this.applyCustomStreamSettings(this.streamWidth, f, this.streamQuality, false))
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
            .padding({ left: 8, right: 8 })
            .onClick(() => this.applyCustomStreamSettings(
              this.streamWidth, this.streamFps, q, this.streamAdaptive))
        }, (q: number) => `q_${q}`)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Divider().color('#1E293B')

      Button(this.autoHdEnabled ? '局部高清 ROI: 开' : '局部高清 ROI: 关')
        .width('100%')
        .height(34)
        .fontSize(12)
        .backgroundColor(this.autoHdEnabled ? '#15803D' : '#1E293B')
        .fontColor('#F8FAFC')
        .borderRadius(8)
        .onClick(() => {
          this.autoHdEnabled = !this.autoHdEnabled;
          this.scheduleRoiUpdate(0);
        })
    }
    .width('100%')
  }
}
