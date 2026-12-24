/** Text reflow model and DOM reader for the phone remote client. */
import { CellFlags } from '../lib/types';
import type { TerminalCell } from '../lib/types';
import type { RemoteScreenBuffer } from './screen-buffer';

export type ReaderLineKind = 'text' | 'rule' | 'box';

export interface TextRun {
  text: string;
  fg: number;
  bg: number;
  bold: boolean;
  italic: boolean;
  underline: boolean;
  strike: boolean;
  cursor: boolean;
}

export interface ReaderLine {
  kind: ReaderLineKind;
  runs: TextRun[];
  /** Non-default background of the trimmed tail, kept so diff rows stay coloured. */
  background?: number;
  firstRow: number;
  lastRow: number;
}

export interface ReaderGroup {
  kind: 'line' | 'block';
  lines: ReaderLine[];
}

interface Token {
  text: string;
  row: number;
  col: number;
  width: number;
  fg: number;
  bg: number;
  bold: boolean;
  italic: boolean;
  underline: boolean;
  strike: boolean;
  cursor: boolean;
}

const rgb = (r: number, g: number, b: number): number => (r << 16) | (g << 8) | b;
const hexColor = (color: number): string => `#${color.toString(16).padStart(6, '0')}`;

const cellText = (buffer: RemoteScreenBuffer, row: number, col: number, cell: TerminalCell): string => {
  const grapheme = buffer.getGraphemeString(row, col);
  if (grapheme) return grapheme;
  return cell.codepoint > 0 ? String.fromCodePoint(cell.codepoint) : ' ';
};

const tokenFromCell = (
  buffer: RemoteScreenBuffer,
  row: number,
  col: number,
  cell: TerminalCell | undefined,
  text: string,
  width: number,
  fallbackFg: number,
  fallbackBg: number
): Token => {
  if (!cell) {
    return {
      text, row, col, width,
      fg: fallbackFg, bg: fallbackBg,
      bold: false, italic: false, underline: false, strike: false, cursor: false,
    };
  }
  return {
    text,
    row,
    col,
    width,
    fg: rgb(cell.fg_r, cell.fg_g, cell.fg_b),
    bg: rgb(cell.bg_r, cell.bg_g, cell.bg_b),
    bold: (cell.flags & CellFlags.BOLD) !== 0,
    italic: (cell.flags & CellFlags.ITALIC) !== 0,
    underline: (cell.flags & CellFlags.UNDERLINE) !== 0,
    strike: (cell.flags & CellFlags.STRIKETHROUGH) !== 0,
    cursor: false,
  };
};

const rowTokens = (buffer: RemoteScreenBuffer, row: number, cols: number): Token[] => {
  const line = buffer.getLine(row);
  if (!line) return [];
  const tokens: Token[] = [];
  const fallbackFg = buffer.getForeground();
  const fallbackBg = buffer.getBackground();
  for (let col = 0; col < line.length && col < cols; col++) {
    const cell = line[col];
    if (cell.width === 0) continue;
    tokens.push(tokenFromCell(buffer, row, col, cell, cellText(buffer, row, col, cell), cell.width, fallbackFg, fallbackBg));
  }
  return tokens;
};

interface TrimmedRow {
  tokens: Token[];
  background?: number;
}

const trimTail = (tokens: Token[], defaultBg: number): TrimmedRow => {
  let end = tokens.length;
  let background: number | undefined;
  while (end > 0) {
    const token = tokens[end - 1];
    if (token.text !== ' ' || token.width === 0) break;
    if (token.bg !== defaultBg) background = token.bg;
    end--;
  }
  return { tokens: tokens.slice(0, end), background };
};

const isHorizontal = (cp: number): boolean =>
  cp === 0x2500 || cp === 0x2501 || cp === 0x2504 || cp === 0x2505 || cp === 0x2508 || cp === 0x2509 ||
  cp === 0x254c || cp === 0x254d || cp === 0x2550 || cp === 0x2574 || cp === 0x2576 || cp === 0x2578 || cp === 0x257a;

const isBoxCharacter = (cp: number): boolean => {
  if (isHorizontal(cp)) return false;
  return (cp >= 0x2502 && cp <= 0x254b) || (cp >= 0x2551 && cp <= 0x256c) || (cp >= 0x256d && cp <= 0x2570);
};

