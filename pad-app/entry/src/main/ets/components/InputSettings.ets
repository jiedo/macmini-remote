import { router } from '@kit.ArkUI';
import {
  cloneBindingsWithUpdate,
  createDefaultRemoteConfig,
  getBindingActionId,
  getRemoteActionById,
  REMOTE_ACTION_CATALOG,
  REMOTE_MAPPABLE_BUTTONS,
  RemoteActionButtonId,
  RemoteActionSpec,
  RemoteButtonMeta,
  RemoteControlConfig,
  RemoteControlProfile
} from '../services/RemoteControlService';
import {
  createInitialRemoteVoiceStatus,
  RemoteVoiceStatus
} from '../services/RemoteVoiceService';

@Component
export struct InputSettings {
  @Link showRemoteCursor: boolean;
  @Link invertScroll: boolean;
  @Link swapCtrlCmd: boolean;
  @Link keyboardFocused: boolean;
  @Prop @Watch('onUnlockPasswordChanged') unlockPassword: string = '';
  @Prop remoteConfig: RemoteControlConfig = createDefaultRemoteConfig();
  @Prop remoteLearnedDeviceId: number = -1;
  @Prop remoteVoiceEnabled: boolean = true;
  @Prop remoteVoiceGainDb: number = 6;
  @Prop remoteVoiceStatus: RemoteVoiceStatus = createInitialRemoteVoiceStatus();
  @Prop hudCustomKeys: string[];
  @Require onUpdateHudKey: (slot: number, actionId: string) => void = () => {};
  @Require syncStreamConfig: () => void = () => {};
  @Require closeOverlays: () => void = () => {};
  @Require dismissKeyboard: () => void = () => {};
  @Require saveUnlockPassword: (password: string) => void = () => {};
  @Require onUpdateRemoteConfig: (next: RemoteControlConfig, showHud: boolean) => void = () => {};
  @Require onResetRemoteConfig: () => void = () => {};
  @Require onToggleRemoteVoice: () => void = () => {};
  @Require onConnectRemoteVoice: () => void = () => {};
  @Require onCycleRemoteVoiceGain: () => void = () => {};

  @State private unlockPasswordDraft: string = '';
  @State private showMappingEditor: boolean = false;
  @State private editingButtonId: string = '';
  @State private editingHudSlot: number = -1;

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

  private getActiveProfile(): RemoteControlProfile {
    for (let i = 0; i < this.remoteConfig.profiles.length; i++) {
      if (this.remoteConfig.profiles[i].id === this.remoteConfig.activeProfileId) {
        return this.remoteConfig.profiles[i];
      }
    }
    return this.remoteConfig.profiles[0];
  }

  private toggleRemoteEnabled(): void {
    this.onUpdateRemoteConfig({
      enabled: !this.remoteConfig.enabled,
      activeProfileId: this.remoteConfig.activeProfileId,
      profiles: this.remoteConfig.profiles,
    }, false);
  }

  private selectRemoteProfile(profileId: string): void {
    this.editingButtonId = '';
    this.onUpdateRemoteConfig({
      enabled: this.remoteConfig.enabled,
      activeProfileId: profileId,
      profiles: this.remoteConfig.profiles,
    }, true);
  }

  private updateButtonBinding(buttonId: RemoteActionButtonId, actionId: string): void {
    const activeId = this.remoteConfig.activeProfileId;
    const nextProfiles: RemoteControlProfile[] = this.remoteConfig.profiles.map((p: RemoteControlProfile) => {
      if (p.id !== activeId) {
        return p;
      }
      return {
        id: p.id,
        name: p.name,
        shortName: p.shortName,
        bindings: cloneBindingsWithUpdate(p.bindings, buttonId, actionId),
      };
    });
    this.editingButtonId = '';
    this.onUpdateRemoteConfig({
      enabled: this.remoteConfig.enabled,
      activeProfileId: activeId,
      profiles: nextProfiles,
    }, false);
  }

  private remoteVoiceBadgeText(): string {
    switch (this.remoteVoiceStatus.state) {
      case 'ready':
        return this.remoteVoiceStatus.isSpeaking
          ? '语音中 (Fn)'
          : `已就绪${this.remoteVoiceStatus.deviceName.length > 0 ? ` · ${this.remoteVoiceStatus.deviceName}` : ''}`;
      case 'connecting':
        return '连接中...';
      case 'no_permission':
        return '需蓝牙权限';
      case 'bt_off':
        return '蓝牙未开';
      case 'not_found':
        return '未发现 G9N9N';
      case 'disabled':
        return '已关闭';
      default:
        return this.remoteVoiceStatus.detail || '未连接';
    }
  }

