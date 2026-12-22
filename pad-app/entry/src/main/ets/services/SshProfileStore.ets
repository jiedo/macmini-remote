import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0001;
const LOG_TAG = 'SshProfileStore';
const PREFERENCES_NAME = 'macmini_ssh_tunnel_settings';
const SSH_PROFILE_KEY = 'ssh_profile';

export const DEFAULT_SSH_PORT = 22;
export const DEFAULT_REMOTE_PORT = 8765;

export interface SshProfile {
  host: string;
  port: number;
  username: string;
  privateKey: string;
  passphrase: string;
  remotePort: number;
  hostFingerprint: string;
  /** Offer the public key to a Mac reached directly until it accepts or rejects it. */
  requestsAuthorization: boolean;
}

export function createDefaultSshProfile(): SshProfile {
  return {
    host: '',
    port: DEFAULT_SSH_PORT,
    username: '',
    privateKey: '',
    passphrase: '',
    remotePort: DEFAULT_REMOTE_PORT,
    hostFingerprint: '',
    requestsAuthorization: false
  };
}

export class SshProfileStore {
  private readonly context: common.UIAbilityContext;
  private dataStore: preferences.Preferences | null = null;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  public async load(): Promise<SshProfile> {
    try {
      const store = await this.getStore();
      const raw = await store.get(SSH_PROFILE_KEY, '');
      if (typeof raw !== 'string' || raw.length === 0) {
        return createDefaultSshProfile();
      }
      const parsed = JSON.parse(raw) as Partial<SshProfile>;
      return this.normalize(parsed);
    } catch (err) {
      hilog.warn(DOMAIN, LOG_TAG, 'Failed to load SSH profile: %{public}s', String(err));
      return createDefaultSshProfile();
    }
  }

  public async save(profile: SshProfile): Promise<void> {
    try {
      const store = await this.getStore();
      const normalized = this.normalize(profile);
      await store.put(SSH_PROFILE_KEY, JSON.stringify(normalized));
      await store.flush();
    } catch (err) {
      hilog.warn(DOMAIN, LOG_TAG, 'Failed to save SSH profile: %{public}s', String(err));
    }
  }

  private async getStore(): Promise<preferences.Preferences> {
    if (this.dataStore !== null) {
      return this.dataStore;
    }
    this.dataStore = await preferences.getPreferences(this.context, {
      name: PREFERENCES_NAME
    });
    return this.dataStore;
  }

  private normalize(raw: Partial<SshProfile>): SshProfile {
    const port = typeof raw.port === 'number' && Number.isFinite(raw.port) && raw.port >= 1 && raw.port <= 65535
      ? Math.floor(raw.port)
      : DEFAULT_SSH_PORT;
    const remotePort = typeof raw.remotePort === 'number' && Number.isFinite(raw.remotePort) &&
      raw.remotePort >= 1 && raw.remotePort <= 65535
      ? Math.floor(raw.remotePort)
      : DEFAULT_REMOTE_PORT;
    return {
      host: typeof raw.host === 'string' ? raw.host.trim() : '',
      port,
      username: typeof raw.username === 'string' ? raw.username.trim() : '',
      privateKey: typeof raw.privateKey === 'string' ? raw.privateKey : '',
      passphrase: typeof raw.passphrase === 'string' ? raw.passphrase : '',
      remotePort,
      hostFingerprint: typeof raw.hostFingerprint === 'string' ? raw.hostFingerprint.trim() : '',
      requestsAuthorization: raw.requestsAuthorization === true
    };
  }
}
