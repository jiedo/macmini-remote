import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { router } from '@kit.ArkUI';
import { PcmClipPlayer } from '../services/AtvvAudioPlayer';
import {
  BleDeviceItem,
  createEmptyHardwareInfo,
  G9N9NBleInspector,
  G9N9NHardwareInfo,
  G9N9N_BUTTONS,
  getKeyCodeName,
  mapKeyCodeToRemoteButton,
  RemoteButtonId,
} from '../services/RemoteInspectorService';

const TAG = 'RemoteInspectorUI';
const DOMAIN = 0x0002;
const MAX_LOGS = 120;

interface ButtonHitState {
  count: number;
  pressed: boolean;
  lastSource: string;
  lastDetail: string;
}

interface InspectorLogItem {
  id: number;
  time: string;
  channel: string;
  message: string;
}

@Entry
@Component
struct RemoteInspector {
  @State hasKeyFocus: boolean = false;
  @State interceptBackKey: boolean = true;
  @State totalKeyEvents: number = 0;
  @State unmappedKeyEvents: number = 0;
  @State lastRawSummary: string = '等待遥控器按键输入...';
  @State detectedCount: number = 0;
  @State buttonStates: Record<string, ButtonHitState> = {};

  @State btStateText: string = '未检查';
  @State btDevices: BleDeviceItem[] = [];
  @State hwInfo: G9N9NHardwareInfo = createEmptyHardwareInfo();
  @State logs: InspectorLogItem[] = [];

  @State isVoiceRecording: boolean = false;
  @State voiceLevelPercent: number = 0;
  @State voiceDurationSec: number = 0;
  @State hasVoiceClip: boolean = false;
  @State isPlayingVoice: boolean = false;
  @State autoPlayVoice: boolean = true;
  @State voiceGainDb: number = 6;

  private bleInspector: G9N9NBleInspector | null = null;
  private voicePlayer: PcmClipPlayer = new PcmClipPlayer();
  private lastVoiceClipPcm: Uint8Array = new Uint8Array(0);
  private lastKeyEventSig: string = '';
  private nextLogId: number = 1;

  aboutToAppear(): void {
    this.resetButtonStates();
    this.bleInspector = new G9N9NBleInspector({
      onLog: (channel: string, message: string) => {
        this.appendLog(channel, message);
      },
      onHardwareUpdate: (info: G9N9NHardwareInfo) => {
        this.hwInfo = info;
      },
      onButtonDetected: (buttonId: RemoteButtonId, isDown: boolean, source: string, detail: string) => {
        this.recordButtonHit(buttonId, isDown, source, detail);
      },
      onVoiceStreamUpdate: (isRecording: boolean, levelPercent: number, durationSec: number) => {
        this.isVoiceRecording = isRecording;
        this.voiceLevelPercent = levelPercent;
        this.voiceDurationSec = durationSec;
      },
      onVoiceClipReady: (pcmBytes: Uint8Array, durationSec: number) => {
        this.lastVoiceClipPcm = pcmBytes;
        this.voiceDurationSec = durationSec;
        this.hasVoiceClip = pcmBytes.length > 0;
        if (this.autoPlayVoice && pcmBytes.length > 0) {
          this.playRecordedVoice();
        }
      },
    });
    this.bleInspector.setVoiceGainDb(this.voiceGainDb);
    this.btStateText = this.bleInspector.getBluetoothStateText();
    this.appendLog('SYS', '遥控器检查页已就绪：可直接按 G9N9N 任意键，或点击右侧扫描 BLE GATT');
  }

  onPageShow(): void {
    this.requestCaptureFocus();
  }

  aboutToDisappear(): void {
    this.voicePlayer.stop();
    this.bleInspector?.disconnect();
    this.bleInspector = null;
  }

  private playRecordedVoice(): void {
    if (this.lastVoiceClipPcm.length === 0) {
      return;
    }
    this.appendLog('AUDIO', `开始回放解码语音 (${this.voiceDurationSec.toFixed(2)}s, 16kHz PCM16LE)`);
    this.voicePlayer.play(this.lastVoiceClipPcm, (playing: boolean) => {
      this.isPlayingVoice = playing;
    });
  }

