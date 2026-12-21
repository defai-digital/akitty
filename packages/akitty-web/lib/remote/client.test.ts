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

const flush = async (): Promise<void> => {
  for (let i = 0; i < 12; i++) await Promise.resolve();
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

afterEach(() => {
  for (const handle of handles.splice(0)) handle.dispose();
  FakeSocket.instances = [];
  document.body.innerHTML = '';
  vi.useRealTimers();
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
    expect(canvas!.style.width).toBe('100%');
    expect(canvas!.style.height).toBe('auto');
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

  test('IME composition commits once without sticky Ctrl', async () => {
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

    expect(inputs()).toEqual([{ t: 'input', data: 'c' }]);
    expect(textarea.value).toBe('');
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
});
