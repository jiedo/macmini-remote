import sshTunnel, { NativeSshTunnelEvent, NativeSshTunnelProfile } from 'libsshtunnel.so';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { SshProfile } from './SshProfileStore';

const DOMAIN = 0x0001;
const LOG_TAG = 'SshTunnelService';

export interface SshTunnelCallbacks {
  onReady: (localPort: number) => void;
  onHostFingerprint: (fingerprint: string) => void;
  /** `permanent` means retrying with the same profile cannot succeed (login or fingerprint rejected). */
  onDisconnected: (reason: string, permanent: boolean) => void;
  onError: (message: string) => void;
}

export class SshTunnelService {
  private readonly callbacks: SshTunnelCallbacks;
  private sessionId: number = 0;
  private pollTimer: number = -1;
  private active: boolean = false;
  private stopping: boolean = false;
  private lastError: string = '';

  constructor(callbacks: SshTunnelCallbacks) {
    this.callbacks = callbacks;
    this.sessionId = sshTunnel.createSession();
  }

  public isActive(): boolean {
    return this.active;
  }

  public start(profile: SshProfile): void {
    this.stop();
    if (this.sessionId === 0) {
      this.sessionId = sshTunnel.createSession();
    }
    this.active = true;
    this.stopping = false;
    this.lastError = '';

    const nativeProfile: NativeSshTunnelProfile = {
      host: profile.host.trim(),
      port: profile.port,
      username: profile.username.trim(),
      privateKey: profile.privateKey,
      passphrase: profile.passphrase,
      remotePort: profile.remotePort,
      expectedFingerprint: profile.hostFingerprint.trim()
    };

    hilog.info(
      DOMAIN,
      LOG_TAG,
      'Starting SSH tunnel to %{public}s:%{public}d -> 127.0.0.1:%{public}d',
      nativeProfile.host,
      nativeProfile.port,
      nativeProfile.remotePort
    );
    sshTunnel.startSession(this.sessionId, nativeProfile);
    this.startPolling();
  }

  public stop(): void {
    this.stopping = true;
    this.active = false;
    this.stopPolling();
    if (this.sessionId !== 0) {
      sshTunnel.stopSession(this.sessionId);
    }
  }

  public dispose(): void {
    this.stopping = true;
    this.active = false;
    this.stopPolling();
    if (this.sessionId !== 0) {
      sshTunnel.destroySession(this.sessionId);
      this.sessionId = 0;
    }
  }

  private startPolling(): void {
    this.stopPolling();
    this.pollTimer = setInterval(() => {
      this.drainEvents();
    }, 50);
  }

  private stopPolling(): void {
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
  }

  private drainEvents(): void {
    if (this.sessionId === 0) {
      return;
    }
    const events: NativeSshTunnelEvent[] = sshTunnel.readEvents(this.sessionId);
    for (let i = 0; i < events.length; i++) {
      const ev = events[i];
      if (this.stopping) {
        return;
      }
      if (ev.type === 'local-port') {
        const localPort = Number.parseInt(ev.message, 10);
        if (Number.isFinite(localPort) && localPort > 0) {
          hilog.info(DOMAIN, LOG_TAG, 'SSH tunnel ready on 127.0.0.1:%{public}d', localPort);
          this.callbacks.onReady(localPort);
        }
      } else if (ev.type === 'host-fingerprint') {
        if (ev.message.length > 0) {
          this.callbacks.onHostFingerprint(ev.message);
        }
      } else if (ev.type === 'error') {
        this.lastError = ev.message;
        hilog.error(DOMAIN, LOG_TAG, 'SSH tunnel error: %{public}s', ev.message);
        this.callbacks.onError(ev.message);
      } else if (ev.type === 'state') {
        if (ev.state === 'failed' || ev.state === 'rejected' || ev.state === 'disconnected') {
          const reason = this.lastError.length > 0 ? this.lastError : 'SSH 隧道已断开';
          this.active = false;
          this.stopPolling();
          this.callbacks.onDisconnected(reason, ev.state === 'rejected');
          return;
        }
      }
    }
  }
}
