import { describe, expect, test } from 'vitest';
import { applyCtrl, keyBarBytes, softKeyboardBytes } from './key-bar';

describe('keyBarBytes', () => {
  test('maps every key bar key to terminal bytes', () => {
    expect(keyBarBytes('esc')).toBe('\x1b');
    expect(keyBarBytes('tab')).toBe('\t');
    expect(keyBarBytes('alt')).toBe('');
    expect(keyBarBytes('up')).toBe('\x1b[A');
    expect(keyBarBytes('down')).toBe('\x1b[B');
    expect(keyBarBytes('right')).toBe('\x1b[C');
    expect(keyBarBytes('left')).toBe('\x1b[D');
    expect(keyBarBytes('ctrl-c')).toBe('\x03');
    expect(keyBarBytes('home')).toBe('\x1b[H');
    expect(keyBarBytes('end')).toBe('\x1b[F');
    expect(keyBarBytes('pgup')).toBe('\x1b[5~');
    expect(keyBarBytes('pgdn')).toBe('\x1b[6~');
  });

  test('maps symbol keys to their characters', () => {
    expect(keyBarBytes('pipe')).toBe('|');
    expect(keyBarBytes('tilde')).toBe('~');
    expect(keyBarBytes('slash')).toBe('/');
    expect(keyBarBytes('dash')).toBe('-');
  });
});

describe('applyCtrl', () => {
  test('maps letters and symbols to control codes', () => {
    expect(applyCtrl('a')).toBe('\x01');
    expect(applyCtrl('A')).toBe('\x01');
    expect(applyCtrl('c')).toBe('\x03');
    expect(applyCtrl('z')).toBe('\x1a');
    expect(applyCtrl('Z')).toBe('\x1a');
    expect(applyCtrl('@')).toBe('\x00');
    expect(applyCtrl('[')).toBe('\x1b');
    expect(applyCtrl('\\')).toBe('\x1c');
    expect(applyCtrl(']')).toBe('\x1d');
    expect(applyCtrl('^')).toBe('\x1e');
    expect(applyCtrl('_')).toBe('\x1f');
    expect(applyCtrl('?')).toBe('\x7f');
  });

  test('leaves other text unchanged', () => {
    expect(applyCtrl('')).toBe('');
    expect(applyCtrl('ab')).toBe('ab');
    expect(applyCtrl('1')).toBe('1');
    expect(applyCtrl(' ')).toBe(' ');
    expect(applyCtrl('é')).toBe('é');
  });
});

describe('softKeyboardBytes', () => {
  test('maps beforeinput events to terminal bytes', () => {
    expect(softKeyboardBytes('insertText', 'hi')).toBe('hi');
    expect(softKeyboardBytes('insertText', '')).toBe('');
    expect(softKeyboardBytes('insertText', null)).toBeNull();
    expect(softKeyboardBytes('insertLineBreak', null)).toBe('\r');
    expect(softKeyboardBytes('insertParagraph', null)).toBe('\r');
    expect(softKeyboardBytes('deleteContentBackward', null)).toBe('\x7f');
  });

  test('ignores unrelated input types and composition events', () => {
    expect(softKeyboardBytes('deleteContentForward', null)).toBeNull();
    expect(softKeyboardBytes('insertReplacementText', 'x')).toBeNull();
    expect(softKeyboardBytes('insertFromComposition', '日')).toBeNull();
    expect(softKeyboardBytes('insertCompositionText', '日')).toBeNull();
    expect(softKeyboardBytes('deleteCompositionText', null)).toBeNull();
    expect(softKeyboardBytes('', null)).toBeNull();
  });
});
