import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { access, ble, connection, constant } from '@kit.ConnectivityKit';
import { KeyCode } from '@kit.InputKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AtvvImaAdpcmDecoder } from './AtvvAudioPlayer';

const TAG = 'RemoteInspector';
const DOMAIN = 0x0002;

// Standard Bluetooth GATT Service & Characteristic UUID prefixes (normalized uppercase)
const UUID_SVC_DEVICE_INFO = '0000180A';
const UUID_SVC_BATTERY = '0000180F';
const UUID_SVC_HID = '00001812';
const UUID_SVC_ATVV = 'AB5E0001-5A21-4F05-BC7D-AF01F617B664';

const UUID_CHAR_MODEL_NUMBER = '00002A24';
const UUID_CHAR_FIRMWARE_REV = '00002A26';
const UUID_CHAR_HARDWARE_REV = '00002A27';
const UUID_CHAR_MANUFACTURER = '00002A29';
const UUID_CHAR_PNP_ID = '00002A50';
const UUID_CHAR_BATTERY_LEVEL = '00002A19';
const UUID_CHAR_HID_REPORT = '00002A4D';

const UUID_CHAR_ATVV_TX = 'AB5E0002-5A21-4F05-BC7D-AF01F617B664';
const UUID_CHAR_ATVV_AUDIO = 'AB5E0003-5A21-4F05-BC7D-AF01F617B664';
const UUID_CHAR_ATVV_CTL = 'AB5E0004-5A21-4F05-BC7D-AF01F617B664';

export type RemoteButtonId =
  'power' | 'input' |
  'up' | 'down' | 'left' | 'right' | 'ok' |
  'back' | 'voice' | 'home' |
  'volume_up' | 'volume_down' | 'mute' |
  'youtube' | 'netflix';

export interface RemoteButtonDef {
  id: RemoteButtonId;
  label: string;
  shortLabel: string;
  hidUsageHex: string;
}

export const G9N9N_BUTTONS: RemoteButtonDef[] = [
  { id: 'power', label: '电源', shortLabel: '电源', hidUsageHex: '0x019E' },
  { id: 'input', label: '输入源', shortLabel: '输入源', hidUsageHex: '0x0089' },
  { id: 'up', label: '上', shortLabel: '↑', hidUsageHex: '0x0042' },
  { id: 'down', label: '下', shortLabel: '↓', hidUsageHex: '0x0043' },
  { id: 'left', label: '左', shortLabel: '←', hidUsageHex: '0x0044' },
  { id: 'right', label: '右', shortLabel: '→', hidUsageHex: '0x0045' },
  { id: 'ok', label: '确认 OK', shortLabel: 'OK', hidUsageHex: '0x0041' },
  { id: 'back', label: '返回', shortLabel: '返回', hidUsageHex: '0x0224' },
  { id: 'voice', label: '语音键', shortLabel: '语音', hidUsageHex: 'ATVV / 0x0221' },
  { id: 'home', label: '主页', shortLabel: '主页', hidUsageHex: '0x0223' },
  { id: 'volume_up', label: '音量+', shortLabel: 'Vol+', hidUsageHex: '0x00E9' },
  { id: 'mute', label: '静音', shortLabel: '静音', hidUsageHex: '0x00E2' },
  { id: 'volume_down', label: '音量-', shortLabel: 'Vol-', hidUsageHex: '0x00EA' },
  { id: 'youtube', label: 'YouTube', shortLabel: 'YouTube', hidUsageHex: '0x0077' },
  { id: 'netflix', label: 'Netflix', shortLabel: 'Netflix', hidUsageHex: '0x0078' },
];

// Indexed Consumer Control layout from remote-buddy G9N9NProtocol.swift (1-based index)
const INDEXED_CONSUMER_USAGES: number[] = [
  0x019E, 0x00CD, 0x0042, 0x0043, 0x0044, 0x0045,
  0x0041, 0x00E2, 0x0221, 0x0223, 0x0224, 0x00E9,
  0x00EA, 0x0077, 0x0078, 0x0079, 0x0089,
];

export interface BleDeviceItem {
  deviceId: string;
  name: string;
  isConnectedBle: boolean;
  isGoogleCandidate: boolean;
}

export interface G9N9NHardwareInfo {
  deviceId: string;
  deviceName: string;
  connectionState: string;
  manufacturer: string;
  modelNumber: string;
  firmwareRevision: string;
  hardwareRevision: string;
  vendorIdHex: string;
  productIdHex: string;
  hidVersionHex: string;
  batchHint: string;
  batteryLevel: number;
  serviceCount: number;
  hasHidService: boolean;
  hidReportCount: number;
  hidSubscribedCount: number;
  hasAtvvService: boolean;
  atvvCapsSummary: string;
  atvvAudioPackets: number;
  atvvAudioBytes: number;
}

