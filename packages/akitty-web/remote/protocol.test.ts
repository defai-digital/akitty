import { describe, expect, test } from 'vitest';
import { MAX_CELLS, MAX_PANES, MAX_PASTE_BYTES, MAX_PASTE_FRAME_BYTES, MAX_RESUME_TOKEN, encodeHello, encodeInput, encodePaste, encodeSelect, parseServerMessage } from './protocol';
import type { EndReason, HistoryMessage } from './protocol';

const screen = (overrides: Record<string, unknown> = {}): Record<string, unknown> => ({
  t: 'screen',
  pane: '1',
  seq: 1,
  cols: 4,
  rows: 2,
  title: 'shell',
  cursor: { row: 0, col: 0, visible: true },
  fg: 0xcccccc,
  bg: 0x111111,
  cursorColor: 0xffffff,
  agent: false,
  exited: false,
  lines: ['row0', 'row1'],
  cells: [[0, 0, 'A', 0xffffff, 0x000000, 0]],
  ...overrides,
});

const panes = (overrides: Record<string, unknown> = {}): Record<string, unknown> => ({
  t: 'panes',
  active: '1',
  items: [
    { id: '1', title: 'zsh', agent: false, exited: false },
    { id: '2', title: 'build', agent: true, exited: false },
  ],
  ...overrides,
});

const parse = (value: unknown) => parseServerMessage(JSON.stringify(value));

