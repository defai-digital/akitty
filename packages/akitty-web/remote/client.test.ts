import { afterEach, describe, expect, test, vi } from 'vitest';
import { startRemoteClient } from './client';
import type { RemoteClientHandle } from './client';

class FakeSocket {
  static instances: FakeSocket[] = [];
  url: string;
  sent: string[] = [];
  readyState = 0;
  closed = false;
  onopen: (() => void) | null = null;
  onmessage: ((event: { data?: unknown }) => void) | null = null;
  onclose: (() => void) | null = null;
  onerror: (() => void) | null = null;

  constructor(url: string) {
    this.url = url;
    FakeSocket.instances.push(this);
  }

  send(data: string): void {
    this.sent.push(data);
  }

  close(): void {
    this.closed = true;
    this.readyState = 3;
    this.onclose?.();
  }

  open(): void {
    this.readyState = 1;
    this.onopen?.();
  }

  message(payload: unknown): void {
    const data = typeof payload === 'string' ? payload : JSON.stringify(payload);
    this.onmessage?.({ data });
  }

  closeFromServer(): void {
    this.readyState = 3;
    this.onclose?.();
  }
}

interface SetupOptions {
  token?: string;
  ok?: boolean;
  status?: number;
  body?: unknown;
  reject?: boolean;
}

const handles: RemoteClientHandle[] = [];
const originalClipboard = Object.getOwnPropertyDescriptor(navigator, 'clipboard');
const originalConfirm = window.confirm;
const originalVisualViewport = Object.getOwnPropertyDescriptor(window, 'visualViewport');
const originalInnerHeight = Object.getOwnPropertyDescriptor(window, 'innerHeight');

const setClipboard = (value: unknown): void => {
  Object.defineProperty(navigator, 'clipboard', { configurable: true, value });
};

const flush = async (): Promise<void> => {
  for (let i = 0; i < 12; i++) await Promise.resolve();
};

const nextFrame = async (): Promise<void> => {
  await new Promise((resolve) => setTimeout(resolve, 40));
};

const touchEvent = (type: string, points: Array<[number, number]>): Event => {
  const event = new Event(type, { cancelable: true });
  Object.defineProperty(event, 'touches', {
    value: points.map(([clientX, clientY]) => ({ clientX, clientY })),
  });
  return event;
};

const setStageSize = (stage: HTMLElement, width: number, height = 800): void => {
  Object.defineProperty(stage, 'clientWidth', { configurable: true, value: width });
  Object.defineProperty(stage, 'clientHeight', { configurable: true, value: height });
};

const setup = (options: SetupOptions = {}) => {
  const root = document.createElement('div');
  document.body.appendChild(root);
  const calls: string[] = [];
  const historyCalls: unknown[][] = [];
  const location = {
    hash: `#${options.token ?? 'a'.repeat(43)}`,
    pathname: '/',
    host: 'phone.trycloudflare.com',
  };
  const history = {
    replaceState: (...args: unknown[]) => {
      calls.push('replaceState');
      historyCalls.push(args);
    },
  };
  const fetchCalls: { url: string; init?: RequestInit }[] = [];
  const fetch = async (url: string, init?: RequestInit) => {
    calls.push('fetch');
    fetchCalls.push({ url, init });
    if (options.reject) throw new Error('network down');
    return {
      ok: options.ok ?? true,
      status: options.status ?? 200,
      json: async () => options.body ?? { ticket: 't'.repeat(43), code: '123456' },
    };
  };
  const handle = startRemoteClient(root, { location, history, fetch, WebSocket: FakeSocket as never });
  handles.push(handle);
  return { root, calls, historyCalls, fetchCalls, handle, location };
};

const screenMessage = (overrides: Record<string, unknown> = {}) => ({
  t: 'screen',
  seq: 7,
  cols: 4,
  rows: 2,
  title: 'shell',
  cursor: { row: 1, col: 2, visible: true },
  fg: 0xcccccc,
  bg: 0x101010,
  cursorColor: 0xffffff,
  agent: false,
  exited: false,
  lines: ['ab', 'cd'],
  cells: [[0, 0, 'A', 0xffffff, 0x000000, 0]],
  ...overrides,
});

const actionButton = (root: HTMLElement, action: string): HTMLButtonElement => {
  const found = root.querySelector<HTMLButtonElement>(`[data-action="${action}"]`);
  if (!found) throw new Error(`missing action ${action}`);
  return found;
};

const parsedMessages = (socket: FakeSocket) => socket.sent.map((data) => JSON.parse(data));

const goLive = async () => {
  const instance = setup();
  await flush();
  const socket = FakeSocket.instances[0];
  socket.open();
  socket.message(screenMessage());
  return { ...instance, socket };
};

afterEach(() => {
  for (const handle of handles.splice(0)) handle.dispose();
  FakeSocket.instances = [];
  document.body.innerHTML = '';
  if (originalClipboard) Object.defineProperty(navigator, 'clipboard', originalClipboard);
  else delete (navigator as unknown as Record<string, unknown>).clipboard;
  if (originalVisualViewport) Object.defineProperty(window, 'visualViewport', originalVisualViewport);
  else delete (window as unknown as Record<string, unknown>).visualViewport;
  if (originalInnerHeight) Object.defineProperty(window, 'innerHeight', originalInnerHeight);
  else delete (window as unknown as Record<string, unknown>).innerHeight;
  window.confirm = originalConfirm;
  vi.useRealTimers();
  vi.restoreAllMocks();
});