export function createEmptyHardwareInfo(): G9N9NHardwareInfo {
  return {
    deviceId: '',
    deviceName: '',
    connectionState: '未连接',
    manufacturer: '-',
    modelNumber: '-',
    firmwareRevision: '-',
    hardwareRevision: '-',
    vendorIdHex: '-',
    productIdHex: '-',
    hidVersionHex: '-',
    batchHint: '点击已配对设备进行 GATT 探测',
    batteryLevel: -1,
    serviceCount: 0,
    hasHidService: false,
    hidReportCount: 0,
    hidSubscribedCount: 0,
    hasAtvvService: false,
    atvvCapsSummary: '未检测',
    atvvAudioPackets: 0,
    atvvAudioBytes: 0,
  };
}

export interface BleProbeCallbacks {
  onLog: (channel: string, message: string) => void;
  onHardwareUpdate: (info: G9N9NHardwareInfo) => void;
  onButtonDetected: (buttonId: RemoteButtonId, isDown: boolean, source: string, detail: string) => void;
  onVoiceStreamUpdate?: (isRecording: boolean, levelPercent: number, durationSec: number) => void;
  onVoiceClipReady?: (pcmBytes: Uint8Array, durationSec: number) => void;
}

export function isGoogleRemoteName(raw: string): boolean {
  const normalized = raw.trim().toLowerCase().replace(/_/g, ' ').replace(/-/g, ' ');
  return normalized.includes('chromecast') ||
    normalized.includes('g9n9n') ||
    normalized.includes('google tv') ||
    normalized.includes('gy3le');
}

export function mapKeyCodeToRemoteButton(keyCode: number): RemoteButtonId | null {
  switch (keyCode) {
    case KeyCode.KEYCODE_DPAD_UP:
      return 'up';
    case KeyCode.KEYCODE_DPAD_DOWN:
      return 'down';
    case KeyCode.KEYCODE_DPAD_LEFT:
      return 'left';
    case KeyCode.KEYCODE_DPAD_RIGHT:
      return 'right';
    case KeyCode.KEYCODE_DPAD_CENTER:
    case KeyCode.KEYCODE_ENTER:
    case KeyCode.KEYCODE_NUMPAD_ENTER:
      return 'ok';
    case KeyCode.KEYCODE_BACK:
    case KeyCode.KEYCODE_ESCAPE:
      return 'back';
    case KeyCode.KEYCODE_HOME:
      return 'home';
    case KeyCode.KEYCODE_VOLUME_UP:
      return 'volume_up';
    case KeyCode.KEYCODE_VOLUME_DOWN:
      return 'volume_down';
    case KeyCode.KEYCODE_VOLUME_MUTE:
    case KeyCode.KEYCODE_MUTE:
      return 'mute';
    case KeyCode.KEYCODE_ASSISTANT:
    case KeyCode.KEYCODE_SEARCH:
      return 'voice';
    case KeyCode.KEYCODE_POWER:
    case 2809: // G9N9N Power -> KEYCODE_SCREENLOCK
      return 'power';
    case KeyCode.KEYCODE_SWITCHVIDEOMODE:
    case 2672: // G9N9N Input -> KEYCODE_TV
      return 'input';
    case 10588: // G9N9N YouTube (HID 0x0077)
      return 'youtube';
    case 10589: // G9N9N Netflix (HID 0x0078)
      return 'netflix';
    default:
      return null;
  }
}

export function getKeyCodeName(keyCode: number): string {
  switch (keyCode) {
    case KeyCode.KEYCODE_HOME: return 'HOME';
    case KeyCode.KEYCODE_BACK: return 'BACK';
    case KeyCode.KEYCODE_VOLUME_UP: return 'VOLUME_UP';
    case KeyCode.KEYCODE_VOLUME_DOWN: return 'VOLUME_DOWN';
    case KeyCode.KEYCODE_VOLUME_MUTE: return 'VOLUME_MUTE';
    case KeyCode.KEYCODE_MUTE: return 'MUTE';
    case KeyCode.KEYCODE_POWER: return 'POWER';
    case KeyCode.KEYCODE_DPAD_UP: return 'DPAD_UP';
    case KeyCode.KEYCODE_DPAD_DOWN: return 'DPAD_DOWN';
    case KeyCode.KEYCODE_DPAD_LEFT: return 'DPAD_LEFT';
    case KeyCode.KEYCODE_DPAD_RIGHT: return 'DPAD_RIGHT';
    case KeyCode.KEYCODE_DPAD_CENTER: return 'DPAD_CENTER';
    case KeyCode.KEYCODE_ENTER: return 'ENTER';
    case KeyCode.KEYCODE_ESCAPE: return 'ESCAPE';
    case KeyCode.KEYCODE_MENU: return 'MENU';
    case KeyCode.KEYCODE_SEARCH: return 'SEARCH';
    case KeyCode.KEYCODE_ASSISTANT: return 'ASSISTANT';
    case KeyCode.KEYCODE_MEDIA_PLAY_PAUSE: return 'MEDIA_PLAY_PAUSE';
    case KeyCode.KEYCODE_MEDIA_NEXT: return 'MEDIA_NEXT';
    case KeyCode.KEYCODE_MEDIA_PREVIOUS: return 'MEDIA_PREVIOUS';
    case KeyCode.KEYCODE_SWITCHVIDEOMODE: return 'SWITCHVIDEOMODE';
    case 2672: return 'TV(Input)';
    case 2809: return 'SCREENLOCK(Power)';
    case 10588: return 'G9N9N_YOUTUBE';
    case 10589: return 'G9N9N_NETFLIX';
    case KeyCode.KEYCODE_RED: return 'RED';
    case KeyCode.KEYCODE_GREEN: return 'GREEN';
    case KeyCode.KEYCODE_YELLOW: return 'YELLOW';
    case KeyCode.KEYCODE_BLUE: return 'BLUE';
    default: return `KEY_${keyCode}`;
  }
}

