/** Pure byte mapping for the phone key bar, sticky Ctrl/Alt and soft-keyboard input events. */

export type KeyBarKey =
  | 'esc'
  | 'tab'
  | 'alt'
  | 'up'
  | 'down'
  | 'left'
  | 'right'
  | 'ctrl-c'
  | 'home'
  | 'end'
  | 'pgup'
  | 'pgdn'
  | 'pipe'
  | 'tilde'
  | 'slash'
  | 'dash';

export function keyBarBytes(key: KeyBarKey): string {
  switch (key) {
    case 'esc': return '\x1b';
    case 'tab': return '\t';
    case 'alt': return '';
    case 'up': return '\x1b[A';
    case 'down': return '\x1b[B';
    case 'right': return '\x1b[C';
    case 'left': return '\x1b[D';
    case 'ctrl-c': return '\x03';
    case 'home': return '\x1b[H';
    case 'end': return '\x1b[F';
    case 'pgup': return '\x1b[5~';
    case 'pgdn': return '\x1b[6~';
    case 'pipe': return '|';
    case 'tilde': return '~';
    case 'slash': return '/';
    case 'dash': return '-';
    default: return '';
  }
}

/** Turn one letter or symbol into its control code; leave anything else untouched. */
export function applyCtrl(text: string): string {
  if (text.length !== 1) return text;
  const code = text.charCodeAt(0);
  if (code >= 0x61 && code <= 0x7a) return String.fromCharCode(code - 0x60);
  if (code >= 0x41 && code <= 0x5a) return String.fromCharCode(code - 0x40);
  switch (text) {
    case '@': return '\x00';
    case '[': return '\x1b';
    case '\\': return '\x1c';
    case ']': return '\x1d';
    case '^': return '\x1e';
    case '_': return '\x1f';
    case '?': return '\x7f';
    default: return text;
  }
}

/** Map a textarea `beforeinput` event to terminal bytes, or null when it is not text input. */
export function softKeyboardBytes(inputType: string, data: string | null): string | null {
  switch (inputType) {
    case 'insertText': return data ?? null;
    case 'insertLineBreak':
    case 'insertParagraph': return '\r';
    case 'deleteContentBackward': return '\x7f';
    case 'insertFromComposition':
    case 'insertCompositionText':
    case 'deleteCompositionText': return null;
    default: return null;
  }
}
