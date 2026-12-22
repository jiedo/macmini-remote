const METER_WIDTH: number = 180;

/** Non-blocking status pill shown while a voice session is streaming to the Mac. */
@Component
export struct VoicePill {
  @Prop title: string;
  @Prop warning: boolean;
  @Prop levelPercent: number;
  @Prop durationSec: number;

  build() {
    Column({ space: 6 }) {
      Row({ space: 8 }) {
        SymbolGlyph($r('sys.symbol.mic_fill'))
          .fontSize(15)
          .fontColor([this.warning ? '#FBBF24' : '#F87171'])
        Text(this.title)
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.warning ? '#FBBF24' : '#F8FAFC')
        Text(`${this.durationSec.toFixed(1)}s`)
          .fontSize(12)
          .fontColor('#94A3B8')
          .fontFamily('monospace')
      }

      Stack({ alignContent: Alignment.Start }) {
        Row()
          .width(METER_WIDTH)
          .height(6)
          .backgroundColor('#1E293B')
          .borderRadius(3)
        Row()
          .width(Math.max(8, Math.round(METER_WIDTH * Math.max(0, Math.min(100, this.levelPercent)) / 100)))
          .height(6)
          .backgroundColor(this.levelPercent > 90 ? '#EF4444' : '#22C55E')
          .borderRadius(3)
          .animation({ duration: 90, curve: Curve.Linear })
      }
      .width(METER_WIDTH)
      .height(6)
    }
    .padding({ left: 14, right: 14, top: 8, bottom: 8 })
    .backgroundColor('#E60F172A')
    .border({ width: 1, color: this.warning ? '#F59E0B' : '#EF4444' })
    .borderRadius(12)
    .shadow({ radius: 16, color: '#00000099', offsetX: 0, offsetY: 4 })
  }
}