function mapConsumerUsageToButton(usage: number): RemoteButtonId | null {
  switch (usage) {
    case 0x0042: return 'up';
    case 0x0043: return 'down';
    case 0x0044: return 'left';
    case 0x0045: return 'right';
    case 0x0041: return 'ok';
    case 0x0224: return 'back';
    case 0x0223: return 'home';
    case 0x0221: return 'voice';
    case 0x00E9: return 'volume_up';
    case 0x00EA: return 'volume_down';
    case 0x00E2: return 'mute';
    case 0x0077: return 'youtube';
    case 0x0078: return 'netflix';
    case 0x0089:
    case 0x0189:
      return 'input';
    case 0x019E: return 'power';
    default: return null;
  }
}

function bytesToHex(bytes: Uint8Array): string {
  const parts: string[] = [];
  for (let i = 0; i < bytes.length; i++) {
    parts.push(bytes[i].toString(16).toUpperCase().padStart(2, '0'));
  }
  return parts.join(' ');
}

function bytesToAscii(bytes: Uint8Array): string {
  let out = '';
  for (let i = 0; i < bytes.length; i++) {
    const b = bytes[i];
    if (b === 0) {
      break;
    }
    if (b >= 32 && b <= 126) {
      out += String.fromCharCode(b);
    }
  }
  return out.trim() || '-';
}

function matchesUuid(uuid: string, prefixOrFull: string): boolean {
  const u = uuid.toUpperCase();
  const target = prefixOrFull.toUpperCase();
  return u === target || u.startsWith(target);
}

function hex16(val: number): string {
  return '0x' + val.toString(16).toUpperCase().padStart(4, '0');
}

export class G9N9NBleInspector {
  private gattClient: ble.GattClientDevice | null = null;
  private info: G9N9NHardwareInfo = createEmptyHardwareInfo();
  private callbacks: BleProbeCallbacks;
  private atvvTxChar: ble.BLECharacteristic | null = null;
  private atvvVersion: number = 0x0100;
  private atvvSelectedCodec: number = 0x01;
  private atvvFrameSize: number = 134;
  private atvvGainDb: number = 6.0;
  private atvvDecoder: AtvvImaAdpcmDecoder = new AtvvImaAdpcmDecoder();
  private isVoiceRecording: boolean = false;
  private recordedPcmChunks: Uint8Array[] = [];
  private recordedPcmBytesTotal: number = 0;
  private readonly maxRecordedPcmBytes: number = 16000 * 2 * 60; // 60s @ 16kHz PCM16
  private activeHidButtons: Set<RemoteButtonId> = new Set();

  public setVoiceGainDb(gainDb: number): void {
    this.atvvGainDb = gainDb;
  }

  constructor(callbacks: BleProbeCallbacks) {
    this.callbacks = callbacks;
  }

  public async requestBluetoothPermission(context: common.UIAbilityContext): Promise<boolean> {
    const atManager = abilityAccessCtrl.createAtManager();
    const permissions: Array<Permissions> = ['ohos.permission.ACCESS_BLUETOOTH'];
    try {
      const result = await atManager.requestPermissionsFromUser(context, permissions);
      const granted = result.authResults.length > 0 && result.authResults[0] === 0;
      if (!granted) {
        this.callbacks.onLog('BLE', '蓝牙权限未授予，无法读取已配对设备与 GATT 服务');
      }
      return granted;
    } catch (err) {
      this.callbacks.onLog('BLE', `申请蓝牙权限异常: ${JSON.stringify(err)}`);
      return false;
    }
  }

  public getBluetoothStateText(): string {
    try {
      const state = access.getState();
      if (state === access.BluetoothState.STATE_ON) {
        return '已开启';
      }
      if (state === access.BluetoothState.STATE_OFF) {
        return '已关闭';
      }
      return `状态(${state})`;
    } catch (err) {
      return '未知(需蓝牙权限)';
    }
  }

