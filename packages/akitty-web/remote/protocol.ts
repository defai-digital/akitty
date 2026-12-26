/** Wire types and strict parsing for the AkiTTY remote-control phone protocol (version 2). */

export const MAX_COLS = 1024;
export const MAX_ROWS = 512;
export const MAX_CELLS = 262144;
export const MAX_CELL_TEXT = 64;
export const MAX_INPUT_BYTES = 4096;
export const MAX_PASTE_BYTES = 16384;
export const MAX_PASTE_FRAME_BYTES = 60000;
export const MAX_PANES = 16;
export const MAX_PANE_ID = 64;
export const MAX_RESUME_TOKEN = 128;
export const DEFAULT_GRACE = 120;
export const MAX_GRACE = 259200;

export type EndReason = 'stopped' | 'denied' | 'expired' | 'closed' | 'replaced' | 'error';

export type RemoteCell = [row: number, col: number, text: string, fg: number, bg: number, attrs: number, ucolor?: number];

export interface RemoteCursor {
  row: number;
  col: number;
  visible: boolean;
}

export interface PendingMessage {
  t: 'pending';
  code: string;
}

export interface ScreenMessage {
  t: 'screen';
  pane: string;
  seq: number;
  /** 0 for a full frame; the acknowledged frame's seq for a row-level delta. */
  base: number;
  /** Changed row indices, strictly increasing; present when base > 0. */
  changed?: number[];
  cols: number;
  rows: number;
  title: string;
  cursor: RemoteCursor;
  fg: number;
  bg: number;
  cursorColor: number;
  agent: boolean;
  exited: boolean;
  /** Visible row indices that continue on the next row; always the whole screen. */
  wrapped?: number[];
  wrapPadding?: number[];
  /** True while the alternate screen is shown; missing means false. */
  alternate?: boolean;
  lines: string[];
  cells: RemoteCell[];
}

export interface NoticeMessage {
  t: 'notice';
  text: string;
  historyId?: number;
}

export interface PongMessage {
  t: 'pong';
}

export interface ResumeMessage {
  t: 'resume';
  token: string;
  grace?: number;
}

export interface AccessMessage {
  t: 'access';
  input: boolean;
}

export interface ResumedMessage {
  t: 'resumed';
}

export interface EndMessage {
  t: 'end';
  reason: EndReason;
}

export interface HistoryMessage {
  t: 'history';
  pane: string;
  text: string;
  historyId?: number;
}

export interface RemotePaneItem {
  id: string;
  title: string;
  agent: boolean;
  exited: boolean;
}

export interface PanesMessage {
  t: 'panes';
  active: string;
  items: RemotePaneItem[];
  previews?: boolean;
  request?: number;
  requests?: boolean;
}

export type PreviewMessage = { t: 'preview'; pane: string; request: number } & (
  | { status: 'ready'; screen: ScreenMessage }
  | { status: 'same' | 'waiting' | 'large' | 'paused' }
);

export type ServerMessage =
  | PendingMessage
  | ScreenMessage
  | NoticeMessage
  | PongMessage
  | AccessMessage
  | ResumeMessage
  | ResumedMessage
  | EndMessage
  | HistoryMessage
  | PreviewMessage
  | PanesMessage;

export type HelloMessage =
  | { t: 'hello'; ticket: string; v: 2 }
  | { t: 'hello'; resume: string; v: 2 };

export type ClientMessage =
  | HelloMessage
  | { t: 'input'; data: string; pane?: string }
  | { t: 'ack'; seq: number }
  | { t: 'resync' }
  | { t: 'ping' }
  | { t: 'history'; pane: string; historyId: number }
  | { t: 'paste'; data: string; pane?: string }
  | { t: 'preview'; pane: string; request: number; version: number }
  | { t: 'select'; pane: string };

