import { KeyCode } from '@kit.InputKit';

export function isModifierKeyCode(keyCode: number): boolean {
  return keyCode === KeyCode.KEYCODE_SHIFT_LEFT ||
    keyCode === KeyCode.KEYCODE_SHIFT_RIGHT ||
    keyCode === KeyCode.KEYCODE_CTRL_LEFT ||
    keyCode === KeyCode.KEYCODE_CTRL_RIGHT ||
    keyCode === KeyCode.KEYCODE_ALT_LEFT ||
    keyCode === KeyCode.KEYCODE_ALT_RIGHT ||
    keyCode === KeyCode.KEYCODE_META_LEFT ||
    keyCode === KeyCode.KEYCODE_META_RIGHT;
}

export function mapKeyCodeToMac(keyCode: number, swapCtrlCmd: boolean): string | null {
  switch (keyCode) {
    // Modifiers
    case KeyCode.KEYCODE_SHIFT_LEFT:
    case KeyCode.KEYCODE_SHIFT_RIGHT:
      return 'shift';
    case KeyCode.KEYCODE_CTRL_LEFT:
    case KeyCode.KEYCODE_CTRL_RIGHT:
      return swapCtrlCmd ? 'cmd' : 'ctrl';
    case KeyCode.KEYCODE_META_LEFT:
    case KeyCode.KEYCODE_META_RIGHT:
      return swapCtrlCmd ? 'ctrl' : 'cmd';
    case KeyCode.KEYCODE_ALT_LEFT:
    case KeyCode.KEYCODE_ALT_RIGHT:
      return 'opt';

    // Letters
    case KeyCode.KEYCODE_A: return 'a';
    case KeyCode.KEYCODE_B: return 'b';
    case KeyCode.KEYCODE_C: return 'c';
    case KeyCode.KEYCODE_D: return 'd';
    case KeyCode.KEYCODE_E: return 'e';
    case KeyCode.KEYCODE_F: return 'f';
    case KeyCode.KEYCODE_G: return 'g';
    case KeyCode.KEYCODE_H: return 'h';
    case KeyCode.KEYCODE_I: return 'i';
    case KeyCode.KEYCODE_J: return 'j';
    case KeyCode.KEYCODE_K: return 'k';
    case KeyCode.KEYCODE_L: return 'l';
    case KeyCode.KEYCODE_M: return 'm';
    case KeyCode.KEYCODE_N: return 'n';
    case KeyCode.KEYCODE_O: return 'o';
    case KeyCode.KEYCODE_P: return 'p';
    case KeyCode.KEYCODE_Q: return 'q';
    case KeyCode.KEYCODE_R: return 'r';
    case KeyCode.KEYCODE_S: return 's';
    case KeyCode.KEYCODE_T: return 't';
    case KeyCode.KEYCODE_U: return 'u';
    case KeyCode.KEYCODE_V: return 'v';
    case KeyCode.KEYCODE_W: return 'w';
    case KeyCode.KEYCODE_X: return 'x';
    case KeyCode.KEYCODE_Y: return 'y';
    case KeyCode.KEYCODE_Z: return 'z';

    // Digits
    case KeyCode.KEYCODE_0: return '0';
    case KeyCode.KEYCODE_1: return '1';
    case KeyCode.KEYCODE_2: return '2';
    case KeyCode.KEYCODE_3: return '3';
    case KeyCode.KEYCODE_4: return '4';
    case KeyCode.KEYCODE_5: return '5';
    case KeyCode.KEYCODE_6: return '6';
    case KeyCode.KEYCODE_7: return '7';
    case KeyCode.KEYCODE_8: return '8';
    case KeyCode.KEYCODE_9: return '9';

    // Punctuation & symbols
    case KeyCode.KEYCODE_MINUS: return '-';
    case KeyCode.KEYCODE_EQUALS: return '=';
    case KeyCode.KEYCODE_LEFT_BRACKET: return '[';
    case KeyCode.KEYCODE_RIGHT_BRACKET: return ']';
    case KeyCode.KEYCODE_BACKSLASH: return '\\';
    case KeyCode.KEYCODE_SEMICOLON: return ';';
    case KeyCode.KEYCODE_APOSTROPHE: return '\'';
    case KeyCode.KEYCODE_GRAVE: return '`';
    case KeyCode.KEYCODE_COMMA: return ',';
    case KeyCode.KEYCODE_PERIOD: return '.';
    case KeyCode.KEYCODE_SLASH: return '/';

    // Control & whitespace
    case KeyCode.KEYCODE_ENTER:
      return 'enter';
    case KeyCode.KEYCODE_NUMPAD_ENTER:
      return 'numpad_enter';
    case KeyCode.KEYCODE_TAB: return 'tab';
    case KeyCode.KEYCODE_SPACE: return 'space';
    case KeyCode.KEYCODE_DEL: return 'backspace';
    case KeyCode.KEYCODE_FORWARD_DEL: return 'forwarddelete';
    case KeyCode.KEYCODE_ESCAPE: return 'escape';
    case KeyCode.KEYCODE_CAPS_LOCK: return 'capslock';
    case KeyCode.KEYCODE_INSERT: return 'insert';

    // Navigation
    case KeyCode.KEYCODE_DPAD_LEFT: return 'left';
    case KeyCode.KEYCODE_DPAD_RIGHT: return 'right';
    case KeyCode.KEYCODE_DPAD_UP: return 'up';
    case KeyCode.KEYCODE_DPAD_DOWN: return 'down';
    case KeyCode.KEYCODE_MOVE_HOME: return 'home';
    case KeyCode.KEYCODE_MOVE_END: return 'end';
    case KeyCode.KEYCODE_PAGE_UP: return 'pageup';
    case KeyCode.KEYCODE_PAGE_DOWN: return 'pagedown';

    // Function keys (including PC PrintScreen/ScrollLock/Pause -> Mac F13/F14/F15)
    case KeyCode.KEYCODE_F1: return 'f1';
    case KeyCode.KEYCODE_F2: return 'f2';
    case KeyCode.KEYCODE_F3: return 'f3';
    case KeyCode.KEYCODE_F4: return 'f4';
    case KeyCode.KEYCODE_F5: return 'f5';
    case KeyCode.KEYCODE_F6: return 'f6';
    case KeyCode.KEYCODE_F7: return 'f7';
    case KeyCode.KEYCODE_F8: return 'f8';
    case KeyCode.KEYCODE_F9: return 'f9';
    case KeyCode.KEYCODE_F10: return 'f10';
    case KeyCode.KEYCODE_F11: return 'f11';
    case KeyCode.KEYCODE_F12: return 'f12';
    case KeyCode.KEYCODE_F13:
    case KeyCode.KEYCODE_SYSRQ:
    case KeyCode.KEYCODE_PRINT:
      return 'f13';
    case KeyCode.KEYCODE_F14:
    case KeyCode.KEYCODE_SCROLL_LOCK:
      return 'f14';
    case KeyCode.KEYCODE_F15:
    case KeyCode.KEYCODE_BREAK:
      return 'f15';
    case KeyCode.KEYCODE_F16: return 'f16';
    case KeyCode.KEYCODE_F17: return 'f17';
    case KeyCode.KEYCODE_F18: return 'f18';
    case KeyCode.KEYCODE_F19: return 'f19';
    case KeyCode.KEYCODE_F20: return 'f20';

    // Numpad
    case KeyCode.KEYCODE_NUM_LOCK: return 'numlock';
    case KeyCode.KEYCODE_NUMPAD_0: return 'numpad0';
    case KeyCode.KEYCODE_NUMPAD_1: return 'numpad1';
    case KeyCode.KEYCODE_NUMPAD_2: return 'numpad2';
    case KeyCode.KEYCODE_NUMPAD_3: return 'numpad3';
    case KeyCode.KEYCODE_NUMPAD_4: return 'numpad4';
    case KeyCode.KEYCODE_NUMPAD_5: return 'numpad5';
    case KeyCode.KEYCODE_NUMPAD_6: return 'numpad6';
    case KeyCode.KEYCODE_NUMPAD_7: return 'numpad7';
    case KeyCode.KEYCODE_NUMPAD_8: return 'numpad8';
    case KeyCode.KEYCODE_NUMPAD_9: return 'numpad9';
    case KeyCode.KEYCODE_NUMPAD_DOT: return 'numpad_dot';
    case KeyCode.KEYCODE_NUMPAD_ADD: return 'numpad_add';
    case KeyCode.KEYCODE_NUMPAD_SUBTRACT: return 'numpad_subtract';
    case KeyCode.KEYCODE_NUMPAD_MULTIPLY: return 'numpad_multiply';
    case KeyCode.KEYCODE_NUMPAD_DIVIDE: return 'numpad_divide';
    case KeyCode.KEYCODE_NUMPAD_EQUALS: return 'numpad_equals';
    case KeyCode.KEYCODE_NUMPAD_COMMA: return ',';

    default:
      return null;
  }
}

