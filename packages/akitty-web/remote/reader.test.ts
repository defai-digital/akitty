import { afterEach, describe, expect, test, vi } from 'vitest';
import { ReaderView, buildReaderLines, groupReaderLines } from './reader';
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
  cursor: { row: 0, col: 0, visible: false },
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
  fg = 0xcccccc,
  bg = 0x111111,
  attrs = 0
): RemoteCell => [row, col, text, fg, bg, attrs];

const rowCells = (row: number, text: string, fg = 0xcccccc, bg = 0x111111, attrs = 0): RemoteCell[] =>
  Array.from(text, (character, col) => cell(row, col, character, fg, bg, attrs));

const textOf = (buffer: RemoteScreenBuffer): string[] =>
  buildReaderLines(buffer).map((line) => line.runs.map((run) => run.text).join(''));

afterEach(() => {
  vi.restoreAllMocks();
});

describe('buildReaderLines', () => {
  test('joins rows marked wrapped and keeps hard newlines as breaks', () => {
    const wrapped = new RemoteScreenBuffer();
    wrapped.apply(screen({
      cols: 4,
      rows: 2,
      wrapped: [0],
      cells: [...rowCells(0, 'abcd'), ...rowCells(1, 'ef')],
    }));
    const lines = buildReaderLines(wrapped);
    expect(lines).toHaveLength(1);
    expect(lines[0].runs.map((run) => run.text).join('')).toBe('abcdef');
    expect(lines[0].firstRow).toBe(0);
    expect(lines[0].lastRow).toBe(1);

    const hard = new RemoteScreenBuffer();
    hard.apply(screen({
      cols: 4,
      rows: 3,
      cells: [...rowCells(0, 'ab'), ...rowCells(1, 'cd'), ...rowCells(2, 'ef')],
    }));
    expect(textOf(hard)).toEqual(['ab', 'cd', 'ef']);
  });

  test('drops the single padding cell before a width-2 cell on the next wrapped row', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({
      cols: 4,
      rows: 2,
      wrapped: [0],
      wrapPadding: [0],
      cells: [...rowCells(0, 'abc'), cell(1, 0, '界', 0xcccccc, 0x111111, 16)],
    }));
    expect(textOf(buffer)).toEqual(['abc界']);
    const view = new ReaderView();
    try {
      view.render(buffer);
      expect(view.element.textContent).toBe('abc界');
      // A space typed in the last column has the same pixels as padding.
      buffer.apply(screen({ cols: 4, rows: 2, base: 1, seq: 2, changed: [], wrapped: [0] }));
      view.render(buffer);
      expect(view.element.textContent).toBe('abc 界');
    } finally {
      view.dispose();
    }
  });

  test('classifies blank and space-padded short lines as text instead of rules', () => {
    const blank = new RemoteScreenBuffer();
    blank.apply(screen({ cols: 20, rows: 2, cursor: { row: 0, col: 7, visible: true } }));
    expect(buildReaderLines(blank)).toHaveLength(1);
    expect(buildReaderLines(blank)[0].kind).toBe('text');

    const dash = new RemoteScreenBuffer();
    dash.apply(screen({ cols: 20, rows: 1, cells: rowCells(0, '   -    ') }));
    expect(buildReaderLines(dash)[0].kind).toBe('text');
  });

  test('trims the last row and keeps a non-default tail background', () => {
    const buffer = new RemoteScreenBuffer();
    const tail = [2, 3, 4, 5].map((col) => cell(0, col, ' ', 0xcccccc, 0x335577));
    buffer.apply(screen({
      cols: 6,
      rows: 2,
      cells: [...rowCells(0, 'hi'), ...tail],
    }));
    const lines = buildReaderLines(buffer);
    expect(lines).toHaveLength(1);
    expect(lines[0].runs.map((run) => run.text).join('')).toBe('hi');
    expect(lines[0].background).toBe(0x335577);
  });

  test('does not trim trailing blanks inside a wrapped row', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({
      cols: 5,
      rows: 2,
      wrapped: [0],
      cells: [...rowCells(0, 'ab'), ...rowCells(1, 'cd')],
    }));
    expect(textOf(buffer)).toEqual(['ab   cd']);
  });

  test('pads the cursor run past trimmed text and omits it when hidden', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({
      cols: 5,
      rows: 1,
      cursor: { row: 0, col: 4, visible: true },
      cells: rowCells(0, 'A'),
    }));
    const visible = buildReaderLines(buffer)[0];
    expect(visible.runs.map((run) => run.text).join('')).toBe('A    ');
    expect(visible.runs).toHaveLength(2);
    expect(visible.runs[0]).toMatchObject({ text: 'A   ', cursor: false });
    expect(visible.runs[1]).toMatchObject({ text: ' ', cursor: true });

    buffer.apply(screen({
      cols: 5,
      rows: 1,
      cursor: { row: 0, col: 4, visible: false },
      cells: rowCells(0, 'A'),
    }));
    const hidden = buildReaderLines(buffer)[0];
    expect(hidden.runs.map((run) => run.text).join('')).toBe('A');
    expect(hidden.runs).toHaveLength(1);

    buffer.apply(screen({
      cols: 3,
      rows: 1,
      cursor: { row: 0, col: 1, visible: true },
      cells: rowCells(0, 'ABC'),
    }));
    const inside = buildReaderLines(buffer)[0];
    expect(inside.runs.map((run) => run.text)).toEqual(['A', 'B', 'C']);
    expect(inside.runs.map((run) => run.cursor)).toEqual([false, true, false]);
  });

  test('merges neighbouring cells of equal style and preserves colours and attributes', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({
      cols: 4,
      rows: 1,
      cells: [
        cell(0, 0, 'A'),
        cell(0, 1, 'B'),
        cell(0, 2, 'C', 0x00ff00, 0x222222, 1),
        cell(0, 3, 'D', 0xffffff, 0x111111, 2 | 4 | 32),
      ],
    }));
    const line = buildReaderLines(buffer)[0];
    expect(line.runs).toEqual([
      { text: 'AB', fg: 0xcccccc, bg: 0x111111, bold: false, italic: false, underline: false, strike: false, cursor: false },
      { text: 'C', fg: 0x00ff00, bg: 0x222222, bold: true, italic: false, underline: false, strike: false, cursor: false },
      { text: 'D', fg: 0xffffff, bg: 0x111111, bold: false, italic: true, underline: true, strike: true, cursor: false },
    ]);
  });

  test('drops blank rows only below the last non-blank row and never above the cursor', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({
      cols: 2,
      rows: 5,
      cursor: { row: 3, col: 0, visible: false },
      cells: rowCells(0, 'A'),
    }));
    const lines = buildReaderLines(buffer);
    expect(lines.map((line) => line.firstRow)).toEqual([0, 1, 2, 3]);
    expect(textOf(buffer)).toEqual(['A', '', '', '']);

    buffer.apply(screen({
      cols: 2,
      rows: 5,
      cursor: { row: 0, col: 0, visible: false },
      cells: rowCells(0, 'A'),
    }));
    expect(textOf(buffer)).toEqual(['A']);
  });

  test('classifies rules and boxes and groups them into blocks', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({
      cols: 8,
      rows: 5,
      cells: [
        ...rowCells(0, 'plain'),
        ...rowCells(1, '────────'),
        ...rowCells(2, '│ab│'),
        ...rowCells(3, '└──┘'),
        ...rowCells(4, 'next'),
      ],
    }));
    const lines = buildReaderLines(buffer);
    expect(lines.map((line) => line.kind)).toEqual(['text', 'rule', 'box', 'box', 'text']);
    const groups = groupReaderLines(lines);
    expect(groups.map((group) => group.kind)).toEqual(['line', 'block', 'line']);
    expect(groups[1].lines).toHaveLength(3);
    expect(groups[1].lines.map((line) => line.kind)).toEqual(['rule', 'box', 'box']);

    buffer.apply(screen({
      cols: 8,
      rows: 2,
      cells: [...rowCells(0, '────────'), ...rowCells(1, '========')],
    }));
    const rules = groupReaderLines(buildReaderLines(buffer));
    expect(rules.map((group) => group.kind)).toEqual(['line', 'line']);
  });
});