const END_REASONS: readonly EndReason[] = ['stopped', 'denied', 'expired', 'closed', 'replaced', 'error'];
const MAX_TITLE = 1024;
const MAX_NOTICE = 4096;
const MAX_HISTORY = 65536;

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === 'object' && value !== null && !Array.isArray(value);
const isString = (value: unknown): value is string => typeof value === 'string';
const isPaneID = (value: unknown): value is string =>
  isString(value) && value.length >= 1 && value.length <= MAX_PANE_ID;
const isBoolean = (value: unknown): value is boolean => typeof value === 'boolean';
const isInteger = (value: unknown, min: number, max: number): value is number =>
  typeof value === 'number' && Number.isInteger(value) && value >= min && value <= max;
const isColor = (value: unknown): value is number => isInteger(value, 0, 0xffffff);
const isAttrs = (value: unknown): value is number => isInteger(value, 0, 0x1ffff);
const isEndReason = (value: string): value is EndReason => (END_REASONS as readonly string[]).includes(value);

function parseCell(value: unknown, cols: number, rows: number): RemoteCell | null {
  if (!Array.isArray(value) || (value.length !== 6 && value.length !== 7)) return null;
  const [row, col, text, fg, bg, attrs, ucolor] = value;
  if (!isInteger(row, 0, rows - 1) || !isInteger(col, 0, cols - 1)) return null;
  if (!isString(text) || text.length > MAX_CELL_TEXT) return null;
  if (!isColor(fg) || !isColor(bg) || !isAttrs(attrs)) return null;
  if (value.length === 7) {
    if (!isColor(ucolor)) return null;
    return [row, col, text, fg, bg, attrs, ucolor];
  }
  return [row, col, text, fg, bg, attrs];
}

function parseScreen(raw: Record<string, unknown>): ScreenMessage | null {
  const pane = raw.pane;
  if (!isPaneID(pane)) return null;
  const cols = raw.cols;
  const rows = raw.rows;
  if (!isInteger(cols, 2, MAX_COLS) || !isInteger(rows, 1, MAX_ROWS)) return null;
  if (cols * rows > MAX_CELLS) return null;
  if (!isInteger(raw.seq, 0, Number.MAX_SAFE_INTEGER)) return null;
  const base = raw.base === undefined ? 0 : raw.base;
  if (!isInteger(base, 0, Number.MAX_SAFE_INTEGER)) return null;
  if (!isString(raw.title) || raw.title.length > MAX_TITLE) return null;
  const cursor = raw.cursor;
  if (!isRecord(cursor)) return null;
  if (!isInteger(cursor.row, 0, rows - 1) || !isInteger(cursor.col, 0, cols - 1) || !isBoolean(cursor.visible)) return null;
  if (!isColor(raw.fg) || !isColor(raw.bg) || !isColor(raw.cursorColor)) return null;
  if (!isBoolean(raw.agent) || !isBoolean(raw.exited)) return null;
  let changed: number[] | undefined;
  let expectedLineCount = rows;
  let maxCellCount = cols * rows;
  if (base > 0) {
    if (!Array.isArray(raw.changed) || raw.changed.length > rows) return null;
    changed = [];
    let previous = -1;
    for (const value of raw.changed) {
      if (!isInteger(value, 0, rows - 1) || value <= previous) return null;
      previous = value;
      changed.push(value);
    }
    expectedLineCount = changed.length;
    maxCellCount = changed.length * cols;
  }
  if (!Array.isArray(raw.lines) || (raw.lines.length !== 0 && raw.lines.length !== expectedLineCount)) return null;
  const lines: string[] = [];
  for (const line of raw.lines) {
    if (!isString(line)) return null;
    lines.push(line);
  }
  if (!Array.isArray(raw.cells) || raw.cells.length > maxCellCount) return null;
  const allowedRows = changed === undefined ? null : new Set(changed);
  const cells: RemoteCell[] = [];
  for (const entry of raw.cells) {
    const cell = parseCell(entry, cols, rows);
    if (!cell) return null;
    if (allowedRows && !allowedRows.has(cell[0])) return null;
    cells.push(cell);
  }
  let wrapped: number[] | undefined;
  if (raw.wrapped !== undefined) {
    if (!Array.isArray(raw.wrapped) || raw.wrapped.length > rows) return null;
    wrapped = [];
    let previous = -1;
    for (const value of raw.wrapped) {
      if (!isInteger(value, 0, rows - 1) || value <= previous) return null;
      previous = value;
      wrapped.push(value);
    }
  }
  const wrapPadding = raw.wrapPadding;
  if (wrapPadding !== undefined) {
    if (!Array.isArray(wrapPadding) || !wrapped || wrapPadding.length > wrapped.length) return null;
    const continued = new Set(wrapped);
    let previous = -1;
    for (const row of wrapPadding) {
      if (!isInteger(row, 0, rows - 1) || row <= previous || !continued.has(row)) return null;
      previous = row;
    }
  }
  const alternate = raw.alternate;
  if (alternate !== undefined && !isBoolean(alternate)) return null;
  const message: ScreenMessage = {
    t: 'screen',
    pane,
    seq: raw.seq,
    base,
    cols,
    rows,
    title: raw.title,
    cursor: { row: cursor.row, col: cursor.col, visible: cursor.visible },
    fg: raw.fg,
    bg: raw.bg,
    cursorColor: raw.cursorColor,
    agent: raw.agent,
    exited: raw.exited,
    lines,
    cells,
  };
  if (changed !== undefined) message.changed = changed;
  if (wrapped !== undefined) message.wrapped = wrapped;
  if (wrapPadding !== undefined) message.wrapPadding = wrapPadding;
  if (alternate !== undefined) message.alternate = alternate;
  return message;
}