  public listDevices(): BleDeviceItem[] {
    const results: BleDeviceItem[] = [];
    const seen = new Set<string>();
    const connectedBleSet = new Set<string>();

    try {
      const connectedBle = ble.getConnectedBLEDevices();
      for (let i = 0; i < connectedBle.length; i++) {
        connectedBleSet.add(connectedBle[i]);
      }
    } catch (err) {
      this.callbacks.onLog('BLE', `getConnectedBLEDevices 失败: ${JSON.stringify(err)}`);
    }

    try {
      const paired = connection.getPairedDevices();
      for (let i = 0; i < paired.length; i++) {
        const addr = paired[i];
        if (seen.has(addr)) {
          continue;
        }
        seen.add(addr);
        let name = addr;
        try {
          const remoteName = connection.getRemoteDeviceName(addr);
          if (remoteName && remoteName.trim().length > 0) {
            name = remoteName.trim();
          }
        } catch (_e) {
          // fallback to addr
        }
        results.push({
          deviceId: addr,
          name,
          isConnectedBle: connectedBleSet.has(addr),
          isGoogleCandidate: isGoogleRemoteName(name),
        });
      }
    } catch (err) {
      this.callbacks.onLog('BLE', `getPairedDevices 失败: ${JSON.stringify(err)}`);
    }

    connectedBleSet.forEach((addr: string) => {
      if (!seen.has(addr)) {
        seen.add(addr);
        let name = addr;
        try {
          const remoteName = connection.getRemoteDeviceName(addr);
          if (remoteName && remoteName.trim().length > 0) {
            name = remoteName.trim();
          }
        } catch (_e) {
          // fallback
        }
        results.push({
          deviceId: addr,
          name,
          isConnectedBle: true,
          isGoogleCandidate: isGoogleRemoteName(name),
        });
      }
    });

    // Sort: Google candidates first, then connected BLE
    results.sort((a: BleDeviceItem, b: BleDeviceItem) => {
      if (a.isGoogleCandidate !== b.isGoogleCandidate) {
        return a.isGoogleCandidate ? -1 : 1;
      }
      if (a.isConnectedBle !== b.isConnectedBle) {
        return a.isConnectedBle ? -1 : 1;
      }
      return a.name.localeCompare(b.name);
    });

    this.callbacks.onLog('BLE', `扫描完成: 已配对/已连设备 ${results.length} 台`);
    return results;
  }

  public connectAndProbe(device: BleDeviceItem): void {
    this.disconnect();

    this.info = createEmptyHardwareInfo();
    this.info.deviceId = device.deviceId;
    this.info.deviceName = device.name;
    this.info.connectionState = '正在连接 GATT...';
    this.info.batchHint = '正在建立 BLE GATT 连接...';
    this.emitInfo();
    this.callbacks.onLog('BLE', `开始连接 ${device.name} (${device.deviceId})`);

    try {
      const client = ble.createGattClientDevice(device.deviceId);
      this.gattClient = client;

      client.on('BLEConnectionStateChange', (state: ble.BLEConnectionChangeState) => {
        hilog.info(DOMAIN, TAG, 'GATT state=%{public}d dev=%{public}s', state.state, state.deviceId);
        if (state.state === constant.ProfileConnectionState.STATE_CONNECTED) {
          this.info.connectionState = 'GATT 已连接';
          this.emitInfo();
          this.callbacks.onLog('BLE', `GATT 已连接，开始发现服务...`);
          this.discoverAndInspect(client);
        } else if (state.state === constant.ProfileConnectionState.STATE_DISCONNECTED) {
          this.info.connectionState = '已断开';
          this.emitInfo();
          this.callbacks.onLog('BLE', 'GATT 连接已断开');
        } else if (state.state === constant.ProfileConnectionState.STATE_CONNECTING) {
          this.info.connectionState = '连接中...';
          this.emitInfo();
        }
      });

      client.on('BLECharacteristicChange', (characteristic: ble.BLECharacteristic) => {
        this.handleCharacteristicNotification(characteristic);
      });

      client.connect();
    } catch (err) {
      this.info.connectionState = '连接失败';
      this.info.batchHint = `GATT 连接失败: ${JSON.stringify(err)}`;
      this.emitInfo();
      this.callbacks.onLog('BLE', `createGattClientDevice/connect 失败: ${JSON.stringify(err)}`);
    }
  }

  public disconnect(): void {
    this.atvvTxChar = null;
    this.activeHidButtons.clear();
    if (this.gattClient !== null) {
      try {
        this.gattClient.off('BLEConnectionStateChange');
        this.gattClient.off('BLECharacteristicChange');
        this.gattClient.disconnect();
        this.gattClient.close();
      } catch (_e) {
        // ignore close error
      }
      this.gattClient = null;
      this.info.connectionState = '已断开';
      this.emitInfo();
    }
  }

  public async sendAtvvMicOpen(): Promise<void> {
    if (!this.gattClient || !this.atvvTxChar) {
      this.callbacks.onLog('ATVV', 'ATVV 服务未就绪，无法发送 MIC_OPEN');
      return;
    }
    const payload = this.atvvVersion >= 0x0100
      ? new Uint8Array([0x0C, 0x00])
      : new Uint8Array([0x0C, 0x00, this.atvvSelectedCodec]);
    await this.writeAtvvCommand(payload, 'MIC_OPEN');
  }

