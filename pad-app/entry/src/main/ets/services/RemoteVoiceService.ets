import { abilityAccessCtrl, bundleManager, common, Permissions } from '@kit.AbilityKit';
import { access, ble, connection, constant } from '@kit.ConnectivityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AtvvImaAdpcmDecoder } from './AtvvAudioPlayer';
import { ImaAdpcmEncoder } from './ImaAdpcmCodec';
import { isGoogleRemoteName } from './RemoteInspectorService';

const TAG = 'RemoteVoice';
const DOMAIN = 0x0002;

const UUID_SVC_ATVV = 'AB5E0001-5A21-4F05-BC7D-AF01F617B664';
const UUID_CHAR_ATVV_TX = 'AB5E0002-5A21-4F05-BC7D-AF01F617B664';
const UUID_CHAR_ATVV_AUDIO = 'AB5E0003-5A21-4F05-BC7D-AF01F617B664';
const UUID_CHAR_ATVV_CTL = 'AB5E0004-5A21-4F05-BC7D-AF01F617B664';

const VOICE_TAIL_RELEASE_MS = 150;
const VOICE_WATCHDOG_MS = 2500;
const MIC_OPEN_FALLBACK_MS = 150;
const RECONNECT_DELAY_MS = 3500;
const LEVEL_EMIT_INTERVAL_MS = 65;

export type RemoteVoiceConnectionState =
  'disabled' | 'no_permission' | 'bt_off' | 'not_found' | 'connecting' | 'ready' | 'error';

export interface RemoteVoiceStatus {
  state: RemoteVoiceConnectionState;
  deviceName: string;
  deviceId: string;
  detail: string;
  isSpeaking: boolean;
  levelPercent: number;
  durationSec: number;
}

export function createInitialRemoteVoiceStatus(): RemoteVoiceStatus {
  return {
    state: 'disabled',
    deviceName: '',
    deviceId: '',
    detail: '未连接',
    isSpeaking: false,
    levelPercent: 0,
    durationSec: 0,
  };
}

export interface RemoteVoiceCallbacks {
  onStatusChange: (status: RemoteVoiceStatus) => void;
  onVoiceStart: () => void;
  onAudioPacket: (adpcmPayload: ArrayBuffer) => void;
  onVoiceStop: () => void;
}

interface RemoteDeviceCandidate {
  deviceId: string;
  name: string;
}

function matchesUuid(uuid: string, target: string): boolean {
  const u = uuid.toUpperCase();
  const t = target.toUpperCase();
  return u === t || u.startsWith(t);
}

/**
 * Background BLE ATVV voice service for Google G9N9N remote in the main control page.
 * Holds macOS Fn key via callbacks while streaming decoded 16kHz ATVV audio to Mac BlackHole 2ch.
 */
export class RemoteVoiceService {
  private callbacks: RemoteVoiceCallbacks;
  private gattClient: ble.GattClientDevice | null = null;
  private atvvTxChar: ble.BLECharacteristic | null = null;
  private atvvVersion: number = 0x0100;
  private atvvSelectedCodec: number = 0x01;
  private atvvFrameSize: number = 134;
  private gainDb: number = 6.0;

  private atvvDecoder: AtvvImaAdpcmDecoder = new AtvvImaAdpcmDecoder();
  private uplinkEncoder: ImaAdpcmEncoder = new ImaAdpcmEncoder();

  private enabled: boolean = true;
  private paused: boolean = false;
  private isSpeaking: boolean = false;
  private voiceAudioStarted: boolean = false;
  private voicePcmBytes: number = 0;
  private lastLevelEmitMs: number = 0;
  private micOpenFallbackTimer: number = -1;
  private voiceWatchdogTimer: number = -1;
  private tailStopTimer: number = -1;
  private reconnectTimer: number = -1;
  private lastContext: common.UIAbilityContext | null = null;

  private status: RemoteVoiceStatus = createInitialRemoteVoiceStatus();

  constructor(callbacks: RemoteVoiceCallbacks) {
    this.callbacks = callbacks;
  }