describe('startRemoteClient', () => {
  test('removes the hash before any network request', () => {
    const token = 'Q'.repeat(43);
    const { root, calls, historyCalls, fetchCalls } = setup({ token });
    expect(calls.slice(0, 2)).toEqual(['replaceState', 'fetch']);
    expect(historyCalls[0]).toEqual([null, '', '/']);
    expect(fetchCalls).toHaveLength(1);
    expect(fetchCalls[0].url).toBe('/pair');
    expect(fetchCalls[0].init?.method).toBe('POST');
    expect(fetchCalls[0].init?.credentials).toBe('same-origin');
    expect((fetchCalls[0].init?.headers as Record<string, string>)['Content-Type']).toBe('application/json');
    expect(JSON.parse(fetchCalls[0].init?.body as string)).toEqual({ token });
    expect(root.textContent).toContain('Pairing');
  });

  test('sends hello with the ticket once the socket opens', async () => {
    const { root } = setup();
    await flush();
    expect(FakeSocket.instances).toHaveLength(1);
    const socket = FakeSocket.instances[0];
    expect(socket.url).toBe('wss://phone.trycloudflare.com/ws');
    expect(root.textContent).toContain('Confirm on your Mac: 123456');

    socket.open();
    socket.open();
    const hello = socket.sent.map((data) => JSON.parse(data)).filter((message) => message.t === 'hello');
    expect(hello).toEqual([{ t: 'hello', ticket: 't'.repeat(43) }]);

    socket.message({ t: 'pending', code: '654321' });
    expect(root.textContent).toContain('Confirm on your Mac: 654321');
  });

  test('renders a screen and acks its sequence', async () => {
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    socket.message(screenMessage());

    expect(socket.sent.map((data) => JSON.parse(data))).toContainEqual({ t: 'ack', seq: 7 });
    expect(root.dataset.state).toBe('live');
    const canvas = root.querySelector('canvas');
    expect(canvas).not.toBeNull();
    expect(canvas!.width).toBeGreaterThan(0);
    expect(canvas!.style.width).toMatch(/^\d+px$/);
    expect(canvas!.style.height).toMatch(/^\d+px$/);
  });

  test('sends resync for a delta against an unknown base without acking it', async () => {
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    socket.message(screenMessage({ base: 0 }));
    expect(socket.sent.map((data) => JSON.parse(data))).toContainEqual({ t: 'ack', seq: 7 });

    const before = socket.sent.length;
    socket.message(screenMessage({
      seq: 8,
      base: 6,
      changed: [0],
      lines: ['ab'],
      cells: [[0, 0, 'Z', 0xffffff, 0x000000, 0]],
    }));
    expect(socket.sent.slice(before).map((data) => JSON.parse(data))).toEqual([{ t: 'resync' }]);
    expect(root.dataset.state).toBe('live');
  });

  test('applies and acks a delta against the current sequence', async () => {
    setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    socket.message(screenMessage({ base: 0 }));
    socket.message(screenMessage({
      seq: 8,
      base: 7,
      changed: [0],
      lines: ['ab'],
      cells: [[0, 0, 'Z', 0xffffff, 0x000000, 0]],
    }));
    const messages = socket.sent.map((data) => JSON.parse(data));
    expect(messages).toContainEqual({ t: 'ack', seq: 8 });
    expect(messages).not.toContainEqual({ t: 'resync' });
  });

  test('ignores malformed and invalid messages', async () => {
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    const before = socket.sent.length;
    socket.message('{not json');
    socket.message({ t: 'screen', seq: 1, cols: 1, rows: 1 });
    socket.message({ ...screenMessage(), cells: [[0, 0, 'A', 0x1000000, 0, 0]] });
    socket.message({ t: 'end', reason: 'bogus' });
    socket.message({ t: 'unknown' });
    expect(socket.sent).toHaveLength(before);
    expect(root.dataset.state).toBe('pending');
  });

  test('shows ended with the reason, stops input and never reconnects', async () => {
    const { root, fetchCalls } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    socket.message({ t: 'end', reason: 'stopped' });
    expect(root.textContent).toContain('Session ended');
    expect(root.textContent).toContain('stopped');
    expect(root.dataset.state).toBe('ended');
    expect(socket.closed).toBe(true);

    const sentAfterEnd = socket.sent.length;
    socket.closeFromServer();
    socket.message(screenMessage());
    socket.message({ t: 'pending', code: '999999' });
    await flush();
    expect(FakeSocket.instances).toHaveLength(1);
    expect(fetchCalls).toHaveLength(1);
    expect(socket.sent).toHaveLength(sentAfterEnd);
    expect(root.textContent).toContain('Session ended');
  });

  test('an unexpected close ends the session without reconnecting', async () => {
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    socket.closeFromServer();
    expect(root.textContent).toContain('Session ended');
    expect(root.textContent).toContain('closed');
    expect(root.dataset.state).toBe('ended');
    await flush();
    expect(FakeSocket.instances).toHaveLength(1);
  });

  test('sends pings every 20 s and stops them after end', async () => {
    vi.useFakeTimers();
    const { handle } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    const countPings = () => socket.sent.map((data) => JSON.parse(data)).filter((message) => message.t === 'ping').length;
    expect(countPings()).toBe(0);
    await vi.advanceTimersByTimeAsync(20000);
    expect(countPings()).toBe(1);
    socket.message({ t: 'end', reason: 'closed' });
    await vi.advanceTimersByTimeAsync(60000);
    expect(countPings()).toBe(1);
    handle.dispose();
  });

  test('shows notices briefly', async () => {
    vi.useFakeTimers();
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    socket.message({ t: 'notice', text: 'An agent controls this terminal; input was not sent.' });
    expect(root.textContent).toContain('input was not sent');
    await vi.advanceTimersByTimeAsync(5000);
    expect(root.textContent).not.toContain('input was not sent');
  });

  test('shows pairing errors', async () => {
    const { root } = setup({ ok: false, status: 401, body: { error: 'invalid or expired' } });
    await flush();
    expect(root.dataset.state).toBe('error');
    expect(root.textContent).toContain('invalid or expired');
    expect(FakeSocket.instances).toHaveLength(0);
  });

  test('reports a missing token without fetching', () => {
    const { root, calls } = setup({ token: '' });
    expect(calls).toEqual(['replaceState']);
    expect(root.dataset.state).toBe('error');
    expect(FakeSocket.instances).toHaveLength(0);
  });

  test('key bar, sticky Ctrl and soft keyboard input send input messages', async () => {
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    const messages = () => socket.sent.map((data) => JSON.parse(data));
    const button = (label: string): HTMLButtonElement => {
      const found = Array.from(root.querySelectorAll('button')).find((item) => item.textContent === label);
      if (!found) throw new Error(`missing button ${label}`);
      return found;
    };
    const canvas = root.querySelector('canvas')!;
    const textarea = root.querySelector('textarea')!;
    canvas.click();
    expect(document.activeElement).toBe(textarea);

    button('Esc').click();
    expect(messages()).toContainEqual({ t: 'input', data: '\x1b' });
    button('Tab').click();
    expect(messages()).toContainEqual({ t: 'input', data: '\t' });
    button('↑').click();
    expect(messages()).toContainEqual({ t: 'input', data: '\x1b[A' });
    button('↓').click();
    expect(messages()).toContainEqual({ t: 'input', data: '\x1b[B' });
    button('→').click();
    expect(messages()).toContainEqual({ t: 'input', data: '\x1b[C' });
    button('←').click();
    expect(messages()).toContainEqual({ t: 'input', data: '\x1b[D' });
    button('^C').click();
    expect(messages()).toContainEqual({ t: 'input', data: '\x03' });

    const fireBeforeInput = (inputType: string, data: string | null): void => {
      const event = new Event('beforeinput');
      Object.defineProperty(event, 'inputType', { value: inputType });
      Object.defineProperty(event, 'data', { value: data });
      textarea.dispatchEvent(event);
    };
    fireBeforeInput('insertText', 'l');
    expect(messages()).toContainEqual({ t: 'input', data: 'l' });
    fireBeforeInput('insertLineBreak', null);
    expect(messages()).toContainEqual({ t: 'input', data: '\r' });
    fireBeforeInput('deleteContentBackward', null);
    expect(messages()).toContainEqual({ t: 'input', data: '\x7f' });

    button('Ctrl').click();
    expect(button('Ctrl').getAttribute('aria-pressed')).toBe('true');
    fireBeforeInput('insertText', 'c');
    expect(messages()).toContainEqual({ t: 'input', data: '\x03' });
    expect(button('Ctrl').getAttribute('aria-pressed')).toBe('false');
    fireBeforeInput('insertText', 'x');
    expect(messages()).toContainEqual({ t: 'input', data: 'x' });

    const sentBeforeOversize = socket.sent.length;
    fireBeforeInput('insertText', 'x'.repeat(5000));
    expect(socket.sent).toHaveLength(sentBeforeOversize);
  });

  test('a single mapped character committed by an IME consumes sticky Ctrl once', async () => {
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    const textarea = root.querySelector('textarea')!;
    const inputs = () => socket.sent.map((data) => JSON.parse(data)).filter((message) => message.t === 'input');
    const ctrl = Array.from(root.querySelectorAll('button')).find((item) => item.textContent === 'Ctrl');
    if (!ctrl) throw new Error('missing Ctrl button');
    ctrl.click();

    textarea.dispatchEvent(new Event('compositionstart'));
    const composingInput = new Event('beforeinput', { cancelable: true });
    Object.defineProperty(composingInput, 'inputType', { value: 'insertCompositionText' });
    Object.defineProperty(composingInput, 'data', { value: 'c' });
    textarea.dispatchEvent(composingInput);
    expect(composingInput.defaultPrevented).toBe(false);
    expect(inputs()).toHaveLength(0);

    const commit = new Event('compositionend');
    Object.defineProperty(commit, 'data', { value: 'c' });
    textarea.dispatchEvent(commit);

    expect(inputs()).toEqual([{ t: 'input', data: '\x03' }]);
    expect(ctrl.getAttribute('aria-pressed')).toBe('false');
    expect(textarea.value).toBe('');
  });

  test('a multi-character IME commit sends the original text', async () => {
    const { root, socket } = await goLive();
    const textarea = root.querySelector('textarea')!;
    const ctrl = root.querySelector<HTMLButtonElement>('[data-key="ctrl"]')!;
    ctrl.click();
    textarea.dispatchEvent(new Event('compositionstart'));
    const commit = new Event('compositionend');
    Object.defineProperty(commit, 'data', { value: '中文' });
    textarea.dispatchEvent(commit);

    expect(parsedMessages(socket).filter((message) => message.t === 'input')).toEqual([
      { t: 'input', data: '中文' },
    ]);
    expect(ctrl.getAttribute('aria-pressed')).toBe('false');
  });

  test('a key-bar action consumes sticky Ctrl without changing the shortcut bytes', async () => {
    const { root, socket } = await goLive();
    const ctrl = root.querySelector<HTMLButtonElement>('[data-key="ctrl"]')!;
    ctrl.click();
    root.querySelector<HTMLButtonElement>('[data-key="up"]')!.click();

    expect(parsedMessages(socket).filter((message) => message.t === 'input')).toEqual([
      { t: 'input', data: '\x1b[A' },
    ]);
    expect(ctrl.getAttribute('aria-pressed')).toBe('false');
  });

  test('cancelled IME composition sends nothing', async () => {
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    const textarea = root.querySelector('textarea')!;
    textarea.value = 'draft';
    textarea.dispatchEvent(new Event('compositionstart'));
    const cancel = new Event('compositionend');
    Object.defineProperty(cancel, 'data', { value: '' });
    textarea.dispatchEvent(cancel);
    expect(socket.sent.map((data) => JSON.parse(data)).filter((message) => message.t === 'input')).toEqual([]);
    expect(textarea.value).toBe('');
  });

  test('top bar is hidden before live, shows the title and disables Fit at zoom 1', async () => {
    const { root } = setup();
    await flush();
    const topbar = root.querySelector<HTMLElement>('.remote-topbar')!;
    expect(topbar.hidden).toBe(true);
    const socket = FakeSocket.instances[0];
    socket.open();
    socket.message(screenMessage({ title: 'my shell' }));
    expect(topbar.hidden).toBe(false);
    expect(root.querySelector('.remote-title')!.textContent).toBe('my shell');
    for (const name of ['fit', 'paste', 'history']) {
      expect(actionButton(root, name).type).toBe('button');
    }
    const fit = actionButton(root, 'fit');
    expect(fit.disabled).toBe(true);
    fit.click();
    expect(fit.disabled).toBe(true);
  });

  test('pinch focal point subtracts stage padding before compensating scroll', async () => {
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    const stage = root.querySelector<HTMLElement>('.remote-stage')!;
    setStageSize(stage, 1000);
    stage.style.paddingLeft = '12px';
    stage.style.paddingTop = '56px';
    socket.message(screenMessage());
    stage.scrollLeft = 0;
    stage.scrollTop = 0;
    stage.dispatchEvent(touchEvent('touchstart', [[50, 100], [150, 100]]));
    const move = touchEvent('touchmove', [[0, 100], [200, 100]]);
    stage.dispatchEvent(move);
    expect(move.defaultPrevented).toBe(true);
    await nextFrame();
    expect(stage.scrollLeft).toBe(88);
    expect(stage.scrollTop).toBe(44);
  });

  test('pinch past the font-size cap changes neither zoom nor scroll', async () => {
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    const stage = root.querySelector<HTMLElement>('.remote-stage')!;
    const canvas = root.querySelector<HTMLCanvasElement>('canvas')!;
    setStageSize(stage, 1000);
    socket.message(screenMessage());
    stage.scrollLeft = 0;
    stage.scrollTop = 0;
    stage.dispatchEvent(touchEvent('touchstart', [[50, 100], [150, 100]]));
    stage.dispatchEvent(touchEvent('touchmove', [[-100, 100], [300, 100]]));
    await nextFrame();
    expect(stage.scrollLeft).toBe(100);
    expect(stage.scrollTop).toBe(100);
    expect(canvas.style.height).toBe('96px');

    stage.dispatchEvent(touchEvent('touchmove', [[-300, 100], [500, 100]]));
    await nextFrame();
    expect(stage.scrollLeft).toBe(100);
    expect(stage.scrollTop).toBe(100);
    expect(canvas.style.height).toBe('96px');

    setStageSize(stage, 20);
    window.dispatchEvent(new Event('resize'));
    expect(canvas.style.height).toBe('22px');
  });

  test('recomputing the fit size reclamps an existing zoom', async () => {
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    const stage = root.querySelector<HTMLElement>('.remote-stage')!;
    const canvas = root.querySelector<HTMLCanvasElement>('canvas')!;
    setStageSize(stage, 20);
    socket.message(screenMessage());
    expect(canvas.style.height).toBe('14px');
    stage.dispatchEvent(touchEvent('touchstart', [[50, 100], [150, 100]]));
    stage.dispatchEvent(touchEvent('touchmove', [[-100, 100], [300, 100]]));
    await nextFrame();
    expect(canvas.style.height).toBe('40px');

    setStageSize(stage, 1000);
    window.dispatchEvent(new Event('resize'));
    expect(canvas.style.height).toBe('96px');

    setStageSize(stage, 20);
    window.dispatchEvent(new Event('resize'));
    expect(canvas.style.height).toBe('22px');
  });

  test('two-finger touchstart prevents browser pan while one finger does not', async () => {
    const { root } = await goLive();
    const stage = root.querySelector<HTMLElement>('.remote-stage')!;
    const one = touchEvent('touchstart', [[10, 10]]);
    stage.dispatchEvent(one);
    expect(one.defaultPrevented).toBe(false);
    const two = touchEvent('touchstart', [[10, 10], [20, 20]]);
    stage.dispatchEvent(two);
    expect(two.defaultPrevented).toBe(true);
  });

  test('Fit resets horizontal scroll and keeps the cursor row visible programmatically', async () => {
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    const stage = root.querySelector<HTMLElement>('.remote-stage')!;
    const canvas = root.querySelector<HTMLCanvasElement>('canvas')!;
    const topbar = root.querySelector<HTMLElement>('.remote-topbar')!;
    setStageSize(stage, 1000, 300);
    Object.defineProperty(stage, 'getBoundingClientRect', {
      configurable: true,
      value: () => ({ x: 0, y: 0, left: 0, top: 0, right: 1000, bottom: 300, width: 1000, height: 300, toJSON: () => ({}) }),
    });
    Object.defineProperty(topbar, 'getBoundingClientRect', {
      configurable: true,
      value: () => ({ x: 0, y: 0, left: 0, top: 0, right: 1000, bottom: 56, width: 1000, height: 56, toJSON: () => ({}) }),
    });
    Object.defineProperty(canvas, 'getBoundingClientRect', {
      configurable: true,
      value: () => {
        const top = 56 - stage.scrollTop;
        const left = -stage.scrollLeft;
        return { x: left, y: top, left, top, right: left + 32, bottom: top + 50, width: 32, height: 50, toJSON: () => ({}) };
      },
    });
    socket.message(screenMessage());
    stage.scrollLeft = 0;
    stage.scrollTop = 0;
    stage.dispatchEvent(touchEvent('touchstart', [[50, 100], [150, 100]]));
    stage.dispatchEvent(touchEvent('touchmove', [[-100, 100], [300, 100]]));
    await nextFrame();
    expect(stage.scrollTop).toBe(100);

    const nowSpy = vi.spyOn(Date, 'now');
    actionButton(root, 'fit').click();
    expect(stage.scrollLeft).toBe(0);
    expect(stage.scrollTop).toBe(25);
    const callsBefore = nowSpy.mock.calls.length;
    stage.dispatchEvent(new Event('scroll'));
    expect(nowSpy.mock.calls.length).toBe(callsBefore);
    nowSpy.mockRestore();
  });

  test('history button sends one request while outstanding and unlocks after the 5 s timeout', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const history = actionButton(root, 'history');
    const requests = () => parsedMessages(socket).filter((message) => message.t === 'history');
    history.click();
    expect(history.textContent).toBe('Loading…');
    expect(history.disabled).toBe(true);
    history.click();
    expect(requests()).toEqual([{ t: 'history', historyId: 1 }]);
    socket.message({ t: 'notice', text: 'An agent controls this terminal; input was not sent.' });
    history.click();
    expect(requests()).toHaveLength(1);
    await vi.advanceTimersByTimeAsync(4999);
    history.click();
    expect(requests()).toHaveLength(1);
    await vi.advanceTimersByTimeAsync(1);
    expect(history.textContent).toBe('History');
    expect(history.disabled).toBe(false);
    expect(root.querySelector('.remote-notice')?.textContent).toBe('Could not load history. Try again.');
    history.click();
    expect(requests()).toHaveLength(2);
  });

  test('a late history reply or notice leaves the retry available without displaying old text', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const history = actionButton(root, 'history');
    const overlay = root.querySelector<HTMLElement>('.remote-history')!;
    const pre = root.querySelector<HTMLElement>('.remote-history-text')!;
    const notice = root.querySelector<HTMLElement>('.remote-notice')!;

    socket.message({ t: 'history', text: 'unsolicited' });
    expect(overlay.hidden).toBe(true);
    expect(pre.textContent).toBe('');
    expect(history.disabled).toBe(false);
    history.click();
    await vi.advanceTimersByTimeAsync(5000);
    socket.message({ t: 'history', historyId: 1, text: 'late' });
    socket.message({ t: 'notice', historyId: 1, text: 'History is not available.' });
    expect(overlay.hidden).toBe(true);
    expect(pre.textContent).toBe('');
    expect(history.disabled).toBe(false);
    expect(notice.textContent).toBe('Could not load history. Try again.');

    history.click();
    expect(notice.hidden).toBe(true);
    expect(parsedMessages(socket).filter((m) => m.t === 'history')).toHaveLength(2);
    socket.message({ t: 'history', historyId: 2, text: 'requested' });
    expect(overlay.hidden).toBe(false);
    expect(pre.textContent).toBe('requested');
    socket.message({ t: 'history', historyId: 2, text: 'duplicate' });
    expect(pre.textContent).toBe('requested');
    actionButton(root, 'done').click();
    socket.message({ t: 'history', historyId: 2, text: 'extra' });
    expect(overlay.hidden).toBe(true);
    expect(pre.textContent).toBe('requested');
  });

  test('Done cancels a refresh without reopening History or reporting a stale timeout', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const history = actionButton(root, 'history');
    const overlay = root.querySelector<HTMLElement>('.remote-history')!;
    history.click();
    socket.message({ t: 'history', historyId: 1, text: 'shown' });
    await vi.advanceTimersByTimeAsync(2000);
    history.click();
    expect(history.textContent).toBe('Loading…');
    actionButton(root, 'done').click();
    expect(overlay.hidden).toBe(true);
    expect(history.textContent).toBe('History');
    expect(history.disabled).toBe(true);

    socket.message({ t: 'history', historyId: 2, text: 'late refresh' });
    socket.message({ t: 'notice', historyId: 2, text: 'History is not available.' });
    expect(overlay.hidden).toBe(true);
    expect(root.querySelector('.remote-history-text')?.textContent).toBe('shown');
    await vi.advanceTimersByTimeAsync(2000);
    expect(history.disabled).toBe(false);
    await vi.advanceTimersByTimeAsync(3000);
    expect(root.querySelector<HTMLElement>('.remote-notice')?.hidden).toBe(true);

    history.click();
    socket.message({ t: 'history', historyId: 2, text: 'cancelled refresh' });
    expect(overlay.hidden).toBe(true);
    expect(history.textContent).toBe('Loading…');
    socket.message({ t: 'history', historyId: 3, text: 'new' });
    expect(overlay.hidden).toBe(false);
    expect(root.querySelector('.remote-history-text')?.textContent).toBe('new');
  });

  test('a timed-out reply or notice cannot complete the next History request', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const history = actionButton(root, 'history');
    const overlay = root.querySelector<HTMLElement>('.remote-history')!;
    const notice = root.querySelector<HTMLElement>('.remote-notice')!;
    history.click();
    await vi.advanceTimersByTimeAsync(5000);
    history.click();
    socket.message({ t: 'history', historyId: 1, text: 'previous' });
    socket.message({ t: 'notice', historyId: 1, text: 'History is not available.' });
    socket.message({ t: 'history', text: 'untagged' });
    expect(overlay.hidden).toBe(true);
    expect(notice.hidden).toBe(true);
    expect(history.textContent).toBe('Loading…');
    expect(parsedMessages(socket).filter((m) => m.t === 'history')).toEqual([
      { t: 'history', historyId: 1 }, { t: 'history', historyId: 2 },
    ]);
    socket.message({ t: 'history', historyId: 2, text: 'fresh' });
    expect(overlay.hidden).toBe(false);
    expect(root.querySelector('.remote-history-text')?.textContent).toBe('fresh');
    await vi.advanceTimersByTimeAsync(5000);
    expect(history.disabled).toBe(false);
    expect(notice.hidden).toBe(true);
  });

  test('a stale History error cannot dismiss a refresh and only the matching error ends it', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const history = actionButton(root, 'history');
    const notice = root.querySelector<HTMLElement>('.remote-notice')!;
    history.click();
    await vi.advanceTimersByTimeAsync(5000);
    history.click();
    socket.message({ t: 'notice', historyId: 1, text: 'History is not available.' });
    expect(notice.hidden).toBe(true);
    expect(history.textContent).toBe('Loading…');
    socket.message({ t: 'notice', historyId: 2, text: 'Try again later.' });
    expect(notice.textContent).toBe('Try again later.');
    expect(history.textContent).toBe('History');
    expect(history.disabled).toBe(true);
    await vi.advanceTimersByTimeAsync(2000);
    history.click();
    expect(notice.hidden).toBe(true);
  });

  test('retrying history preserves an unrelated input notice', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const history = actionButton(root, 'history');
    history.click();
    await vi.advanceTimersByTimeAsync(5000);
    socket.message({ t: 'notice', text: 'Input was not sent.' });
    history.click();
    const notice = root.querySelector<HTMLElement>('.remote-notice')!;
    expect(notice.hidden).toBe(false);
    expect(notice.textContent).toBe('Input was not sent.');
    expect(history.textContent).toBe('Loading…');
  });

  test('history enforces a 2 s cooldown after a history notice or reply', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const history = actionButton(root, 'history');
    const requests = () => parsedMessages(socket).filter((message) => message.t === 'history');

    history.click();
    expect(requests()).toHaveLength(1);
    socket.message({ t: 'notice', historyId: 1, text: 'History is limited to one request every 2 seconds.' });
    expect(history.disabled).toBe(true);
    history.click();
    expect(requests()).toHaveLength(1);
    await vi.advanceTimersByTimeAsync(1999);
    expect(history.disabled).toBe(true);
    await vi.advanceTimersByTimeAsync(1);
    expect(history.disabled).toBe(false);
    const notice = root.querySelector<HTMLElement>('.remote-notice')!;
    expect(notice.hidden).toBe(false);
    history.click();
    expect(requests()).toHaveLength(2);
    expect(notice.hidden).toBe(true);

    socket.message({ t: 'history', historyId: 2, text: 'one' });
    expect(history.disabled).toBe(true);
    history.click();
    expect(requests()).toHaveLength(2);
    await vi.advanceTimersByTimeAsync(1999);
    expect(history.disabled).toBe(true);
    await vi.advanceTimersByTimeAsync(1);
    expect(history.disabled).toBe(false);
    history.click();
    expect(requests()).toHaveLength(3);
  });

  test('end clears the history cooldown timer', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const history = actionButton(root, 'history');
    history.click();
    socket.message({ t: 'history', historyId: 1, text: 'one' });
    expect(history.disabled).toBe(true);
    expect(vi.getTimerCount()).toBeGreaterThan(0);
    socket.message({ t: 'end', reason: 'stopped' });
    expect(history.disabled).toBe(false);
    expect(vi.getTimerCount()).toBe(0);
  });

  test('dispose clears the history cooldown timer', async () => {
    vi.useFakeTimers();
    const { root, socket, handle } = await goLive();
    const history = actionButton(root, 'history');
    history.click();
    socket.message({ t: 'history', historyId: 1, text: 'one' });
    expect(history.disabled).toBe(true);
    expect(vi.getTimerCount()).toBeGreaterThan(0);
    handle.dispose();
    expect(history.disabled).toBe(false);
    expect(vi.getTimerCount()).toBe(0);
  });

  test('a history reply starts the cooldown and unlocks the next request after 2 s', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const history = actionButton(root, 'history');
    history.click();
    socket.message({ t: 'history', historyId: 1, text: 'one' });
    history.click();
    expect(parsedMessages(socket).filter((message) => message.t === 'history')).toHaveLength(1);
    expect(history.disabled).toBe(true);
    await vi.advanceTimersByTimeAsync(2000);
    expect(history.disabled).toBe(false);
    history.click();
    expect(parsedMessages(socket).filter((message) => message.t === 'history')).toHaveLength(2);
  });

  test('history reply opens the overlay with literal text and Done/end close it', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    actionButton(root, 'history').click();
    const text = '<img src=x onerror=alert(1)>\nsecond line';
    socket.message({ t: 'history', historyId: 1, text });
    const overlay = root.querySelector<HTMLElement>('.remote-history')!;
    expect(overlay.hidden).toBe(false);
    expect(overlay.getAttribute('role')).toBe('dialog');
    expect(overlay.getAttribute('aria-label')).toBe('History');
    const pre = root.querySelector<HTMLElement>('.remote-history-text')!;
    expect(pre.textContent).toBe(text);
    expect(pre.children).toHaveLength(0);
    expect(pre.querySelector('img')).toBeNull();

    // Screen frames keep updating underneath while history stays open.
    socket.message(screenMessage({
      seq: 8,
      base: 7,
      changed: [0],
      lines: ['ab'],
      cells: [[0, 0, 'Z', 0xffffff, 0x000000, 0]],
    }));
    expect(parsedMessages(socket)).toContainEqual({ t: 'ack', seq: 8 });
    expect(overlay.hidden).toBe(false);

    actionButton(root, 'done').click();
    expect(overlay.hidden).toBe(true);

    await vi.advanceTimersByTimeAsync(2000);
    actionButton(root, 'history').click();
    socket.message({ t: 'history', historyId: 2, text: 'again' });
    expect(overlay.hidden).toBe(false);
    socket.message({ t: 'end', reason: 'stopped' });
    expect(overlay.hidden).toBe(true);
  });

  test('Copy All writes history text and shows Copied', async () => {
    const writeText = vi.fn(async () => {});
    setClipboard({ writeText });
    const { root, socket } = await goLive();
    actionButton(root, 'history').click();
    const text = 'history text\nsecond line';
    socket.message({ t: 'history', historyId: 1, text });
    actionButton(root, 'copy-all').click();
    await flush();
    expect(writeText).toHaveBeenCalledWith(text);
    expect(root.textContent).toContain('Copied');
  });

  test('Copy All falls back to a selection notice when writing fails or is unavailable', async () => {
    const writeText = vi.fn(async () => { throw new Error('denied'); });
    setClipboard({ writeText });
    const { root, socket } = await goLive();
    actionButton(root, 'history').click();
    socket.message({ t: 'history', historyId: 1, text: 'abc' });
    actionButton(root, 'copy-all').click();
    await flush();
    expect(root.textContent).toContain('Select text and choose Copy');

    setClipboard(undefined);
    actionButton(root, 'copy-all').click();
    await flush();
    expect(writeText).toHaveBeenCalledTimes(1);
    expect(root.textContent).toContain('Select text and choose Copy');
  });

  test('Copy All shows no notice if the session ends while writing', async () => {
    let resolveWrite: () => void = () => {};
    const writeText = vi.fn(() => new Promise<void>((resolve) => { resolveWrite = resolve; }));
    setClipboard({ writeText });
    const { root, socket } = await goLive();
    actionButton(root, 'history').click();
    socket.message({ t: 'history', historyId: 1, text: 'abc' });
    actionButton(root, 'copy-all').click();
    socket.message({ t: 'end', reason: 'stopped' });
    resolveWrite();
    await flush();
    const notice = root.querySelector<HTMLElement>('.remote-notice')!;
    expect(notice.hidden).toBe(true);
    expect(notice.textContent).toBe('');
  });

  test('Copy All shows no notice if the client is disposed while writing', async () => {
    let resolveWrite: () => void = () => {};
    const writeText = vi.fn(() => new Promise<void>((resolve) => { resolveWrite = resolve; }));
    setClipboard({ writeText });
    const { root, handle, socket } = await goLive();
    actionButton(root, 'history').click();
    socket.message({ t: 'history', historyId: 1, text: 'abc' });
    actionButton(root, 'copy-all').click();
    handle.dispose();
    resolveWrite();
    await flush();
    const notice = root.querySelector<HTMLElement>('.remote-notice')!;
    expect(notice.hidden).toBe(true);
    expect(notice.textContent).toBe('');
  });

  test('Copy All shows no fallback notice if writing rejects after the session ends', async () => {
    let rejectWrite: (error: Error) => void = () => {};
    const writeText = vi.fn(() => new Promise<void>((_resolve, reject) => { rejectWrite = reject; }));
    setClipboard({ writeText });
    const { root, socket } = await goLive();
    actionButton(root, 'history').click();
    socket.message({ t: 'history', historyId: 1, text: 'abc' });
    actionButton(root, 'copy-all').click();
    socket.message({ t: 'end', reason: 'stopped' });
    rejectWrite(new Error('denied'));
    await flush();
    const notice = root.querySelector<HTMLElement>('.remote-notice')!;
    expect(notice.hidden).toBe(true);
    expect(notice.textContent).toBe('');
  });

  test('paste button reads the clipboard and sends a paste frame', async () => {
    const readText = vi.fn(async () => 'ls -la');
    setClipboard({ readText });
    const { root, socket } = await goLive();
    actionButton(root, 'paste').click();
    await flush();
    expect(readText).toHaveBeenCalledTimes(1);
    expect(parsedMessages(socket)).toContainEqual({ t: 'paste', data: 'ls -la' });
  });

  test('multi-line paste asks for confirmation and sends only when accepted', async () => {
    const confirm = vi.fn(() => false);
    window.confirm = confirm as unknown as typeof window.confirm;
    const readText = vi.fn(async () => 'echo one\nrm -rf /');
    setClipboard({ readText });
    const { root, socket } = await goLive();
    actionButton(root, 'paste').click();
    await flush();
    expect(confirm).toHaveBeenCalledWith('Paste text with line breaks or control characters? It can run commands.');
    expect(parsedMessages(socket).some((message) => message.t === 'paste')).toBe(false);

    confirm.mockReturnValue(true);
    actionButton(root, 'paste').click();
    await flush();
    expect(parsedMessages(socket)).toContainEqual({ t: 'paste', data: 'echo one\nrm -rf /' });
  });

  test('paste strips NUL bytes and allows tabs without confirmation', async () => {
    const confirm = vi.fn(() => false);
    window.confirm = confirm as unknown as typeof window.confirm;
    const readText = vi.fn(async () => 'a\u0000b\tc');
    setClipboard({ readText });
    const { root, socket } = await goLive();
    actionButton(root, 'paste').click();
    await flush();
    expect(confirm).not.toHaveBeenCalled();
    expect(parsedMessages(socket)).toContainEqual({ t: 'paste', data: 'ab\tc' });
  });

  test('oversize paste shows a notice and sends nothing', async () => {
    const readText = vi.fn(async () => 'a'.repeat(16385));
    setClipboard({ readText });
    const { root, socket } = await goLive();
    actionButton(root, 'paste').click();
    await flush();
    expect(root.textContent).toContain('Paste is limited to 16 KB');
    expect(parsedMessages(socket).some((message) => message.t === 'paste')).toBe(false);
  });

  test('paste within 16 KB that encodes over the frame limit shows Paste is too large', async () => {
    window.confirm = vi.fn(() => true) as unknown as typeof window.confirm;
    const readText = vi.fn(async () => '\u0001'.repeat(16384));
    setClipboard({ readText });
    const { root, socket } = await goLive();
    actionButton(root, 'paste').click();
    await flush();
    expect(root.textContent).toContain('Paste is too large');
    expect(root.textContent).not.toContain('Paste is limited to 16 KB');
    expect(parsedMessages(socket).some((message) => message.t === 'paste')).toBe(false);
  });

  test('clipboard read times out after 10 s, opens the paste sheet and ignores the late result', async () => {
    vi.useFakeTimers();
    let resolveRead: (value: string) => void = () => {};
    const readText = vi.fn(() => new Promise<string>((resolve) => { resolveRead = resolve; }));
    setClipboard({ readText });
    const { root, socket } = await goLive();
    actionButton(root, 'paste').click();
    const sheet = root.querySelector<HTMLElement>('.remote-paste')!;
    expect(sheet.hidden).toBe(true);
    await vi.advanceTimersByTimeAsync(9999);
    expect(sheet.hidden).toBe(true);
    await vi.advanceTimersByTimeAsync(1);
    expect(sheet.hidden).toBe(false);
    resolveRead('too late');
    await flush();
    expect(parsedMessages(socket).some((message) => message.t === 'paste')).toBe(false);
  });

  test('a late clipboard result is ignored after the paste sheet opens', async () => {
    let resolveRead: (value: string) => void = () => {};
    const readText = vi.fn(() => new Promise<string>((resolve) => { resolveRead = resolve; }));
    setClipboard({ readText });
    const { root, socket } = await goLive();
    actionButton(root, 'paste').click();
    setClipboard(undefined);
    actionButton(root, 'paste').click();
    await flush();
    expect(root.querySelector<HTMLElement>('.remote-paste')!.hidden).toBe(false);
    resolveRead('stale');
    await flush();
    expect(parsedMessages(socket).some((message) => message.t === 'paste')).toBe(false);
  });

  test('a late clipboard result is ignored after the session ends', async () => {
    let resolveRead: (value: string) => void = () => {};
    setClipboard({ readText: vi.fn(() => new Promise<string>((resolve) => { resolveRead = resolve; })) });
    const { root, socket } = await goLive();
    actionButton(root, 'paste').click();
    socket.message({ t: 'end', reason: 'stopped' });
    resolveRead('late after end');
    await flush();
    expect(parsedMessages(socket).some((message) => message.t === 'paste')).toBe(false);
  });

  test('a late clipboard result is ignored after the client is disposed', async () => {
    let resolveRead: (value: string) => void = () => {};
    setClipboard({ readText: vi.fn(() => new Promise<string>((resolve) => { resolveRead = resolve; })) });
    const { root, handle, socket } = await goLive();
    actionButton(root, 'paste').click();
    handle.dispose();
    resolveRead('late after dispose');
    await flush();
    expect(parsedMessages(socket).some((message) => message.t === 'paste')).toBe(false);
  });

  test('missing clipboard API opens the paste sheet, Send sends and Cancel closes', async () => {
    setClipboard(undefined);
    const { root, socket } = await goLive();
    actionButton(root, 'paste').click();
    await flush();
    const sheet = root.querySelector<HTMLElement>('.remote-paste')!;
    expect(sheet.hidden).toBe(false);
    expect(sheet.getAttribute('role')).toBe('dialog');
    expect(sheet.getAttribute('aria-label')).toBe('Paste');
    expect(root.textContent).toContain('Long-press and choose Paste, then Send.');
    const area = root.querySelector<HTMLTextAreaElement>('.remote-paste-text')!;
    area.value = 'pwd';
    actionButton(root, 'send-paste').click();
    expect(sheet.hidden).toBe(true);
    expect(parsedMessages(socket)).toContainEqual({ t: 'paste', data: 'pwd' });

    actionButton(root, 'paste').click();
    await flush();
    expect(sheet.hidden).toBe(false);
    area.value = 'discarded';
    actionButton(root, 'cancel-paste').click();
    expect(sheet.hidden).toBe(true);
    expect(parsedMessages(socket).some((message) => message.t === 'paste' && message.data === 'discarded')).toBe(false);
  });

  test('cancelling the paste confirm keeps the sheet open with its text', async () => {
    setClipboard(undefined);
    const confirm = vi.fn(() => false);
    window.confirm = confirm as unknown as typeof window.confirm;
    const { root, socket } = await goLive();
    actionButton(root, 'paste').click();
    await flush();
    const sheet = root.querySelector<HTMLElement>('.remote-paste')!;
    const area = root.querySelector<HTMLTextAreaElement>('.remote-paste-text')!;
    area.value = 'echo one\necho two';
    actionButton(root, 'send-paste').click();
    expect(confirm).toHaveBeenCalledTimes(1);
    expect(sheet.hidden).toBe(false);
    expect(area.value).toBe('echo one\necho two');
    expect(parsedMessages(socket).some((message) => message.t === 'paste')).toBe(false);

    confirm.mockReturnValue(true);
    actionButton(root, 'send-paste').click();
    expect(confirm).toHaveBeenCalledTimes(2);
    expect(sheet.hidden).toBe(true);
    expect(area.value).toBe('');
    expect(parsedMessages(socket)).toContainEqual({ t: 'paste', data: 'echo one\necho two' });
  });

  test('top-bar Paste does nothing while the paste sheet is open', async () => {
    setClipboard(undefined);
    const { root, socket } = await goLive();
    const paste = actionButton(root, 'paste');
    paste.click();
    await flush();
    const sheet = root.querySelector<HTMLElement>('.remote-paste')!;
    const area = root.querySelector<HTMLTextAreaElement>('.remote-paste-text')!;
    area.value = 'keep me';
    const readText = vi.fn(async () => 'replacement');
    setClipboard({ readText });
    paste.click();
    await flush();
    expect(paste.disabled).toBe(true);
    expect(sheet.hidden).toBe(false);
    expect(area.value).toBe('keep me');
    expect(readText).not.toHaveBeenCalled();
    expect(parsedMessages(socket).some((message) => message.t === 'paste')).toBe(false);
  });

  test('a rejected clipboard read opens the paste sheet', async () => {
    const readText = vi.fn(async () => { throw new Error('denied'); });
    setClipboard({ readText });
    const { root } = await goLive();
    actionButton(root, 'paste').click();
    await flush();
    expect(root.querySelector<HTMLElement>('.remote-paste')!.hidden).toBe(false);
  });

  test('pasting into the terminal textarea sends a paste frame and no raw input', async () => {
    const { root, socket } = await goLive();
    const textarea = root.querySelector<HTMLTextAreaElement>('.remote-input')!;
    const event = new Event('paste', { cancelable: true });
    Object.defineProperty(event, 'clipboardData', {
      value: { getData: (type: string) => (type === 'text/plain' ? 'echo hi' : '') },
    });
    textarea.dispatchEvent(event);
    expect(event.defaultPrevented).toBe(true);
    const sent = parsedMessages(socket);
    expect(sent).toContainEqual({ t: 'paste', data: 'echo hi' });
    expect(sent.filter((message) => message.t === 'input')).toEqual([]);
  });

  test('an empty paste event leaves insertFromPaste to handle the text once', async () => {
    const { root, socket } = await goLive();
    const textarea = root.querySelector<HTMLTextAreaElement>('.remote-input')!;
    const paste = new Event('paste', { cancelable: true });
    Object.defineProperty(paste, 'clipboardData', {
      value: { getData: () => '' },
    });
    textarea.dispatchEvent(paste);
    expect(paste.defaultPrevented).toBe(false);

    const beforeInput = new Event('beforeinput', { cancelable: true });
    Object.defineProperty(beforeInput, 'inputType', { value: 'insertFromPaste' });
    Object.defineProperty(beforeInput, 'data', { value: 'echo hi' });
    textarea.dispatchEvent(beforeInput);
    expect(beforeInput.defaultPrevented).toBe(true);
    expect(parsedMessages(socket).filter((message) => message.t === 'paste')).toEqual([
      { t: 'paste', data: 'echo hi' },
    ]);
  });

  test('beforeinput insertFromPaste routes through paste without raw input', async () => {
    const { root, socket } = await goLive();
    const textarea = root.querySelector<HTMLTextAreaElement>('.remote-input')!;
    const event = new Event('beforeinput', { cancelable: true });
    Object.defineProperty(event, 'inputType', { value: 'insertFromPaste' });
    Object.defineProperty(event, 'data', { value: 'echo yo' });
    textarea.dispatchEvent(event);
    expect(event.defaultPrevented).toBe(true);
    const sent = parsedMessages(socket);
    expect(sent).toContainEqual({ t: 'paste', data: 'echo yo' });
    expect(sent.filter((message) => message.t === 'input')).toEqual([]);
  });

  test('ignores insertFromPaste right after a paste event in the same task', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const textarea = root.querySelector<HTMLTextAreaElement>('.remote-input')!;
    const paste = new Event('paste', { cancelable: true });
    Object.defineProperty(paste, 'clipboardData', {
      value: { getData: (type: string) => (type === 'text/plain' ? 'echo hi' : '') },
    });
    textarea.dispatchEvent(paste);
    const beforeInput = new Event('beforeinput', { cancelable: true });
    Object.defineProperty(beforeInput, 'inputType', { value: 'insertFromPaste' });
    Object.defineProperty(beforeInput, 'data', { value: 'echo hi' });
    textarea.dispatchEvent(beforeInput);
    expect(beforeInput.defaultPrevented).toBe(true);
    expect(parsedMessages(socket).filter((message) => message.t === 'paste')).toEqual([{ t: 'paste', data: 'echo hi' }]);

    await vi.advanceTimersByTimeAsync(0);
    const later = new Event('beforeinput', { cancelable: true });
    Object.defineProperty(later, 'inputType', { value: 'insertFromPaste' });
    Object.defineProperty(later, 'data', { value: 'echo yo' });
    textarea.dispatchEvent(later);
    expect(parsedMessages(socket).filter((message) => message.t === 'paste')).toEqual([
      { t: 'paste', data: 'echo hi' },
      { t: 'paste', data: 'echo yo' },
    ]);
  });

  test('tracks the keyboard inset from visualViewport events and removes listeners on dispose', async () => {
    class FakeVisualViewport extends EventTarget {
      height = 700;
      offsetTop = 0;
    }
    const vv = new FakeVisualViewport();
    Object.defineProperty(window, 'visualViewport', { configurable: true, value: vv });
    Object.defineProperty(window, 'innerHeight', { configurable: true, value: 800 });
    const { root, handle } = await goLive();
    expect(root.style.getPropertyValue('--keyboard-inset')).toBe('100px');

    vv.height = 400;
    vv.offsetTop = 50;
    vv.dispatchEvent(new Event('resize'));
    expect(root.style.getPropertyValue('--keyboard-inset')).toBe('350px');

    vv.height = 700;
    vv.offsetTop = 200;
    vv.dispatchEvent(new Event('scroll'));
    expect(root.style.getPropertyValue('--keyboard-inset')).toBe('0px');

    vv.height = 400;
    vv.offsetTop = 50;
    vv.dispatchEvent(new Event('resize'));
    expect(root.style.getPropertyValue('--keyboard-inset')).toBe('350px');

    handle.dispose();
    vv.height = 100;
    vv.offsetTop = 0;
    vv.dispatchEvent(new Event('resize'));
    expect(root.style.getPropertyValue('--keyboard-inset')).toBe('350px');
  });

  test('opening the phone keyboard and receiving output keep the focused cursor visible at Fit', async () => {
    const viewport = Object.assign(new EventTarget(), { height: 800, offsetTop: 0 });
    Object.defineProperty(window, 'visualViewport', { configurable: true, value: viewport });
    Object.defineProperty(window, 'innerHeight', { configurable: true, value: 800 });
    const { root, socket } = await goLive();
    const stage = root.querySelector<HTMLElement>('.remote-stage')!;
    const canvas = root.querySelector('canvas')!;
    vi.spyOn(canvas, 'getBoundingClientRect').mockImplementation(() => new DOMRect(0, -stage.scrollTop));
    setStageSize(stage, 1000, 55);
    window.dispatchEvent(new Event('resize'));
    const input = root.querySelector('textarea')!;
    input.focus();
    expect(document.activeElement).toBe(input);
    socket.message(screenMessage({ seq: 8, rows: 5, lines: [], cursor: { row: 2, col: 2, visible: true } }));
    expect(parsedMessages(socket)).toContainEqual({ t: 'ack', seq: 8 });
    expect(stage.scrollTop).toBe(0);

    viewport.height = 400;
    viewport.dispatchEvent(new Event('resize'));
    const firstScroll = stage.scrollTop;
    expect(firstScroll).toBeGreaterThan(0);
    expect(actionButton(root, 'fit').disabled).toBe(true);

    socket.message(screenMessage({ seq: 9, rows: 5, lines: [], cursor: { row: 4, col: 2, visible: true } }));
    expect(stage.scrollTop).toBeGreaterThan(firstScroll);
  });

  test('Fit reveals the cursor when terminal focus arrives after the keyboard resize', async () => {
    const viewport = Object.assign(new EventTarget(), { height: 800, offsetTop: 0 });
    Object.defineProperty(window, 'visualViewport', { configurable: true, value: viewport });
    Object.defineProperty(window, 'innerHeight', { configurable: true, value: 800 });
    const { root, socket } = await goLive();
    const stage = root.querySelector<HTMLElement>('.remote-stage')!;
    setStageSize(stage, 1000, 55);
    window.dispatchEvent(new Event('resize'));
    socket.message(screenMessage({ seq: 8, rows: 5, lines: [], cursor: { row: 4, col: 2, visible: true } }));

    viewport.height = 400;
    viewport.dispatchEvent(new Event('resize'));
    expect(stage.scrollTop).toBe(0);
    root.querySelector('textarea')!.focus();
    expect(stage.scrollTop).toBeGreaterThan(0);
  });

  test('end closes and clears the history overlay and paste sheet', async () => {
    setClipboard(undefined);
    const { root, socket } = await goLive();
    const overlay = root.querySelector<HTMLElement>('.remote-history')!;
    const pre = root.querySelector<HTMLElement>('.remote-history-text')!;
    const sheet = root.querySelector<HTMLElement>('.remote-paste')!;
    const area = root.querySelector<HTMLTextAreaElement>('.remote-paste-text')!;
    actionButton(root, 'history').click();
    socket.message({ t: 'history', historyId: 1, text: 'history text' });
    expect(overlay.hidden).toBe(false);
    actionButton(root, 'paste').click();
    await flush();
    expect(sheet.hidden).toBe(false);
    area.value = 'draft';
    socket.message({ t: 'end', reason: 'stopped' });
    expect(overlay.hidden).toBe(true);
    expect(pre.textContent).toBe('');
    expect(sheet.hidden).toBe(true);
    expect(area.value).toBe('');
  });

  test('a socket error closes and clears the history overlay and paste sheet', async () => {
    setClipboard(undefined);
    const { root, socket } = await goLive();
    const overlay = root.querySelector<HTMLElement>('.remote-history')!;
    const pre = root.querySelector<HTMLElement>('.remote-history-text')!;
    const sheet = root.querySelector<HTMLElement>('.remote-paste')!;
    actionButton(root, 'history').click();
    socket.message({ t: 'history', historyId: 1, text: 'history text' });
    actionButton(root, 'paste').click();
    await flush();
    socket.onerror?.();
    expect(root.dataset.state).toBe('error');
    expect(overlay.hidden).toBe(true);
    expect(pre.textContent).toBe('');
    expect(sheet.hidden).toBe(true);
  });

  test('dispose closes and clears the history overlay and paste sheet', async () => {
    setClipboard(undefined);
    const { root, socket, handle } = await goLive();
    const overlay = root.querySelector<HTMLElement>('.remote-history')!;
    const pre = root.querySelector<HTMLElement>('.remote-history-text')!;
    const sheet = root.querySelector<HTMLElement>('.remote-paste')!;
    const area = root.querySelector<HTMLTextAreaElement>('.remote-paste-text')!;
    actionButton(root, 'history').click();
    socket.message({ t: 'history', historyId: 1, text: 'history text' });
    actionButton(root, 'paste').click();
    await flush();
    area.value = 'draft';
    handle.dispose();
    expect(overlay.hidden).toBe(true);
    expect(pre.textContent).toBe('');
    expect(sheet.hidden).toBe(true);
    expect(area.value).toBe('');
  });
});
