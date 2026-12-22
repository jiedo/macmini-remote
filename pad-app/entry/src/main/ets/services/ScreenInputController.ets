import { AnimatorResult, UIContext } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { hapticFirm } from './Haptics';
import { isModifierKeyCode, mapKeyCodeToMac } from './KeyMapper';
import { RemoteClient } from './RemoteClient';

const MAX_SCREEN_SCALE: number = 2.5;
const LONG_PRESS_MS: number = 420;
const LONG_PRESS_DRAG_SLOP: number = 8;
const TWO_FINGER_TAP_MS: number = 320;
const THREE_FINGER_SWIPE_DISTANCE: number = 56;

export interface ScreenInputHost {
  client: RemoteClient | null;
  isConnected: boolean;
  keyboardFocused: boolean;
  activePopover: string;
  swapCtrlCmd: boolean;
  invertScroll: boolean;
  screenViewWidth: number;
  screenViewHeight: number;
  screenScale: number;
  screenOffsetX: number;
  screenOffsetY: number;
  getUIContext(): UIContext;
  focusScreenCanvas(): void;
  dismissKeyboard(): void;
  clearRoiDebounce(): void;
  scheduleRoiUpdate(delayMs: number): void;
  getDrawWidth(): number;
  getDrawHeight(): number;
  clampScreenOffset(ox: number, oy: number, scale: number): void;
  isPointInsideVideoRect(px: number, py: number): boolean;
  mapScreenPoint(px: number, py: number): number[];
  handleRemoteKeyEvent(event: KeyEvent): boolean;
  showTouchCue(x: number, y: number): void;
  hideTouchCue(): void;
}

export class ScreenInputController {
  private host: ScreenInputHost;
  private lastTouchX: number = -1;
  private lastTouchY: number = -1;
  private touchDownX: number = 0;
  private touchDownY: number = 0;
  private touchMoved: boolean = false;
  // 'none' | 'pan' | 'scroll' | 'vscroll' | 'hscroll' | 'press' (long press armed) | 'drag' | 'ignored'
  private singleFingerMode: string = 'none';
  private horizontalDrag: boolean = false;
  private panInertia: AnimatorResult | null = null;
  private touchDownTime: number = 0;
  private lastTapTime: number = 0;
  private lastTapX: number = 0;
  private lastTapY: number = 0;
  private longPressTimer: number = -1;
  private isTwoFinger: boolean = false;
  private twoFingerMode: string = 'none'; // 'none' | 'undecided' | 'pinch' | 'scroll'
  private twoFingerStartTime: number = 0;
  private twoFingerTapEligible: boolean = false;
  private isThreeFinger: boolean = false;
  private threeFingerFired: boolean = false;
  private threeFingerStartX: number = 0;
  private threeFingerStartY: number = 0;
  private twoFingerStartDist: number = 1;
  private twoFingerStartMidX: number = 0;
  private twoFingerStartMidY: number = 0;
  private twoFingerPrevMidX: number = 0;
  private twoFingerPrevMidY: number = 0;
  private pinchStartScale: number = 1.0;
  private pinchStartOffsetX: number = 0;
  private pinchStartOffsetY: number = 0;
  private lastMouseMoveSent: number = 0;
  private mouseMoveTimer: number = -1;
  private heldMacModifiers: Set<string> = new Set<string>();
  private activeMouseButton: string | null = null;
  private mouseVpPerUnit: number = 1;
  windowWidth: number = 0;
  windowHeight: number = 0;
  private lastWindowX: number = -1;
  private lastWindowY: number = -1;
  private touchMouseDragging: boolean = false;
  private touchWheelActive: boolean = false;
  private lastHoverX: number = -9999;
  private lastHoverY: number = -9999;
  private wheelPanActive: boolean = false;
  private lastWheelPanX: number = 0;
  private lastWheelPanY: number = 0;
  private lastAxisEventTime: number = 0;
  private lastKeyEventSig: string = '';

  constructor(host: ScreenInputHost) {
    this.host = host;
  }

  resetHover(): void {
    this.lastHoverX = -9999;
    this.lastHoverY = -9999;
  }

  private cancelPendingMouseMove(): void {
    if (this.mouseMoveTimer >= 0) {
      clearTimeout(this.mouseMoveTimer);
      this.mouseMoveTimer = -1;
    }
  }

  clearHeldInputState(): void {
    this.cancelPendingMouseMove();
    this.stopPanInertia();
    this.resetHover();
    this.mouseVpPerUnit = 1;
    this.lastWindowX = -1;
    this.lastWindowY = -1;
    this.heldMacModifiers.clear();
    this.activeMouseButton = null;
    this.touchMouseDragging = false;
    if (this.singleFingerMode === 'press' || this.singleFingerMode === 'drag') {
      // The finger may still be down; ignore it until the next touch.
      this.singleFingerMode = 'ignored';
      this.host.hideTouchCue();
    } else {
      this.singleFingerMode = 'none';
    }
    this.handleMouseWheelPanEnd();
  }

