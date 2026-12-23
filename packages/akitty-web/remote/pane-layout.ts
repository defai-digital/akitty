import { CanvasRenderer } from '../lib/renderer';
import type { ClientMessage, PreviewMessage, RemotePaneItem } from './protocol';
import { RemoteScreenBuffer } from './screen-buffer';

type Mode = 'Single' | 'Split' | 'Grid';
interface LayoutActions {
  live(): boolean;
  send(message: ClientMessage): void;
  select(id: string): void;
  resize(): void;
  closePicker(): void;
}

export const hex = (color: number): string => `#${color.toString(16).padStart(6, '0')}`;
export const paneDisplayTitle = (item: RemotePaneItem): string => item.title || `Terminal ${item.id}`;

class PreviewTile {
  readonly button = document.createElement('button');
  readonly label = document.createElement('span');
  private readonly canvas = document.createElement('canvas');
  private readonly hint = document.createElement('span');
  private readonly renderer: CanvasRenderer;
  version = 0;

  constructor(id: string, select: () => void) {
    this.button.type = 'button';
    this.button.className = 'remote-preview';
    this.button.dataset.pane = id;
    this.label.className = 'remote-tile-label';
    this.hint.className = 'remote-tile-hint';
    const viewport = document.createElement('span');
    viewport.className = 'remote-preview-screen';
    viewport.append(this.canvas, this.hint);
    this.button.append(this.label, viewport);
    this.button.addEventListener('click', select);
    this.renderer = new CanvasRenderer(this.canvas, {
      fontFamily: 'ui-monospace, Menlo, monospace', fontSize: 10, lineHeight: 1.15,
      devicePixelRatio: Math.min(window.devicePixelRatio || 1, 2),
    });
    this.placeholder('Waiting…');
  }

  placeholder(text: string): void {
    this.hint.textContent = text;
    this.hint.hidden = false;
    this.canvas.hidden = true;
    this.version = 0;
  }

  render(message: PreviewMessage): void {
    if (message.status === 'same') return;
    if (message.status !== 'ready') {
      this.placeholder({ large: 'Tap to view', paused: 'Mac scrolling', waiting: 'Waiting…' }[message.status]);
      return;
    }
    const { screen } = message;
    const buffer = new RemoteScreenBuffer();
    if (!buffer.apply(screen)) return;
    const background = hex(screen.bg);
    this.renderer.setTheme({ background, foreground: hex(screen.fg), cursor: hex(screen.cursorColor) });
    // Keep the working row in view when a landscape tile cannot fit all rows.
    this.canvas.style.objectPosition = `left ${100 * (screen.cursor.row + 0.5) / screen.rows}%`;
    this.canvas.style.backgroundColor = background;
    this.canvas.hidden = false;
    this.hint.hidden = true;
    this.renderer.render(buffer, true);
    this.version = screen.seq;
  }

  dispose(): void {
    this.renderer.dispose();
    this.button.remove();
  }
}

/** A single interactive stage moves between slots. Other tiles never install input handlers. */
export class PhonePaneLayout {
  private readonly container = document.createElement('div');
  private readonly focused = document.createElement('div');
  private readonly expand = document.createElement('button');
  private readonly picker = document.createElement('div');
  private readonly tiles = new Map<string, PreviewTile>();
  private mode: Mode = 'Single';
  private items: RemotePaneItem[] = [];
  private selected = '';
  private first = 0;
  private tap?: { pane: string; time: number };
  private timer?: ReturnType<typeof setInterval>;
  private pending?: { pane: string; request: number; time: number };
  private request = 0;
  private next = 0;

  constructor(stage: HTMLElement, list: HTMLElement, private readonly actions: LayoutActions) {
    this.container.className = 'remote-layout';
    this.focused.className = 'remote-focused';
    this.expand.className = 'remote-tile-label';
    this.expand.type = 'button';
    this.expand.hidden = true;
    this.expand.addEventListener('click', () => this.choose('Single'));
    stage.addEventListener('click', () => {
      if (this.mode === 'Single') return;
      const time = performance.now();
      if (this.tap?.pane === this.selected && time - this.tap.time < 400) this.choose('Single');
      else this.tap = { time, pane: this.selected };
    });
    stage.replaceWith(this.container);
    this.container.append(this.focused);
    this.focused.append(this.expand, stage);
    this.picker.className = 'remote-layout-picker';
    this.picker.setAttribute('role', 'group');
    this.picker.setAttribute('aria-label', 'Layout');
    this.picker.hidden = true;
    for (const mode of ['Single', 'Split', 'Grid'] as const) {
      const button = document.createElement('button');
      button.type = 'button';
      button.textContent = mode;
      button.dataset.layout = mode;
      button.addEventListener('click', () => this.choose(mode));
      this.picker.append(button);
    }
    list.before(this.picker);
  }