const classifyText = (text: string): ReaderLineKind => {
  let length = 0;
  let onlyRule = true;
  let box = false;
  for (const character of text) {
    length++;
    const cp = character.codePointAt(0) ?? 0;
    if (character === ' ') continue;
    if (isBoxCharacter(cp)) {
      box = true;
      onlyRule = false;
      continue;
    }
    if (character === '-' || character === '=' || character === '_' || isHorizontal(cp)) continue;
    onlyRule = false;
  }
  if (onlyRule && length >= 8) return 'rule';
  return box ? 'box' : 'text';
};

const mergeRuns = (tokens: Token[]): TextRun[] => {
  const runs: TextRun[] = [];
  for (const token of tokens) {
    const previous = runs[runs.length - 1];
    if (previous && previous.fg === token.fg && previous.bg === token.bg && previous.bold === token.bold &&
        previous.italic === token.italic && previous.underline === token.underline && previous.strike === token.strike &&
        previous.cursor === token.cursor) {
      previous.text += token.text;
      continue;
    }
    runs.push({
      text: token.text,
      fg: token.fg,
      bg: token.bg,
      bold: token.bold,
      italic: token.italic,
      underline: token.underline,
      strike: token.strike,
      cursor: token.cursor,
    });
  }
  return runs;
};

const hasVisibleText = (line: ReaderLine): boolean => line.runs.some((run) => /[^ ]/.test(run.text));

/**
 * Finished lines by the cells of their first row. The buffer replaces a row's cell array whenever
 * the row changes and never moves one, so the same arrays always mean the same line.
 */
export type ReaderLineCache = WeakMap<TerminalCell[], { rows: Array<TerminalCell[] | null>; line: ReaderLine }>;

/** Build logical, trimmed and run-merged lines from the current screen. */
export function buildReaderLines(buffer: RemoteScreenBuffer, cache?: ReaderLineCache): ReaderLine[] {
  const { cols, rows } = buffer.getDimensions();
  if (cols <= 0 || rows <= 0) return [];
  const defaultBg = buffer.getBackground();
  const defaultFg = buffer.getForeground();
  const cursor = buffer.getCursor();

  // Rows joined by isWrapped become one logical line; a real newline always breaks.
  const groups: number[][] = [];
  let start = 0;
  for (let row = 0; row < rows; row++) {
    if (buffer.isWrapped(row)) continue;
    const group: number[] = [];
    for (let index = start; index <= row; index++) group.push(index);
    groups.push(group);
    start = row + 1;
  }
  if (start < rows) {
    const group: number[] = [];
    for (let index = start; index < rows; index++) group.push(index);
    groups.push(group);
  }

  const lines: ReaderLine[] = [];
  for (const group of groups) {
    const lastRow = group[group.length - 1];
    const hasCursor = cursor.visible && group.includes(cursor.y);
    const rowCells = group.map((row) => buffer.getLine(row));
    const cached = hasCursor || !rowCells[0] ? undefined : cache?.get(rowCells[0]);
    if (cached && cached.rows.length === rowCells.length && cached.rows.every((cells, index) => cells === rowCells[index])) {
      lines.push(cached.line);
      continue;
    }
    const rowsTokens = group.map((row) => rowTokens(buffer, row, cols));
    const tokens: Token[] = [];
    let background: number | undefined;
    for (let index = 0; index < group.length; index++) {
      const row = group[index];
      if (index < group.length - 1) {
        const rowTokensList = rowsTokens[index];
        // Do not trim inside a wrapped row; only drop the padding cell before a width-2 start.
        if (rowTokensList.length > 0) {
          const last = rowTokensList[rowTokensList.length - 1];
          const nextFirst = rowsTokens[index + 1][0];
          if (last.text === ' ' && last.width > 0 && nextFirst && nextFirst.width === 2) {
            tokens.push(...rowTokensList.slice(0, -1));
          } else {
            tokens.push(...rowTokensList);
          }
        }
      } else {
        const trimmed = trimTail(rowsTokens[index], defaultBg);
        tokens.push(...trimmed.tokens);
        if (trimmed.background !== undefined) background = trimmed.background;
      }
    }

    if (hasCursor) {
      let cursorIndex = -1;
      for (let index = 0; index < tokens.length; index++) {
        const token = tokens[index];
        if (token.row !== cursor.y) continue;
        if (token.col === cursor.x || (token.width > 1 && cursor.x > token.col && cursor.x < token.col + token.width)) {
          cursorIndex = index;
          break;
        }
      }
      if (cursorIndex < 0 && cursor.y === lastRow) {
        let endCol = 0;
        for (const token of tokens) {
          if (token.row === cursor.y) endCol = Math.max(endCol, token.col + token.width);
        }
        if (cursor.x >= endCol) {
          const line = buffer.getLine(cursor.y);
          for (let col = endCol; col <= cursor.x; col++) {
            const cell = line && col < line.length ? line[col] : undefined;
            const token = tokenFromCell(buffer, cursor.y, col, cell, ' ', 1, defaultFg, defaultBg);
            token.cursor = col === cursor.x;
            tokens.push(token);
          }
          cursorIndex = tokens.length - 1;
        }
      }
      if (cursorIndex >= 0) tokens[cursorIndex].cursor = true;
    }

    const runs = mergeRuns(tokens);
    const text = runs.map((run) => run.text).join('');
    const line: ReaderLine = {
      kind: classifyText(text),
      runs,
      firstRow: group[0],
      lastRow,
    };
    if (background !== undefined) line.background = background;
    if (!hasCursor && rowCells[0]) cache?.set(rowCells[0], { rows: rowCells, line });
    lines.push(line);
  }

  // Drop blank rows below the last non-blank line, but never above or at the cursor row.
  let lastNonBlank = -1;
  for (let index = 0; index < lines.length; index++) {
    if (hasVisibleText(lines[index])) lastNonBlank = index;
  }
  return lines.filter((line, index) => index <= lastNonBlank || line.firstRow <= cursor.y);
}

