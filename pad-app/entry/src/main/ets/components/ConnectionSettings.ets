import { pasteboard } from '@kit.BasicServicesKit';
import { APP_VERSION } from '../services/Protocol';
import {
  generateSshKey,
  sshAuthorizeCommand,
  sshAuthorizedKeysLine,
  sshFingerprintOf,
  sshPublicKeyOf
} from '../services/SshKey';
import { BandwidthChart, BandwidthSample } from './BandwidthChart';

export interface QuickHostItem {
  label: string;
  address: string;
}

export const OFFICE_HOST_ADDRESS: string = '192.168.31.30:8765';

export const QUICK_HOSTS: QuickHostItem[] = [
  { label: '办公室', address: OFFICE_HOST_ADDRESS }
];

@Component
export struct ConnectionSettings {
  @Link serverAddress: string;
  @Link sshHost: string;
  @Link sshPortText: string;
  @Link sshUsername: string;
  @Link sshRemotePortText: string;
  @Link @Watch('updatePublicKey') sshPrivateKey: string;
  @Link sshPassphrase: string;
  @Link sshHostFingerprint: string;
  @Link sshRequestsAuthorization: boolean;
  @Link keyboardFocused: boolean;
  @State private sshPublicKey: string = '';
  @State private sshKeyFingerprint: string = '';
  @Prop connectionMode: string;
  @Prop isConnected: boolean;
  /** A session is connecting, connected or retrying. */
  @Prop sessionWanted: boolean;
  @Prop sshErrorText: string;
  @Prop hostSummary: string;
  @Prop hasPermissionWarn: boolean;
  @Prop totalTrafficBytes: number;
  @Prop autoPrivacyCurtainOnConnect: boolean;
  @Prop autoDisplayProfileOnConnect: boolean;
  @Prop activeDisplayProfile: string;
  @Prop downloadRate: string;
  @Prop uploadRate: string;
  @Prop bandwidthSamples: BandwidthSample[] = [];
  @Prop bandwidthHistoryVersion: number = 0;
  @Require selectQuickHost: (address: string) => void = () => {};
  @Require selectSshMode: () => void = () => {};
  @Require dismissKeyboard: () => void = () => {};
  @Require toggleConnect: () => void = () => {};
  @Require persistSshProfile: () => void = () => {};
  @Require requestKeyAuthorization: () => void = () => {};
  @Require resetTrafficStats: () => void = () => {};
  @Require toggleAutoPrivacyCurtainOnConnect: () => void = () => {};
  @Require toggleAutoDisplayProfileOnConnect: () => void = () => {};
  @Require applyDisplayProfile: (profile: string) => void = () => {};

  aboutToAppear(): void {
    this.updatePublicKey();
  }

  private updatePublicKey(): void {
    this.sshPublicKey = sshPublicKeyOf(this.sshPrivateKey);
    this.sshKeyFingerprint = sshFingerprintOf(this.sshPublicKey);
  }

  private requestGenerateKey(): void {
    this.dismissKeyboard();
    if (this.sshPrivateKey.trim().length === 0) {
      this.generateKey();
      return;
    }
    this.getUIContext().showAlertDialog({
      title: '替换现有私钥？',
      message: '旧私钥无法恢复，需要在 Mac 上重新授权新公钥。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '重新生成', fontColor: '#DC2626', action: () => this.generateKey() }
    });
  }

  private generateKey(): void {
    try {
      this.sshPrivateKey = generateSshKey();
    } catch (_e) {
      this.showToast('生成密钥失败');
      return;
    }
    this.sshPassphrase = '';
    this.sshRequestsAuthorization = true;
    // Save at once: the public key may be authorized long before the first connection.
    this.persistSshProfile();
    this.showToast('已生成 Ed25519 密钥，下次直连 Mac 时会请求授权');
  }