  public getStatus(): RemoteVoiceStatus {
    return this.status;
  }

  public isVoiceActive(): boolean {
    return this.isSpeaking;
  }

  public setGainDb(gainDb: number): void {
    this.gainDb = gainDb;
  }

  public setEnabled(enabled: boolean, context?: common.UIAbilityContext): void {
    if (context) {
      this.lastContext = context;
    }
    this.enabled = enabled;
    if (!enabled) {
      this.clearReconnectTimer();
      this.disconnectGatt(false);
      this.updateStatus('disabled', '', '', '已关闭');
      return;
    }
    if (!this.paused && this.lastContext !== null) {
      this.connectIfPermitted(this.lastContext);
    }
  }

  public pause(): void {
    this.paused = true;
    this.clearReconnectTimer();
    this.disconnectGatt(false);
  }

  public resume(context: common.UIAbilityContext): void {
    this.lastContext = context;
    this.paused = false;
    if (this.enabled) {
      this.connectIfPermitted(context);
    }
  }

  public dispose(): void {
    this.paused = true;
    this.enabled = false;
    this.clearReconnectTimer();
    this.disconnectGatt(false);
  }

  public hasBluetoothPermission(): boolean {
    try {
      const bundleInfo = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION
      );
      const tokenId = bundleInfo.appInfo.accessTokenId;
      const atManager = abilityAccessCtrl.createAtManager();
      const grant = atManager.checkAccessTokenSync(tokenId, 'ohos.permission.ACCESS_BLUETOOTH');
      return grant === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    } catch (_e) {
      return false;
    }
  }

  public async connectWithPermissionRequest(context: common.UIAbilityContext): Promise<boolean> {
    this.lastContext = context;
    if (!this.enabled) {
      return false;
    }
    const atManager = abilityAccessCtrl.createAtManager();
    const permissions: Array<Permissions> = ['ohos.permission.ACCESS_BLUETOOTH'];
    try {
      const result = await atManager.requestPermissionsFromUser(context, permissions);
      const granted = result.authResults.length > 0 && result.authResults[0] === 0;
      if (!granted) {
        this.updateStatus('no_permission', '', '', '需要蓝牙权限');
        return false;
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Request Bluetooth permission failed: %{public}s', JSON.stringify(err));
      this.updateStatus('no_permission', '', '', '蓝牙权限申请失败');
      return false;
    }
    return this.connectToPairedRemote();
  }

  public connectIfPermitted(context: common.UIAbilityContext): boolean {
    this.lastContext = context;
    if (!this.enabled || this.paused) {
      return false;
    }
    if (!this.hasBluetoothPermission()) {
      this.updateStatus('no_permission', '', '', '点“连接语音”授权蓝牙');
      return false;
    }
    return this.connectToPairedRemote();
  }

  public connectToPairedRemote(): boolean {
    if (!this.enabled || this.paused) {
      return false;
    }
    this.clearReconnectTimer();

    try {
      const btState = access.getState();
      if (btState !== access.BluetoothState.STATE_ON) {
        this.updateStatus('bt_off', '', '', '系统蓝牙未开启');
        return false;
      }
    } catch (_e) {
      this.updateStatus('no_permission', '', '', '需要蓝牙权限');
      return false;
    }

    const candidate = this.findGoogleRemoteCandidate();
    if (candidate === null) {
      this.disconnectGatt(false);
      this.updateStatus('not_found', '', '', '未找到已配对 G9N9N 遥控器');
      return false;
    }

    if (this.gattClient !== null && this.status.deviceId === candidate.deviceId &&
      (this.status.state === 'ready' || this.status.state === 'connecting')) {
      return true;
    }

    this.disconnectGatt(false);
    this.updateStatus('connecting', candidate.name, candidate.deviceId, '正在连接 ATVV...');
    hilog.info(DOMAIN, TAG, 'Connecting GATT to %{public}s (%{public}s)', candidate.name, candidate.deviceId);

    try {
      const client = ble.createGattClientDevice(candidate.deviceId);
      this.gattClient = client;

      client.on('BLEConnectionStateChange', (state: ble.BLEConnectionChangeState) => {
        if (this.gattClient !== client) {
          return;
        }
        hilog.info(DOMAIN, TAG, 'GATT state=%{public}d dev=%{public}s', state.state, state.deviceId);
        if (state.state === constant.ProfileConnectionState.STATE_CONNECTED) {
          this.updateStatus('connecting', candidate.name, candidate.deviceId, '正在握手 ATVV...');
          this.discoverAtvvService(client, candidate.name, candidate.deviceId);
        } else if (state.state === constant.ProfileConnectionState.STATE_DISCONNECTED) {
          this.finishVoiceSession(false);
          this.atvvTxChar = null;
          this.updateStatus('error', candidate.name, candidate.deviceId, 'GATT 已断开，等待重连');
          this.scheduleReconnect();
        }
      });

      client.on('BLECharacteristicChange', (characteristic: ble.BLECharacteristic) => {
        if (this.gattClient !== client) {
          return;
        }
        this.handleCharacteristicNotification(characteristic);
      });

      client.connect();
      return true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'GATT connect failed: %{public}s', JSON.stringify(err));
      this.updateStatus('error', candidate.name, candidate.deviceId, 'GATT 连接失败');
      this.scheduleReconnect();
      return false;
    }
  }

  private findGoogleRemoteCandidate(): RemoteDeviceCandidate | null {
    const connectedSet = new Set<string>();
    const allIds: string[] = [];
    const seen = new Set<string>();

    try {
      const connectedBle = ble.getConnectedBLEDevices();
      for (let i = 0; i < connectedBle.length; i++) {
        const addr = connectedBle[i];
        connectedSet.add(addr);
        if (!seen.has(addr)) {
          seen.add(addr);
          allIds.push(addr);
        }
      }
    } catch (_e) {
      // ignore
    }

    try {
      const paired = connection.getPairedDevices();
      for (let i = 0; i < paired.length; i++) {
        const addr = paired[i];
        if (!seen.has(addr)) {
          seen.add(addr);
          allIds.push(addr);
        }
      }
    } catch (_e) {
      // ignore
    }

    let bestConnected: RemoteDeviceCandidate | null = null;
    let bestPaired: RemoteDeviceCandidate | null = null;

    for (let i = 0; i < allIds.length; i++) {
      const addr = allIds[i];
      let name = addr;
      try {
        const remoteName = connection.getRemoteDeviceName(addr);
        if (remoteName && remoteName.trim().length > 0) {
          name = remoteName.trim();
        }
      } catch (_e) {
        // fallback to addr
      }
      if (isGoogleRemoteName(name)) {
        if (connectedSet.has(addr)) {
          bestConnected = { deviceId: addr, name };
          break;
        }
        if (bestPaired === null) {
          bestPaired = { deviceId: addr, name };
        }
      }
    }

    return bestConnected ?? bestPaired;
  }

  private async discoverAtvvService(
    client: ble.GattClientDevice,
    deviceName: string,
    deviceId: string
  ): Promise<void> {
    try {
      const services = await client.getServices();
      if (this.gattClient !== client) {
        return;
      }

      let atvvSvc: ble.GattService | null = null;
      for (let i = 0; i < services.length; i++) {
        if (matchesUuid(services[i].serviceUuid, UUID_SVC_ATVV)) {
          atvvSvc = services[i];
          break;
        }
      }

      if (atvvSvc === null) {
        this.updateStatus('error', deviceName, deviceId, '未发现 ATVV 语音服务');
        return;
      }

      let ctlChar: ble.BLECharacteristic | null = null;
      let audioChar: ble.BLECharacteristic | null = null;
      this.atvvTxChar = null;

      for (let i = 0; i < atvvSvc.characteristics.length; i++) {
        const ch = atvvSvc.characteristics[i];
        if (matchesUuid(ch.characteristicUuid, UUID_CHAR_ATVV_TX)) {
          this.atvvTxChar = ch;
        } else if (matchesUuid(ch.characteristicUuid, UUID_CHAR_ATVV_CTL)) {
          ctlChar = ch;
        } else if (matchesUuid(ch.characteristicUuid, UUID_CHAR_ATVV_AUDIO)) {
          audioChar = ch;
        }
      }

      if (ctlChar !== null) {
        await client.setCharacteristicChangeNotification(ctlChar, true);
      }
      if (audioChar !== null) {
        await client.setCharacteristicChangeNotification(audioChar, true);
      }

      if (this.atvvTxChar !== null) {
        const getCaps = new Uint8Array([0x0A, 0x01, 0x00, 0x00, 0x03, 0x03]);
        await this.writeAtvvCommand(getCaps);
      }

      if (this.gattClient === client) {
        this.updateStatus('ready', deviceName, deviceId, '按住语音键说豆包语音 (Fn)');
        hilog.info(DOMAIN, TAG, 'ATVV voice service ready on %{public}s', deviceName);
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'discoverAtvvService failed: %{public}s', JSON.stringify(err));
      if (this.gattClient === client) {
        this.updateStatus('error', deviceName, deviceId, 'ATVV 服务握手失败');
        this.scheduleReconnect();
      }
    }
  }

  private async writeAtvvCommand(payload: Uint8Array): Promise<void> {
    if (this.gattClient === null || this.atvvTxChar === null) {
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
    } catch (_e) {
      try {
        await this.gattClient.writeCharacteristicValue(writeChar, ble.GattWriteType.WRITE);
      } catch (err2) {
        hilog.warn(DOMAIN, TAG, 'writeAtvvCommand failed: %{public}s', JSON.stringify(err2));
      }
    }
  }

  private sendAtvvMicOpen(): void {
    const payload = this.atvvVersion >= 0x0100
      ? new Uint8Array([0x0C, 0x00])
      : new Uint8Array([0x0C, 0x00, this.atvvSelectedCodec]);
    this.writeAtvvCommand(payload);
  }

  private handleCharacteristicNotification(ch: ble.BLECharacteristic): void {
    const bytes = new Uint8Array(ch.characteristicValue);
    const uuid = ch.characteristicUuid;

    if (matchesUuid(uuid, UUID_CHAR_ATVV_AUDIO)) {
      this.handleAtvvAudioPacket(bytes);
      return;
    }
    if (matchesUuid(uuid, UUID_CHAR_ATVV_CTL)) {
      this.handleAtvvControlPacket(bytes);
    }
  }

  private handleAtvvControlPacket(bytes: Uint8Array): void {
    if (bytes.length === 0) {
      return;
    }
    const opcode = bytes[0];

    if (opcode === 0x0B && bytes.length >= 7) {
      // CAPS_RESP
      const version = (bytes[1] << 8) | bytes[2];
      const codecs = bytes[3];
      const frameSize = (bytes[5] << 8) | bytes[6];
      this.atvvVersion = version;
      this.atvvSelectedCodec = (codecs & 0x01) !== 0 ? 0x01 : codecs;
      if (frameSize >= 1 && frameSize <= 512) {
        this.atvvFrameSize = frameSize;
      }
      hilog.info(DOMAIN, TAG, 'ATVV CAPS v%{public}d.%{public}d frame=%{public}d',
        version >> 8, version & 0xFF, this.atvvFrameSize);
      return;
    }

    if (opcode === 0x0A && bytes.length >= 7) {
      // AUDIO_SYNC: big-endian Int16 predictor at bytes[4..5], stepIndex at bytes[6]
      const rawPred = (bytes[4] << 8) | bytes[5];
      const predictor = rawPred >= 0x8000 ? rawPred - 0x10000 : rawPred;
      const stepIndex = bytes[6];
      const ignoreZeroAfterFirstSync = this.atvvVersion === 0x0100;
      this.atvvDecoder.synchronize(predictor, stepIndex, ignoreZeroAfterFirstSync);
      return;
    }

    if (opcode === 0x08) {
      // START_SEARCH: voice button pressed on remote
      hilog.info(DOMAIN, TAG, 'ATVV START_SEARCH -> begin voice session');
      this.beginVoiceSession();
      this.clearMicOpenFallbackTimer();
      this.micOpenFallbackTimer = setTimeout(() => {
        this.micOpenFallbackTimer = -1;
        if (this.isSpeaking && !this.voiceAudioStarted) {
          hilog.info(DOMAIN, TAG, 'No AUDIO_START yet, sending ATVV MIC_OPEN');
          this.sendAtvvMicOpen();
        }
      }, MIC_OPEN_FALLBACK_MS);
      return;
    }

    if (opcode === 0x04) {
      // AUDIO_START
      hilog.info(DOMAIN, TAG, 'ATVV AUDIO_START');
      this.clearMicOpenFallbackTimer();
      if (!this.isSpeaking) {
        this.beginVoiceSession();
      }
      this.voiceAudioStarted = true;
      this.atvvDecoder.reset(this.atvvFrameSize);
      this.uplinkEncoder.reset();
      this.resetVoiceWatchdog();
      return;
    }

    if (opcode === 0x00) {
      // AUDIO_STOP
      hilog.info(DOMAIN, TAG, 'ATVV AUDIO_STOP -> finish voice session');
      this.finishVoiceSession(true);
    }
  }

  private handleAtvvAudioPacket(bytes: Uint8Array): void {
    if (bytes.length === 0) {
      return;
    }
    if (!this.isSpeaking) {
      this.beginVoiceSession();
    }
    this.voiceAudioStarted = true;
    this.clearMicOpenFallbackTimer();
    this.resetVoiceWatchdog();

    const decoded = this.atvvDecoder.append(bytes, this.gainDb);
    if (decoded === null || decoded.pcmBytes.length === 0) {
      return;
    }

    this.emitDecodedPcmUplink(decoded.pcmBytes);
    this.voicePcmBytes += decoded.pcmBytes.length;

    const now = Date.now();
    if (now - this.lastLevelEmitMs >= LEVEL_EMIT_INTERVAL_MS) {
      this.lastLevelEmitMs = now;
      const durationSec = this.voicePcmBytes / 32000.0;
      this.emitVoiceLevel(decoded.levelPercent, durationSec);
    }
  }

  private emitDecodedPcmUplink(pcmBytes: Uint8Array): void {
    const pcmBuf = pcmBytes.buffer.slice(pcmBytes.byteOffset, pcmBytes.byteOffset + pcmBytes.byteLength);
    const encoded = this.uplinkEncoder.encodePcm16Le(pcmBuf);
    if (encoded.byteLength > 0) {
      this.callbacks.onAudioPacket(encoded);
    }
  }

  private beginVoiceSession(): void {
    // If a previous release tail timer is still pending, complete that release first
    // so Doubao IME observes a clean Fn Up -> Fn Down edge.
    if (this.tailStopTimer >= 0) {
      this.clearTailStopTimer();
      this.isSpeaking = false;
      this.callbacks.onVoiceStop();
    }
    if (this.isSpeaking) {
      return;
    }
    this.isSpeaking = true;
    this.voiceAudioStarted = false;
    this.voicePcmBytes = 0;
    this.lastLevelEmitMs = 0;
    this.atvvDecoder.reset(this.atvvFrameSize);
    this.uplinkEncoder.reset();
    this.resetVoiceWatchdog();

    this.status = {
      state: this.status.state,
      deviceName: this.status.deviceName,
      deviceId: this.status.deviceId,
      detail: this.status.detail,
      isSpeaking: true,
      levelPercent: 0,
      durationSec: 0,
    };
    this.callbacks.onStatusChange(this.status);
    this.callbacks.onVoiceStart();
  }

  private finishVoiceSession(withTailDelay: boolean): void {
    this.clearMicOpenFallbackTimer();
    this.clearVoiceWatchdog();

    if (!this.isSpeaking) {
      this.clearTailStopTimer();
      return;
    }

    // Flush any remaining decoded samples before releasing Fn
    const flushed = this.atvvDecoder.flush(this.gainDb);
    if (flushed !== null && flushed.pcmBytes.length > 0) {
      this.emitDecodedPcmUplink(flushed.pcmBytes);
      this.voicePcmBytes += flushed.pcmBytes.length;
    }

    const completeStop = (): void => {
      this.clearTailStopTimer();
      if (!this.isSpeaking) {
        return;
      }
      this.isSpeaking = false;
      this.voiceAudioStarted = false;
      this.uplinkEncoder.reset();
      this.status = {
        state: this.status.state,
        deviceName: this.status.deviceName,
        deviceId: this.status.deviceId,
        detail: this.status.detail,
        isSpeaking: false,
        levelPercent: 0,
        durationSec: 0,
      };
      this.callbacks.onStatusChange(this.status);
      this.callbacks.onVoiceStop();
    };

    if (withTailDelay) {
      this.clearTailStopTimer();
      this.tailStopTimer = setTimeout(() => {
        this.tailStopTimer = -1;
        completeStop();
      }, VOICE_TAIL_RELEASE_MS);
    } else {
      completeStop();
    }
  }

  private disconnectGatt(scheduleRetry: boolean): void {
    this.finishVoiceSession(false);
    this.atvvTxChar = null;
    if (this.gattClient !== null) {
      const client = this.gattClient;
      this.gattClient = null;
      try {
        client.off('BLEConnectionStateChange');
        client.off('BLECharacteristicChange');
        client.disconnect();
        client.close();
      } catch (_e) {
        // ignore
      }
    }
    if (scheduleRetry) {
      this.scheduleReconnect();
    }
  }

  private scheduleReconnect(): void {
    this.clearReconnectTimer();
    if (!this.enabled || this.paused) {
      return;
    }
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = -1;
      if (this.enabled && !this.paused && this.lastContext !== null) {
        this.connectIfPermitted(this.lastContext);
      }
    }, RECONNECT_DELAY_MS);
  }

  private clearReconnectTimer(): void {
    if (this.reconnectTimer >= 0) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = -1;
    }
  }

  private clearMicOpenFallbackTimer(): void {
    if (this.micOpenFallbackTimer >= 0) {
      clearTimeout(this.micOpenFallbackTimer);
      this.micOpenFallbackTimer = -1;
    }
  }

  private clearVoiceWatchdog(): void {
    if (this.voiceWatchdogTimer >= 0) {
      clearTimeout(this.voiceWatchdogTimer);
      this.voiceWatchdogTimer = -1;
    }
  }

  private resetVoiceWatchdog(): void {
    this.clearVoiceWatchdog();
    this.voiceWatchdogTimer = setTimeout(() => {
      this.voiceWatchdogTimer = -1;
      hilog.warn(DOMAIN, TAG, 'Voice watchdog timeout -> releasing Fn');
      this.finishVoiceSession(false);
    }, VOICE_WATCHDOG_MS);
  }

  private clearTailStopTimer(): void {
    if (this.tailStopTimer >= 0) {
      clearTimeout(this.tailStopTimer);
      this.tailStopTimer = -1;
    }
  }

  private updateStatus(
    state: RemoteVoiceConnectionState,
    deviceName: string,
    deviceId: string,
    detail: string
  ): void {
    this.status = {
      state,
      deviceName,
      deviceId,
      detail,
      isSpeaking: this.isSpeaking,
      levelPercent: this.isSpeaking ? this.status.levelPercent : 0,
      durationSec: this.isSpeaking ? this.status.durationSec : 0,
    };
    this.callbacks.onStatusChange(this.status);
  }

  private emitVoiceLevel(levelPercent: number, durationSec: number): void {
    this.status = {
      state: this.status.state,
      deviceName: this.status.deviceName,
      deviceId: this.status.deviceId,
      detail: this.status.detail,
      isSpeaking: this.isSpeaking,
      levelPercent,
      durationSec,
    };
    this.callbacks.onStatusChange(this.status);
  }
}