export interface MacKeyStroke {
  code: string;
  modifiers: string[];
}

export function mapCharToMacKey(ch: string): MacKeyStroke | null {
  if (ch.length !== 1) {
    return null;
  }
  const code = ch.charCodeAt(0);
  if (code >= 97 && code <= 122) {
    return { code: ch, modifiers: [] };
  }
  if (code >= 65 && code <= 90) {
    return { code: ch.toLowerCase(), modifiers: ['shift'] };
  }
  if (code >= 48 && code <= 57) {
    return { code: ch, modifiers: [] };
  }
  switch (ch) {
    case ' ': return { code: 'space', modifiers: [] };
    case '-':
    case '=':
    case '[':
    case ']':
    case '\\':
    case ';':
    case '\'':
    case '`':
    case ',':
    case '.':
    case '/':
      return { code: ch, modifiers: [] };
    case '!': return { code: '1', modifiers: ['shift'] };
    case '@': return { code: '2', modifiers: ['shift'] };
    case '#': return { code: '3', modifiers: ['shift'] };
    case '$': return { code: '4', modifiers: ['shift'] };
    case '%': return { code: '5', modifiers: ['shift'] };
    case '^': return { code: '6', modifiers: ['shift'] };
    case '&': return { code: '7', modifiers: ['shift'] };
    case '*': return { code: '8', modifiers: ['shift'] };
    case '(': return { code: '9', modifiers: ['shift'] };
    case ')': return { code: '0', modifiers: ['shift'] };
    case '_': return { code: '-', modifiers: ['shift'] };
    case '+': return { code: '=', modifiers: ['shift'] };
    case '{': return { code: '[', modifiers: ['shift'] };
    case '}': return { code: ']', modifiers: ['shift'] };
    case '|': return { code: '\\', modifiers: ['shift'] };
    case ':': return { code: ';', modifiers: ['shift'] };
    case '"': return { code: '\'', modifiers: ['shift'] };
    case '<': return { code: ',', modifiers: ['shift'] };
    case '>': return { code: '.', modifiers: ['shift'] };
    case '?': return { code: '/', modifiers: ['shift'] };
    case '~': return { code: '`', modifiers: ['shift'] };
    default:
      return null;
  }
}
