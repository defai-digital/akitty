/** Latest phone screen as an IRenderable, rebuilt from non-default wire cells. */
import { isRenderableCodepoint } from '../lib/codepoint';
import type { IRenderable } from '../lib/renderer';
import { CellFlags } from '../lib/types';
import type { TerminalCell } from '../lib/types';
import type { RemoteCell, ScreenMessage } from './protocol';

interface RGB {
  r: number;
  g: number;
  b: number;
}

const ATTR_BOLD = 1;
const ATTR_ITALIC = 2;
const ATTR_UNDERLINE = 4;
const ATTR_WIDE = 16;
const ATTR_STRIKE = 32;

const unpack = (color: number): RGB => ({
  r: (color >>> 16) & 0xff,
  g: (color >>> 8) & 0xff,
  b: color & 0xff,
});

function hashRow(cells: TerminalCell[], row: number, cols: number, graphemes: Map<number, string>): number {
  let hash = 2166136261;
  const mix = (value: number): void => { hash = Math.imul(hash ^ value, 16777619); };
  for (let col = 0; col < cells.length; col++) {
    const cell = cells[col];
    mix(cell.codepoint);
    mix(cell.flags);
    mix(cell.width);
    mix(cell.hyperlink_id);
    mix(cell.grapheme_len);
    mix((cell.fg_r << 16) | (cell.fg_g << 8) | cell.fg_b);
    mix((cell.bg_r << 16) | (cell.bg_g << 8) | cell.bg_b);
    mix(cell.underline_style === undefined ? 0x100 : cell.underline_style);
    mix(cell.underline_color === undefined ? 0x1000000 : cell.underline_color);
    if (cell.grapheme_len) {
      const grapheme = graphemes.get(row * cols + col) ?? '';
      for (let index = 0; index < grapheme.length; index++) mix(grapheme.charCodeAt(index));
    }
  }
  return hash >>> 0;
}

export class RemoteScreenBuffer implements IRenderable {
  private cols = 0;
  private rows = 0;
  private lines: TerminalCell[][] = [];
  private graphemes = new Map<number, string>();
  private rowHashes: number[] = [];
  private dirtyRows = new Set<number>();
  private fullRedraw = true;
  private hasFrame = false;
  private title = '';
  private defaultFg = 0;
  private defaultBg = 0;
  private cursorColor = 0;
  private cursor = { row: 0, col: 0, visible: false };
  private agent = false;
  private exited = false;
  private wrapped = new Set<number>();
  private wrapPadding = new Set<number>();
  private alternate = false;
  private seq = 0;

  apply(screen: ScreenMessage): boolean {
    const base = screen.base ?? 0;
    if (base > 0) return this.applyDelta(screen, base);
    const { cols, rows } = screen;
    const sizeChanged = this.cols !== cols || this.rows !== rows;
    const colorChanged = this.defaultFg !== screen.fg || this.defaultBg !== screen.bg || this.cursorColor !== screen.cursorColor;
    const redrawAll = !this.hasFrame || sizeChanged || colorChanged;
    const fg = unpack(screen.fg);
    const bg = unpack(screen.bg);
    const blank = (): TerminalCell => ({
      codepoint: 32,
      fg_r: fg.r, fg_g: fg.g, fg_b: fg.b,
      bg_r: bg.r, bg_g: bg.g, bg_b: bg.b,
      flags: 0,
      width: 1,
      hyperlink_id: 0,
      grapheme_len: 0,
    });
    const lines: TerminalCell[][] = [];
    for (let row = 0; row < rows; row++) {
      const line: TerminalCell[] = new Array(cols);
      for (let col = 0; col < cols; col++) line[col] = blank();
      lines.push(line);
    }
    const graphemes = new Map<number, string>();
    for (const entry of screen.cells) this.writeCell(entry, lines, graphemes, cols);
    const hashes: number[] = new Array(rows);
    for (let row = 0; row < rows; row++) hashes[row] = hashRow(lines[row], row, cols, graphemes);
    const nextDirty = new Set<number>();
    if (redrawAll) {
      for (let row = 0; row < rows; row++) nextDirty.add(row);
    } else {
      for (let row = 0; row < rows; row++) {
        if (this.dirtyRows.has(row) || hashes[row] !== this.rowHashes[row]) nextDirty.add(row);
      }
    }
    this.cols = cols;
    this.rows = rows;
    this.lines = lines;
    this.graphemes = graphemes;
    this.rowHashes = hashes;
    this.dirtyRows = nextDirty;
    this.fullRedraw = this.fullRedraw || redrawAll;
    this.hasFrame = true;
    this.title = screen.title;
    this.defaultFg = screen.fg;
    this.defaultBg = screen.bg;
    this.cursorColor = screen.cursorColor;
    this.cursor = { ...screen.cursor };
    this.agent = screen.agent;
    this.exited = screen.exited;
    this.applyLineMetadata(screen);
    this.seq = screen.seq;
    return true;
  }