  releaseAllRemoteInputs(): void {
    this.clearHeldInputState();
    if (this.host.isConnected) {
      this.host.client?.sendReleaseAll();
    }
  }

  clearLongPressTimer(): void {
    if (this.longPressTimer >= 0) {
      clearTimeout(this.longPressTimer);
      this.longPressTimer = -1;
    }
  }

  handleHardwareKeyEvent(event: KeyEvent): boolean {
    if (this.host.keyboardFocused || this.host.activePopover === 'connection') {
      return false;
    }

    // Deduplicate when both onKeyPreIme and onKeyEventDispatch/onKeyEvent see the same event
    const sig = `${event.timestamp}_${event.keyCode}_${event.type}`;
    if (sig === this.lastKeyEventSig) {
      event.stopPropagation();
      return true;
    }
    this.lastKeyEventSig = sig;

    const isDown = event.type === KeyType.Down;
    const keyCode = event.keyCode;
    hilog.info(0x0002, 'KeyInput', 'keyCode=%{public}d type=%{public}d connected=%{public}s', keyCode, event.type, `${this.host.isConnected}`);

    if (this.host.handleRemoteKeyEvent(event)) {
      return true;
    }

    if (!this.host.isConnected) {
      return false;
    }

    const macKey = mapKeyCodeToMac(keyCode, this.host.swapCtrlCmd);
    if (macKey === null) {
      return false;
    }

    event.stopPropagation();

    if (isModifierKeyCode(keyCode)) {
      if (isDown) {
        this.heldMacModifiers.add(macKey);
      } else {
        this.heldMacModifiers.delete(macKey);
      }
      this.host.client?.sendKeyEvent(macKey, isDown);
      return true;
    }

    const mods: string[] = Array.from(this.heldMacModifiers);
    this.host.client?.sendKeyEvent(macKey, isDown, mods);
    return true;
  }

  updateEdgePan(event: MouseEvent): void {
    if (!this.host.isConnected || event.action !== MouseAction.Move) {
      return;
    }
    const prevX = this.lastWindowX;
    const prevY = this.lastWindowY;
    this.lastWindowX = event.x;
    this.lastWindowY = event.y;
    if (this.touchWheelActive || this.wheelPanActive || prevX < 0 || prevY < 0 ||
      this.windowWidth <= 0 || this.windowHeight <= 0) {
      return;
    }
    const rawX = event.rawDeltaX ?? 0;
    const rawY = event.rawDeltaY ?? 0;
    const dx = event.x - prevX;
    const dy = event.y - prevY;
    const left = event.x <= 1;
    const right = event.x >= this.windowWidth - 1;
    const top = event.y <= 1;
    const bottom = event.y >= this.windowHeight - 1;
    if (!left && !right && !top && !bottom) {
      // Learn the system pointer gain only from unconstrained motion.
      const rawDistance = Math.hypot(rawX, rawY);
      if (rawDistance > 0 && dx * rawX + dy * rawY > 0) {
        this.mouseVpPerUnit = Math.hypot(dx, dy) / rawDistance;
      }
      return;
    }
    // Only the part of each outward movement lost to clipping moves the desktop.
    const excessX = rawX * this.mouseVpPerUnit - dx;
    const excessY = rawY * this.mouseVpPerUnit - dy;
    const panX = left && rawX < 0 ? Math.min(0, excessX) : right && rawX > 0 ? Math.max(0, excessX) : 0;
    const panY = top && rawY < 0 ? Math.min(0, excessY) : bottom && rawY > 0 ? Math.max(0, excessY) : 0;
    if (panX === 0 && panY === 0) {
      return;
    }
    const x = this.host.screenOffsetX;
    const y = this.host.screenOffsetY;
    this.host.clampScreenOffset(x - panX, y - panY, this.host.screenScale);
    if (x !== this.host.screenOffsetX || y !== this.host.screenOffsetY) {
      this.host.scheduleRoiUpdate(100);
    }
  }

  stopPanInertia(): void {
    this.horizontalDrag = false;
    if (this.panInertia) {
      const motion = this.panInertia;
      this.panInertia = null;
      motion.cancel();
      this.host.scheduleRoiUpdate(80);
    }
  }

