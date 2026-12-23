// Semantic version (MAJOR.MINOR.PATCH).
// Same MAJOR version guarantees protocol compatibility between Pad and Server.
// Bump MAJOR only when making breaking protocol changes.
export const APP_VERSION: string = '2.0.0';
export const PROTOCOL_MAJOR: number = 2;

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

export const TAG_UPLINK_AUDIO_ADPCM: number = 0x05;
export const TAG_DOWNLINK_AUDIO_ADPCM: number = 0x06;
export const TAG_SCREEN_H264_FRAME: number = 0x07;
export const TAG_SCREEN_H264_ROI_FRAME: number = 0x08;

export interface RemoteDisplayInfo {
  index: number;
  name: string;
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface ServerHelloMessage {
  type: string;
  host?: string;
  serverVersion?: string;
  protocolMajor?: number;
  screenWidth?: number;
  screenHeight?: number;
  desktopX?: number;
  desktopY?: number;
  desktopWidth?: number;
  desktopHeight?: number;
  activeDisplayIndex?: number;
  displays?: RemoteDisplayInfo[];
  blackholeFound?: boolean;
  blackholeName?: string;
  accessibilityGranted?: boolean;
  screenRecordingGranted?: boolean;
  privacyCurtain?: boolean;
  privacyCurtainVerified?: boolean;
  isSSHConnection?: boolean;
  enabled?: boolean;
  verified?: boolean;
  ok?: boolean;
  profile?: string;
  message?: string;
  publicKey?: string;
  state?: string;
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
  /** Let the server raise the frame rate above `fps` while input is arriving. */
  adaptiveFps?: boolean;
}

export interface PingMessage {
  type: string;
}

export interface RequestKeyFrameMessage {
  type: string;
  displayIndex?: number;
}

export interface SetRoiMessage {
  type: string;
  active: boolean;
  displayIndex: number;
  x: number;
  y: number;
  w: number;
  h: number;
}

export interface SetPrivacyCurtainMessage {
  type: string;
  enabled: boolean;
}

export interface ApplyDisplayProfileMessage {
  type: string;
  profile: string;
}

/** Asks the Mac to accept an SSH public key; the user decides there. */
export interface AuthorizeKeyMessage {
  type: string;
  publicKey: string;
  device: string;
}

export interface LockScreenMessage {
  type: string;
}

export function packBinaryMessage(tag: number, payload: ArrayBuffer): ArrayBuffer {
  const src = new Uint8Array(payload);
  const out = new Uint8Array(src.byteLength + 1);
  out[0] = tag;
  out.set(src, 1);
  return out.buffer;
}
