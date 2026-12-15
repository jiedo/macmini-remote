@Component
export struct AudioSettings {
  @Link pttPressed: boolean;
  @Prop micLockedOn: boolean;
  @Prop downlinkAudioOn: boolean;
  @Require setMicActive: (enable: boolean) => void = () => {};
  @Require toggleMicLock: () => void = () => {};
  @Require toggleDownlinkAudio: () => void = () => {};

  build() {
    Column({ space: 10 }) {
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
    .width('100%')
  }
}