  /** Apply a row-level delta against the frame currently shown; false when it does not fit. */
  private applyDelta(screen: ScreenMessage, base: number): boolean {
    if (!this.hasFrame || base !== this.seq) return false;
    const { cols, rows } = screen;
    if (cols !== this.cols || rows !== this.rows) return false;
    if (screen.fg !== this.defaultFg || screen.bg !== this.defaultBg || screen.cursorColor !== this.cursorColor) return false;
    const changed = screen.changed;
    if (!changed) return false;
    const valid = new Set<number>();
    for (const row of changed) {
      if (!Number.isInteger(row) || row < 0 || row >= rows) return false;
      valid.add(row);
    }
    for (const entry of screen.cells) {
      if (!valid.has(entry[0])) return false;
    }
    const fg = unpack(screen.fg);
    const bg = unpack(screen.bg);
    const blank = (): TerminalCell => ({
      codepoint: 32,
      fg_r: fg.r, fg_g: fg.g, fg_b: fg.b,
      bg_r: bg.r, bg_g: bg.g, bg_b: bg.b,
      flags: 0,
      width: 1,
      hyperlink_id: 0,
      grapheme_len: 0,
    });
    for (const row of changed) {
      const line: TerminalCell[] = new Array(cols);
      for (let col = 0; col < cols; col++) line[col] = blank();
      this.lines[row] = line;
      for (let col = 0; col < cols; col++) this.graphemes.delete(row * cols + col);
    }
    for (const entry of screen.cells) this.writeCell(entry, this.lines, this.graphemes, cols);
    const nextDirty = new Set<number>(this.dirtyRows);
    for (const row of changed) {
      this.rowHashes[row] = hashRow(this.lines[row], row, cols, this.graphemes);
      nextDirty.add(row);
    }
    this.dirtyRows = nextDirty;
    this.hasFrame = true;
    this.title = screen.title;
    this.cursor = { ...screen.cursor };
    this.agent = screen.agent;
    this.exited = screen.exited;
    this.applyLineMetadata(screen);
    this.seq = screen.seq;
    return true;
  }

