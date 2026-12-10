export interface NativeSshTunnelProfile {
  host: string;
  port: number;
  username: string;
  privateKey: string;
  passphrase: string;
  remotePort: number;
  expectedFingerprint: string;
}

export interface NativeSshTunnelEvent {
  type: string;
  message: string;
  state: string;
}

export const createSession: () => number;
export const startSession: (sessionId: number, profile: NativeSshTunnelProfile) => void;
export const stopSession: (sessionId: number) => void;
export const readEvents: (sessionId: number) => NativeSshTunnelEvent[];
export const destroySession: (sessionId: number) => void;
