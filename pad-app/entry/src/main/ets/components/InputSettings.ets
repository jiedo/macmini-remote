import { router } from '@kit.ArkUI';

@Component
export struct InputSettings {
  @Link showRemoteCursor: boolean;
  @Link invertScroll: boolean;
  @Link swapCtrlCmd: boolean;
  @Link keyboardFocused: boolean;
  @Prop @Watch('onUnlockPasswordChanged') unlockPassword: string = '';
  @Require syncStreamConfig: () => void = () => {};
  @Require closeOverlays: () => void = () => {};
  @Require dismissKeyboard: () => void = () => {};
  @Require saveUnlockPassword: (password: string) => void = () => {};

  @State private unlockPasswordDraft: string = '';

  aboutToAppear(): void {
    this.unlockPasswordDraft = this.unlockPassword;
  }

  private onUnlockPasswordChanged(): void {
    this.unlockPasswordDraft = this.unlockPassword;
  }

  private commitUnlockPassword(): void {
    this.dismissKeyboard();
    this.saveUnlockPassword(this.unlockPasswordDraft);
  }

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

      Row() {
        Text('锁屏解锁密码')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor('#F8FAFC')
        Blank()
        Text(this.unlockPassword.length > 0 ? '已配置' : '未配置')
          .fontSize(11)
          .fontColor(this.unlockPassword.length > 0 ? '#22C55E' : '#64748B')
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Row({ space: 8 }) {
        TextInput({ text: this.unlockPasswordDraft, placeholder: '输入 Mac 锁屏解锁密码' })
          .layoutWeight(1)
          .height(36)
          .fontSize(12)
          .type(InputType.Password)
          .fontColor('#F8FAFC')
          .placeholderColor('#64748B')
          .backgroundColor('#1E293B')
          .borderRadius(8)
          .padding({ left: 10, right: 10 })
          .onFocus(() => {
            this.keyboardFocused = true;
          })
          .onBlur(() => {
            this.keyboardFocused = false;
          })
          .onChange((val: string) => {
            this.unlockPasswordDraft = val;
          })
          .onSubmit(() => {
            this.commitUnlockPassword();
          })

        Button('保存')
          .height(36)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .backgroundColor('#2563EB')
          .fontColor('#FFFFFF')
          .borderRadius(8)
          .padding({ left: 12, right: 12 })
          .onClick(() => {
            this.commitUnlockPassword();
          })

        if (this.unlockPassword.length > 0) {
          Button('清除')
            .height(36)
            .fontSize(12)
            .backgroundColor('#1E293B')
            .fontColor('#F87171')
            .borderRadius(8)
            .padding({ left: 10, right: 10 })
            .onClick(() => {
              this.unlockPasswordDraft = '';
              this.dismissKeyboard();
              this.saveUnlockPassword('');
            })
        }
      }
      .width('100%')

      Text('点击浮窗 🔓 按钮时，自动输入已保存的密码并回车解锁')
        .fontSize(11)
        .fontColor('#94A3B8')
        .width('100%')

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
