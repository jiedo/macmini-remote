const MIN_INTERVAL_MS: number = 500;
const MAX_INTERVAL_MS: number = 4000;

interface SlotState {
  lastSentMs: number;
  intervalMs: number;
  timer: number;
}

/**
 * Rate-limits keyframe requests per display. A request inside the quiet period is deferred, not dropped:
 * on a static screen no later frame would arrive to trigger it again. The period doubles while requests
 * go unanswered so a decoder that keeps failing cannot flood the link with IDR frames.
 */
export class KeyFrameRequester {
  private readonly send: (displayIndex: number) => void;
  private readonly slots: Map<number, SlotState> = new Map();

  constructor(send: (displayIndex: number) => void) {
    this.send = send;
  }

  public request(displayIndex: number): void {
    let slot = this.slots.get(displayIndex);
    if (slot === undefined) {
      slot = { lastSentMs: 0, intervalMs: MIN_INTERVAL_MS, timer: -1 };
      this.slots.set(displayIndex, slot);
    }
    if (slot.timer >= 0) {
      return;
    }
    const target = slot;
    const waitMs = target.lastSentMs + target.intervalMs - Date.now();
    if (waitMs <= 0) {
      this.sendNow(displayIndex, target);
      return;
    }
    target.timer = setTimeout(() => {
      target.timer = -1;
      this.sendNow(displayIndex, target);
    }, waitMs);
  }

  /** A keyframe was accepted by the decoder: the pending request, if any, is satisfied. */
  public satisfied(displayIndex: number): void {
    const slot = this.slots.get(displayIndex);
    if (slot === undefined) {
      return;
    }
    if (slot.timer >= 0) {
      clearTimeout(slot.timer);
      slot.timer = -1;
    }
    // Keep the backoff if decoding breaks again right after this keyframe; relax it once it has held for a while.
    if (Date.now() - slot.lastSentMs > MAX_INTERVAL_MS) {
      slot.intervalMs = MIN_INTERVAL_MS;
    }
  }

  public reset(): void {
    this.slots.forEach((slot: SlotState) => {
      if (slot.timer >= 0) {
        clearTimeout(slot.timer);
      }
    });
    this.slots.clear();
  }

  private sendNow(displayIndex: number, slot: SlotState): void {
    const now = Date.now();
    slot.intervalMs = now - slot.lastSentMs > MAX_INTERVAL_MS * 2
      ? MIN_INTERVAL_MS
      : Math.min(slot.intervalMs * 2, MAX_INTERVAL_MS);
    slot.lastSentMs = now;
    this.send(displayIndex);
  }
}