  startPanInertia(event: GestureEvent): void {
    if (!this.horizontalDrag || this.touchWheelActive || this.isTwoFinger || !this.host.isConnected ||
      Math.abs(event.velocityX) < 200 || Math.abs(event.velocityX) < Math.abs(event.velocityY)) {
      return;
    }
    const start = this.host.screenOffsetX;
    const limit = Math.max(0, (this.host.getDrawWidth() * this.host.screenScale - this.host.screenViewWidth) / 2);
    const velocity = Math.max(-5000, Math.min(5000, event.velocityX));
    const distance = Math.min(limit - start, Math.max(-limit - start, velocity * 0.18));
    if (Math.abs(distance) < 1) {
      return;
    }
    // Quadratic easing starts at the release velocity and stops at the target.
    const motion = this.host.getUIContext().createAnimator({
      duration: Math.max(1, Math.round(2000 * distance / velocity)), easing: 'linear', delay: 0,
      fill: 'forwards', direction: 'normal', iterations: 1, begin: 0, end: 1
    });
    this.host.clearRoiDebounce();
    this.panInertia = motion;
    motion.onFrame = (t: number) => {
      if (this.panInertia === motion) {
        this.host.screenOffsetX = start + distance * t * (2 - t);
      }
    };
    motion.onFinish = () => {
      if (this.panInertia === motion) {
        this.panInertia = null;
        this.host.scheduleRoiUpdate(80);
      }
    };
    motion.play();
  }

  private canPanHorizontally(): boolean {
    return this.host.screenScale > 1.01
      && this.host.getDrawWidth() * this.host.screenScale > this.host.screenViewWidth + 0.5;
  }

  private canPanVertically(): boolean {
    return this.host.screenScale > 1.01
      && this.host.getDrawHeight() * this.host.screenScale > this.host.screenViewHeight + 0.5;
  }

  private routeWheel(dx: number, dy: number): void {
    this.stopPanInertia();
    const dir = this.host.invertScroll ? 1 : -1;
    this.host.client?.sendScroll(dx * dir, dy * dir);
  }

  handleScreenTouch(event: TouchEvent): void {
    const stoppedInertia = this.panInertia !== null;
    if (event.type === TouchType.Down || event.type === TouchType.Cancel) {
      this.stopPanInertia();
    }
    if (event.type === TouchType.Down && this.host.keyboardFocused) {
      this.host.dismissKeyboard();
    }
    if (!this.host.isConnected) {
      return;
    }

    const t = event.touches[0] ?? event.changedTouches[0];
    // HarmonyOS can deliver wheel axes through touch events.
    const axisV = event.axisVertical ?? 0;
    const axisH = event.axisHorizontal ?? 0;
    if (axisV !== 0 || axisH !== 0) {
      this.lastAxisEventTime = Date.now();
      const scaleV = Math.abs(axisV) <= 2 ? 32.0 : 4.0;
      const scaleH = Math.abs(axisH) <= 2 ? 32.0 : 4.0;
      hilog.info(0x0001, 'MouseInput', 'TouchAxis v=%{public}s h=%{public}s', axisV.toFixed(2), axisH.toFixed(2));
      this.routeWheel(axisH * scaleH, axisV * scaleV);
      return;
    }

    if (!t) {
      return;
    }

    // On HarmonyOS tablets, external mouse left-click & drag is delivered to onTouch with
    // source=TouchScreen(2) and sourceTool=MOUSE(7 or SourceTool.MOUSE), bypassing onMouse Press/Release.
    const isMouseTool = event.source === SourceType.Mouse ||
      event.sourceTool === SourceTool.MOUSE ||
      event.sourceTool === 7;
    if (isMouseTool) {
      if (this.activeMouseButton !== null) {
        return;
      }
      const mappedMouse = this.host.mapScreenPoint(t.x, t.y);
      const mnx = mappedMouse[0];
      const mny = mappedMouse[1];
      this.lastHoverX = t.x;
      this.lastHoverY = t.y;
      if (event.type === TouchType.Down) {
        if (!this.host.isPointInsideVideoRect(t.x, t.y)) {
          return;
        }
        this.touchMouseDragging = true;
        this.lastMouseMoveSent = Date.now();
        hilog.info(0x0001, 'MouseInput', 'TouchMouseDown nx=%{public}s ny=%{public}s', mnx.toFixed(3), mny.toFixed(3));
        this.host.client?.sendMouseAbs(mnx, mny);
        this.host.client?.sendMouseDown('left');
      } else if (event.type === TouchType.Move) {
        if (this.touchMouseDragging) {
          const now = Date.now();
          if (now - this.lastMouseMoveSent >= 8) {
            this.lastMouseMoveSent = now;
            this.host.client?.sendMouseAbs(mnx, mny);
          }
        }
      } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        if (this.touchMouseDragging) {
          this.touchMouseDragging = false;
          hilog.info(0x0001, 'MouseInput', 'TouchMouseUp nx=%{public}s ny=%{public}s', mnx.toFixed(3), mny.toFixed(3));
          this.host.client?.sendMouseAbs(mnx, mny);
          this.host.client?.sendMouseUp('left');
        }
      }
      return;
    }