  private remoteVoiceBadgeColor(): string {
    if (this.remoteVoiceStatus.isSpeaking) {
      return '#F87171';
    }
    if (this.remoteVoiceStatus.state === 'ready') {
      return '#22C55E';
    }
    if (this.remoteVoiceStatus.state === 'connecting') {
      return '#38BDF8';
    }
    if (this.remoteVoiceStatus.state === 'no_permission' || this.remoteVoiceStatus.state === 'bt_off') {
      return '#FBBF24';
    }
    return '#94A3B8';
  }

  @Builder
  HudKeyEditor() {
    Row() {
      Text('浮窗自定义键')
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor('#F8FAFC')
      Blank()
      Text(this.editingHudSlot >= 0 ? '选择动作' : '点按修改')
        .fontSize(11)
        .fontColor('#94A3B8')
    }
    .width('100%')

    Row({ space: 8 }) {
      ForEach(this.hudCustomKeys, (actionId: string, index: number) => {
        Button(getRemoteActionById(actionId).shortLabel, { type: ButtonType.Normal })
          .layoutWeight(1)
          .height(44)
          .fontSize(14)
          .backgroundColor(this.editingHudSlot === index ? '#0284C7' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(8)
          .onClick(() => {
            this.editingHudSlot = this.editingHudSlot === index ? -1 : index;
          })
      }, (actionId: string, index: number) => `${index}_${actionId}`)
    }
    .width('100%')

    if (this.editingHudSlot >= 0) {
      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(REMOTE_ACTION_CATALOG, (act: RemoteActionSpec) => {
          Text(act.label)
            .fontSize(12)
            .fontColor(this.hudCustomKeys[this.editingHudSlot] === act.id ? '#FFFFFF' : '#CBD5E1')
            .padding({ left: 10, right: 10, top: 9, bottom: 9 })
            .margin({ right: 6, bottom: 6 })
            .backgroundColor(this.hudCustomKeys[this.editingHudSlot] === act.id ? '#2563EB' : '#1E293B')
            .borderRadius(8)
            .onClick(() => {
              const slot = this.editingHudSlot;
              this.editingHudSlot = -1;
              this.onUpdateHudKey(slot, act.id);
            })
        }, (act: RemoteActionSpec) => `hud_${act.id}`)
      }
      .width('100%')
    }

    Divider().color('#1E293B')
  }

