import { describe, expect, test } from 'vitest';
import { CellFlags } from '../lib/types';
import { RemoteScreenBuffer } from './screen-buffer';
import type { RemoteCell, ScreenMessage } from './protocol';

const screen = (overrides: Partial<ScreenMessage> = {}): ScreenMessage => ({
  t: 'screen',
  pane: '1',
  seq: 1,
  base: 0,
  cols: 2,
  rows: 1,
  title: '',
  cursor: { row: 0, col: 0, visible: true },
  fg: 0xcccccc,
  bg: 0x111111,
  cursorColor: 0xffffff,
  agent: false,
  exited: false,
  lines: [],
  cells: [],
  ...overrides,
});

const cell = (
  row: number,
  col: number,
  text: string,
  fg = 0xffffff,
  bg = 0x000000,
  attrs = 0,
  ucolor?: number
): RemoteCell => (ucolor === undefined ? [row, col, text, fg, bg, attrs] : [row, col, text, fg, bg, attrs, ucolor]);

describe('RemoteScreenBuffer', () => {
  test('fills unlisted cells with the frame defaults', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({ cols: 3, rows: 1, fg: 0xcccccc, bg: 0x111111, cells: [] }));
    const row = buffer.getLine(0)!;
    expect(row).toHaveLength(3);
    expect(row[0]).toEqual({
      codepoint: 32,
      fg_r: 0xcc, fg_g: 0xcc, fg_b: 0xcc,
      bg_r: 0x11, bg_g: 0x11, bg_b: 0x11,
      flags: 0,
      width: 1,
      hyperlink_id: 0,
      grapheme_len: 0,
    });
    expect(buffer.getLine(1)).toBeNull();
    expect(buffer.getDimensions()).toEqual({ cols: 3, rows: 1 });
    expect(buffer.getCursor()).toEqual({ x: 0, y: 0, visible: true });
    expect(buffer.getColors()).toEqual({ cursor: { r: 255, g: 255, b: 255 } });
  });

  test('maps attributes, underline style and colors', () => {
    const buffer = new RemoteScreenBuffer();
    const attrs = 1 | 2 | 4 | 32 | (3 << 8);
    buffer.apply(screen({
      cols: 2,
      rows: 1,
      cursor: { row: 0, col: 1, visible: false },
      cursorColor: 0x123456,
      cells: [cell(0, 1, 'A', 0x112233, 0x445566, attrs, 0x778899)],
    }));
    const row = buffer.getLine(0)!;
    const target = row[1];
    expect(row[0].codepoint).toBe(32);
    expect(target.codepoint).toBe(0x41);
    expect(target.flags & CellFlags.BOLD).toBeTruthy();
    expect(target.flags & CellFlags.ITALIC).toBeTruthy();
    expect(target.flags & CellFlags.UNDERLINE).toBeTruthy();
    expect(target.flags & CellFlags.STRIKETHROUGH).toBeTruthy();
    expect(target.flags & CellFlags.INVERSE).toBe(0);
    expect(target.underline_style).toBe(3);
    expect(target.underline_color).toBe(0x778899);
    expect([target.fg_r, target.fg_g, target.fg_b]).toEqual([0x11, 0x22, 0x33]);
    expect([target.bg_r, target.bg_g, target.bg_b]).toEqual([0x44, 0x55, 0x66]);
    expect(buffer.getCursor()).toEqual({ x: 1, y: 0, visible: false });
    expect(buffer.getColors()).toEqual({ cursor: { r: 0x12, g: 0x34, b: 0x56 } });
  });

  test('defaults underline style to single when the style bits are empty', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({ cells: [cell(0, 0, 'u', 0xffffff, 0x000000, 4)] }));
    expect(buffer.getLine(0)![0].underline_style).toBe(1);
  });

  test('marks a wide cell and turns the next column into a continuation cell', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({ cols: 4, rows: 1, cells: [cell(0, 1, '界', 0xffffff, 0x222222, 16)] }));
    const row = buffer.getLine(0)!;
    expect(row[0].codepoint).toBe(32);
    expect(row[1].codepoint).toBe(0x754c);
    expect(row[1].width).toBe(2);
    expect(row[2].codepoint).toBe(0);
    expect(row[2].width).toBe(0);
    expect(row[2].bg_r).toBe(0x22);
    expect(row[3].width).toBe(1);
  });

  test('tracks multi-codepoint graphemes', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({
      cols: 2,
      rows: 1,
      cells: [cell(0, 0, '👨‍💻'), cell(0, 1, '😀')],
    }));
    const row = buffer.getLine(0)!;
    expect(row[0].codepoint).toBe(0x1f468);
    expect(row[0].grapheme_len).toBe(3);
    expect(buffer.getGraphemeString(0, 0)).toBe('👨‍💻');
    expect(row[1].codepoint).toBe(0x1f600);
    expect(row[1].grapheme_len).toBe(0);
    expect(buffer.getGraphemeString(0, 1)).toBe('');
  });

  test('clears stored graphemes when cells are overwritten', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({
      cols: 4,
      rows: 1,
      cells: [cell(0, 0, 'e\u0301'), cell(0, 0, 'a'), cell(0, 1, 'e\u0302'), cell(0, 0, '界', 0xffffff, 0x000000, 16)],
    }));
    expect(buffer.getLine(0)![0].codepoint).toBe(0x754c);
    expect(buffer.getLine(0)![1].width).toBe(0);
    expect(buffer.getGraphemeString(0, 0)).toBe('');
    expect(buffer.getGraphemeString(0, 1)).toBe('');

    const edge = new RemoteScreenBuffer();
    edge.apply(screen({
      cols: 2,
      rows: 2,
      cells: [cell(1, 0, 'e\u0301'), cell(0, 1, '界', 0xffffff, 0x000000, 16)],
    }));
    expect(edge.getGraphemeString(1, 0)).toBe('e\u0301');
  });

  test('tracks dirty rows between frames and clears them', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({ cols: 2, rows: 2, cells: [cell(0, 0, 'A')] }));
    expect(buffer.needsFullRedraw()).toBe(true);
    expect(buffer.isDirty()).toBe(true);
    expect(buffer.isRowDirty(0)).toBe(true);
    expect(buffer.isRowDirty(1)).toBe(true);
    buffer.clearDirty();
    expect(buffer.isDirty()).toBe(false);
    expect(buffer.needsFullRedraw()).toBe(false);
    expect(buffer.isRowDirty(0)).toBe(false);

    buffer.apply(screen({ cols: 2, rows: 2, cells: [cell(0, 0, 'A'), cell(1, 0, 'B')] }));
    expect(buffer.isDirty()).toBe(true);
    expect(buffer.isRowDirty(0)).toBe(false);
    expect(buffer.isRowDirty(1)).toBe(true);
    expect(buffer.needsFullRedraw()).toBe(false);

    buffer.clearDirty();
    buffer.apply(screen({ cols: 2, rows: 2, cells: [cell(0, 0, 'A'), cell(1, 0, 'B')] }));
    expect(buffer.isDirty()).toBe(false);
    expect(buffer.isRowDirty(1)).toBe(false);
  });

  test('marks a grapheme-only change dirty', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({ cols: 1, rows: 1, cells: [cell(0, 0, 'e\u0301')] }));
    buffer.clearDirty();
    buffer.apply(screen({ cols: 1, rows: 1, cells: [cell(0, 0, 'e\u0302')] }));
    expect(buffer.isRowDirty(0)).toBe(true);
    expect(buffer.getGraphemeString(0, 0)).toBe('e\u0302');
  });

  test('marks every row dirty and requests a full redraw on size change', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({ cols: 2, rows: 2 }));
    buffer.clearDirty();
    buffer.apply(screen({ cols: 3, rows: 1 }));
    expect(buffer.needsFullRedraw()).toBe(true);
    expect(buffer.isDirty()).toBe(true);
    expect(buffer.isRowDirty(0)).toBe(true);
    expect(buffer.getDimensions()).toEqual({ cols: 3, rows: 1 });
    expect(buffer.getLine(0)).toHaveLength(3);
    expect(buffer.getLine(1)).toBeNull();
  });

  test('marks every row dirty and requests a full redraw on color change', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({ cols: 2, rows: 2, bg: 0x111111 }));
    buffer.clearDirty();
    buffer.apply(screen({ cols: 2, rows: 2, bg: 0x222222 }));
    expect(buffer.needsFullRedraw()).toBe(true);
    expect(buffer.isRowDirty(0)).toBe(true);
    expect(buffer.isRowDirty(1)).toBe(true);
    expect(buffer.getLine(0)![0].bg_r).toBe(0x22);
  });

  test('applies a delta to the listed rows and blanks unlisted cells on them', () => {
    const buffer = new RemoteScreenBuffer();
    expect(buffer.apply(screen({
      cols: 3,
      rows: 2,
      cells: [cell(0, 0, 'A'), cell(0, 1, 'B'), cell(1, 0, 'X'), cell(1, 1, 'Y')],
    }))).toBe(true);
    expect(buffer.currentSeq).toBe(1);
    buffer.clearDirty();

    expect(buffer.apply(screen({
      seq: 2,
      base: 1,
      cols: 3,
      rows: 2,
      changed: [1],
      title: 'next',
      cursor: { row: 1, col: 2, visible: false },
      cells: [cell(1, 0, 'Z')],
      lines: ['', 'Z  '],
    }))).toBe(true);

    expect(buffer.currentSeq).toBe(2);
    expect(buffer.getSeq()).toBe(2);
    expect(buffer.getTitle()).toBe('next');
    expect(buffer.getCursor()).toEqual({ x: 2, y: 1, visible: false });
    const row0 = buffer.getLine(0)!;
    expect(row0[0].codepoint).toBe(0x41);
    expect(row0[1].codepoint).toBe(0x42);
    const row1 = buffer.getLine(1)!;
    expect(row1[0].codepoint).toBe(0x5a);
    expect(row1[1].codepoint).toBe(32);
    expect(row1[1].bg_r).toBe(0x11);
    expect(row1[2].codepoint).toBe(32);
    expect(buffer.isRowDirty(0)).toBe(false);
    expect(buffer.isRowDirty(1)).toBe(true);
    expect(buffer.needsFullRedraw()).toBe(false);
  });

  test('updates flags carried by a delta with no changed rows', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({ cols: 1, rows: 1 }));
    expect(buffer.apply(screen({
      seq: 2,
      base: 1,
      cols: 1,
      rows: 1,
      changed: [],
      agent: true,
      exited: true,
      lines: [],
      cells: [],
    }))).toBe(true);
    expect(buffer.isAgent()).toBe(true);
    expect(buffer.isExited()).toBe(true);
    expect(buffer.currentSeq).toBe(2);
  });

  test('stores wrapped rows and the alternate screen from full frames and deltas', () => {
    const buffer = new RemoteScreenBuffer();
    expect(buffer.isWrapped(0)).toBe(false);
    expect(buffer.isAlternate()).toBe(false);
    buffer.apply(screen({ cols: 2, rows: 2, wrapped: [0], alternate: true }));
    expect(buffer.isWrapped(0)).toBe(true);
    expect(buffer.isWrapped(1)).toBe(false);
    expect(buffer.isAlternate()).toBe(true);

    buffer.apply(screen({
      seq: 2,
      base: 1,
      cols: 2,
      rows: 2,
      changed: [],
      lines: [],
      cells: [],
      wrapped: [1],
      alternate: true,
    }));
    expect(buffer.isWrapped(0)).toBe(false);
    expect(buffer.isWrapped(1)).toBe(true);
    expect(buffer.isAlternate()).toBe(true);

    buffer.apply(screen({
      seq: 3,
      base: 2,
      cols: 2,
      rows: 2,
      changed: [0],
      lines: [],
      cells: [[0, 0, 'A', 0xffffff, 0x000000, 0]],
    }));
    expect(buffer.isWrapped(1)).toBe(false);
    expect(buffer.isAlternate()).toBe(false);
  });

  test('refuses a delta whose base is not the current sequence', () => {
    const buffer = new RemoteScreenBuffer();
    const delta = screen({
      seq: 2,
      base: 1,
      cols: 2,
      rows: 1,
      changed: [0],
      cells: [cell(0, 0, 'Z')],
      lines: [],
    });
    expect(buffer.apply(delta)).toBe(false);
    expect(buffer.currentSeq).toBe(0);

    buffer.apply(screen({ seq: 1, cols: 2, rows: 1, cells: [cell(0, 0, 'A')] }));
    buffer.clearDirty();
    expect(buffer.apply(screen({
      seq: 3,
      base: 2,
      cols: 2,
      rows: 1,
      changed: [0],
      cells: [cell(0, 0, 'Z')],
      lines: [],
    }))).toBe(false);
    expect(buffer.currentSeq).toBe(1);
    expect(buffer.getLine(0)![0].codepoint).toBe(0x41);
    expect(buffer.isDirty()).toBe(false);
  });
});