describe('parseServerMessage', () => {
  test('checks reconnect grace and input access', () => {
    for (const grace of [120, 300, 259200]) {
      const message = { t: 'resume', token: 'abc', grace };
      expect(parse(message)).toEqual(message);
    }
    for (const grace of [null, '120', 119, 120.5, 259201, true]) {
      expect(parse({ t: 'resume', token: 'abc', grace })).toBeNull();
    }
    for (const input of [true, false]) expect(parse({ t: 'access', input })).toEqual({ t: 'access', input });
    for (const input of [undefined, null, 0, 'false']) expect(parse({ t: 'access', input })).toBeNull();
  });

  test('accepts each valid server message shape', () => {
    expect(parse(screen())).toMatchObject({ t: 'screen', seq: 1, cols: 4, rows: 2 });
    expect(parse({ t: 'pending', code: '123456' })).toEqual({ t: 'pending', code: '123456' });
    expect(parse({ t: 'notice', text: 'input was not sent' })).toEqual({ t: 'notice', text: 'input was not sent' });
    expect(parse({ t: 'pong' })).toEqual({ t: 'pong' });
    expect(parse({ t: 'resume', token: 'r'.repeat(43) })).toEqual({ t: 'resume', token: 'r'.repeat(43) });
    expect(parse({ t: 'resumed' })).toEqual({ t: 'resumed' });
    for (const reason of ['stopped', 'denied', 'expired', 'closed', 'replaced', 'error'] as EndReason[]) {
      expect(parse({ t: 'end', reason })).toEqual({ t: 'end', reason });
    }
    const history: HistoryMessage = { t: 'history', pane: '1', text: '$ pwd\n/tmp' };
    expect(parse(history)).toEqual(history);
    expect(parse(panes())).toEqual(panes());
  });

  test('accepts valid panes messages', () => {
    expect(parse(panes())).toEqual(panes());
    const emptyTitle = [{ id: '1', title: '', agent: false, exited: true }];
    expect(parse(panes({ active: '1', items: emptyTitle }))).toEqual({ t: 'panes', active: '1', items: emptyTitle });
    expect(parse(panes({ items: [{ id: '1', title: 'x'.repeat(1024), agent: false, exited: false }] }))).not.toBeNull();
    const items = Array.from({ length: MAX_PANES }, (_, index) => ({
      id: String(index + 1),
      title: `t${index}`,
      agent: index % 2 === 0,
      exited: false,
    }));
    expect(parse(panes({ active: '16', items }))).toEqual({ t: 'panes', active: '16', items });
    expect(parse(panes({ request: 7 }))).toEqual(panes({ request: 7 }));
    expect(parse(panes({ requests: true }))).toEqual(panes({ requests: true }));
  });

  test('rejects invalid panes messages', () => {
    expect(MAX_PANES).toBe(16);
    expect(parse(panes({ active: '3' }))).toBeNull();
    expect(parse(panes({ active: '' }))).toBeNull();
    expect(parse(panes({ active: 1 }))).toBeNull();
    expect(parse(panes({ active: 'x'.repeat(65) }))).toBeNull();
    expect(parse(panes({ items: [] }))).toBeNull();
    expect(parse(panes({ items: 'nope' }))).toBeNull();
    const tooMany = Array.from({ length: MAX_PANES + 1 }, (_, index) => ({
      id: String(index + 1),
      title: '',
      agent: false,
      exited: false,
    }));
    expect(parse(panes({ items: tooMany }))).toBeNull();
    const duplicate = [
      { id: '1', title: 'a', agent: false, exited: false },
      { id: '1', title: 'b', agent: false, exited: false },
    ];
    expect(parse(panes({ items: duplicate }))).toBeNull();
    expect(parse(panes({ items: [null] }))).toBeNull();
    expect(parse(panes({ items: [{ id: '', title: '', agent: false, exited: false }] }))).toBeNull();
    expect(parse(panes({ items: [{ id: 1, title: '', agent: false, exited: false }] }))).toBeNull();
    expect(parse(panes({ items: [{ id: 'x'.repeat(65), title: '', agent: false, exited: false }] }))).toBeNull();
    expect(parse(panes({ items: [{ id: '1', title: 7, agent: false, exited: false }] }))).toBeNull();
    expect(parse(panes({ items: [{ id: '1', title: 'x'.repeat(1025), agent: false, exited: false }] }))).toBeNull();
    expect(parse(panes({ items: [{ id: '1', title: '', agent: 'no', exited: false }] }))).toBeNull();
    expect(parse(panes({ items: [{ id: '1', title: '', agent: false, exited: 0 }] }))).toBeNull();
    for (const request of [0, -1, 1.5, '1', null]) expect(parse(panes({ request }))).toBeNull();
  });

  test('requires a valid pane id on screen messages', () => {
    expect(parse(screen())).toMatchObject({ t: 'screen', pane: '1' });
    const { pane: _pane, ...withoutPane } = screen();
    expect(parse(withoutPane)).toBeNull();
    expect(parse(screen({ pane: 1 }))).toBeNull();
    expect(parse(screen({ pane: '' }))).toBeNull();
    expect(parse(screen({ pane: 'x'.repeat(65) }))).toBeNull();
    expect(parse(screen({ pane: 'x'.repeat(64) }))).not.toBeNull();
  });

  test('accepts optional underline colors, wide cells and empty lines', () => {
    const parsed = parse(screen({
      lines: [],
      cells: [[0, 1, '界', 0xff0000, 0x00ff00, 16 | 4 | (2 << 8), 0x123456]],
    }));
    expect(parsed).toMatchObject({
      t: 'screen',
      lines: [],
      cells: [[0, 1, '界', 0xff0000, 0x00ff00, 16 | 4 | (2 << 8), 0x123456]],
    });
  });

  test('rejects malformed JSON and unknown message kinds', () => {
    expect(parseServerMessage('{')).toBeNull();
    expect(parseServerMessage('null')).toBeNull();
    expect(parseServerMessage('[]')).toBeNull();
    expect(parseServerMessage('{}')).toBeNull();
    expect(parseServerMessage('{"t":1}')).toBeNull();
    expect(parse({ t: 'other' })).toBeNull();
  });

  test('rejects out-of-range and non-finite screen numbers', () => {
    expect(parse(screen({ cols: 1 }))).toBeNull();
    expect(parse(screen({ cols: 1025, lines: [], cells: [] }))).toBeNull();
    expect(parse(screen({ rows: 0 }))).toBeNull();
    expect(parse(screen({ rows: 513, lines: [], cells: [] }))).toBeNull();
    expect(parse(screen({ cols: 2.5 }))).toBeNull();
    expect(parse(screen({ cols: 1024, rows: 257, lines: [], cells: [] }))).toBeNull();
    expect(parse(screen({ cols: 1024, rows: 256, lines: [], cells: [], cursor: { row: 0, col: 0, visible: true } }))).not.toBeNull();
    expect(parse(screen({ cols: 512, rows: 512, lines: [], cells: [], cursor: { row: 0, col: 0, visible: true } }))).not.toBeNull();
    expect(parse(screen({ seq: -1 }))).toBeNull();
    expect(parse(screen({ seq: 1.5 }))).toBeNull();
    expect(parseServerMessage(JSON.stringify(screen()).replace('"seq":1', '"seq":1e999'))).toBeNull();
  });

  test('accepts a 1024x256 frame at the cell limit', () => {
    const frame = screen({
      cols: 1024,
      rows: 256,
      lines: [],
      cells: [],
      cursor: { row: 0, col: 0, visible: true },
    });
    const parsed = parse(frame);
    expect(parsed).toMatchObject({ t: 'screen', cols: 1024, rows: 256 });
  });

  test('rejects invalid cursor and flags', () => {
    expect(parse(screen({ cursor: null }))).toBeNull();
    expect(parse(screen({ cursor: { row: 2, col: 0, visible: true } }))).toBeNull();
    expect(parse(screen({ cursor: { row: 0, col: 4, visible: true } }))).toBeNull();
    expect(parse(screen({ cursor: { row: 0, col: 0, visible: 'yes' } }))).toBeNull();
    expect(parse(screen({ agent: 1 }))).toBeNull();
    expect(parse(screen({ exited: 'no' }))).toBeNull();
    expect(parse(screen({ title: 7 }))).toBeNull();
    expect(parse(screen({ title: 'x'.repeat(1025) }))).toBeNull();
  });

  test('rejects invalid lines and oversized cell arrays', () => {
    expect(parse(screen({ lines: 'row0' }))).toBeNull();
    expect(parse(screen({ lines: ['row0', 2] }))).toBeNull();
    expect(parse(screen({ lines: ['only one'] }))).toBeNull();
    const cell = [0, 0, 'A', 0, 0, 0];
    expect(parse(screen({ cols: 2, rows: 1, lines: [], cells: [cell, cell, cell] }))).toBeNull();
    expect(parse(screen({ cols: 2, rows: 1, lines: [], cells: [cell, cell] }))).not.toBeNull();
    expect(MAX_CELLS).toBe(262144);
  });

  test('rejects invalid packed colors and attrs', () => {
    expect(parse(screen({ fg: -1 }))).toBeNull();
    expect(parse(screen({ bg: 0x1000000 }))).toBeNull();
    expect(parse(screen({ cursorColor: 1.5 }))).toBeNull();
    expect(parse(screen({ cells: [[0, 0, 'A', 0x1000000, 0, 0]] }))).toBeNull();
    expect(parse(screen({ cells: [[0, 0, 'A', 0, -1, 0]] }))).toBeNull();
    expect(parse(screen({ cells: [[0, 0, 'A', 0, 0, 0, 0x1000000]] }))).toBeNull();
    expect(parse(screen({ cells: [[0, 0, 'A', 0, 0, -1]] }))).toBeNull();
    expect(parse(screen({ cells: [[0, 0, 'A', 0, 0, 0x20000]] }))).toBeNull();
    expect(parse(screen({ cells: [[0, 0, 'A', 0, 0, 0.5]] }))).toBeNull();
  });

  test('rejects invalid cells: shape, coordinates and text length', () => {
    expect(parse(screen({ cells: 'nope' }))).toBeNull();
    expect(parse(screen({ cells: [[0, 0, 'A', 0, 0]] }))).toBeNull();
    expect(parse(screen({ cells: [[0, 0, 'A', 0, 0, 0, 0, 0]] }))).toBeNull();
    expect(parse(screen({ cells: [[0, 0, 7, 0, 0, 0]] }))).toBeNull();
    expect(parse(screen({ cells: [[0, 4, 'A', 0, 0, 0]] }))).toBeNull();
    expect(parse(screen({ cells: [[2, 0, 'A', 0, 0, 0]] }))).toBeNull();
    expect(parse(screen({ cells: [[0, -1, 'A', 0, 0, 0]] }))).toBeNull();
    expect(parse(screen({ cells: [[0, 0, 'x'.repeat(65), 0, 0, 0]] }))).toBeNull();
    expect(parse(screen({ cells: [[0, 0, 'x'.repeat(64), 0, 0, 0]] }))).not.toBeNull();
  });

  test('defaults base to zero and rejects invalid base values', () => {
    expect(parse(screen())).toMatchObject({ t: 'screen', base: 0 });
    expect(parse(screen({ base: 0 }))).toMatchObject({ base: 0 });
    expect(parse(screen({ base: -1 }))).toBeNull();
    expect(parse(screen({ base: 1.5 }))).toBeNull();
    expect(parse(screen({ base: '1' }))).toBeNull();
    expect(parse(screen({ base: null }))).toBeNull();
  });

  test('accepts valid row deltas', () => {
    expect(parse(screen({ base: 1, changed: [0], lines: ['row0'], cells: [] }))).toMatchObject({
      t: 'screen',
      base: 1,
      changed: [0],
      lines: ['row0'],
    });
    expect(parse(screen({ base: 1, changed: [0, 1], lines: [], cells: [] }))).toMatchObject({ changed: [0, 1] });
    expect(parse(screen({ base: 1, changed: [], lines: [], cells: [] }))).toMatchObject({ changed: [] });
    expect(parse(screen({
      base: 1,
      changed: [1],
      lines: ['row1'],
      cells: [[1, 0, 'B', 0xffffff, 0x000000, 0]],
    }))).not.toBeNull();
  });

  test('rejects malformed row deltas', () => {
    // changed is required and must be strictly increasing row indices
    expect(parse(screen({ base: 1, lines: [], cells: [] }))).toBeNull();
    expect(parse(screen({ base: 1, changed: '0', lines: [], cells: [] }))).toBeNull();
    expect(parse(screen({ base: 1, changed: [1, 0], lines: [], cells: [] }))).toBeNull();
    expect(parse(screen({ base: 1, changed: [0, 0], lines: [], cells: [] }))).toBeNull();
    expect(parse(screen({ base: 1, changed: [2], lines: [], cells: [] }))).toBeNull();
    expect(parse(screen({ base: 1, changed: [-1], lines: [], cells: [] }))).toBeNull();
    expect(parse(screen({ base: 1, changed: [0.5], lines: [], cells: [] }))).toBeNull();

    // cells may only appear on listed rows
    expect(parse(screen({
      base: 1,
      changed: [0],
      lines: [],
      cells: [[1, 0, 'B', 0xffffff, 0x000000, 0]],
    }))).toBeNull();

    // lines are either empty or one per changed row
    expect(parse(screen({ base: 1, changed: [0], lines: ['a', 'b'], cells: [] }))).toBeNull();
    expect(parse(screen({ base: 1, changed: [0, 1], lines: ['only one'], cells: [] }))).toBeNull();

    // cell count is bounded by the listed rows
    const cell = [0, 0, 'A', 0, 0, 0];
    expect(parse(screen({
      cols: 2,
      rows: 2,
      base: 1,
      changed: [0],
      lines: [],
      cells: [cell, [0, 1, 'B', 0, 0, 0], [0, 0, 'C', 0, 0, 0]],
    }))).toBeNull();
  });

  test('rejects invalid pending, notice and end fields', () => {
    expect(parse({ t: 'pending' })).toBeNull();
    expect(parse({ t: 'pending', code: 123456 })).toBeNull();
    expect(parse({ t: 'pending', code: '' })).toBeNull();
    expect(parse({ t: 'pending', code: 'x'.repeat(65) })).toBeNull();
    expect(parse({ t: 'notice', text: 1 })).toBeNull();
    expect(parse({ t: 'notice', text: 'x'.repeat(4097) })).toBeNull();
    expect(parse({ t: 'end' })).toBeNull();
    expect(parse({ t: 'end', reason: 'bogus' })).toBeNull();
    expect(parse({ t: 'end', reason: 1 })).toBeNull();
  });

  test('accepts resume tokens from 1 to 128 characters and rejects malformed ones', () => {
    expect(MAX_RESUME_TOKEN).toBe(128);
    expect(parse({ t: 'resume', token: 'a' })).toEqual({ t: 'resume', token: 'a' });
    expect(parse({ t: 'resume', token: 'a'.repeat(128) })).toEqual({ t: 'resume', token: 'a'.repeat(128) });
    expect(parse({ t: 'resume' })).toBeNull();
    expect(parse({ t: 'resume', token: '' })).toBeNull();
    expect(parse({ t: 'resume', token: 'a'.repeat(129) })).toBeNull();
    expect(parse({ t: 'resume', token: 7 })).toBeNull();
    expect(parse({ t: 'resume', token: null })).toBeNull();
    expect(parse({ t: 'resume', token: ['a'] })).toBeNull();
  });

  test('accepts only the exact resumed message type', () => {
    expect(parse({ t: 'resumed' })).toEqual({ t: 'resumed' });
    expect(parse({ t: 'resumed', token: 'x' })).toEqual({ t: 'resumed' });
    expect(parseServerMessage('{"t":"resumed"')).toBeNull();
  });

  test('accepts history text up to 65536 UTF-16 units', () => {
    expect(parse({ t: 'history', pane: '1', text: '' })).toEqual({ t: 'history', pane: '1', text: '' });
    expect(parse({ t: 'history', pane: '1', text: 'x'.repeat(65536) })).toEqual({
      t: 'history',
      pane: '1',
      text: 'x'.repeat(65536),
    });
  });

  test('history replies and notices preserve only valid positive request numbers', () => {
    for (const message of [{ t: 'history', pane: '1' }, { t: 'notice' }]) {
      for (const historyId of [1, 2, Number.MAX_SAFE_INTEGER]) {
        const row = { ...message, historyId, text: 'reply' };
        expect(parse(row)).toEqual(row);
      }
      for (const historyId of [0, -1, 1.5, true, null, '2', [], {}, Number.MAX_SAFE_INTEGER + 1]) {
        expect(parse({ ...message, historyId, text: 'invalid' })).toBeNull();
      }
    }
  });

  test('rejects malformed or oversized history messages', () => {
    expect(parse({ t: 'history' })).toBeNull();
    expect(parse({ t: 'history', pane: '1' })).toBeNull();
    expect(parse({ t: 'history', pane: '1', text: 7 })).toBeNull();
    expect(parse({ t: 'history', pane: '1', text: null })).toBeNull();
    expect(parse({ t: 'history', pane: '1', text: ['x'] })).toBeNull();
    expect(parse({ t: 'history', pane: '1', text: 'x'.repeat(65537) })).toBeNull();
  });

  test('requires a valid pane id on history messages', () => {
    expect(parse({ t: 'history', pane: '1', text: 'ok' })).toEqual({ t: 'history', pane: '1', text: 'ok' });
    expect(parse({ t: 'history', text: 'ok' })).toBeNull();
    expect(parse({ t: 'history', pane: 1, text: 'ok' })).toBeNull();
    expect(parse({ t: 'history', pane: '', text: 'ok' })).toBeNull();
    expect(parse({ t: 'history', pane: 'x'.repeat(65), text: 'ok' })).toBeNull();
  });

  test('accepts wrapped and alternate screen fields on full, delta and preview frames', () => {
    expect(parse(screen({ wrapped: [0, 1], alternate: true }))).toMatchObject({ wrapped: [0, 1], alternate: true });
    expect(parse(screen({ wrapped: [] }))).toMatchObject({ wrapped: [] });
    expect(parse(screen({ alternate: false }))).toMatchObject({ alternate: false });
    expect(parse(screen({ base: 1, changed: [0], lines: ['row0'], cells: [], wrapped: [1], alternate: true })))
      .toMatchObject({ wrapped: [1], alternate: true });
    const preview = {
      t: 'preview',
      pane: '1',
      request: 1,
      status: 'ready',
      screen: screen({ lines: [], cells: [], wrapped: [1], alternate: true }),
    };
    expect(parse(preview)).toMatchObject({ t: 'preview', screen: { wrapped: [1], alternate: true } });
  });

  test('rejects invalid wrapped and alternate fields', () => {
    expect(parse(screen({ wrapPadding: [0], wrapped: [0] }))).toMatchObject({ wrapPadding: [0] });
    expect(parse(screen({ wrapPadding: [1], wrapped: [0] }))).toBeNull();
    expect(parse(screen({ wrapPadding: [0, 0], wrapped: [0, 1] }))).toBeNull();
    expect(parse(screen({ wrapPadding: '0' }))).toBeNull();
    expect(parse(screen({ wrapped: '0' }))).toBeNull();
    expect(parse(screen({ wrapped: null }))).toBeNull();
    expect(parse(screen({ wrapped: [2] }))).toBeNull();
    expect(parse(screen({ wrapped: [-1] }))).toBeNull();
    expect(parse(screen({ wrapped: [1, 0] }))).toBeNull();
    expect(parse(screen({ wrapped: [0, 0] }))).toBeNull();
    expect(parse(screen({ wrapped: [0.5] }))).toBeNull();
    expect(parse(screen({ wrapped: [0, 1, 2] }))).toBeNull();
    for (const alternate of [0, 1, 'true', null, []]) {
      expect(parse(screen({ alternate }))).toBeNull();
    }
    const preview = {
      t: 'preview',
      pane: '1',
      request: 1,
      status: 'ready',
      screen: screen({ lines: [], cells: [], wrapped: [1, 0] }),
    };
    expect(parse(preview)).toBeNull();
  });
});