  private copyText(text: string, message: string): void {
    pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text))
      .then(() => this.showToast(message))
      .catch(() => this.showToast('复制失败'));
  }

  private showToast(message: string): void {
    this.getUIContext().getPromptAction().showToast({ message, duration: 2200 });
  }

  @Builder
  private KeyButton(label: string, action: () => void, enabled: boolean) {
    Button(label)
      .layoutWeight(1)
      .height(30)
      .fontSize(11)
      .backgroundColor('#1E293B')
      .fontColor('#F8FAFC')
      .borderRadius(7)
      .enabled(enabled)
      .onClick(() => action())
  }

  private formatBytes(bytes: number): string {
    if (bytes < 1024) {
      return `${Math.round(bytes)} B`;
    }
    if (bytes < 1024 * 1024) {
      return `${(bytes / 1024).toFixed(1)} KB`;
    }
    if (bytes < 1024 * 1024 * 1024) {
      return `${(bytes / (1024 * 1024)).toFixed(2)} MB`;
    }
    return `${(bytes / (1024 * 1024 * 1024)).toFixed(2)} GB`;
  }

  build() {
    Column({ space: 12 }) {
      Row() {
        Row({ space: 8 }) {
          Circle({ width: 9, height: 9 })
            .fill(this.isConnected ? '#22C55E' : '#F59E0B')
          Text('连接与网速')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor('#F8FAFC')
        }
        Blank()
        Text(`Pad v${APP_VERSION}`)
          .fontSize(11)
          .fontColor('#64748B')
          .margin({ right: 8 })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Row({ space: 8 }) {
        Text('常用主机')
          .fontSize(12)
          .fontColor('#94A3B8')
        ForEach(QUICK_HOSTS, (item: QuickHostItem) => {
          Button(item.label)
            .height(28)
            .fontSize(12)
            .backgroundColor(
              this.connectionMode === 'direct' && this.serverAddress.trim() === item.address
                ? '#0284C7'
                : '#1E293B'
            )
            .fontColor('#F8FAFC')
            .borderRadius(7)
            .padding({ left: 12, right: 12 })
            .onClick(() => this.selectQuickHost(item.address))
        }, (item: QuickHostItem) => item.address)
        Button('SSH 隧道')
          .height(28)
          .fontSize(12)
          .backgroundColor(this.connectionMode === 'ssh' ? '#0284C7' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(7)
          .padding({ left: 12, right: 12 })
          .onClick(() => this.selectSshMode())
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.connectionMode === 'direct') {
        Row({ space: 8 }) {
          TextInput({ text: this.serverAddress, placeholder: 'Mac mini IP:8765' })
            .layoutWeight(1)
            .height(36)
            .fontSize(13)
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
              this.serverAddress = val;
            })
            .onSubmit(() => {
              this.dismissKeyboard();
              if (!this.sessionWanted) {
                this.toggleConnect();
              }
            })

          Button(this.isConnected ? '断开' : (this.sessionWanted ? '取消' : '连接'))
            .height(36)
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .backgroundColor(this.sessionWanted ? '#DC2626' : '#2563EB')
            .fontColor('#FFFFFF')
            .borderRadius(8)
            .padding({ left: 14, right: 14 })
            .onClick(() => this.toggleConnect())
        }
        .width('100%')
      } else {
        Column({ space: 8 }) {
          Row({ space: 8 }) {
            TextInput({ text: this.sshHost, placeholder: '外网 IP 或域名' })
              .layoutWeight(1)
              .height(34)
              .fontSize(12)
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
                if (val.trim() !== this.sshHost.trim()) {
                  this.sshHostFingerprint = '';
                }
                this.sshHost = val;
              })

            TextInput({ text: this.sshPortText, placeholder: 'SSH 端口' })
              .width(86)
              .height(34)
              .fontSize(12)
              .type(InputType.Number)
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
                if (val.trim() !== this.sshPortText.trim()) {
                  this.sshHostFingerprint = '';
                }
                this.sshPortText = val;
              })
          }
          .width('100%')

          Row({ space: 8 }) {
            TextInput({ text: this.sshUsername, placeholder: 'SSH 用户名 (如 hk)' })
              .layoutWeight(1)
              .height(34)
              .fontSize(12)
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
                this.sshUsername = val;
              })

            TextInput({ text: this.sshRemotePortText, placeholder: '服务端口' })
              .width(86)
              .height(34)
              .fontSize(12)
              .type(InputType.Number)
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
                this.sshRemotePortText = val;
              })
          }
          .width('100%')

          TextArea({
            text: this.sshPrivateKey,
            placeholder: 'SSH 私钥 (粘贴 PEM 原文或 Base64)'
          })
            .width('100%')
            .height(74)
            .fontSize(11)
            .fontColor('#F8FAFC')
            .placeholderColor('#64748B')
            .backgroundColor('#1E293B')
            .borderRadius(8)
            .padding(8)
            .onFocus(() => {
              this.keyboardFocused = true;
            })
            .onBlur(() => {
              this.keyboardFocused = false;
            })
            .onChange((val: string) => {
              if (val !== this.sshPrivateKey) {
                // Only keys generated here are offered without being asked.
                this.sshRequestsAuthorization = false;
              }
              this.sshPrivateKey = val;
            })

          // Replacing the key during a session would make the next reconnect fail.
          if (this.sessionWanted) {
            this.KeyButton('断开后可生成密钥', () => {}, false)
          } else {
            this.KeyButton(this.sshPrivateKey.trim().length === 0 ? '生成 Ed25519 密钥' : '重新生成 Ed25519 密钥',
              () => this.requestGenerateKey(), true)
          }

          if (this.sshPublicKey.length > 0) {
            Text(`${sshAuthorizedKeysLine(this.sshPublicKey)}\n指纹 ${this.sshKeyFingerprint}`)
              .width('100%')
              .fontSize(10)
              .fontColor('#94A3B8')
              .wordBreak(WordBreak.BREAK_ALL)
              .copyOption(CopyOptions.LocalDevice)
            this.KeyButton(this.sshRequestsAuthorization ? '等待 Mac 授权（直连时自动请求）' : '请求 Mac 授权',
              () => this.requestKeyAuthorization(), true)
            Row({ space: 8 }) {
              this.KeyButton('复制授权命令',
                () => this.copyText(sshAuthorizeCommand(this.sshPublicKey), '已复制，请在 Mac 终端执行'), true)
              this.KeyButton('复制公钥', () => this.copyText(sshAuthorizedKeysLine(this.sshPublicKey), '公钥已复制'), true)
            }
            .width('100%')
            Text('直连 Mac 后会自动发送公钥，在 Mac 菜单栏核对指纹并批准即可；也可以在 Mac 上以 SSH 登录用户打开「终端」，执行一次授权命令。')
              .width('100%')
              .fontSize(10)
              .fontColor('#64748B')
          }

          Row({ space: 8 }) {
            TextInput({ text: this.sshPassphrase, placeholder: '私钥口令 (无则留空)' })
              .layoutWeight(1)
              .height(34)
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
                this.sshPassphrase = val;
              })

            Button(this.isConnected ? '断开' : (this.sessionWanted ? '取消' : 'SSH 连接'))
              .height(34)
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .backgroundColor(this.sessionWanted ? '#DC2626' : '#2563EB')
              .fontColor('#FFFFFF')
              .borderRadius(8)
              .padding({ left: 14, right: 14 })
              .onClick(() => this.toggleConnect())
          }
          .width('100%')

          if (this.sshHostFingerprint.length > 0) {
            Row({ space: 6 }) {
              Text(`已信任指纹: ${this.sshHostFingerprint}`)
                .layoutWeight(1)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .fontSize(10)
                .fontColor('#64748B')
              Button('重置')
                .height(22)
                .fontSize(10)
                .backgroundColor('#1E293B')
                .fontColor('#94A3B8')
                .borderRadius(5)
                .padding({ left: 6, right: 6 })
                .onClick(() => {
                  this.sshHostFingerprint = '';
                  this.persistSshProfile();
                })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }

          if (this.sshErrorText.length > 0) {
            Text(this.sshErrorText)
              .fontSize(11)
              .fontColor('#FCA5A5')
              .width('100%')
              .padding(8)
              .backgroundColor('#450A0A')
              .borderRadius(8)
          }
        }
        .width('100%')
      }

      if (this.hostSummary.length > 0) {
        Text(this.hostSummary)
          .fontSize(11)
          .fontColor(this.hasPermissionWarn ? '#FBBF24' : '#94A3B8')
          .width('100%')
          .padding(8)
          .backgroundColor('#0B1120')
          .borderRadius(8)
      }

      Button(this.autoPrivacyCurtainOnConnect ? 'SSH 连接时自动开启遮罩: 开' : 'SSH 连接时自动开启遮罩: 关')
        .width('100%')
        .height(34)
        .fontSize(12)
        .backgroundColor(this.autoPrivacyCurtainOnConnect ? '#7C3AED' : '#1E293B')
        .fontColor('#F8FAFC')
        .borderRadius(8)
        .onClick(() => this.toggleAutoPrivacyCurtainOnConnect())

      Button(this.autoDisplayProfileOnConnect ? '连接时默认 720p 竖屏: 开' : '连接时默认 720p 竖屏: 关')
        .width('100%')
        .height(34)
        .fontSize(12)
        .backgroundColor(this.autoDisplayProfileOnConnect ? '#0284C7' : '#1E293B')
        .fontColor('#F8FAFC')
        .borderRadius(8)
        .onClick(() => this.toggleAutoDisplayProfileOnConnect())

      if (this.isConnected) {
        Row({ space: 6 }) {
          Button('横屏 720p')
            .layoutWeight(1)
            .height(30)
            .fontSize(11)
            .backgroundColor(this.activeDisplayProfile === 'remote_mirrored_720p' ? '#0284C7' : '#1E293B')
            .fontColor('#F8FAFC')
            .borderRadius(7)
            .onClick(() => this.applyDisplayProfile('remote_mirrored_720p'))

          Button('竖屏 720p')
            .layoutWeight(1)
            .height(30)
            .fontSize(11)
            .backgroundColor(this.activeDisplayProfile === 'remote_mirrored_720p_portrait' ? '#0284C7' : '#1E293B')
            .fontColor('#F8FAFC')
            .borderRadius(7)
            .onClick(() => this.applyDisplayProfile('remote_mirrored_720p_portrait'))

          Button('竖屏 1080p')
            .layoutWeight(1)
            .height(30)
            .fontSize(11)
            .backgroundColor(this.activeDisplayProfile === 'remote_mirrored_1080p_portrait' ? '#0284C7' : '#1E293B')
            .fontColor('#F8FAFC')
            .borderRadius(7)
            .onClick(() => this.applyDisplayProfile('remote_mirrored_1080p_portrait'))
        }
        .width('100%')
      }

      Divider().color('#1E293B')

      Row({ space: 10 }) {
        Text(`↓ ${this.downloadRate}`)
          .fontSize(12)
          .fontColor('#38BDF8')
        Text(`↑ ${this.uploadRate}`)
          .fontSize(12)
          .fontColor('#4ADE80')
        Text(`总计 ${this.formatBytes(this.totalTrafficBytes)}`)
          .fontSize(12)
          .fontColor('#CBD5E1')
        Blank()
        if (this.totalTrafficBytes > 0) {
          Button('清零')
            .height(24)
            .fontSize(11)
            .backgroundColor('#1E293B')
            .fontColor('#94A3B8')
            .borderRadius(6)
            .padding({ left: 8, right: 8 })
            .onClick(() => this.resetTrafficStats())
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      BandwidthChart({
        samples: this.bandwidthSamples,
        historyVersion: this.bandwidthHistoryVersion
      })
    }
    .width('100%')
  }
}