/** Group two or more consecutive box/rule lines (with at least one box) into a block. */
export function groupReaderLines(lines: ReaderLine[]): ReaderGroup[] {
  const groups: ReaderGroup[] = [];
  let index = 0;
  while (index < lines.length) {
    if (lines[index].kind === 'text') {
      groups.push({ kind: 'line', lines: [lines[index]] });
      index++;
      continue;
    }
    let end = index;
    let hasBox = false;
    while (end < lines.length && lines[end].kind !== 'text') {
      if (lines[end].kind === 'box') hasBox = true;
      end++;
    }
    if (end - index >= 2 && hasBox) {
      groups.push({ kind: 'block', lines: lines.slice(index, end) });
    } else {
      for (let position = index; position < end; position++) {
        groups.push({ kind: 'line', lines: [lines[position]] });
      }
    }
    index = end;
  }
  return groups;
}

/** True when the document selection is non-collapsed and anchored inside the element. */
export function hasSelectionInside(element: HTMLElement): boolean {
  const fallback = typeof window !== 'undefined' && typeof window.getSelection === 'function' ? window.getSelection() : null;
  const selection = element.ownerDocument?.getSelection?.() ?? fallback;
  if (!selection || selection.isCollapsed) return false;
  const anchor = selection.anchorNode;
  return anchor !== null && anchor !== undefined && element.contains(anchor);
}

const lineSignature = (line: ReaderLine, inBlock: boolean): string =>
  JSON.stringify([
    line.kind,
    inBlock,
    line.background ?? null,
    line.firstRow,
    line.lastRow,
    line.runs.map((run) => [run.text, run.fg, run.bg, run.bold, run.italic, run.underline, run.strike, run.cursor]),
  ]);

interface LineNode {
  line: ReaderLine;
  inBlock: boolean;
  signature: string;
  element: HTMLDivElement;
}

interface TopItem {
  kind: 'line' | 'block';
  indices: number[];
  element: HTMLElement;
}

const sameIndices = (a: number[], b: number[]): boolean =>
  a.length === b.length && a.every((value, index) => value === b[index]);

/** DOM renderer for the text view. Reuses line elements and holds updates during a selection. */
export class ReaderView {
  readonly element: HTMLDivElement;
  private readonly document: Document;
  private readonly lines: LineNode[] = [];
  private readonly top: TopItem[] = [];
  private readonly cache: ReaderLineCache = new WeakMap();
  private pending: { lines: ReaderLine[]; groups: ReaderGroup[] } | null = null;

  constructor() {
    this.element = document.createElement('div');
    this.element.className = 'remote-reader';
    this.document = this.element.ownerDocument ?? document;
    this.document.addEventListener('selectionchange', this.onSelectionChange);
  }