describe('encodeInput', () => {
  test('encodes input messages within the byte limit', () => {
    expect(encodeInput('hi')).toBe('{"t":"input","data":"hi"}');
    expect(JSON.parse(encodeInput('')!)).toEqual({ t: 'input', data: '' });
    expect(encodeInput('a'.repeat(4096))).not.toBeNull();
    expect(encodeInput('é'.repeat(2048))).not.toBeNull();
    expect(encodeInput('😀'.repeat(1024))).not.toBeNull();
  });

  test('returns null over 4096 UTF-8 bytes', () => {
    expect(encodeInput('a'.repeat(4097))).toBeNull();
    expect(encodeInput('é'.repeat(2048) + 'a')).toBeNull();
    expect(encodeInput('😀'.repeat(1025))).toBeNull();
  });

  test('includes an optional pane id', () => {
    expect(encodeInput('hi', '2')).toBe('{"t":"input","data":"hi","pane":"2"}');
    expect(JSON.parse(encodeInput('x', 'pane-16')!)).toEqual({ t: 'input', data: 'x', pane: 'pane-16' });
    expect(encodeInput('a'.repeat(4096), '2')).not.toBeNull();
    expect(encodeInput('a'.repeat(4097), '2')).toBeNull();
  });
});

describe('encodePaste', () => {
  test('encodes paste messages within the byte limit', () => {
    expect(MAX_PASTE_BYTES).toBe(16384);
    expect(encodePaste('hi')).toBe('{"t":"paste","data":"hi"}');
    expect(JSON.parse(encodePaste('a\nb')!)).toEqual({ t: 'paste', data: 'a\nb' });
    expect(JSON.parse(encodePaste('"quoted"')!)).toEqual({ t: 'paste', data: '"quoted"' });
    expect(encodePaste('a'.repeat(16384))).not.toBeNull();
    expect(encodePaste('é'.repeat(8192))).not.toBeNull();
    expect(encodePaste('😀'.repeat(4096))).not.toBeNull();
  });

  test('returns null for empty or NUL-bearing text', () => {
    expect(encodePaste('')).toBeNull();
    expect(encodePaste('\u0000')).toBeNull();
    expect(encodePaste('a\u0000b')).toBeNull();
  });

  test('returns null over 16384 UTF-8 bytes', () => {
    expect(encodePaste('a'.repeat(16385))).toBeNull();
    expect(encodePaste('é'.repeat(8192) + 'a')).toBeNull();
    expect(encodePaste('😀'.repeat(4096) + 'a')).toBeNull();
  });

  test('returns null when JSON escaping exceeds the frame byte limit', () => {
    expect(MAX_PASTE_FRAME_BYTES).toBe(60000);
    expect(encodePaste('\u0001'.repeat(16384))).toBeNull();
    expect(encodePaste('a'.repeat(16384))).not.toBeNull();
  });

  test('includes an optional pane id and keeps the frame byte limit', () => {
    expect(encodePaste('hi', '2')).toBe('{"t":"paste","data":"hi","pane":"2"}');
    expect(JSON.parse(encodePaste('a\nb', '2')!)).toEqual({ t: 'paste', data: 'a\nb', pane: '2' });
    expect(encodePaste('a'.repeat(16384), '2')).not.toBeNull();
    expect(encodePaste('\u0001'.repeat(16384), '2')).toBeNull();
  });
});

