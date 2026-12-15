import { router } from '@kit.ArkUI';

@Component
export struct InputSettings {
  @Link showRemoteCursor: boolean;
  @Link invertScroll: boolean;
  @Link swapCtrlCmd: boolean;
  @Require syncStreamConfig: () => void = () => {};
  @Require closeOverlays: () => void = () => {};

  build() {
    Column({ space: 10 }) {
      Text('鼠标与键盘')
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor('#F8FAFC')
        .width('100%')

      Row({ space: 8 }) {
        Button(this.showRemoteCursor ? '远程光标: 显示' : '远程光标: 隐藏')
          .layoutWeight(1)
          .height(34)
          .fontSize(12)
          .backgroundColor(!this.showRemoteCursor ? '#0284C7' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(8)
          .onClick(() => {
            this.showRemoteCursor = !this.showRemoteCursor;
            this.syncStreamConfig();
          })

        Button(this.invertScroll ? '滚轮: 反转' : '滚轮: 默认')
          .layoutWeight(1)
          .height(34)
          .fontSize(12)
          .backgroundColor(this.invertScroll ? '#0284C7' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(8)
          .onClick(() => {
            this.invertScroll = !this.invertScroll;
          })
      }
      .width('100%')

      Button(this.swapCtrlCmd ? '键位: Ctrl→⌘' : '键位: 标准 Meta→⌘')
        .width('100%')
        .height(34)
        .fontSize(12)
        .backgroundColor(this.swapCtrlCmd ? '#0284C7' : '#1E293B')
        .fontColor('#F8FAFC')
        .borderRadius(8)
        .onClick(() => {
          this.swapCtrlCmd = !this.swapCtrlCmd;
        })

      Divider().color('#1E293B')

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
}