    // On HarmonyOS tablets, external mouse scroll wheel (axis-begin/update/end) is converted into
    // a synthetic single-finger TouchEvent (src=2, tool=1) starting at the exact mouse cursor position
    // (or with synthetic finger id >= 10000).
    if (event.touches.length === 1 && event.type === TouchType.Down) {
      const nearMouseCursor = Math.abs(t.x - this.lastHoverX) <= 6 && Math.abs(t.y - this.lastHoverY) <= 6;
      if (t.id >= 10000 || nearMouseCursor) {
        this.touchMoved = true;
        this.touchWheelActive = true;
        this.lastTouchX = t.x;
        this.lastTouchY = t.y;
        hilog.info(0x0001, 'MouseInput', 'TouchWheelBegin id=%{public}d x=%{public}s y=%{public}s',
          t.id, t.x.toFixed(1), t.y.toFixed(1));
        return;
      }
    }
    if (this.touchWheelActive) {
      if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        this.touchWheelActive = false;
      }
      // PanGesture handles the continuous 60Hz wheel deltas losslessly (avoiding onTouch dropouts & double-sends)
      return;
    }

    if (event.touches.length >= 2) {
      this.clearLongPressTimer();
      this.finishFingerDrag(false);
    }
    if (this.handleThreeFinger(event)) {
      return;
    }

    if (event.touches.length >= 2) {
      const t0 = event.touches[0];
      const t1 = event.touches[1];
      const midX = (t0.x + t1.x) / 2;
      const midY = (t0.y + t1.y) / 2;
      const dist = Math.hypot(t1.x - t0.x, t1.y - t0.y);

      if (!this.isTwoFinger) {
        this.isTwoFinger = true;
        this.twoFingerMode = 'undecided';
        this.twoFingerStartTime = Date.now();
        // A second finger that joins an ongoing drag or pan is not a two-finger tap.
        this.twoFingerTapEligible = this.singleFingerMode === 'none' && !this.touchMoved;
        this.singleFingerMode = 'none';
        this.touchMoved = true;
        this.lastTouchX = -1;
        this.lastTouchY = -1;
        this.twoFingerStartDist = Math.max(dist, 1);
        this.twoFingerStartMidX = midX;
        this.twoFingerStartMidY = midY;
        this.twoFingerPrevMidX = midX;
        this.twoFingerPrevMidY = midY;
        this.pinchStartScale = this.host.screenScale;
        this.pinchStartOffsetX = this.host.screenOffsetX;
        this.pinchStartOffsetY = this.host.screenOffsetY;
      } else if (event.type === TouchType.Move) {
        if (this.twoFingerMode === 'undecided') {
          const distDelta = Math.abs(dist - this.twoFingerStartDist);
          const scaleRatio = dist / this.twoFingerStartDist;
          const midMove = Math.hypot(midX - this.twoFingerStartMidX, midY - this.twoFingerStartMidY);
          if (distDelta > 16 || scaleRatio > 1.14 || scaleRatio < 0.87) {
            this.twoFingerMode = 'pinch';
            this.host.clearRoiDebounce();
          } else if (midMove > 10) {
            this.twoFingerMode = 'scroll';
            if (this.host.isPointInsideVideoRect(midX, midY)) {
              const scrollTarget = this.host.mapScreenPoint(midX, midY);
              this.host.client?.sendMouseAbs(scrollTarget[0], scrollTarget[1]);
            }
          }
        }
        if (this.twoFingerMode === 'pinch') {
          const rawScale = dist / this.twoFingerStartDist;
          const next = Math.min(Math.max(this.pinchStartScale * rawScale, 1.0), MAX_SCREEN_SCALE);
          const ratio = next / Math.max(this.pinchStartScale, 0.1);
          const cx = this.host.screenViewWidth / 2;
          const cy = this.host.screenViewHeight / 2;
          const nextOx = (midX - cx) - ((this.twoFingerStartMidX - cx) - this.pinchStartOffsetX) * ratio;
          const nextOy = (midY - cy) - ((this.twoFingerStartMidY - cy) - this.pinchStartOffsetY) * ratio;
          this.host.screenScale = next;
          this.host.clampScreenOffset(nextOx, nextOy, next);
        } else if (this.twoFingerMode === 'scroll') {
          const dx = midX - this.twoFingerPrevMidX;
          const dy = midY - this.twoFingerPrevMidY;
          if (dx !== 0 || dy !== 0) {
            const dir = this.host.invertScroll ? -1 : 1;
            this.host.client?.sendScroll(dx * 2.2 * dir, dy * 2.2 * dir);
          }
        }
        this.twoFingerPrevMidX = midX;
        this.twoFingerPrevMidY = midY;
      } else if (event.type === TouchType.Cancel) {
        const wasPinch = this.twoFingerMode === 'pinch';
        this.isTwoFinger = false;
        this.twoFingerMode = 'none';
        this.lastTouchX = -1;
        this.lastTouchY = -1;
        if (wasPinch) {
          this.host.scheduleRoiUpdate(80);
        }
      }
      return;
    }

    if (this.isTwoFinger) {
      if ((event.type === TouchType.Up && event.touches.length <= 1) || event.type === TouchType.Cancel) {
        const wasPinch = this.twoFingerMode === 'pinch';
        const wasTap = this.twoFingerTapEligible && this.twoFingerMode === 'undecided' && event.type === TouchType.Up
          && Date.now() - this.twoFingerStartTime < TWO_FINGER_TAP_MS;
        this.isTwoFinger = false;
        this.twoFingerMode = 'none';
        this.lastTouchX = -1;
        this.lastTouchY = -1;
        if (wasPinch) {
          this.host.scheduleRoiUpdate(80);
        } else if (wasTap) {
          this.rightClickAt(this.twoFingerStartMidX, this.twoFingerStartMidY);
        }
      }
      return;
    }

    // Unified single-finger touch:
    // - Tap / Double-tap -> Mac left click / double-click
    // - Long press, then release -> Mac right click
    // - Long press, then move -> Mac left-button drag (select text, move windows)
    // - Drag -> Pan the overflow; axes without viewport overflow scroll remote content
    if (event.type === TouchType.Down) {
      this.clearLongPressTimer();
      this.host.clearRoiDebounce();
      this.lastTouchX = t.x;
      this.lastTouchY = t.y;
      this.touchDownX = t.x;
      this.touchDownY = t.y;
      // A touch that brakes a fling must not click the remote desktop.
      this.touchMoved = stoppedInertia;
      this.singleFingerMode = 'none';
      this.touchDownTime = Date.now();
      const pressX = t.x;
      const pressY = t.y;
      this.longPressTimer = setTimeout(() => {
        this.longPressTimer = -1;
        if (!this.touchMoved && !this.isTwoFinger && this.host.isConnected && this.host.isPointInsideVideoRect(pressX, pressY)) {
          this.singleFingerMode = 'press';
          hapticFirm();
          this.host.showTouchCue(pressX, pressY);
          const mapped = this.host.mapScreenPoint(pressX, pressY);
          this.host.client?.sendMouseAbs(mapped[0], mapped[1]);
        }
      }, LONG_PRESS_MS);
    } else if (event.type === TouchType.Move) {
      if (this.singleFingerMode === 'ignored') {
        return;
      }
      if (this.singleFingerMode === 'press' || this.singleFingerMode === 'drag') {
        this.lastTouchX = t.x;
        this.lastTouchY = t.y;
        this.updateFingerDrag(t.x, t.y);
        return;
      }
      if (this.lastTouchX < 0 || this.lastTouchY < 0) {
        this.lastTouchX = t.x;
        this.lastTouchY = t.y;
        return;
      }
      const dx = t.x - this.lastTouchX;
      const dy = t.y - this.lastTouchY;
      this.lastTouchX = t.x;
      this.lastTouchY = t.y;
      const totalDx = t.x - this.touchDownX;
      const totalDy = t.y - this.touchDownY;
      const movedPastSlop = Math.hypot(totalDx, totalDy) > 6;
      if (!this.touchMoved && movedPastSlop) {
        this.touchMoved = true;
        this.clearLongPressTimer();
      }
      // A synthetic wheel move can arrive before PanGesture identifies the wheel.
      // Leave the first vertical delta to the same recognizer used by the pan callbacks.
      if (this.singleFingerMode === 'none' && !this.wheelPanActive && this.isWheelPan(totalDx, totalDy)) {
        return;
      }
      if (this.singleFingerMode === 'none' && movedPastSlop) {
        const canPanH = this.canPanHorizontally();
        const canPanV = this.canPanVertically();
        if (!canPanH && !canPanV) {
          this.singleFingerMode = 'scroll';
        } else if (!canPanV && Math.abs(totalDy) > Math.abs(totalDx)) {
          this.singleFingerMode = 'vscroll';
        } else if (!canPanH && Math.abs(totalDx) > Math.abs(totalDy)) {
          this.singleFingerMode = 'hscroll';
        } else {
          this.singleFingerMode = 'pan';
        }
        if (this.singleFingerMode !== 'pan' && this.host.isPointInsideVideoRect(this.touchDownX, this.touchDownY)) {
          const scrollTarget = this.host.mapScreenPoint(this.touchDownX, this.touchDownY);
          this.host.client?.sendMouseAbs(scrollTarget[0], scrollTarget[1]);
        }
      }
      if (this.singleFingerMode === 'scroll') {
        if (dx !== 0 || dy !== 0) {
          const dir = this.host.invertScroll ? -1 : 1;
          this.host.client?.sendScroll(dx * 2.2 * dir, dy * 2.2 * dir);
        }
      } else if (this.singleFingerMode === 'vscroll') {
        if (dy !== 0) {
          const dir = this.host.invertScroll ? -1 : 1;
          this.host.client?.sendScroll(0, dy * 2.2 * dir);
        }
      } else if (this.singleFingerMode === 'hscroll') {
        if (dx !== 0) {
          const dir = this.host.invertScroll ? -1 : 1;
          this.host.client?.sendScroll(dx * 2.2 * dir, 0);
        }
      } else if (this.singleFingerMode === 'pan') {
        if (dx !== 0) {
          this.horizontalDrag = true;
        }
        this.host.clampScreenOffset(this.host.screenOffsetX + dx, this.host.screenOffsetY + dy, this.host.screenScale);
      }
    } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
      this.clearLongPressTimer();
      const endedMode = this.singleFingerMode;
      if (endedMode === 'press' || endedMode === 'drag') {
        this.lastTouchX = t.x;
        this.lastTouchY = t.y;
        this.finishFingerDrag(event.type === TouchType.Up);
        this.singleFingerMode = 'none';
        return;
      }
      this.singleFingerMode = 'none';
      if (endedMode === 'ignored' || event.type === TouchType.Cancel) {
        return;
      }
      const elapsed = Date.now() - this.touchDownTime;
      if (this.touchMoved) {
        if (this.host.screenScale > 1.15 && !this.panInertia) {
          this.host.scheduleRoiUpdate(80);
        }
      } else if (elapsed < 300 && this.host.isPointInsideVideoRect(t.x, t.y)) {
        const mapped = this.host.mapScreenPoint(t.x, t.y);
        this.host.client?.sendMouseAbs(mapped[0], mapped[1]);
        const now = Date.now();
        const nearLastTap = Math.hypot(t.x - this.lastTapX, t.y - this.lastTapY) < 28;
        if (now - this.lastTapTime < 300 && nearLastTap) {
          this.host.client?.sendClick('left', 2);
          this.lastTapTime = 0;
        } else {
          this.host.client?.sendClick('left', 1);
          this.lastTapTime = now;
          this.lastTapX = t.x;
          this.lastTapY = t.y;
        }
      }
    }
  }

  private rightClickAt(x: number, y: number): void {
    if (!this.host.isPointInsideVideoRect(x, y)) {
      return;
    }
    hapticFirm();
    const mapped = this.host.mapScreenPoint(x, y);
    this.host.client?.sendMouseAbs(mapped[0], mapped[1]);
    this.host.client?.sendClick('right', 1);
  }

  private updateFingerDrag(x: number, y: number): void {
    if (this.singleFingerMode === 'press') {
      if (Math.hypot(x - this.touchDownX, y - this.touchDownY) <= LONG_PRESS_DRAG_SLOP) {
        return;
      }
      // Press exactly where the finger first landed so text selection starts at the intended glyph.
      this.singleFingerMode = 'drag';
      this.host.hideTouchCue();
      const start = this.host.mapScreenPoint(this.touchDownX, this.touchDownY);
      this.host.client?.sendMouseAbs(start[0], start[1]);
      this.host.client?.sendMouseDown('left');
      this.lastMouseMoveSent = 0;
    }
    const now = Date.now();
    if (now - this.lastMouseMoveSent >= 8) {
      this.lastMouseMoveSent = now;
      const mapped = this.host.mapScreenPoint(x, y);
      this.host.client?.sendMouseAbs(mapped[0], mapped[1]);
    }
  }

  /** End an armed long press or an active drag. A plain long press only right-clicks on a clean release. */
  private finishFingerDrag(allowRightClick: boolean): void {
    if (this.singleFingerMode === 'drag') {
      const mapped = this.host.mapScreenPoint(this.lastTouchX, this.lastTouchY);
      this.host.client?.sendMouseAbs(mapped[0], mapped[1]);
      this.host.client?.sendMouseUp('left');
    } else if (this.singleFingerMode === 'press') {
      this.host.hideTouchCue();
      if (allowRightClick) {
        this.host.client?.sendClick('right', 1);
      }
    } else {
      return;
    }
    this.singleFingerMode = 'ignored';
  }

  /** Three-finger swipe: left/right switches macOS spaces, up opens Mission Control. */
  private handleThreeFinger(event: TouchEvent): boolean {
    const count = event.touches.length;
    if (!this.isThreeFinger) {
      if (count < 3) {
        return false;
      }
      if (this.isTwoFinger && this.twoFingerMode === 'pinch') {
        this.host.scheduleRoiUpdate(80);
      }
      this.isTwoFinger = false;
      this.twoFingerMode = 'none';
      this.isThreeFinger = true;
      this.threeFingerFired = false;
      this.touchMoved = true;
      this.lastTouchX = -1;
      this.lastTouchY = -1;
      this.singleFingerMode = 'ignored';
      this.threeFingerStartX = (event.touches[0].x + event.touches[1].x + event.touches[2].x) / 3;
      this.threeFingerStartY = (event.touches[0].y + event.touches[1].y + event.touches[2].y) / 3;
      return true;
    }
    if (event.type === TouchType.Cancel || (event.type === TouchType.Up && count <= 1)) {
      this.isThreeFinger = false;
      return true;
    }
    if (event.type === TouchType.Down && count === 1) {
      // A missed release must not swallow a fresh touch.
      this.isThreeFinger = false;
      return false;
    }
    if (event.type === TouchType.Move && count >= 3 && !this.threeFingerFired) {
      const dx = (event.touches[0].x + event.touches[1].x + event.touches[2].x) / 3 - this.threeFingerStartX;
      const dy = (event.touches[0].y + event.touches[1].y + event.touches[2].y) / 3 - this.threeFingerStartY;
      let code = '';
      if (Math.abs(dx) >= THREE_FINGER_SWIPE_DISTANCE && Math.abs(dx) > Math.abs(dy) * 1.5) {
        // Content follows the fingers, matching the macOS trackpad.
        code = dx < 0 ? 'right' : 'left';
      } else if (dy <= -THREE_FINGER_SWIPE_DISTANCE && Math.abs(dy) > Math.abs(dx) * 1.5) {
        code = 'up';
      }
      if (code.length > 0) {
        this.threeFingerFired = true;
        hapticFirm();
        this.host.client?.sendKey(code, ['ctrl']);
      }
    }
    return true;
  }

  private mapMouseButton(button: MouseButton): string | null {
    if (button === MouseButton.Left) {
      return 'left';
    }
    if (button === MouseButton.Right) {
      return 'right';
    }
    if (button === MouseButton.Middle) {
      return 'middle';
    }
    return null;
  }

  handleScreenMouse(event: MouseEvent): void {
    if (this.panInertia) {
      this.stopPanInertia();
    }
    this.lastHoverX = event.x;
    this.lastHoverY = event.y;

    if (event.action === MouseAction.Press && this.host.keyboardFocused) {
      this.host.dismissKeyboard();
    }

    if (!this.host.isConnected) {
      return;
    }

    // Let moves bubble to the window for edge panning.
    if (event.action !== MouseAction.Move) {
      event.stopPropagation();
    }

    // A held-back move must never be delivered after the press/release that follows it.
    this.cancelPendingMouseMove();
    const mapped = this.host.mapScreenPoint(event.x, event.y);
    const nx = mapped[0];
    const ny = mapped[1];

    if (event.action === MouseAction.Move) {
      const now = Date.now();
      const minInterval = this.activeMouseButton !== null ? 8 : 12;
      const waitMs = minInterval - (now - this.lastMouseMoveSent);
      if (waitMs <= 0) {
        this.lastMouseMoveSent = now;
        this.host.client?.sendMouseAbs(nx, ny);
      } else {
        // Without this the pointer rests wherever the last unthrottled move happened to be.
        this.mouseMoveTimer = setTimeout(() => {
          this.mouseMoveTimer = -1;
          this.lastMouseMoveSent = Date.now();
          this.host.client?.sendMouseAbs(nx, ny);
        }, waitMs);
      }
    } else if (event.action === MouseAction.Press) {
      // Ignore clicks on letterbox black bars
      if (!this.host.isPointInsideVideoRect(event.x, event.y)) {
        return;
      }
      const btn = this.mapMouseButton(event.button);
      if (btn !== null) {
        this.activeMouseButton = btn;
        this.lastMouseMoveSent = Date.now();
        hilog.info(0x0002, 'MouseInput', 'Press btn=%{public}s nx=%{public}s ny=%{public}s', btn, nx.toFixed(3), ny.toFixed(3));
        this.host.client?.sendMouseAbs(nx, ny);
        this.host.client?.sendMouseDown(btn);
      }
    } else if (event.action === MouseAction.Release) {
      const btn = this.activeMouseButton;
      if (btn !== null) {
        this.activeMouseButton = null;
        hilog.info(0x0002, 'MouseInput', 'Release btn=%{public}s nx=%{public}s ny=%{public}s', btn, nx.toFixed(3), ny.toFixed(3));
        this.host.client?.sendMouseAbs(nx, ny);
        this.host.client?.sendMouseUp(btn);
      }
      this.host.focusScreenCanvas();
    } else if (event.action === MouseAction.CANCEL) {
      hilog.info(0x0002, 'MouseInput', 'Cancel activeBtn=%{public}s', this.activeMouseButton ?? 'none');
      if (this.activeMouseButton !== null) {
        const btn = this.activeMouseButton;
        this.activeMouseButton = null;
        this.host.client?.sendMouseUp(btn);
      }
    }
  }

  handleMouseWheel(event: AxisEvent): void {
    const v = event.getVerticalAxisValue();
    const h = event.getHorizontalAxisValue();
    hilog.info(0x0001, 'MouseInput', 'Axis action=%{public}d v=%{public}s h=%{public}s step=%{public}s',
      event.action, v.toFixed(2), h.toFixed(2), `${event.scrollStep ?? 0}`);
    if (!this.host.isConnected || event.action === AxisAction.END) {
      return;
    }
    if (v !== 0 || h !== 0) {
      this.lastAxisEventTime = Date.now();
      const scaleV = Math.abs(v) <= 2 ? 32.0 : 4.0;
      const scaleH = Math.abs(h) <= 2 ? 32.0 : 4.0;
      this.routeWheel(h * scaleH, v * scaleV);
    }
  }

  private isWheelPan(dx: number, dy: number): boolean {
    return this.activeMouseButton === null && !this.touchMouseDragging && dx === 0 && Math.abs(dy) >= 2;
  }

  handleMouseWheelPanStart(event: GestureEvent): void {
    this.lastWheelPanX = event.offsetX;
    this.lastWheelPanY = event.offsetY;
    if (!this.host.isConnected) {
      return;
    }
    this.wheelPanActive = true;
    // Even if mouse moved slightly right before scrolling (missing TouchDown cursor check),
    // a HarmonyOS wheel pan always has exact 0 horizontal offset with non-zero vertical offset.
    if (!this.touchWheelActive && this.singleFingerMode === 'none' && this.isWheelPan(event.offsetX, event.offsetY)) {
      this.touchWheelActive = true;
      this.clearLongPressTimer();
      this.touchMoved = true;
    }
    if (this.touchWheelActive && Date.now() - this.lastAxisEventTime >= 40 &&
      (event.offsetX !== 0 || event.offsetY !== 0)) {
      this.routeWheel(-event.offsetX * 2.2, -event.offsetY * 2.2);
    }
  }

  handleMouseWheelPanUpdate(event: GestureEvent): void {
    if (!this.host.isConnected) {
      return;
    }
    // Skip if onAxisEvent already handled this wheel event
    if (Date.now() - this.lastAxisEventTime < 40) {
      this.lastWheelPanX = event.offsetX;
      this.lastWheelPanY = event.offsetY;
      return;
    }
    if (!this.touchWheelActive && this.singleFingerMode === 'none' && this.isWheelPan(event.offsetX, event.offsetY)) {
      this.touchWheelActive = true;
      this.clearLongPressTimer();
      this.touchMoved = true;
    }
    const axisV = event.axisVertical ?? 0;
    const axisH = event.axisHorizontal ?? 0;
    const isWheelSource = this.touchWheelActive ||
      (axisV !== 0 || axisH !== 0) ||
      (event.source === SourceType.Mouse && this.activeMouseButton === null && !this.touchMouseDragging);
    if (!isWheelSource) {
      this.lastWheelPanX = event.offsetX;
      this.lastWheelPanY = event.offsetY;
      return;
    }
    const dx = event.offsetX - this.lastWheelPanX;
    const dy = event.offsetY - this.lastWheelPanY;
    this.lastWheelPanX = event.offsetX;
    this.lastWheelPanY = event.offsetY;
    const scrollX = axisH !== 0 ? axisH * (Math.abs(axisH) <= 2 ? 32.0 : 4.0) : dx * 2.2;
    const scrollY = axisV !== 0 ? axisV * (Math.abs(axisV) <= 2 ? 32.0 : 4.0) : dy * 2.2;
    if (scrollX !== 0 || scrollY !== 0) {
      const dir = this.touchWheelActive ? -1 : 1;
      this.routeWheel(scrollX * dir, scrollY * dir);
    }
  }

  handleMouseWheelPanEnd(): void {
    this.horizontalDrag = false;
    this.wheelPanActive = false;
    this.touchWheelActive = false;
  }
}