describe('encodeSelect', () => {
  test('encodes pane selection messages', () => {
    expect(encodeSelect('2')).toBe('{"t":"select","pane":"2"}');
    expect(JSON.parse(encodeSelect('16')!)).toEqual({ t: 'select', pane: '16' });
    expect(JSON.parse(encodeSelect('2', 3)!)).toEqual({ t: 'select', pane: '2', request: 3 });
    expect(encodeSelect('2', 0)).toBeNull();
    expect(encodeSelect('')).toBeNull();
    expect(encodeSelect('x'.repeat(65))).toBeNull();
  });
});

describe('encodeHello', () => {
  test('encodes a ticket hello', () => {
    expect(encodeHello({ ticket: 't'.repeat(43) })).toBe(`{"t":"hello","ticket":"${'t'.repeat(43)}","v":2}`);
    expect(encodeHello({ ticket: '' })).toBeNull();
  });

  test('encodes a resume hello and enforces the token bounds', () => {
    expect(JSON.parse(encodeHello({ resume: 'r'.repeat(43) })!)).toEqual({
      t: 'hello',
      resume: 'r'.repeat(43),
      v: 2,
    });
    expect(JSON.parse(encodeHello({ resume: 'r'.repeat(128) })!)).toEqual({
      t: 'hello',
      resume: 'r'.repeat(128),
      v: 2,
    });
    expect(encodeHello({ resume: '' })).toBeNull();
    expect(encodeHello({ resume: 'r'.repeat(129) })).toBeNull();
  });
});

test('preview replies require the requested pane and a bounded full frame without text history', () => {
  const reply = { t: 'preview', request: 8, pane: '1' };
  expect(parse(panes({ previews: true }))).toEqual(panes({ previews: true }));
  expect(parse(panes({ previews: 'yes' }))).toEqual(panes());
  for (const status of ['same', 'paused', 'waiting', 'large']) {
    expect(parse({ ...reply, status })).toEqual({ ...reply, status });
  }
  const ready = { ...reply, status: 'ready', screen: screen({ base: 0, lines: [] }) };
  expect(parse(ready)).toEqual(ready);
  expect(parse({ ...ready, request: 0 })).toBeNull();
  expect(parse({ ...ready, status: 'same' })).toBeNull();
  for (const bad of [{ pane: '2' }, { seq: 0 }, { base: 1, changed: [0] }, { lines: ['one', 'two'] },
    { cols: 321 }, { rows: 161 }, { cols: 300, rows: 81 }]) {
    expect(parse({ ...ready, screen: { ...ready.screen, ...bad } })).toBeNull();
  }
});