function parsePanes(raw: Record<string, unknown>): PanesMessage | null {
  const active = raw.active;
  if (!isPaneID(active)) return null;
  const rawItems = raw.items;
  if (!Array.isArray(rawItems) || rawItems.length < 1 || rawItems.length > MAX_PANES) return null;
  const items: RemotePaneItem[] = [];
  const seen = new Set<string>();
  for (const entry of rawItems) {
    if (!isRecord(entry)) return null;
    const id = entry.id;
    if (!isPaneID(id) || seen.has(id)) return null;
    const title = entry.title;
    if (!isString(title) || title.length > MAX_TITLE) return null;
    const agent = entry.agent;
    const exited = entry.exited;
    if (!isBoolean(agent) || !isBoolean(exited)) return null;
    seen.add(id);
    items.push({ id, title, agent, exited });
  }
  if (!seen.has(active)) return null;
  const request = raw.request;
  if (request !== undefined && !isInteger(request, 1, Number.MAX_SAFE_INTEGER)) return null;
  return { t: 'panes', active, items, ...(raw.previews === true ? { previews: true } : {}), ...(request === undefined ? {} : { request }), ...(raw.requests === true ? { requests: true } : {}) };
}

function parsePreview(raw: Record<string, unknown>): PreviewMessage | null {
  const { pane, request, status } = raw;
  if (!isPaneID(pane) || !isInteger(request, 1, Number.MAX_SAFE_INTEGER)) return null;
  if (status === 'same' || status === 'waiting' || status === 'large' || status === 'paused') {
    return raw.screen === undefined ? { t: 'preview', pane, request, status } : null;
  }
  if (status !== 'ready' || !isRecord(raw.screen) || raw.screen.t !== 'screen') return null;
  const screen = parseScreen(raw.screen);
  if (!screen || screen.pane !== pane || screen.seq === 0 || screen.base !== 0 || screen.lines.length ||
      screen.cols > 320 || screen.rows > 160 || screen.cols * screen.rows > 24000) return null;
  return { t: 'preview', pane, request, status, screen };
}

/** Parse and strictly validate one Mac-to-phone JSON text frame. */
export function parseServerMessage(text: string): ServerMessage | null {
  if (typeof text !== 'string') return null;
  let raw: unknown;
  try {
    raw = JSON.parse(text);
  } catch {
    return null;
  }
  return parseServerValue(raw);
}