  private writeCell(entry: RemoteCell, lines: TerminalCell[][], graphemes: Map<number, string>, cols: number): void {
    const [row, col, text, fgColor, bgColor, attrs, ucolor] = entry;
    const line = lines[row];
    if (!line || col < 0 || col >= cols) return;
    const fg = unpack(fgColor);
    const bg = unpack(bgColor);
    const cell = line[col];
    const points = Array.from(text);
    const first = points.length > 0 ? points[0].codePointAt(0) : undefined;
    const codepoint = isRenderableCodepoint(first) ? first : 32;
    const graphemeLen = points.length > 1 ? points.length : 0;
    cell.codepoint = codepoint;
    cell.grapheme_len = graphemeLen;
    cell.fg_r = fg.r; cell.fg_g = fg.g; cell.fg_b = fg.b;
    cell.bg_r = bg.r; cell.bg_g = bg.g; cell.bg_b = bg.b;
    let flags = 0;
    if (attrs & ATTR_BOLD) flags |= CellFlags.BOLD;
    if (attrs & ATTR_ITALIC) flags |= CellFlags.ITALIC;
    if (attrs & ATTR_UNDERLINE) flags |= CellFlags.UNDERLINE;
    if (attrs & ATTR_STRIKE) flags |= CellFlags.STRIKETHROUGH;
    cell.flags = flags;
    cell.width = 1;
    cell.hyperlink_id = 0;
    if (attrs & ATTR_UNDERLINE) {
      const style = (attrs >>> 8) & 7;
      cell.underline_style = style === 0 ? 1 : style;
    } else {
      delete cell.underline_style;
    }
    if (ucolor !== undefined) cell.underline_color = ucolor;
    else delete cell.underline_color;
    graphemes.delete(row * cols + col);
    if (graphemeLen > 0) graphemes.set(row * cols + col, text);
    if (attrs & ATTR_WIDE) {
      cell.width = 2;
      const next = col + 1 < cols ? line[col + 1] : undefined;
      if (next) {
        graphemes.delete(row * cols + col + 1);
        next.codepoint = 0;
        next.width = 0;
        next.grapheme_len = 0;
        next.fg_r = cell.fg_r; next.fg_g = cell.fg_g; next.fg_b = cell.fg_b;
        next.bg_r = cell.bg_r; next.bg_g = cell.bg_g; next.bg_b = cell.bg_b;
        next.flags = 0;
        next.hyperlink_id = 0;
        delete next.underline_style;
        delete next.underline_color;
      }
    }
  }

  getLine(row: number): TerminalCell[] | null {
    return this.lines[row] ?? null;
  }

  getCursor(): { x: number; y: number; visible: boolean } {
    return { x: this.cursor.col, y: this.cursor.row, visible: this.cursor.visible };
  }

  getDimensions(): { cols: number; rows: number } {
    return { cols: this.cols, rows: this.rows };
  }

  isRowDirty(row: number): boolean {
    return this.dirtyRows.has(row);
  }

  isDirty(): boolean {
    return this.dirtyRows.size > 0;
  }

  needsFullRedraw(): boolean {
    return this.fullRedraw;
  }

  clearDirty(): void {
    this.dirtyRows.clear();
    this.fullRedraw = false;
  }

  getGraphemeString(row: number, col: number): string {
    return this.graphemes.get(row * this.cols + col) ?? '';
  }

  getColors(): { cursor: RGB | null } {
    return { cursor: this.hasFrame ? unpack(this.cursorColor) : null };
  }

  getTitle(): string {
    return this.title;
  }

  getBackground(): number {
    return this.defaultBg;
  }

  getForeground(): number {
    return this.defaultFg;
  }

  getCursorColor(): number {
    return this.cursorColor;
  }

  isExited(): boolean {
    return this.exited;
  }

  isAgent(): boolean {
    return this.agent;
  }

  private applyLineMetadata(screen: ScreenMessage): void {
    this.wrapped = new Set(screen.wrapped ?? []);
    this.alternate = screen.alternate === true;
    const padding = new Set(screen.wrapPadding ?? []);
    // A written space can replace padding without changing the pixels in a delta.
    // Replace that row's identity so the reader rebuilds its cached logical line.
    if (screen.base) {
      for (const row of this.wrapped) {
        if (padding.has(row) !== this.wrapPadding.has(row)) this.lines[row] = this.lines[row].slice();
      }
    }
    this.wrapPadding = padding;
  }

  hasWrapPadding(row: number): boolean {
    return this.wrapPadding.has(row);
  }

  isWrapped(row: number): boolean {
    return this.wrapped.has(row);
  }

  isAlternate(): boolean {
    return this.alternate;
  }

  getSeq(): number {
    return this.seq;
  }

  /** Sequence number of the frame currently shown. */
  get currentSeq(): number {
    return this.seq;
  }
}
