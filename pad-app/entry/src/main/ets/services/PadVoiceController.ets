export type PadVoiceState = 'idle' | 'holding' | 'latched';

const LATCH_TAP_MS: number = 300;
// Keep Fn and the mic open briefly so the last syllable reaches the Mac before Fn is released.
const TAIL_RELEASE_MS: number = 220;

export interface PadVoiceHost {
  /** Returns false (after informing the user) when a session cannot start now. */
  prepareStart: () => boolean;
  setFn: (down: boolean) => void;
  setMic: (on: boolean) => void;
  onStateChange: (state: PadVoiceState) => void;
}

/**
 * On-screen voice key: hold to talk, or tap to latch and tap again to finish.
 * Drives the Mac Fn key and the pad microphone as a single session.
 */
export class PadVoiceController {
  private host: PadVoiceHost;
  private state: PadVoiceState = 'idle';
  private pressTime: number = 0;
  private tailTimer: number = -1;
  private engaged: boolean = false;

  constructor(host: PadVoiceHost) {
    this.host = host;
  }

  public press(): void {
    if (this.state === 'latched') {
      this.finish();
      return;
    }
    if (this.state !== 'idle') {
      return;
    }
    // Complete a pending tail first so the Mac sees a clean Fn up -> down edge.
    this.disengage();
    if (!this.host.prepareStart()) {
      return;
    }
    this.pressTime = Date.now();
    this.engaged = true;
    this.setState('holding');
    this.host.setFn(true);
    this.host.setMic(true);
  }

  public release(): void {
    if (this.state !== 'holding') {
      return;
    }
    if (Date.now() - this.pressTime < LATCH_TAP_MS) {
      this.setState('latched');
    } else {
      this.finish();
    }
  }

  public cancel(): void {
    if (this.state === 'holding') {
      this.finish();
    }
  }

  /** Stop immediately without a tail (disconnect, focus loss, remote voice takeover). */
  public abort(): void {
    this.setState('idle');
    this.disengage();
  }

  private finish(): void {
    this.setState('idle');
    this.tailTimer = setTimeout(() => {
      this.tailTimer = -1;
      this.disengage();
    }, TAIL_RELEASE_MS);
  }

  private disengage(): void {
    if (this.tailTimer >= 0) {
      clearTimeout(this.tailTimer);
      this.tailTimer = -1;
    }
    if (!this.engaged) {
      return;
    }
    this.engaged = false;
    this.host.setFn(false);
    this.host.setMic(false);
  }

  private setState(next: PadVoiceState): void {
    if (this.state !== next) {
      this.state = next;
      this.host.onStateChange(next);
    }
  }
}