export function parseServerValue(raw: unknown): ServerMessage | null {
  if (!isRecord(raw)) return null;
  switch (raw.t) {
    case 'pending':
      if (!isString(raw.code) || raw.code.length === 0 || raw.code.length > 64) return null;
      return { t: 'pending', code: raw.code };
    case 'screen':
      return parseScreen(raw);
    case 'preview':
      return parsePreview(raw);
    case 'panes':
      return parsePanes(raw);
    case 'notice':
    case 'history': {
      if (!isString(raw.text) || raw.text.length > (raw.t === 'notice' ? MAX_NOTICE : MAX_HISTORY)) return null;
      const historyId = raw.historyId;
      if (historyId !== undefined && !isInteger(historyId, 1, Number.MAX_SAFE_INTEGER)) return null;
      const fields = historyId === undefined ? { text: raw.text } : { text: raw.text, historyId };
      if (raw.t === 'notice') return { t: 'notice', ...fields };
      if (!isPaneID(raw.pane)) return null;
      return { t: 'history', pane: raw.pane, ...fields };
    }
    case 'pong':
      return { t: 'pong' };
    case 'access':
      return isBoolean(raw.input) ? { t: 'access', input: raw.input } : null;
    case 'resume':
      if (!isString(raw.token) || raw.token.length < 1 || raw.token.length > MAX_RESUME_TOKEN) return null;
      if (raw.grace === undefined) return { t: 'resume', token: raw.token };
      if (!isInteger(raw.grace, DEFAULT_GRACE, MAX_GRACE)) return null;
      return { t: 'resume', token: raw.token, grace: raw.grace };
    case 'resumed':
      return { t: 'resumed' };
    case 'end':
      if (!isString(raw.reason) || !isEndReason(raw.reason)) return null;
      return { t: 'end', reason: raw.reason };
    default:
      return null;
  }
}

const utf8 = new TextEncoder();

/** Encode a typed input message, or null when it exceeds the 4096-byte wire limit. */
export function encodeInput(data: string, pane?: string): string | null {
  if (utf8.encode(data).length > MAX_INPUT_BYTES) return null;
  return JSON.stringify(pane === undefined ? { t: 'input', data } : { t: 'input', data, pane });
}

/** Encode a pasted-text message, or null when empty, NUL-bearing or over the raw or frame byte limit. */
export function encodePaste(data: string, pane?: string): string | null {
  if (data.length === 0 || data.includes('\u0000')) return null;
  if (utf8.encode(data).length > MAX_PASTE_BYTES) return null;
  const encoded = JSON.stringify(pane === undefined ? { t: 'paste', data } : { t: 'paste', data, pane });
  if (utf8.encode(encoded).length > MAX_PASTE_FRAME_BYTES) return null;
  return encoded;
}

/** Encode a pane selection message, or null when the pane id is invalid. */
export function encodeSelect(pane: string, request?: number): string | null {
  if (!isPaneID(pane) || (request !== undefined && !isInteger(request, 1, Number.MAX_SAFE_INTEGER))) return null;
  return JSON.stringify(request === undefined ? { t: 'select', pane } : { t: 'select', pane, request });
}

export type HelloCredential = { ticket: string } | { resume: string };

/** Encode a hello frame carrying either a pairing ticket or a resume token. */
export function encodeHello(credential: HelloCredential): string | null {
  if ('ticket' in credential) {
    if (!isString(credential.ticket) || credential.ticket.length === 0) return null;
    return JSON.stringify({ t: 'hello', ticket: credential.ticket, v: 2 });
  }
  if (!isString(credential.resume) || credential.resume.length === 0 || credential.resume.length > MAX_RESUME_TOKEN) {
    return null;
  }
  return JSON.stringify({ t: 'hello', resume: credential.resume, v: 2 });
}