  private async writeAtvvCommand(payload: Uint8Array, label: string): Promise<void> {
    if (!this.gattClient || !this.atvvTxChar) {
      return;
    }
    const writeChar: ble.BLECharacteristic = {
      serviceUuid: this.atvvTxChar.serviceUuid,
      characteristicUuid: this.atvvTxChar.characteristicUuid,
      characteristicValue: payload.buffer.slice(payload.byteOffset, payload.byteOffset + payload.byteLength),
      descriptors: this.atvvTxChar.descriptors,
    };
    try {
      await this.gattClient.writeCharacteristicValue(writeChar, ble.GattWriteType.WRITE_NO_RESPONSE);
      this.callbacks.onLog('ATVV', `已发送 ${label}: ${bytesToHex(payload)}`);
    } catch (err) {
      try {
        await this.gattClient.writeCharacteristicValue(writeChar, ble.GattWriteType.WRITE);
        this.callbacks.onLog('ATVV', `已发送 ${label}(WRITE): ${bytesToHex(payload)}`);
      } catch (err2) {
        this.callbacks.onLog('ATVV', `发送 ${label} 失败: ${JSON.stringify(err2)}`);
      }
    }
  }

  private async discoverAndInspect(client: ble.GattClientDevice): Promise<void> {
    try {
      const services = await client.getServices();
      this.info.serviceCount = services.length;
      this.callbacks.onLog('BLE', `发现 ${services.length} 个 GATT 服务`);

      for (let i = 0; i < services.length; i++) {
        const svc = services[i];
        const sUuid = svc.serviceUuid;
        this.callbacks.onLog('BLE', `服务[${i}]: ${sUuid} (chars=${svc.characteristics.length})`);

        if (matchesUuid(sUuid, UUID_SVC_DEVICE_INFO)) {
          await this.inspectDeviceInfoService(client, svc);
        } else if (matchesUuid(sUuid, UUID_SVC_BATTERY)) {
          await this.inspectBatteryService(client, svc);
        } else if (matchesUuid(sUuid, UUID_SVC_HID)) {
          await this.inspectHidService(client, svc);
        } else if (matchesUuid(sUuid, UUID_SVC_ATVV)) {
          await this.inspectAtvvService(client, svc);
        }
      }

      this.updateBatchHint();
      this.emitInfo();
    } catch (err) {
      this.callbacks.onLog('BLE', `getServices 失败: ${JSON.stringify(err)}`);
    }
  }

  private async inspectDeviceInfoService(client: ble.GattClientDevice, svc: ble.GattService): Promise<void> {
    for (let i = 0; i < svc.characteristics.length; i++) {
      const ch = svc.characteristics[i];
      try {
        const readVal = await client.readCharacteristicValue(ch);
        const bytes = new Uint8Array(readVal.characteristicValue);
        if (matchesUuid(ch.characteristicUuid, UUID_CHAR_MANUFACTURER)) {
          this.info.manufacturer = bytesToAscii(bytes);
        } else if (matchesUuid(ch.characteristicUuid, UUID_CHAR_MODEL_NUMBER)) {
          this.info.modelNumber = bytesToAscii(bytes);
        } else if (matchesUuid(ch.characteristicUuid, UUID_CHAR_FIRMWARE_REV)) {
          this.info.firmwareRevision = bytesToAscii(bytes);
        } else if (matchesUuid(ch.characteristicUuid, UUID_CHAR_HARDWARE_REV)) {
          this.info.hardwareRevision = bytesToAscii(bytes);
        } else if (matchesUuid(ch.characteristicUuid, UUID_CHAR_PNP_ID) && bytes.length >= 7) {
          // PnP ID: [source(1), vendorId(2 LE), productId(2 LE), version(2 LE)]
          const vid = bytes[1] | (bytes[2] << 8);
          const pid = bytes[3] | (bytes[4] << 8);
          const ver = bytes[5] | (bytes[6] << 8);
          this.info.vendorIdHex = hex16(vid);
          this.info.productIdHex = hex16(pid);
          this.info.hidVersionHex = hex16(ver);
          this.callbacks.onLog('BLE', `PnP ID: VID=${this.info.vendorIdHex} PID=${this.info.productIdHex} HIDVer=${this.info.hidVersionHex}`);
        }
      } catch (err) {
        this.callbacks.onLog('BLE', `读取 DIS(${ch.characteristicUuid}) 失败: ${JSON.stringify(err)}`);
      }
    }
    this.emitInfo();
  }

