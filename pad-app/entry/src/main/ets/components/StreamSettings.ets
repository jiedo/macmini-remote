import { router } from '@kit.ArkUI';
import { BandwidthChart, BandwidthSample } from './BandwidthChart';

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
  label: '高清流畅',
  width: 1600,
  fps: 15,
  quality: 0.60
};

export const ULTRA_STREAM_PRESET: StreamQualityPreset = {
  id: 'ultra',
  label: '超清',
  width: 1600,
  fps: 30,
  quality: 0.90
};

export const STREAM_PRESETS: StreamQualityPreset[] = [
  { id: 'saver', label: '极省流', width: 640, fps: 1, quality: 0.45 },
  BALANCED_STREAM_PRESET,
  SSH_STREAM_PRESET,
  HD_STREAM_PRESET,
  ULTRA_STREAM_PRESET
];

const STREAM_WIDTH_OPTIONS: number[] = [640, 960, 1280, 1600, 1920];
const STREAM_FPS_OPTIONS: number[] = [1, 2, 4, 8, 15, 30];
const STREAM_QUALITY_OPTIONS: number[] = [0.45, 0.60, 0.75, 0.90];

@Component
export struct StreamSettings {
  @Link autoHdEnabled: boolean;
  @Link showRemoteCursor: boolean;
  @Link invertScroll: boolean;
  @Link swapCtrlCmd: boolean;
  @Prop streamMode: string;
  @Prop streamWidth: number;
  @Prop streamFps: number;
  @Prop streamQuality: number;
  @Prop bandwidthSamples: BandwidthSample[] = [];
  @Prop bandwidthHistoryVersion: number = 0;
  @Require selectStreamPreset: (preset: StreamQualityPreset) => void = () => {};
  @Require applyCustomStreamSettings: (width: number, fps: number, quality: number) => void = () => {};
  @Require scheduleRoiUpdate: (delayMs: number) => void = () => {};
  @Require syncStreamConfig: () => void = () => {};
  @Require closeOverlays: () => void = () => {};

  build() {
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

        BandwidthChart({
          samples: this.bandwidthSamples,
          historyVersion: this.bandwidthHistoryVersion
        })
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

        Button('🎮 打开 Google G9N9N 遥控器检查页')
          .width('100%')
          .height(34)
          .fontSize(12)
          .backgroundColor('#1E293B')
          .fontColor('#38BDF8')
          .border({ width: 1, color: '#334155' })
          .borderRadius(8)
          .onClick(() => {
            this.closeOverlays();
            router.pushUrl({ url: 'pages/RemoteInspector' });
          })
      }
      .width('100%')
    }
    .width('100%')
  }
}