  get multiple(): boolean { return this.mode !== 'Single'; }

  private choose(mode: Mode): void {
    this.actions.closePicker();
    this.tap = undefined;
    this.mode = mode;
    this.first = 0;
    this.update();
    this.actions.resize();
  }

  sync(items: RemotePaneItem[], selected: string, supported: boolean): void {
    this.items = items;
    this.selected = selected;
    this.picker.hidden = !supported || items.length < 2;
    const previous = this.mode;
    if (this.picker.hidden) this.mode = 'Single';
    else if (this.mode === 'Grid' && items.length < 3) this.mode = 'Split';
    this.update();
    if (previous !== this.mode) this.actions.resize();
  }

  private update(): void {
    const size = this.mode === 'Grid' ? 4 : this.mode === 'Split' ? 2 : 1;
    const index = this.items.findIndex(item => item.id === this.selected);
    this.container.dataset.layout = this.mode;
    this.expand.hidden = size === 1;
    this.picker.querySelectorAll('button').forEach(button => {
      button.setAttribute('aria-pressed', String(button.dataset.layout === this.mode));
      button.hidden = button.dataset.layout === 'Grid' && this.items.length < 3;
    });
    if (size === 1 || index < 0 || document.visibilityState === 'hidden') {
      this.pause();
      return;
    }
    // Keep the same positions when focusing a companion on the last, overlapping page.
    if (index < this.first || index >= this.first + size) this.first = Math.floor(index / size) * size;
    this.first = Math.min(this.first, Math.max(0, this.items.length - size));
    const visible = this.items.slice(this.first, this.first + size);
    for (const [id, tile] of this.tiles) {
      if (id === this.selected || !visible.some(item => item.id === id)) {
        if (this.pending?.pane === id) this.pending = undefined;
        tile.dispose();
        this.tiles.delete(id);
      }
    }
    visible.forEach((item, position) => {
      const label = paneDisplayTitle(item);
      if (item.id === this.selected) {
        this.focused.style.order = String(position);
        this.expand.textContent = '↗  ' + label;
        this.expand.setAttribute('aria-label', 'Focused · Expand ' + label);
        return;
      }
      let tile = this.tiles.get(item.id);
      if (!tile) {
        tile = new PreviewTile(item.id, () => {
          if (this.tiles.get(item.id) !== tile || !this.actions.live()) return;
          this.tap = { time: performance.now(), pane: item.id };
          this.actions.select(item.id);
        });
        this.container.append(tile.button);
        this.tiles.set(item.id, tile);
      }
      tile.button.style.order = String(position);
      tile.label.textContent = label + (item.exited ? ' · Exited' : item.agent ? ' · Agent' : '');
    });
    if (this.timer === undefined) this.timer = setInterval(() => this.poll(), 400);
  }

  private poll(): void {
    if (!this.actions.live() || !this.tiles.size || document.visibilityState === 'hidden') return;
    const time = performance.now();
    if (this.pending) {
      if (time - this.pending.time < 3000) return;
      this.tiles.get(this.pending.pane)?.placeholder('Waiting…');
    }
    const [pane, tile] = Array.from(this.tiles)[this.next++ % this.tiles.size];
    const request = ++this.request;
    this.pending = { pane, request, time };
    this.actions.send({ t: 'preview', pane, request, version: tile.version });
  }

  receive(message: PreviewMessage): void {
    if (this.pending?.request !== message.request || this.pending.pane !== message.pane) return;
    this.pending = undefined;
    this.tiles.get(message.pane)?.render(message);
  }

  pause(): void {
    if (this.timer !== undefined) clearInterval(this.timer);
    this.timer = undefined;
    this.pending = undefined;
    this.tap = undefined;
    for (const tile of this.tiles.values()) tile.dispose();
    this.tiles.clear();
  }
}