  private async inspectBatteryService(client: ble.GattClientDevice, svc: ble.GattService): Promise<void> {
    for (let i = 0; i < svc.characteristics.length; i++) {
      const ch = svc.characteristics[i];
      if (matchesUuid(ch.characteristicUuid, UUID_CHAR_BATTERY_LEVEL)) {
        try {
          const readVal = await client.readCharacteristicValue(ch);
          const bytes = new Uint8Array(readVal.characteristicValue);
          if (bytes.length > 0) {
            this.info.batteryLevel = bytes[0];
            this.callbacks.onLog('BLE', `电量: ${bytes[0]}%`);
          }
        } catch (err) {
          this.callbacks.onLog('BLE', `读取电量失败: ${JSON.stringify(err)}`);
        }
      }
    }
    this.emitInfo();
  }

  private async inspectHidService(client: ble.GattClientDevice, svc: ble.GattService): Promise<void> {
    this.info.hasHidService = true;
    let reportCount = 0;
    let subscribedCount = 0;
    for (let i = 0; i < svc.characteristics.length; i++) {
      const ch = svc.characteristics[i];
      if (matchesUuid(ch.characteristicUuid, UUID_CHAR_HID_REPORT)) {
        reportCount++;
        try {
          await client.setCharacteristicChangeNotification(ch, true);
          subscribedCount++;
        } catch (err) {
          this.callbacks.onLog('HID', `订阅 Report(${i}) 失败(系统可能独占 HID): ${JSON.stringify(err)}`);
        }
      }
    }
    this.info.hidReportCount = reportCount;
    this.info.hidSubscribedCount = subscribedCount;
    this.callbacks.onLog('HID', `HID 服务可见: Report 特征 ${reportCount} 个，成功订阅 ${subscribedCount} 个`);
    this.emitInfo();
  }

  private async inspectAtvvService(client: ble.GattClientDevice, svc: ble.GattService): Promise<void> {
    this.info.hasAtvvService = true;
    this.info.atvvCapsSummary = '已发现，正在握手...';
    let ctlChar: ble.BLECharacteristic | null = null;
    let audioChar: ble.BLECharacteristic | null = null;

    for (let i = 0; i < svc.characteristics.length; i++) {
      const ch = svc.characteristics[i];
      if (matchesUuid(ch.characteristicUuid, UUID_CHAR_ATVV_TX)) {
        this.atvvTxChar = ch;
      } else if (matchesUuid(ch.characteristicUuid, UUID_CHAR_ATVV_CTL)) {
        ctlChar = ch;
      } else if (matchesUuid(ch.characteristicUuid, UUID_CHAR_ATVV_AUDIO)) {
        audioChar = ch;
      }
    }

    if (ctlChar) {
      try {
        await client.setCharacteristicChangeNotification(ctlChar, true);
        this.callbacks.onLog('ATVV', '已订阅 ATVV Control (AB5E0004) 通知');
      } catch (err) {
        this.callbacks.onLog('ATVV', `订阅 Control 失败: ${JSON.stringify(err)}`);
      }
    }

    if (audioChar) {
      try {
        await client.setCharacteristicChangeNotification(audioChar, true);
        this.callbacks.onLog('ATVV', '已订阅 ATVV Audio (AB5E0003) 通知');
      } catch (err) {
        this.callbacks.onLog('ATVV', `订阅 Audio 失败: ${JSON.stringify(err)}`);
      }
    }

    if (this.atvvTxChar) {
      // GET_CAPS v1.0 from remote-buddy ATVVProtocol.swift
      const getCaps = new Uint8Array([0x0A, 0x01, 0x00, 0x00, 0x03, 0x03]);
      await this.writeAtvvCommand(getCaps, 'GET_CAPS');
    }
    this.emitInfo();
  }

  private handleCharacteristicNotification(ch: ble.BLECharacteristic): void {
    const bytes = new Uint8Array(ch.characteristicValue);
    const uuid = ch.characteristicUuid;

    if (matchesUuid(uuid, UUID_CHAR_ATVV_AUDIO)) {
      this.info.atvvAudioPackets += 1;
      this.info.atvvAudioBytes += bytes.length;
      if (!this.isVoiceRecording) {
        this.beginVoiceRecording();
      }
      const decoded = this.atvvDecoder.append(bytes, this.atvvGainDb);
      if (decoded !== null) {
        this.pushRecordedPcm(decoded.pcmBytes);
        const durationSec = this.recordedPcmBytesTotal / 32000.0;
        if (this.callbacks.onVoiceStreamUpdate) {
          this.callbacks.onVoiceStreamUpdate(true, decoded.levelPercent, durationSec);
        }
      }
      if (this.info.atvvAudioPackets === 1 || this.info.atvvAudioPackets % 25 === 0) {
        const dur = (this.recordedPcmBytesTotal / 32000.0).toFixed(2);
        this.callbacks.onLog('ATVV', `音频包 #${this.info.atvvAudioPackets} (${this.info.atvvAudioBytes}B -> 解码 ${dur}s)`);
        this.emitInfo();
      }
      return;
    }

    if (matchesUuid(uuid, UUID_CHAR_ATVV_CTL)) {
      this.handleAtvvControlPacket(bytes);
      return;
    }

    if (matchesUuid(uuid, UUID_CHAR_HID_REPORT)) {
      this.handleHidReportPacket(bytes);
      return;
    }

    this.callbacks.onLog('BLE', `通知 ${uuid}: [${bytes.length}B] ${bytesToHex(bytes)}`);
  }

