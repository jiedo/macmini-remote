import { vibrator } from '@kit.SensorServiceKit';

const EFFECT_LIGHT: string = 'haptic.effect.soft';
const EFFECT_FIRM: string = 'haptic.effect.hard';

function play(effectId: string): void {
  try {
    vibrator.startVibration(
      { type: 'preset', effectId: effectId, count: 1 },
      { id: 0, usage: 'touch' }
    ).catch(() => {
      // Devices without a haptic motor reject the call; visual feedback still applies.
    });
  } catch (_e) {
    // ignore
  }
}

/** Light tick for ordinary key presses. */
export function hapticTap(): void {
  play(EFFECT_LIGHT);
}

/** Stronger tick for mode changes (drag armed, voice start, three-finger swipe). */
export function hapticFirm(): void {
  play(EFFECT_FIRM);
}