describe('ReaderView', () => {
  test('renders hostile text literally without creating elements', () => {
    const hostile = '<img src=x onerror=1>';
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({ cols: hostile.length, rows: 1, cells: rowCells(0, hostile) }));
    const view = new ReaderView();
    try {
      view.render(buffer);
      expect(view.element.textContent).toBe(hostile);
      expect(view.element.querySelector('img')).toBeNull();
      expect(Array.from(view.element.children).every((child) => child.tagName === 'SPAN' || child.classList.contains('remote-reader-line'))).toBe(true);
    } finally {
      view.dispose();
    }
  });

  test('keeps an empty line element when a blank row is retained for the cursor', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({
      cols: 2,
      rows: 2,
      cursor: { row: 1, col: 0, visible: false },
      cells: rowCells(0, 'A'),
    }));
    const view = new ReaderView();
    try {
      view.render(buffer);
      const lines = view.element.querySelectorAll<HTMLElement>('.remote-reader-line');
      expect(lines).toHaveLength(2);
      expect(lines[0].textContent).toBe('A');
      expect(lines[1].textContent).toBe('');
      expect(lines[1].classList.contains('remote-reader-line')).toBe(true);
    } finally {
      view.dispose();
    }
  });

  test('reuses unchanged line elements and only appends new lines', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({
      cols: 4,
      rows: 2,
      cells: [...rowCells(0, 'ab'), ...rowCells(1, 'cd')],
    }));
    const view = new ReaderView();
    try {
      view.render(buffer);
      const lines = Array.from(view.element.querySelectorAll<HTMLElement>('.remote-reader-line'));
      expect(lines).toHaveLength(2);
      const first = lines[0];
      const firstSpan = first.querySelector('span');

      buffer.apply(screen({
        cols: 4,
        rows: 2,
        cells: [...rowCells(0, 'ab'), ...rowCells(1, 'XY')],
      }));
      view.render(buffer);
      const updated = Array.from(view.element.querySelectorAll<HTMLElement>('.remote-reader-line'));
      expect(updated[0]).toBe(first);
      expect(updated[0].querySelector('span')).toBe(firstSpan);
      expect(updated[1].textContent).toBe('XY');

      buffer.apply(screen({
        cols: 4,
        rows: 3,
        cells: [...rowCells(0, 'ab'), ...rowCells(1, 'XY'), ...rowCells(2, 'zz')],
      }));
      view.render(buffer);
      expect(view.element.children).toHaveLength(3);
      expect(view.element.children[0]).toBe(first);
      expect(view.element.children[2].textContent).toBe('zz');
    } finally {
      view.dispose();
    }
  });

  test('reused lines always match a full rebuild across deltas, cursor moves and wrap changes', () => {
    let seed = 7;
    const random = (limit: number): number => {
      seed = (seed * 1103515245 + 12345) % 2147483648;
      return Math.floor(seed / 65536) % limit;
    };
    const cols = 6;
    const rows = 5;
    const words = ['', 'a', 'ab cd', 'abcdef', '│ab', '└──', '中文字', '  x'];
    const cellsFor = (row: number): RemoteCell[] => {
      const word = words[random(words.length)];
      if (word !== '中文字') return rowCells(row, word, random(2) ? 0xcccccc : 0xff0000);
      return Array.from(word, (text, index): RemoteCell => [row, index * 2, text, 0xcccccc, 0x111111, 16]);
    };
    const wrappedRows = (): number[] => Array.from({ length: rows }, (_, row) => row).filter(() => random(3) === 0);
    const buffer = new RemoteScreenBuffer();
    const view = new ReaderView();
    try {
      for (let seq = 1; seq <= 300; seq++) {
        const full = seq === 1 || random(20) === 0;
        const changed = Array.from({ length: rows }, (_, row) => row).filter(() => full || random(4) === 0);
        expect(buffer.apply(screen({
          seq,
          base: full ? 0 : seq - 1,
          ...(full ? {} : { changed }),
          cols,
          rows,
          cursor: { row: random(rows), col: random(cols), visible: random(5) !== 0 },
          wrapped: wrappedRows(),
          cells: changed.flatMap(cellsFor),
        }))).toBe(true);
        view.render(buffer);
        const fresh = new ReaderView();
        fresh.render(buffer);
        expect(view.element.innerHTML).toBe(fresh.element.innerHTML);
        fresh.dispose();
      }
    } finally {
      view.dispose();
    }
  });

  test('holds DOM updates during a non-collapsed selection and applies the newest state on collapse', () => {
    const buffer = new RemoteScreenBuffer();
    buffer.apply(screen({ cols: 6, rows: 1, cells: rowCells(0, 'first!') }));
    const view = new ReaderView();
    try {
      view.render(buffer);
      const span = view.element.querySelector('span')!;
      const selection = { isCollapsed: false, anchorNode: document.body, focusNode: span };
      vi.spyOn(document, 'getSelection').mockReturnValue(selection as unknown as Selection);

      buffer.apply(screen({ cols: 6, rows: 1, cells: rowCells(0, 'second') }));
      view.render(buffer);
      expect(view.element.textContent).toBe('first!');

      buffer.apply(screen({ cols: 6, rows: 1, cells: rowCells(0, 'newest') }));
      view.render(buffer);
      expect(view.element.textContent).toBe('first!');

      selection.isCollapsed = true;
      document.dispatchEvent(new Event('selectionchange'));
      expect(view.element.textContent).toBe('newest');

      selection.isCollapsed = false;
      selection.anchorNode = view.element;
      buffer.apply(screen({ cols: 6, rows: 1, cells: rowCells(0, 'held!!') }));
      view.render(buffer);
      view.clear();
      expect(view.element.textContent).toBe('');
      selection.isCollapsed = true;
      document.dispatchEvent(new Event('selectionchange'));
      expect(view.element.textContent).toBe('');
    } finally {
      view.dispose();
    }
  });
});
