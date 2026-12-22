const BASE_DELAY_MS: number = 1000;
const MAX_DELAY_MS: number = 15000;
// A link must survive this long before the next drop starts over from the shortest delay.
const STABLE_LINK_MS: number = 10000;

/** Exponential backoff timer (1s, 2s, 4s ... 15s) for re-opening a dropped link. */
export class ReconnectScheduler {
  private readonly open: () => void;
  private attempt: number = 0;
  private timer: number = -1;
  private linkUpSinceMs: number = 0;

  constructor(open: () => void) {
    this.open = open;
  }

  public getAttempt(): number {
    return this.attempt;
  }

  public linkUp(): void {
    this.clearTimer();
    this.linkUpSinceMs = Date.now();
  }

  public schedule(): void {
    if (this.linkUpSinceMs > 0 && Date.now() - this.linkUpSinceMs >= STABLE_LINK_MS) {
      this.attempt = 0;
    }
    this.linkUpSinceMs = 0;
    this.clearTimer();
    const delayMs = Math.min(BASE_DELAY_MS * Math.pow(2, Math.min(this.attempt, 10)), MAX_DELAY_MS);
    this.attempt += 1;
    this.timer = setTimeout(() => {
      this.timer = -1;
      this.open();
    }, delayMs);
  }

  /** Skips the remaining wait; does nothing while an attempt is already in progress. */
  public retryNow(): void {
    if (this.timer < 0) {
      return;
    }
    this.clearTimer();
    this.attempt = 1;
    this.open();
  }

  public reset(): void {
    this.clearTimer();
    this.attempt = 0;
    this.linkUpSinceMs = 0;
  }

  private clearTimer(): void {
    if (this.timer >= 0) {
      clearTimeout(this.timer);
      this.timer = -1;
    }
  }
}