  private stopRecordedVoice(): void {
    this.voicePlayer.stop().then(() => {
      this.isPlayingVoice = false;
    });
  }

  private cycleVoiceGain(): void {
    if (this.voiceGainDb === 0) {
      this.voiceGainDb = 6;
    } else if (this.voiceGainDb === 6) {
      this.voiceGainDb = 12;
    } else {
      this.voiceGainDb = 0;
    }
    this.bleInspector?.setVoiceGainDb(this.voiceGainDb);
  }

  onBackPress(): boolean {
    if (!this.interceptBackKey) {
      return false;
    }
    this.totalKeyEvents += 1;
    this.lastRawSummary = '[BACK] onBackPress() 拦截到返回键';
    this.appendLog('BACK', 'onBackPress() 触发（遥控器返回键或系统返回）');
    this.recordButtonHit('back', true, 'BACK', 'onBackPress');
    setTimeout(() => {
      this.recordButtonHit('back', false, 'BACK', 'onBackPress');
    }, 180);
    return true;
  }

  private resetButtonStates(): void {
    const fresh: Record<string, ButtonHitState> = {};
    for (let i = 0; i < G9N9N_BUTTONS.length; i++) {
      const id = G9N9N_BUTTONS[i].id;
      fresh[id] = {
        count: 0,
        pressed: false,
        lastSource: '',
        lastDetail: '',
      };
    }
    this.buttonStates = fresh;
    this.detectedCount = 0;
  }

  private requestCaptureFocus(): void {
    try {
      const ok = focusControl.requestFocus('remote_key_capture');
      if (ok) {
        this.hasKeyFocus = true;
      }
      this.appendLog('SYS', ok ? '已请求按键捕获焦点 (成功)' : '已请求按键捕获焦点 (等待组件获焦)');
    } catch (err) {
      this.appendLog('SYS', `请求焦点异常: ${JSON.stringify(err)}`);
    }
  }

  private formatNow(): string {
    const d = new Date();
    const hh = d.getHours().toString().padStart(2, '0');
    const mm = d.getMinutes().toString().padStart(2, '0');
    const ss = d.getSeconds().toString().padStart(2, '0');
    const ms = d.getMilliseconds().toString().padStart(3, '0');
    return `${hh}:${mm}:${ss}.${ms}`;
  }

  private appendLog(channel: string, message: string): void {
    hilog.info(DOMAIN, TAG, '[%{public}s] %{public}s', channel, message);
    const entry: InspectorLogItem = {
      id: this.nextLogId++,
      time: this.formatNow(),
      channel,
      message,
    };
    const next = [entry, ...this.logs];
    if (next.length > MAX_LOGS) {
      next.length = MAX_LOGS;
    }
    this.logs = next;
  }

  private recordButtonHit(buttonId: RemoteButtonId, isDown: boolean, source: string, detail: string): void {
    const prev = this.buttonStates[buttonId];
    // Volume/Mute keys may have DOWN consumed by HarmonyOS and only deliver UP to the app.
    const upOnlyHit = !isDown && !(prev && prev.pressed);
    const shouldIncrement = isDown || upOnlyHit;
    const nextCount = shouldIncrement ? ((prev ? prev.count : 0) + 1) : (prev ? prev.count : 0);
    const updated: Record<string, ButtonHitState> = {};
    let detected = 0;
    for (let i = 0; i < G9N9N_BUTTONS.length; i++) {
      const id = G9N9N_BUTTONS[i].id;
      if (id === buttonId) {
        updated[id] = {
          count: nextCount,
          pressed: isDown,
          lastSource: source,
          lastDetail: detail,
        };
      } else {
        updated[id] = this.buttonStates[id] ?? { count: 0, pressed: false, lastSource: '', lastDetail: '' };
      }
      if (updated[id].count > 0) {
        detected += 1;
      }
    }
    this.buttonStates = updated;
    this.detectedCount = detected;
  }