  private handleAtvvControlPacket(bytes: Uint8Array): void {
    if (bytes.length === 0) {
      return;
    }
    const opcode = bytes[0];
    const hex = bytesToHex(bytes);

    if (opcode === 0x0B && bytes.length >= 7) {
      const version = (bytes[1] << 8) | bytes[2];
      const codecs = bytes[3];
      const frameSize = (bytes[5] << 8) | bytes[6];
      this.atvvVersion = version;
      this.atvvSelectedCodec = (codecs & 0x01) !== 0 ? 0x01 : codecs;
      if (frameSize >= 1 && frameSize <= 512) {
        this.atvvFrameSize = frameSize;
      }
      this.info.atvvCapsSummary = `ATVV v${(version >> 8)}.${version & 0xFF} · codec=0x${codecs.toString(16)} · frame=${frameSize}B`;
      this.callbacks.onLog('ATVV', `CAPS_RESP: ${this.info.atvvCapsSummary} (${hex})`);
      this.emitInfo();
      return;
    }

    if (opcode === 0x0A && bytes.length >= 7) {
      // AUDIO_SYNC: predictor is big-endian Int16 at bytes[4..5], stepIndex at bytes[6]
      const rawPred = (bytes[4] << 8) | bytes[5];
      const predictor = rawPred >= 0x8000 ? rawPred - 0x10000 : rawPred;
      const stepIndex = bytes[6];
      const ignoreZeroAfterFirstSync = this.isGoogleRemote() && this.atvvVersion === 0x0100;
      this.atvvDecoder.synchronize(predictor, stepIndex, ignoreZeroAfterFirstSync);
      return;
    }

    if (opcode === 0x08) {
      this.callbacks.onLog('ATVV', `收到 START_SEARCH (语音键按下): ${hex}`);
      this.callbacks.onButtonDetected('voice', true, 'ATVV', 'START_SEARCH 0x08');
      return;
    }

    if (opcode === 0x04) {
      this.callbacks.onLog('ATVV', `收到 AUDIO_START (开始推流): ${hex}`);
      this.callbacks.onButtonDetected('voice', true, 'ATVV', 'AUDIO_START 0x04');
      this.beginVoiceRecording();
      return;
    }

    if (opcode === 0x00) {
      this.callbacks.onLog('ATVV', `收到 AUDIO_STOP (语音停止): ${hex}`);
      this.callbacks.onButtonDetected('voice', false, 'ATVV', 'AUDIO_STOP 0x00');
      this.finishVoiceRecording();
      this.emitInfo();
      return;
    }

    this.callbacks.onLog('ATVV', `Control opcode=0x${opcode.toString(16).toUpperCase()}: ${hex}`);
  }

  private handleHidReportPacket(bytes: Uint8Array): void {
    const hex = bytesToHex(bytes);
    this.callbacks.onLog('HID', `GATT Report [${bytes.length}B]: ${hex}`);

    // Decode G9N9N indexed or 16-bit LE consumer reports
    const nextButtons = new Set<RemoteButtonId>();
    if (bytes.length === 1 || (bytes.length === 2 && bytes[1] === 0 && bytes[0] > 0 && bytes[0] <= INDEXED_CONSUMER_USAGES.length)) {
      // 1-byte short packet or 2-slot indexed report (0x0110 / 26.2 / 26.7)
      for (let i = 0; i < bytes.length; i++) {
        const idx = bytes[i];
        if (idx >= 1 && idx <= INDEXED_CONSUMER_USAGES.length) {
          const btn = mapConsumerUsageToButton(INDEXED_CONSUMER_USAGES[idx - 1]);
          if (btn) {
            nextButtons.add(btn);
          }
        }
      }
    } else if (bytes.length === 2) {
      // Check 16-bit LE consumer usage first (0x011B batch)
      const usage = bytes[0] | (bytes[1] << 8);
      const btn16 = mapConsumerUsageToButton(usage);
      if (btn16) {
        nextButtons.add(btn16);
      } else {
        // Fallback: 2-slot indexed report (two simultaneous keys)
        for (let i = 0; i < 2; i++) {
          const idx = bytes[i];
          if (idx >= 1 && idx <= INDEXED_CONSUMER_USAGES.length) {
            const btn = mapConsumerUsageToButton(INDEXED_CONSUMER_USAGES[idx - 1]);
            if (btn) {
              nextButtons.add(btn);
            }
          }
        }
      }
    }

    nextButtons.forEach((btn: RemoteButtonId) => {
      if (!this.activeHidButtons.has(btn)) {
        this.callbacks.onButtonDetected(btn, true, 'HID', hex);
      }
    });
    this.activeHidButtons.forEach((btn: RemoteButtonId) => {
      if (!nextButtons.has(btn)) {
        this.callbacks.onButtonDetected(btn, false, 'HID', 'release');
      }
    });
    this.activeHidButtons = nextButtons;
  }

