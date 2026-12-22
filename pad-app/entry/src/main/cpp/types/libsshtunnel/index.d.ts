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
/** Returns a new unencrypted private key in OpenSSH format; throws when the system cannot generate one. */
export const generateEd25519Key: (comment: string) => string;
/** Returns "type base64", or an empty string when the key format does not expose its public half. */
export const publicKeyOf: (privateKey: string) => string;
/** Returns the SHA256 fingerprint of a `publicKeyOf` result, or an empty string for other input. */
export const fingerprintOf: (publicKey: string) => string;