  render(buffer: RemoteScreenBuffer): void {
    const lines = buildReaderLines(buffer, this.cache);
    const groups = groupReaderLines(lines);
    if (hasSelectionInside(this.element)) {
      this.pending = { lines, groups };
      return;
    }
    this.pending = null;
    this.apply({ lines, groups });
  }

  clear(): void {
    this.pending = null;
    this.lines.length = 0;
    this.top.length = 0;
    this.element.textContent = '';
  }

  dispose(): void {
    this.clear();
    this.document.removeEventListener('selectionchange', this.onSelectionChange);
    this.element.remove();
  }

  private readonly onSelectionChange = (): void => {
    if (this.pending === null || hasSelectionInside(this.element)) return;
    const pending = this.pending;
    this.pending = null;
    this.apply(pending);
  };

  private apply(snapshot: { lines: ReaderLine[]; groups: ReaderGroup[] }): void {
    const { lines, groups } = snapshot;
    const flat = new Map<ReaderLine, number>();
    const inBlock = new Map<ReaderLine, boolean>();
    for (const group of groups) {
      for (const line of group.lines) inBlock.set(line, group.kind === 'block');
    }
    lines.forEach((line, index) => flat.set(line, index));

    for (let index = 0; index < lines.length; index++) {
      const line = lines[index];
      const block = inBlock.get(line) === true;
      const existing = this.lines[index];
      if (existing && existing.line === line && existing.inBlock === block) continue;
      const signature = lineSignature(line, block);
      if (existing) {
        if (existing.signature !== signature) this.updateLineElement(existing.element, line, block);
        existing.line = line;
        existing.inBlock = block;
        existing.signature = signature;
      } else {
        const element = document.createElement('div');
        this.updateLineElement(element, line, block);
        this.lines[index] = { line, inBlock: block, signature, element };
      }
    }
    while (this.lines.length > lines.length) this.lines.pop();

    const desired: Array<{ kind: 'line' | 'block'; indices: number[] }> = [];
    for (const group of groups) {
      const indices: number[] = [];
      for (const line of group.lines) {
        const index = flat.get(line);
        if (index !== undefined) indices.push(index);
      }
      if (indices.length > 0) desired.push({ kind: group.kind, indices });
    }
    let common = 0;
    while (common < this.top.length && common < desired.length &&
      this.top[common].kind === desired[common].kind &&
      sameIndices(this.top[common].indices, desired[common].indices)) {
      common++;
    }
    if (common === this.top.length && common === desired.length) return;
    for (let index = this.top.length - 1; index >= common; index--) this.top[index].element.remove();
    this.top.length = common;
    for (let index = common; index < desired.length; index++) {
      const item = desired[index];
      if (item.kind === 'line') {
        const element = this.lines[item.indices[0]].element;
        this.element.appendChild(element);
        this.top.push({ kind: 'line', indices: item.indices, element });
        continue;
      }
      const block = document.createElement('div');
      block.className = 'remote-reader-block';
      for (const lineIndex of item.indices) block.appendChild(this.lines[lineIndex].element);
      this.element.appendChild(block);
      this.top.push({ kind: 'block', indices: item.indices, element: block });
    }
  }

  private updateLineElement(element: HTMLDivElement, line: ReaderLine, inBlock: boolean): void {
    element.className = 'remote-reader-line';
    if (inBlock) element.classList.add('remote-reader-box');
    else if (line.kind === 'rule') element.classList.add('remote-reader-rule');
    element.dataset.firstRow = String(line.firstRow);
    element.dataset.lastRow = String(line.lastRow);
    element.style.backgroundColor = line.background === undefined ? '' : hexColor(line.background);
    element.textContent = '';
    for (const run of line.runs) {
      const span = document.createElement('span');
      span.className = run.cursor ? 'remote-reader-run remote-reader-cursor' : 'remote-reader-run';
      span.textContent = run.text;
      span.style.color = hexColor(run.fg);
      span.style.backgroundColor = hexColor(run.bg);
      span.style.fontWeight = run.bold ? '700' : '';
      span.style.fontStyle = run.italic ? 'italic' : '';
      const decorations: string[] = [];
      if (run.underline) decorations.push('underline');
      if (run.strike) decorations.push('line-through');
      span.style.textDecoration = decorations.join(' ');
      element.appendChild(span);
    }
  }
}