  build() {
    Column({ space: 10 }) {
      this.HudKeyEditor()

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

      // ==================== Remote Control (Pure Short-Press Profiles) ====================
      Row() {
        Text('蓝牙遥控器控 Mac')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor('#F8FAFC')
        Blank()
        Text(this.remoteLearnedDeviceId >= 0 ? `已识别 #${this.remoteLearnedDeviceId}` : '按 Input/OK 自动识别')
          .fontSize(11)
          .fontColor(this.remoteLearnedDeviceId >= 0 ? '#22C55E' : '#94A3B8')
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Row({ space: 8 }) {
        Button(this.remoteConfig.enabled ? '遥控器转发: 开启' : '遥控器转发: 关闭')
          .layoutWeight(1)
          .height(34)
          .fontSize(12)
          .backgroundColor(this.remoteConfig.enabled ? '#0284C7' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(8)
          .onClick(() => {
            this.toggleRemoteEnabled();
          })

        Button(this.showMappingEditor ? '收起映射' : '自定义映射')
          .height(34)
          .fontSize(12)
          .backgroundColor(this.showMappingEditor ? '#334155' : '#1E293B')
          .fontColor('#E2E8F0')
          .borderRadius(8)
          .padding({ left: 12, right: 12 })
          .onClick(() => {
            this.showMappingEditor = !this.showMappingEditor;
            if (!this.showMappingEditor) {
              this.editingButtonId = '';
            }
          })
      }
      .width('100%')

      // Profile selector tabs (Input key cycles these)
      Row({ space: 6 }) {
        ForEach(this.remoteConfig.profiles, (profile: RemoteControlProfile) => {
          Button(profile.shortName)
            .layoutWeight(1)
            .height(32)
            .fontSize(12)
            .fontWeight(this.remoteConfig.activeProfileId === profile.id ? FontWeight.Medium : FontWeight.Normal)
            .backgroundColor(this.remoteConfig.activeProfileId === profile.id ? '#2563EB' : '#1E293B')
            .fontColor(this.remoteConfig.activeProfileId === profile.id ? '#FFFFFF' : '#CBD5E1')
            .borderRadius(8)
            .onClick(() => {
              this.selectRemoteProfile(profile.id);
            })
        }, (profile: RemoteControlProfile) => profile.id)
      }
      .width('100%')

      Text('按遥控器 Input 键可循环切换以上模式，所有按键均为纯短按即时触发')
        .fontSize(11)
        .fontColor('#94A3B8')
        .width('100%')

      // ==================== Remote Voice (ATVV -> Fn for Doubao IME) ====================
      Row() {
        Text('遥控器语音 (豆包 Fn)')
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor('#E2E8F0')
        Blank()
        Text(this.remoteVoiceBadgeText())
          .fontSize(11)
          .fontColor(this.remoteVoiceBadgeColor())
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Row({ space: 6 }) {
        Button(this.remoteVoiceEnabled ? '语音→Fn: 开启' : '语音→Fn: 关闭')
          .layoutWeight(1)
          .height(32)
          .fontSize(12)
          .backgroundColor(this.remoteVoiceEnabled ? '#0284C7' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(8)
          .onClick(() => {
            this.onToggleRemoteVoice();
          })

        Button(this.remoteVoiceStatus.state === 'ready' ? '重连语音' : '连接语音')
          .height(32)
          .fontSize(12)
          .backgroundColor(this.remoteVoiceStatus.state === 'no_permission' ? '#D97706' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(8)
          .padding({ left: 10, right: 10 })
          .onClick(() => {
            this.onConnectRemoteVoice();
          })

        Button(`+${this.remoteVoiceGainDb}dB`)
          .height(32)
          .fontSize(12)
          .backgroundColor('#1E293B')
          .fontColor('#FBBF24')
          .borderRadius(8)
          .padding({ left: 10, right: 10 })
          .onClick(() => {
            this.onCycleRemoteVoiceGain();
          })
      }
      .width('100%')

      Text('按住 G9N9N 语音键：自动按住 Mac Fn 键并推流遥控器麦克风到 BlackHole 2ch，松开上屏')
        .fontSize(11)
        .fontColor('#94A3B8')
        .width('100%')

      if (this.showMappingEditor) {
        Column({ space: 6 }) {
          Row() {
            Text(`当前模式: ${this.getActiveProfile().name}`)
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor('#38BDF8')
            Blank()
            Text('恢复默认')
              .fontSize(11)
              .fontColor('#F87171')
              .onClick(() => {
                this.editingButtonId = '';
                this.onResetRemoteConfig();
              })
          }
          .width('100%')

          ForEach(REMOTE_MAPPABLE_BUTTONS, (btn: RemoteButtonMeta) => {
            Column({ space: 4 }) {
              Row() {
                Text(btn.label)
                  .fontSize(12)
                  .fontColor('#CBD5E1')
                Blank()
                Text(getRemoteActionById(getBindingActionId(this.getActiveProfile().bindings, btn.id)).label)
                  .fontSize(11)
                  .fontColor(this.editingButtonId === btn.id ? '#38BDF8' : '#F8FAFC')
                  .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                  .backgroundColor(this.editingButtonId === btn.id ? '#0C4A6E' : '#0F172A')
                  .border({ width: 1, color: this.editingButtonId === btn.id ? '#38BDF8' : '#334155' })
                  .borderRadius(6)
              }
              .width('100%')
              .padding({ left: 8, right: 8, top: 6, bottom: 6 })
              .backgroundColor('#1E293B')
              .borderRadius(8)
              .onClick(() => {
                this.editingButtonId = this.editingButtonId === btn.id ? '' : btn.id;
              })

              if (this.editingButtonId === btn.id) {
                Flex({ wrap: FlexWrap.Wrap }) {
                  ForEach(REMOTE_ACTION_CATALOG, (act: RemoteActionSpec) => {
                    Text(act.label)
                      .fontSize(11)
                      .fontColor(
                        getBindingActionId(this.getActiveProfile().bindings, btn.id) === act.id
                          ? '#FFFFFF'
                          : '#CBD5E1'
                      )
                      .padding({ left: 8, right: 8, top: 5, bottom: 5 })
                      .margin({ right: 6, bottom: 6 })
                      .backgroundColor(
                        getBindingActionId(this.getActiveProfile().bindings, btn.id) === act.id
                          ? '#2563EB'
                          : '#0F172A'
                      )
                      .border({ width: 1, color: '#334155' })
                      .borderRadius(6)
                      .onClick(() => {
                        this.updateButtonBinding(btn.id, act.id);
                      })
                  }, (act: RemoteActionSpec) => act.id)
                }
                .width('100%')
                .padding({ left: 4, right: 4, top: 4, bottom: 2 })
              }
            }
            .width('100%')
          }, (btn: RemoteButtonMeta) => btn.id)
        }
        .width('100%')
        .padding(8)
        .backgroundColor('#0B1120')
        .border({ width: 1, color: '#1E293B' })
        .borderRadius(10)
      }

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

      Text('点击浮窗「更多 → 解锁」时，自动输入已保存的密码并回车解锁')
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