  private handleKeyEvent(event: KeyEvent, hookName: string): boolean {
    const sig = `${event.timestamp}_${event.keyCode}_${event.type}`;
    if (sig === this.lastKeyEventSig) {
      event.stopPropagation();
      return true;
    }
    this.lastKeyEventSig = sig;

    const isDown = event.type === KeyType.Down;
    const typeLabel = isDown ? 'DOWN' : 'UP';
    const keyCode = event.keyCode;
    const keyName = getKeyCodeName(keyCode);
    const mapped = mapKeyCodeToRemoteButton(keyCode);

    if (isDown) {
      this.totalKeyEvents += 1;
      if (mapped === null) {
        this.unmappedKeyEvents += 1;
      }
    }

    const summary = `${typeLabel} code=${keyCode} (${keyName}) text="${event.keyText}" src=${event.keySource} dev=${event.deviceId} [${hookName}]`;
    this.lastRawSummary = summary;
    this.appendLog('KEY', mapped ? `${summary} -> G9N9N:${mapped}` : `${summary} (未映射按键)`);

    if (mapped !== null) {
      this.recordButtonHit(mapped, isDown, 'KEY', `${keyCode}`);
    }

    event.stopPropagation();
    return true;
  }

  private async scanBluetoothDevices(): Promise<void> {
    if (!this.bleInspector) {
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    const granted = await this.bleInspector.requestBluetoothPermission(ctx);
    this.btStateText = this.bleInspector.getBluetoothStateText();
    if (!granted) {
      return;
    }
    this.btDevices = this.bleInspector.listDevices();
  }

  private clearAll(): void {
    this.resetButtonStates();
    this.totalKeyEvents = 0;
    this.unmappedKeyEvents = 0;
    this.lastRawSummary = '已清空记录，等待遥控器按键输入...';
    this.logs = [];
    this.appendLog('SYS', '记录已清空');
  }

  private getButtonState(id: RemoteButtonId): ButtonHitState {
    return this.buttonStates[id] ?? { count: 0, pressed: false, lastSource: '', lastDetail: '' };
  }

  @Builder
  RemoteKeyTile(id: RemoteButtonId, title: string, subtitle: string, tileHeight: number = 54) {
    Column({ space: 2 }) {
      Text(title)
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.getButtonState(id).pressed ? '#FFFFFF' : (this.getButtonState(id).count > 0 ? '#86EFAC' : '#E2E8F0'))
      Text(
        this.getButtonState(id).count > 0
          ? `${this.getButtonState(id).lastSource}:${this.getButtonState(id).lastDetail} (×${this.getButtonState(id).count})`
          : subtitle
      )
        .fontSize(10)
        .fontColor(this.getButtonState(id).pressed ? '#E0F2FE' : (this.getButtonState(id).count > 0 ? '#4ADE80' : '#64748B'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .layoutWeight(1)
    .height(tileHeight)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .padding({ left: 6, right: 6 })
    .backgroundColor(
      this.getButtonState(id).pressed
        ? '#2563EB'
        : (this.getButtonState(id).count > 0 ? '#052E16' : '#111827')
    )
    .border({
      width: 1,
      color: this.getButtonState(id).pressed
        ? '#60A5FA'
        : (this.getButtonState(id).count > 0 ? '#22C55E' : '#1E293B'),
    })
    .borderRadius(10)
  }

  @Builder
  TopHeader() {
    Row({ space: 10 }) {
      Button('← 返回')
        .height(34)
        .fontSize(13)
        .backgroundColor('#1E293B')
        .fontColor('#F8FAFC')
        .borderRadius(8)
        .padding({ left: 12, right: 12 })
        .focusable(false)
        .onClick(() => {
          router.back();
        })

      Column({ space: 2 }) {
        Text('Google G9N9N 遥控器检查')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor('#F8FAFC')
        Text('同时检测 HarmonyOS 系统按键事件 (KeyEvent) 与 BLE GATT / ATVV 硬件通道')
          .fontSize(11)
          .fontColor('#94A3B8')
      }
      .alignItems(HorizontalAlign.Start)

      Blank()

      Text(this.hasKeyFocus ? '● 按键焦点正常' : '○ 未获焦(点击左侧区域)')
        .fontSize(11)
        .fontColor(this.hasKeyFocus ? '#4ADE80' : '#FBBF24')
        .padding({ left: 10, right: 10, top: 6, bottom: 6 })
        .backgroundColor(this.hasKeyFocus ? '#052E16' : '#451A03')
        .borderRadius(999)

      Text(`已测 ${this.detectedCount} / ${G9N9N_BUTTONS.length} 键`)
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor('#38BDF8')
        .padding({ left: 10, right: 10, top: 6, bottom: 6 })
        .backgroundColor('#0C4A6E')
        .borderRadius(999)

      Button('清空记录')
        .height(32)
        .fontSize(12)
        .backgroundColor('#1E293B')
        .fontColor('#CBD5E1')
        .borderRadius(8)
        .padding({ left: 12, right: 12 })
        .focusable(false)
        .onClick(() => this.clearAll())
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 12, bottom: 10 })
    .backgroundColor('#0F172A')
    .border({ width: { bottom: 1 }, color: '#1E293B' })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  LeftKeyMatrixPanel() {
    Column({ space: 10 }) {
      // Control bar
      Row({ space: 8 }) {
        Button('重新获取焦点')
          .height(32)
          .fontSize(12)
          .backgroundColor('#1D4ED8')
          .fontColor('#FFFFFF')
          .borderRadius(8)
          .focusable(false)
          .onClick(() => this.requestCaptureFocus())

        Button(this.interceptBackKey ? '拦截返回键: 开' : '拦截返回键: 关')
          .height(32)
          .fontSize(12)
          .backgroundColor(this.interceptBackKey ? '#15803D' : '#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(8)
          .focusable(false)
          .onClick(() => {
            this.interceptBackKey = !this.interceptBackKey;
          })

        if (this.hwInfo.hasAtvvService) {
          Button('ATVV 开麦测试')
            .height(32)
            .fontSize(12)
            .backgroundColor('#7C3AED')
            .fontColor('#FFFFFF')
            .borderRadius(8)
            .focusable(false)
            .onClick(() => {
              this.bleInspector?.sendAtvvMicOpen();
            })
        }
      }
      .width('100%')

      // Live raw key readout banner
      Column({ space: 4 }) {
        Row() {
          Text('最近捕获的原始事件')
            .fontSize(11)
            .fontColor('#94A3B8')
          Blank()
          Text(`总计 ${this.totalKeyEvents} 次 · 未映射 ${this.unmappedKeyEvents}`)
            .fontSize(11)
            .fontColor('#64748B')
        }
        .width('100%')

        Text(this.lastRawSummary)
          .fontSize(12)
          .fontColor('#38BDF8')
          .fontFamily('monospace')
          .width('100%')
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .padding(10)
      .backgroundColor('#0B1120')
      .border({ width: 1, color: '#1E293B' })
      .borderRadius(10)

      // G9N9N physical layout grid
      Scroll() {
        Column({ space: 8 }) {
          // Row 1: Power & Input
          Row({ space: 8 }) {
            this.RemoteKeyTile('power', '电源', '0x019E', 48)
            this.RemoteKeyTile('input', '输入源', '0x0089', 48)
          }
          .width('100%')

          // Row 2: D-Pad Up
          Row({ space: 8 }) {
            Blank().layoutWeight(1)
            this.RemoteKeyTile('up', '↑ 上', '0x0042', 52)
            Blank().layoutWeight(1)
          }
          .width('100%')

          // Row 3: D-Pad Left / OK / Right
          Row({ space: 8 }) {
            this.RemoteKeyTile('left', '← 左', '0x0044', 56)
            this.RemoteKeyTile('ok', 'OK 确认', '0x0041', 56)
            this.RemoteKeyTile('right', '→ 右', '0x0045', 56)
          }
          .width('100%')

          // Row 4: D-Pad Down
          Row({ space: 8 }) {
            Blank().layoutWeight(1)
            this.RemoteKeyTile('down', '↓ 下', '0x0043', 52)
            Blank().layoutWeight(1)
          }
          .width('100%')

          // Row 5: Back / Voice / Home
          Row({ space: 8 }) {
            this.RemoteKeyTile('back', '返回', '0x0224', 50)
            this.RemoteKeyTile('voice', '语音键', 'ATVV / 0x0221', 50)
            this.RemoteKeyTile('home', '主页', '0x0223', 50)
          }
          .width('100%')

          // Row 6: Volume+ / Mute / Volume-
          Row({ space: 8 }) {
            this.RemoteKeyTile('volume_up', '音量 +', '0x00E9', 48)
            this.RemoteKeyTile('mute', '静音', '0x00E2', 48)
            this.RemoteKeyTile('volume_down', '音量 -', '0x00EA', 48)
          }
          .width('100%')

          // Row 7: YouTube / Netflix
          Row({ space: 8 }) {
            this.RemoteKeyTile('youtube', 'YouTube', '0x0077', 48)
            this.RemoteKeyTile('netflix', 'Netflix', '0x0078', 48)
          }
          .width('100%')

          Text('说明：如果按下方向键/OK 时此页完全没有新增 [KEY] 日志，同时右侧 BLE GATT 识别出 0x011B 或 26.0/26.7 短包批次，说明方向键在系统 HID 层被丢弃。')
            .fontSize(11)
            .fontColor('#64748B')
            .width('100%')
            .margin({ top: 4 })
        }
        .width('100%')
      }
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
    }
    .layoutWeight(5)
    .height('100%')
    .padding(14)
    .backgroundColor('#0F172A')
    .border({ width: 1, color: '#1E293B' })
    .borderRadius(12)
  }

  @Builder
  InfoCell(label: string, value: string) {
    Column({ space: 2 }) {
      Text(label)
        .fontSize(10)
        .fontColor('#64748B')
      Text(value)
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor('#E2E8F0')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .layoutWeight(1)
    .alignItems(HorizontalAlign.Start)
    .padding(8)
    .backgroundColor('#0B1120')
    .borderRadius(8)
  }

  @Builder
  RightBleAndLogPanel() {
    Column({ space: 10 }) {
      // BLE GATT Probe Card
      Column({ space: 8 }) {
        Row({ space: 8 }) {
          Text('BLE GATT 硬件探测 (语音键 ATVV / 批次)')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor('#F8FAFC')
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(`蓝牙: ${this.btStateText}`)
            .fontSize(11)
            .fontColor('#94A3B8')
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Row({ space: 8 }) {
          Button('扫描已配对设备')
            .height(30)
            .fontSize(12)
            .backgroundColor('#0284C7')
            .fontColor('#FFFFFF')
            .borderRadius(6)
            .focusable(false)
            .onClick(() => {
              this.scanBluetoothDevices();
            })
          if (this.hwInfo.deviceId.length > 0) {
            Button('断开 GATT')
              .height(30)
              .fontSize(12)
              .backgroundColor('#334155')
              .fontColor('#E2E8F0')
              .borderRadius(6)
              .focusable(false)
              .onClick(() => {
                this.bleInspector?.disconnect();
              })
          }
          Blank()
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        if (this.btDevices.length > 0) {
          Scroll() {
            Column({ space: 6 }) {
              ForEach(this.btDevices, (dev: BleDeviceItem) => {
                Row({ space: 8 }) {
                  Column({ space: 2 }) {
                    Row({ space: 6 }) {
                      Text(dev.name)
                        .fontSize(12)
                        .fontWeight(FontWeight.Medium)
                        .fontColor(dev.isGoogleCandidate ? '#38BDF8' : '#E2E8F0')
                      if (dev.isGoogleCandidate) {
                        Text('G9N9N候选')
                          .fontSize(10)
                          .fontColor('#0C4A6E')
                          .backgroundColor('#38BDF8')
                          .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                          .borderRadius(4)
                      }
                      if (dev.isConnectedBle) {
                        Text('BLE已连')
                          .fontSize(10)
                          .fontColor('#86EFAC')
                          .backgroundColor('#052E16')
                          .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                          .borderRadius(4)
                      }
                    }
                    Text(dev.deviceId)
                      .fontSize(10)
                      .fontColor('#64748B')
                      .fontFamily('monospace')
                  }
                  .alignItems(HorizontalAlign.Start)

                  Blank()

                  Button('探测 GATT')
                    .height(26)
                    .fontSize(11)
                    .backgroundColor('#1E293B')
                    .fontColor('#F8FAFC')
                    .borderRadius(6)
                    .focusable(false)
                    .onClick(() => {
                      this.bleInspector?.connectAndProbe(dev);
                    })
                }
                .width('100%')
                .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                .backgroundColor('#0B1120')
                .border({ width: 1, color: dev.isGoogleCandidate ? '#0284C7' : '#1E293B' })
                .borderRadius(8)
              }, (dev: BleDeviceItem) => dev.deviceId)
            }
            .width('100%')
          }
          .constraintSize({ maxHeight: 112 })
          .scrollBar(BarState.Auto)
        }

        // Hardware Info Grid
        Row({ space: 6 }) {
          this.InfoCell('连接状态', this.hwInfo.connectionState)
          this.InfoCell('VID / PID', `${this.hwInfo.vendorIdHex} : ${this.hwInfo.productIdHex}`)
          this.InfoCell('HID 版本', this.hwInfo.hidVersionHex)
          this.InfoCell('固件版本', this.hwInfo.firmwareRevision)
        }
        .width('100%')

        Row({ space: 6 }) {
          this.InfoCell('厂商 / 型号', `${this.hwInfo.manufacturer} / ${this.hwInfo.modelNumber}`)
          this.InfoCell('电量', this.hwInfo.batteryLevel >= 0 ? `${this.hwInfo.batteryLevel}%` : '-')
          this.InfoCell('HID Report', this.hwInfo.hasHidService ? `${this.hwInfo.hidSubscribedCount}/${this.hwInfo.hidReportCount} 已订阅` : '未见/隐藏')
          this.InfoCell('ATVV 语音', this.hwInfo.hasAtvvService ? `${this.hwInfo.atvvAudioPackets}包 (${this.hwInfo.atvvAudioBytes}B)` : '未发现')
        }
        .width('100%')

        Text(this.hwInfo.batchHint)
          .fontSize(11)
          .fontColor('#FBBF24')
          .width('100%')
          .padding({ left: 8, right: 8, top: 6, bottom: 6 })
          .backgroundColor('#1C1917')
          .borderRadius(6)
      }
      .width('100%')
      .padding(12)
      .backgroundColor('#0F172A')
      .border({ width: 1, color: '#1E293B' })
      .borderRadius(12)

      // ATVV Voice Decode & Playback Card
      Column({ space: 8 }) {
        Row({ space: 8 }) {
          Text('ATVV 语音解码与回放 (16kHz IMA-ADPCM)')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor('#F8FAFC')
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(
            this.isVoiceRecording
              ? `● 录音中 ${this.voiceDurationSec.toFixed(1)}s`
              : (this.isPlayingVoice
                ? '▶ 回放中...'
                : (this.hasVoiceClip ? `已录 ${this.voiceDurationSec.toFixed(2)}s` : '按住遥控器语音键说话'))
          )
            .fontSize(11)
            .fontColor(
              this.isVoiceRecording
                ? '#F87171'
                : (this.isPlayingVoice ? '#4ADE80' : (this.hasVoiceClip ? '#38BDF8' : '#94A3B8'))
            )
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        // Real-time volume level meter
        Row({ space: 8 }) {
          Text('电平')
            .fontSize(11)
            .fontColor('#94A3B8')
          Stack({ alignContent: Alignment.Start }) {
            Row()
              .width('100%')
              .height(10)
              .backgroundColor('#0B1120')
              .borderRadius(5)
            Row()
              .width(`${Math.max(0, Math.min(100, this.voiceLevelPercent))}%`)
              .height(10)
              .backgroundColor(this.voiceLevelPercent > 75 ? '#EF4444' : (this.voiceLevelPercent > 35 ? '#22C55E' : '#38BDF8'))
              .borderRadius(5)
          }
          .layoutWeight(1)
          .height(10)

          Text(`${this.voiceLevelPercent}%`)
            .fontSize(11)
            .fontColor('#CBD5E1')
            .fontFamily('monospace')
            .width(34)
            .textAlign(TextAlign.End)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Row({ space: 8 }) {
          Button(this.isPlayingVoice ? '■ 停止回放' : '▶ 回放录音')
            .height(30)
            .fontSize(12)
            .backgroundColor(this.isPlayingVoice ? '#DC2626' : (this.hasVoiceClip ? '#15803D' : '#1E293B'))
            .fontColor(this.hasVoiceClip || this.isPlayingVoice ? '#FFFFFF' : '#64748B')
            .borderRadius(6)
            .enabled(this.hasVoiceClip || this.isPlayingVoice)
            .focusable(false)
            .onClick(() => {
              if (this.isPlayingVoice) {
                this.stopRecordedVoice();
              } else {
                this.playRecordedVoice();
              }
            })

          Button(this.autoPlayVoice ? '录完自动回放: 开' : '录完自动回放: 关')
            .height(30)
            .fontSize(11)
            .backgroundColor(this.autoPlayVoice ? '#0284C7' : '#1E293B')
            .fontColor('#F8FAFC')
            .borderRadius(6)
            .focusable(false)
            .onClick(() => {
              this.autoPlayVoice = !this.autoPlayVoice;
            })

          Button(`增益 +${this.voiceGainDb}dB`)
            .height(30)
            .fontSize(11)
            .backgroundColor('#1E293B')
            .fontColor('#FBBF24')
            .borderRadius(6)
            .focusable(false)
            .onClick(() => this.cycleVoiceGain())
        }
        .width('100%')
      }
      .width('100%')
      .padding(12)
      .backgroundColor('#0F172A')
      .border({ width: 1, color: this.isVoiceRecording ? '#EF4444' : '#1E293B' })
      .borderRadius(12)

      // Event Log Panel
      Column({ space: 6 }) {
        Row() {
          Text('实时事件日志 (最新置顶)')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor('#F8FAFC')
          Blank()
          Text(`共 ${this.logs.length} 条`)
            .fontSize(11)
            .fontColor('#64748B')
        }
        .width('100%')

        List({ space: 4 }) {
          ForEach(this.logs, (item: InspectorLogItem) => {
            ListItem() {
              Row({ space: 6 }) {
                Text(item.time)
                  .fontSize(10)
                  .fontColor('#64748B')
                  .fontFamily('monospace')
                Text(`[${item.channel}]`)
                  .fontSize(10)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(
                    item.channel === 'KEY' ? '#38BDF8'
                      : (item.channel === 'ATVV' ? '#C084FC'
                      : (item.channel === 'HID' ? '#4ADE80'
                      : (item.channel === 'BACK' ? '#FBBF24' : '#94A3B8')))
                  )
                  .fontFamily('monospace')
                Text(item.message)
                  .fontSize(11)
                  .fontColor('#E2E8F0')
                  .fontFamily('monospace')
                  .layoutWeight(1)
              }
              .width('100%')
              .alignItems(VerticalAlign.Top)
              .padding({ left: 8, right: 8, top: 4, bottom: 4 })
              .backgroundColor('#0B1120')
              .borderRadius(6)
            }
          }, (item: InspectorLogItem) => `${item.id}`)
        }
        .layoutWeight(1)
        .width('100%')
      }
      .layoutWeight(1)
      .width('100%')
      .padding(12)
      .backgroundColor('#0F172A')
      .border({ width: 1, color: '#1E293B' })
      .borderRadius(12)
    }
    .layoutWeight(6)
    .height('100%')
  }

  build() {
    Column() {
      this.TopHeader()

      Row({ space: 12 }) {
        this.LeftKeyMatrixPanel()
        this.RightBleAndLogPanel()
      }
      .layoutWeight(1)
      .width('100%')
      .padding(12)
    }
    .id('remote_key_capture')
    .width('100%')
    .height('100%')
    .backgroundColor('#090D16')
    .focusable(true)
    .defaultFocus(true)
    .onFocus(() => {
      this.hasKeyFocus = true;
    })
    .onBlur(() => {
      this.hasKeyFocus = false;
    })
    .onClick(() => {
      this.requestCaptureFocus();
    })
    .onKeyEventDispatch((event: KeyEvent): boolean => this.handleKeyEvent(event, 'dispatch'))
    .onKeyEvent((event: KeyEvent) => {
      this.handleKeyEvent(event, 'onKeyEvent');
    })
  }
}