  private updateBatchHint(): void {
    const vid = this.info.vendorIdHex;
    const pid = this.info.productIdHex;
    const ver = this.info.hidVersionHex;
    const fw = this.info.firmwareRevision;

    if (vid === '0x18D1' && pid === '0x9450') {
      if (ver === '0x011B') {
        this.info.batchHint = '识别为 G9N9N 0x011B (杰理兼容批次)：普通键发 2 字节短包，系统 HID 可能丢弃方向键';
      } else if (fw.includes('26.2')) {
        this.info.batchHint = '识别为 G9N9N 0x0110 / 固件 26.2 (标准原生 HID 批次)';
      } else if (fw.includes('26.7') || fw.includes('26.0')) {
        this.info.batchHint = `识别为 G9N9N 固件 ${fw} (短包批次)：单键可能被系统 HID 丢弃，需观察按键矩阵与 GATT 通道`;
      } else {
        this.info.batchHint = `识别为 Google G9N9N (HID ${ver} / 固件 ${fw})，请实测按键`;
      }
    } else if (this.info.hasAtvvService) {
      this.info.batchHint = `发现 ATVV 语音服务 (VID=${vid} PID=${pid})，可测试语音键与普通按键`;
    } else {
      this.info.batchHint = `已探测 ${this.info.serviceCount} 个 GATT 服务 (VID=${vid} PID=${pid})`;
    }
  }

  private isGoogleRemote(): boolean {
    return (this.info.vendorIdHex === '0x18D1' && this.info.productIdHex === '0x9450') ||
      isGoogleRemoteName(this.info.deviceName);
  }

  private beginVoiceRecording(): void {
    this.isVoiceRecording = true;
    this.recordedPcmChunks = [];
    this.recordedPcmBytesTotal = 0;
    this.atvvDecoder.reset(this.atvvFrameSize);
    if (this.callbacks.onVoiceStreamUpdate) {
      this.callbacks.onVoiceStreamUpdate(true, 0, 0);
    }
  }

  private pushRecordedPcm(pcmBytes: Uint8Array): void {
    if (pcmBytes.length === 0) {
      return;
    }
    if (this.recordedPcmBytesTotal + pcmBytes.length > this.maxRecordedPcmBytes) {
      return;
    }
    this.recordedPcmChunks.push(pcmBytes);
    this.recordedPcmBytesTotal += pcmBytes.length;
  }

  private finishVoiceRecording(): void {
    if (!this.isVoiceRecording) {
      return;
    }
    this.isVoiceRecording = false;
    const flushed = this.atvvDecoder.flush(this.atvvGainDb);
    if (flushed !== null) {
      this.pushRecordedPcm(flushed.pcmBytes);
    }
    const merged = new Uint8Array(this.recordedPcmBytesTotal);
    let offset = 0;
    for (let i = 0; i < this.recordedPcmChunks.length; i++) {
      const chunk = this.recordedPcmChunks[i];
      merged.set(chunk, offset);
      offset += chunk.length;
    }
    const durationSec = merged.length / 32000.0;
    this.callbacks.onLog('ATVV', `解码完成: ${merged.length} 字节 PCM16LE (${durationSec.toFixed(2)} 秒)`);
    if (this.callbacks.onVoiceStreamUpdate) {
      this.callbacks.onVoiceStreamUpdate(false, 0, durationSec);
    }
    if (this.callbacks.onVoiceClipReady && merged.length > 0) {
      this.callbacks.onVoiceClipReady(merged, durationSec);
    }
  }

  private emitInfo(): void {
    const snapshot: G9N9NHardwareInfo = {
      deviceId: this.info.deviceId,
      deviceName: this.info.deviceName,
      connectionState: this.info.connectionState,
      manufacturer: this.info.manufacturer,
      modelNumber: this.info.modelNumber,
      firmwareRevision: this.info.firmwareRevision,
      hardwareRevision: this.info.hardwareRevision,
      vendorIdHex: this.info.vendorIdHex,
      productIdHex: this.info.productIdHex,
      hidVersionHex: this.info.hidVersionHex,
      batchHint: this.info.batchHint,
      batteryLevel: this.info.batteryLevel,
      serviceCount: this.info.serviceCount,
      hasHidService: this.info.hasHidService,
      hidReportCount: this.info.hidReportCount,
      hidSubscribedCount: this.info.hidSubscribedCount,
      hasAtvvService: this.info.hasAtvvService,
      atvvCapsSummary: this.info.atvvCapsSummary,
      atvvAudioPackets: this.info.atvvAudioPackets,
      atvvAudioBytes: this.info.atvvAudioBytes,
    };
    this.callbacks.onHardwareUpdate(snapshot);
  }
}
