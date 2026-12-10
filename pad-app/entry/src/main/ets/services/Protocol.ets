// Semantic version (MAJOR.MINOR.PATCH).
// Same MAJOR version guarantees protocol compatibility between Pad and Server.
// Bump MAJOR only when making breaking protocol changes.
export const APP_VERSION: string = '1.6.0';
export const PROTOCOL_MAJOR: number = 1;

export function parseMajorVersion(version?: string, explicitMajor?: number): number {
  if (explicitMajor !== undefined && explicitMajor > 0) {
    return explicitMajor;
  }
  if (version !== undefined && version.length > 0) {
    const first = Number.parseInt(version.split('.')[0], 10);
    if (!Number.isNaN(first) && first > 0) {
      return first;
    }
  }
  return 1;
}

export function isVersionAtLeast(version: string | undefined, minMajor: number, minMinor: number): boolean {
  if (version === undefined || version.length === 0) {
    return false;
  }
  const parts = version.split('.');
  const major = Number.parseInt(parts[0] ?? '0', 10);
  const minor = Number.parseInt(parts[1] ?? '0', 10);
  if (Number.isNaN(major) || Number.isNaN(minor)) {
    return false;
  }
  return major > minMajor || (major === minMajor && minor >= minMinor);
}

export const TAG_UPLINK_AUDIO: number = 0x01;
export const TAG_DOWNLINK_AUDIO: number = 0x02;
export const TAG_SCREEN_FRAME: number = 0x03;
export const TAG_SCREEN_ROI_FRAME: number = 0x04;
export const TAG_UPLINK_AUDIO_ADPCM: number = 0x05;
export const TAG_DOWNLINK_AUDIO_ADPCM: number = 0x06;
export const TAG_SCREEN_H264_FRAME: number = 0x07;

export interface RemoteDisplayInfo {
  index: number;
  name: string;
  width: number;
  height: number;
}

export interface ServerHelloMessage {
  type: string;
  host?: string;
  serverVersion?: string;
  protocolMajor?: number;
  audioCodec?: string;
  videoCodecs?: string[];
  screenWidth?: number;
  screenHeight?: number;
  activeDisplayIndex?: number;
  displays?: RemoteDisplayInfo[];
  blackholeFound?: boolean;
  blackholeName?: string;
  accessibilityGranted?: boolean;
  screenRecordingGranted?: boolean;
  message?: string;
}

export interface ClientHelloMessage {
  type: string;
  clientVersion: string;
  protocolMajor: number;
}

export interface SelectDisplayMessage {
  type: string;
  index: number;
}

export interface MouseMoveMessage {
  type: string;
  dx: number;
  dy: number;
}

export interface MouseAbsMessage {
  type: string;
  nx: number;
  ny: number;
}

export interface MouseClickMessage {
  type: string;
  button: string;
  count: number;
}

export interface MouseButtonMessage {
  type: string;
  button: string;
}

export interface ScrollMessage {
  type: string;
  dx: number;
  dy: number;
}

export interface TextMessage {
  type: string;
  value: string;
}

export interface KeyMessage {
  type: string;
  code: string;
  modifiers: string[];
}

export interface KeyEventMessage {
  type: string;
  code: string;
  down: boolean;
  modifiers?: string[];
}

export interface ReleaseAllMessage {
  type: string;
}

export interface StreamConfigMessage {
  type: string;
  screen: boolean;
  downlinkAudio: boolean;
  fps: number;
  quality: number;
  width: number;
  showsCursor?: boolean;
  codec?: string;
}

export interface RequestKeyFrameMessage {
  type: string;
}

export interface SetCropMessage {
  type: string;
  x: number;
  y: number;
  w: number;
  h: number;
}

export interface SetRoiMessage {
  type: string;
  active: boolean;
  x: number;
  y: number;
  w: number;
  h: number;
}

export function packBinaryMessage(tag: number, payload: ArrayBuffer): ArrayBuffer {
  const src = new Uint8Array(payload);
  const out = new Uint8Array(src.byteLength + 1);
  out[0] = tag;
  out.set(src, 1);
  return out.buffer;
}
