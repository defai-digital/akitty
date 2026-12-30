import { createCipheriv, createDecipheriv, hkdfSync } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { afterEach, describe, expect, test, vi } from 'vitest';
import type { ChannelFactory } from './secure-channel';
import { startRemoteClient } from './client';
import type { RemoteClientHandle, RemoteStorage } from './client';

const remoteHtml = readFileSync(
  resolve(process.cwd(), '../../macos/Sources/AkittyKit/Resources/remote/index.html'),
  'utf8'
);

class FakeSocket {
  static instances: FakeSocket[] = [];
  url: string;
  binaryType: BinaryType = 'blob';
  sent: string[] = [];
  readyState = 0;
  closed = false;
  onopen: (() => void) | null = null;
  onmessage: ((event: { data?: unknown }) => void) | null = null;
  onclose: ((event?: unknown) => void) | null = null;
  onerror: (() => void) | null = null;

  constructor(url: string) {
    this.url = url;
    FakeSocket.instances.push(this);
  }

  send(data: string | ArrayBuffer): void {
    this.sent.push(data as string);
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

  closeFromServer(event?: unknown): void {
    this.readyState = 3;
    this.onclose?.(event);
  }
}

interface FakeStorage extends RemoteStorage {
  data: Map<string, string>;
}

const memoryStorage = (initial: Record<string, string> = {}): FakeStorage => {
  const data = new Map<string, string>(Object.entries(initial));
  return {
    data,
    getItem: (key) => data.get(key) ?? null,
    setItem: (key, value) => { data.set(key, value); },
    removeItem: (key) => { data.delete(key); },
  };
};

const throwingStorage = (): FakeStorage => ({
  data: new Map(),
  getItem: () => { throw new Error('storage blocked'); },
  setItem: () => { throw new Error('storage blocked'); },
  removeItem: () => { throw new Error('storage blocked'); },
});

const SECRET = 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8';
const PAIR_TOKEN = 'Q0NQ_LZ_-j6VaZDI0JTzko5hNv258apEYJ_pDYIPnV0';
const plaintext: ChannelFactory = {
  pairToken: async () => PAIR_TOKEN,
  connect: (_, events) => ({
    open: events.ready,
    send: events.write,
    receive(frame) {
      if (typeof frame !== 'string') return;
      let message: unknown;
      try { message = JSON.parse(frame); } catch { return; }
      events.message(message, Date.now());
    },
    finish(callback) { callback(); },
  }),
};

interface SetupOptions {
  encrypted?: boolean;
  token?: string;
  noHash?: boolean;
  resumeToken?: string;
  storage?: FakeStorage;
  storageThrows?: boolean;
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
  const storage: FakeStorage = options.storage
    ?? (options.storageThrows
      ? throwingStorage()
      : memoryStorage(options.resumeToken ? { 'akitty-remote-resume': options.resumeToken, 'akitty-remote-secret': SECRET } : {}));
  const location = {
    hash: options.noHash ? '' : `#${options.token ?? SECRET}`,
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
  const handle = startRemoteClient(root, {
    location, history, fetch, WebSocket: FakeSocket as never, storage,
    channel: options.encrypted ? undefined : plaintext,
  });
  handles.push(handle);
  return { root, calls, historyCalls, fetchCalls, handle, location, storage };
};

const screenMessage = (overrides: Record<string, unknown> = {}) => ({
  t: 'screen',
  pane: '1',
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

const panesMessage = (overrides: Record<string, unknown> = {}) => ({
  t: 'panes',
  active: '1',
  items: [{ id: '1', title: 'shell', agent: false, exited: false }],
  ...overrides,
});

const actionButton = (root: HTMLElement, action: string): HTMLButtonElement => {
  const found = root.querySelector<HTMLButtonElement>(`[data-action="${action}"]`);
  if (!found) throw new Error(`missing action ${action}`);
  return found;
};

const keyButton = (root: HTMLElement, key: string): HTMLButtonElement => {
  const found = root.querySelector<HTMLButtonElement>(`.remote-keybar [data-key="${key}"]`);
  if (!found) throw new Error(`missing key ${key}`);
  return found;
};

const pointerEvent = (type: string, clientX: number, clientY: number, pointerId = 1): Event => {
  const event = new Event(type, { bubbles: true, cancelable: true });
  Object.defineProperty(event, 'clientX', { value: clientX });
  Object.defineProperty(event, 'clientY', { value: clientY });
  Object.defineProperty(event, 'pointerId', { value: pointerId });
  Object.defineProperty(event, 'button', { value: 0 });
  return event;
};

const touchSwipeEvent = (type: string, points: Array<[number, number]>): Event => {
  const touches = points.map(([clientX, clientY]) => ({ clientX, clientY }));
  const event = new Event(type, { bubbles: true, cancelable: true });
  Object.defineProperty(event, 'touches', { value: type === 'touchend' ? [] : touches });
  Object.defineProperty(event, 'changedTouches', { value: type === 'touchend' ? touches : [] });
  return event;
};

const fireBeforeInput = (textarea: HTMLTextAreaElement, inputType: string, data: string | null): void => {
  const event = new Event('beforeinput');
  Object.defineProperty(event, 'inputType', { value: inputType });
  Object.defineProperty(event, 'data', { value: data });
  textarea.dispatchEvent(event);
};

const fireCompositionEnd = (textarea: HTMLTextAreaElement, data: string): void => {
  const event = new Event('compositionend');
  Object.defineProperty(event, 'data', { value: data });
  textarea.dispatchEvent(event);
};

const parsedMessages = (socket: FakeSocket) => socket.sent.map((data) => JSON.parse(data));

const openPaneSheet = (root: HTMLElement, socket: FakeSocket): HTMLElement => {
  socket.message(panesMessage({
    items: [
      { id: '1', title: 'shell', agent: false, exited: false },
      { id: '2', title: 'build', agent: false, exited: false },
    ],
  }));
  root.querySelector<HTMLButtonElement>('.remote-title')!.click();
  const sheet = root.querySelector<HTMLElement>('.remote-panes')!;
  expect(sheet.hidden).toBe(false);
  return sheet;
};

const RESUME_TOKEN = 'r'.repeat(43);

const goLive = async (options: SetupOptions = {}) => {
  const instance = setup(options);
  await flush();
  const socket = FakeSocket.instances[0];
  socket.open();
  socket.message(panesMessage());
  socket.message(screenMessage());
  socket.message({ t: 'resume', token: RESUME_TOKEN });
  return { ...instance, socket };
};

const installScreenLock = () => {
  vi.useFakeTimers();
  const visibility = vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('visible');
  const sentinel = () => Object.assign(new EventTarget(), {
    released: false,
    release: vi.fn(async () => {}),
  });
  const request = vi.fn(async (_type: string) => sentinel());
  Object.defineProperty(navigator, 'wakeLock', { configurable: true, value: { request } });
  return { request, visibility, sentinel };
};
const originalWakeLock = Object.getOwnPropertyDescriptor(navigator, 'wakeLock');

/** Past the known end the page asks the Mac for 15 more seconds, then gives up. */
const expectLastTryThenEnd = async (root: HTMLElement): Promise<void> => {
  expect(root.dataset.state).toBe('reconnecting');
  await vi.advanceTimersByTimeAsync(14999);
  expect(root.dataset.state).toBe('reconnecting');
  await vi.advanceTimersByTimeAsync(1);
  expect(root.dataset.state).toBe('ended');
};

const wakeVisible = async (): Promise<void> => {
  document.dispatchEvent(new Event('visibilitychange'));
  await flush();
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
  if (originalWakeLock) Object.defineProperty(navigator, 'wakeLock', originalWakeLock);
  else delete (navigator as unknown as Record<string, unknown>).wakeLock;
  window.confirm = originalConfirm;
  vi.useRealTimers();
  vi.restoreAllMocks();
});

function mac(socket: FakeSocket) {
  socket.open();
  expect(socket.sent).toHaveLength(1);
  expect(socket.binaryType).toBe('arraybuffer');
  expect(socket.url).not.toContain(SECRET);
  expect(socket.sent[0]).not.toContain(SECRET);
  const key = JSON.parse(socket.sent[0]);
  expect(key).toEqual({ t: 'key', v: 1, nonce: expect.stringMatching(/^[A-Za-z0-9_-]{43}$/) });
  const nonce = Buffer.alloc(32, 0x22);
  const salt = Buffer.concat([Buffer.from(key.nonce, 'base64url'), nonce]);
  const derive = (info: string) => Buffer.from(hkdfSync('sha256', Buffer.from(SECRET, 'base64url'), salt, 'akitty-remote v1 ' + info, 32));
  const phoneKey = derive('phone-to-mac');
  const macKey = derive('mac-to-phone');
  let sequence = 0;
  socket.message({ t: 'key', v: 1, nonce: nonce.toString('base64url') });
  return {
    nonce: key.nonce,
    send(payload: unknown) {
      const iv = Buffer.alloc(12);
      iv.writeBigUInt64BE(BigInt(sequence++), 4);
      const cipher = createCipheriv('aes-256-gcm', macKey, iv);
      const frame = Buffer.concat([cipher.update(JSON.stringify(payload)), cipher.final(), cipher.getAuthTag()]);
      socket.onmessage?.({ data: Uint8Array.from(frame).buffer });
    },
    read(index: number) {
      const data = socket.sent[index + 1] as unknown as ArrayBuffer;
      expect(data).toBeInstanceOf(ArrayBuffer);
      const frame = Buffer.from(data);
      expect(frame.includes(SECRET)).toBe(false);
      const iv = Buffer.alloc(12);
      iv.writeBigUInt64BE(BigInt(index), 4);
      const cipher = createDecipheriv('aes-256-gcm', phoneKey, iv);
      cipher.setAuthTag(frame.subarray(-16));
      return JSON.parse(Buffer.concat([cipher.update(frame.subarray(0, -16)), cipher.final()]).toString());
    },
  };
}

describe('startRemoteClient', () => {
  test('removes the hash before any network request', async () => {
    const { root, calls, historyCalls, fetchCalls } = setup({ encrypted: true });
    expect(root.textContent).toContain('Pairing');
    await vi.waitFor(() => expect(fetchCalls).toHaveLength(1));
    expect(calls.slice(0, 2)).toEqual(['replaceState', 'fetch']);
    expect(historyCalls[0]).toEqual([null, '', '/']);
    expect(fetchCalls).toHaveLength(1);
    expect(fetchCalls[0].url).toBe('/pair');
    expect(fetchCalls[0].init?.method).toBe('POST');
    expect(fetchCalls[0].init?.credentials).toBe('same-origin');
    expect((fetchCalls[0].init?.headers as Record<string, string>)['Content-Type']).toBe('application/json');
    expect(JSON.parse(fetchCalls[0].init?.body as string)).toEqual({ token: PAIR_TOKEN });
    expect(JSON.stringify(fetchCalls)).not.toContain(SECRET);
  });

  test.each(['x', 'A'.repeat(42), 'A'.repeat(44), 'a'.repeat(43), '/'.repeat(43), SECRET + '='])(
    'rejects a malformed fragment %s before fetching', (token) => {
      const { calls, root, storage } = setup({ token, resumeToken: RESUME_TOKEN });
      expect(calls).toEqual(['replaceState']);
      expect(root.textContent).toContain('missing pairing token');
      expect(storage.data.size).toBe(0);
    }
  );

  test('fails clearly when Web Crypto is unavailable', () => {
    vi.stubGlobal('crypto', {});
    try {
      const { root, fetchCalls } = setup({ encrypted: true });
      expect(root.textContent).toContain('Web Crypto');
      expect(fetchCalls).toHaveLength(0);
    } finally {
      vi.unstubAllGlobals();
    }
  });

  test('encrypts hello, ack and wake ping, rekeys on reload and drains end before close', async () => {
    const { handle, storage, fetchCalls } = setup({ encrypted: true });
    await vi.waitFor(() => expect(FakeSocket.instances).toHaveLength(1));
    expect(JSON.stringify(fetchCalls)).not.toContain(SECRET);
    const socket = FakeSocket.instances[0];
    const first = mac(socket);
    await vi.waitFor(() => expect(socket.sent).toHaveLength(2));
    expect(first.read(0)).toEqual({ t: 'hello', ticket: 't'.repeat(43), v: 2 });
    first.send(panesMessage());
    first.send(screenMessage());
    first.send({ t: 'resume', token: RESUME_TOKEN, grace: 259200 });
    await vi.waitFor(() => expect(storage.data.get('akitty-remote-secret')).toBe(SECRET));
    expect(Number(storage.data.get('akitty-remote-ends-at'))).toBeGreaterThanOrEqual(Date.now() + 259199000);
    expect(storage.data.has('akitty-remote-grace')).toBe(false);
    await wakeVisible();
    await vi.waitFor(() => expect(socket.sent).toHaveLength(4));
    expect(first.read(1)).toEqual({ t: 'ack', seq: 7 });
    expect(first.read(2)).toEqual({ t: 'ping' });
    handle.dispose();

    const reload = setup({ noHash: true, storage, encrypted: true });
    expect(reload.fetchCalls).toHaveLength(0);
    const next = FakeSocket.instances[1];
    const second = mac(next);
    expect(second.nonce).not.toBe(first.nonce);
    await vi.waitFor(() => expect(next.sent).toHaveLength(2));
    expect(second.read(0)).toEqual({ t: 'hello', resume: RESUME_TOKEN, v: 2 });
    second.send({ t: 'resumed' });
    second.send({ t: 'end', reason: 'stopped' });
    next.closeFromServer();
    await vi.waitFor(() => expect(reload.root.dataset.state).toBe('ended'));
    expect(reload.root.textContent).toContain('stopped');
    expect(storage.data.size).toBe(0);
  });

  test('a bad live tag reconnects and discards the rest of that socket', async () => {
    const { root, storage } = setup({ encrypted: true });
    await vi.waitFor(() => expect(FakeSocket.instances).toHaveLength(1));
    const socket = FakeSocket.instances[0];
    const peer = mac(socket);
    peer.send(panesMessage());
    peer.send(screenMessage());
    peer.send({ t: 'resume', token: RESUME_TOKEN });
    socket.onmessage?.({ data: new ArrayBuffer(16) });
    peer.send({ t: 'end', reason: 'stopped' });
    await vi.waitFor(() => expect(root.dataset.state).toBe('reconnecting'));
    expect(socket.closed).toBe(true);
    expect(storage.data.get('akitty-remote-resume')).toBe(RESUME_TOKEN);
  });

  test('a decryption completing after a socket is replaced cannot end its successor', async () => {
    const { root } = setup({ encrypted: true, noHash: true, resumeToken: RESUME_TOKEN });
    const old = FakeSocket.instances[0];
    const peer = mac(old);
    await vi.waitFor(() => expect(old.sent).toHaveLength(2));
    peer.send({ t: 'end', reason: 'stopped' });
    old.readyState = 2;
    await wakeVisible();
    const next = FakeSocket.instances[1];
    const current = mac(next);
    current.send({ t: 'resumed' });
    await vi.waitFor(() => expect(root.dataset.state).toBe('live'));
    expect(next.closed).toBe(false);
  });

  test('a plaintext frame after the key fails pairing and closes the socket', async () => {
    const { root } = setup({ encrypted: true });
    await vi.waitFor(() => expect(FakeSocket.instances).toHaveLength(1));
    const socket = FakeSocket.instances[0];
    mac(socket);
    socket.message({ t: 'pending', code: '654321' });
    await vi.waitFor(() => expect(socket.closed).toBe(true));
    expect(root.dataset.state).toBe('error');
    expect(root.textContent).toContain('connection failed');
    expect(root.textContent).not.toContain('654321');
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
    expect(hello).toEqual([{ t: 'hello', ticket: 't'.repeat(43), v: 2 }]);

    socket.message({ t: 'pending', code: '654321' });
    expect(root.textContent).toContain('Confirm on your Mac: 654321');
  });

  test('a stalled initial pairing socket fails visibly after 10 seconds', async () => {
    vi.useFakeTimers();
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    expect(root.dataset.state).toBe('pending');

    await vi.advanceTimersByTimeAsync(9999);
    expect(socket.closed).toBe(false);
    expect(root.dataset.state).toBe('pending');
    await vi.advanceTimersByTimeAsync(1);

    expect(socket.closed).toBe(true);
    expect(root.dataset.state).toBe('error');
    expect(root.textContent).toContain('connection failed');
    socket.open();
    expect(socket.sent).toEqual([]);
  });

  test('renders a screen and acks its sequence', async () => {
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    socket.message(panesMessage());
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
    socket.message(panesMessage());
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
    socket.message(panesMessage());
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
    const paneSheet = openPaneSheet(root, socket);
    socket.closeFromServer();
    expect(root.textContent).toContain('Session ended');
    expect(root.textContent).toContain('closed');
    expect(root.dataset.state).toBe('ended');
    expect(paneSheet.hidden).toBe(true);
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
    socket.message(panesMessage());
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
    expect(messages()).toContainEqual({ t: 'input', data: '\x1b', pane: '1' });
    button('Tab').click();
    expect(messages()).toContainEqual({ t: 'input', data: '\t', pane: '1' });
    button('↑').click();
    expect(messages()).toContainEqual({ t: 'input', data: '\x1b[A', pane: '1' });
    button('↓').click();
    expect(messages()).toContainEqual({ t: 'input', data: '\x1b[B', pane: '1' });
    button('→').click();
    expect(messages()).toContainEqual({ t: 'input', data: '\x1b[C', pane: '1' });
    button('←').click();
    expect(messages()).toContainEqual({ t: 'input', data: '\x1b[D', pane: '1' });
    button('^C').click();
    expect(messages()).toContainEqual({ t: 'input', data: '\x03', pane: '1' });

    const fireBeforeInput = (inputType: string, data: string | null): void => {
      const event = new Event('beforeinput');
      Object.defineProperty(event, 'inputType', { value: inputType });
      Object.defineProperty(event, 'data', { value: data });
      textarea.dispatchEvent(event);
    };
    fireBeforeInput('insertText', 'l');
    expect(messages()).toContainEqual({ t: 'input', data: 'l', pane: '1' });
    fireBeforeInput('insertLineBreak', null);
    expect(messages()).toContainEqual({ t: 'input', data: '\r', pane: '1' });
    fireBeforeInput('deleteContentBackward', null);
    expect(messages()).toContainEqual({ t: 'input', data: '\x7f', pane: '1' });

    button('Ctrl').click();
    expect(button('Ctrl').getAttribute('aria-pressed')).toBe('true');
    fireBeforeInput('insertText', 'c');
    expect(messages()).toContainEqual({ t: 'input', data: '\x03', pane: '1' });
    expect(button('Ctrl').getAttribute('aria-pressed')).toBe('false');
    fireBeforeInput('insertText', 'x');
    expect(messages()).toContainEqual({ t: 'input', data: 'x', pane: '1' });

    const sentBeforeOversize = socket.sent.length;
    fireBeforeInput('insertText', 'x'.repeat(5000));
    expect(socket.sent).toHaveLength(sentBeforeOversize);
  });

  test('a single mapped character committed by an IME consumes sticky Ctrl once', async () => {
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    socket.message(panesMessage());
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

    expect(inputs()).toEqual([{ t: 'input', data: '\x03', pane: '1' }]);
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
      { t: 'input', data: '中文', pane: '1' },
    ]);
    expect(ctrl.getAttribute('aria-pressed')).toBe('false');
  });

  test('a key-bar action consumes sticky Ctrl without changing the shortcut bytes', async () => {
    const { root, socket } = await goLive();
    const ctrl = root.querySelector<HTMLButtonElement>('[data-key="ctrl"]')!;
    ctrl.click();
    root.querySelector<HTMLButtonElement>('[data-key="up"]')!.click();

    expect(parsedMessages(socket).filter((message) => message.t === 'input')).toEqual([
      { t: 'input', data: '\x1b[A', pane: '1' },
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

  test('a composition open across a drop is discarded on compositionend', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const textarea = root.querySelector<HTMLTextAreaElement>('.remote-input')!;
    textarea.dispatchEvent(new Event('compositionstart'));
    socket.closeFromServer();
    await vi.advanceTimersByTimeAsync(1000);
    const resumedSocket = FakeSocket.instances[1];
    resumedSocket.open();
    resumedSocket.message({ t: 'resumed' });
    const before = resumedSocket.sent.length;
    const commit = new Event('compositionend');
    Object.defineProperty(commit, 'data', { value: '中文' });
    textarea.dispatchEvent(commit);
    expect(resumedSocket.sent.slice(before).map((data) => JSON.parse(data))).toEqual([]);
    expect(textarea.value).toBe('');
  });

  for (const action of ['next', 'sheet', 'host', 'round trip']) {
    test(`switching panes discards unfinished IME input via ${action}`, async () => {
      const { root, socket } = await goLive();
      const items = [
        { id: '1', title: 'shell', agent: false, exited: false },
        { id: '2', title: 'build', agent: false, exited: false },
      ];
      socket.message(panesMessage({ active: '1', items }));
      const textarea = root.querySelector<HTMLTextAreaElement>('.remote-input')!;
      const inputs = () => parsedMessages(socket).filter((message) => message.t === 'input');
      textarea.dispatchEvent(new Event('compositionstart'));
      textarea.value = 'にほ';
      if (action === 'sheet') {
        root.querySelector<HTMLButtonElement>('.remote-title')!.click();
        root.querySelector<HTMLButtonElement>('button[data-pane="2"]')!.click();
      } else if (action === 'host') {
        socket.message(panesMessage({ active: '2', items }));
      } else {
        actionButton(root, 'next-pane').click();
        if (action === 'round trip') actionButton(root, 'prev-pane').click();
      }
      const draft = textarea.value;
      fireCompositionEnd(textarea, '日本');
      expect(inputs()).toEqual([]);
      expect(draft).toBe('');
      expect(textarea.value).toBe('');
      textarea.dispatchEvent(new Event('compositionstart'));
      fireCompositionEnd(textarea, '中文');
      expect(inputs()).toEqual([{ t: 'input', data: '中文', pane: action === 'round trip' ? '1' : '2' }]);
    });
  }

  test('a focused arrow repeats until release and then restores typing focus', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const up = keyButton(root, 'up');
    const inputs = () => parsedMessages(socket).filter((m) => m.t === 'input');
    up.focus();
    up.dispatchEvent(pointerEvent('pointerdown', 20, 20));
    vi.advanceTimersByTime(640);
    expect(inputs().map((m) => m.data)).toEqual(Array(4).fill('\x1b[A'));
    up.dispatchEvent(pointerEvent('pointerup', 20, 20));
    up.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 1 }));
    vi.advanceTimersByTime(500);
    expect(inputs()).toHaveLength(4);
    expect(document.activeElement).toBe(root.querySelector('.remote-input'));
  });

  test('an interrupted IME cannot send edits while the system is still composing', async () => {
    const { root, socket } = await goLive();
    const textarea = root.querySelector<HTMLTextAreaElement>('.remote-input')!;
    openPaneSheet(root, socket);
    textarea.dispatchEvent(new Event('compositionstart'));
    root.querySelector<HTMLButtonElement>('button[data-pane="2"]')!.click();
    for (const inputType of ['insertText', 'deleteContentBackward', 'insertLineBreak']) {
      const edit = new Event('beforeinput');
      Object.defineProperties(edit, {
        data: { value: '日' }, inputType: { value: inputType }, isComposing: { value: true },
      });
      textarea.dispatchEvent(edit);
    }
    fireCompositionEnd(textarea, '日本');
    fireBeforeInput(textarea, 'insertText', 'a');
    expect(parsedMessages(socket).filter((m) => m.t === 'input')).toEqual([{ t: 'input', data: 'a', pane: '2' }]);
  });

  test('switching panes resets the previous viewport and a pending pinch', async () => {
    const { root, socket } = await goLive();
    openPaneSheet(root, socket);
    const stage = root.querySelector<HTMLElement>('.remote-stage')!;
    stage.scrollLeft = 82;
    stage.scrollTop = 115;
    stage.dispatchEvent(new Event('scroll'));
    stage.dispatchEvent(touchSwipeEvent('touchstart', [[25, 40], [75, 40]]));
    root.querySelector<HTMLButtonElement>('button[data-pane="2"]')!.click();
    socket.message(screenMessage({ pane: '2', seq: 8, base: 0 }));
    expect([stage.scrollLeft, stage.scrollTop]).toEqual([0, 0]);
    stage.dispatchEvent(touchSwipeEvent('touchmove', [[5, 40], [105, 40]]));
    expect(actionButton(root, 'fit').disabled).toBe(true);
  });

  test('a delayed click during the next arrow hold cannot send or stop it', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const up = keyButton(root, 'up');
    const inputs = () => parsedMessages(socket).filter((m) => m.t === 'input');
    const click = () => up.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 1 }));
    up.focus();
    up.dispatchEvent(pointerEvent('pointerdown', 20, 20));
    vi.advanceTimersByTime(400);
    up.dispatchEvent(pointerEvent('pointerup', 20, 20));
    up.dispatchEvent(pointerEvent('pointerdown', 20, 20, 2));
    vi.advanceTimersByTime(300);
    click();
    expect(inputs()).toHaveLength(1);
    vi.advanceTimersByTime(180);
    up.dispatchEvent(pointerEvent('pointerup', 20, 20, 2));
    expect(document.activeElement).toBe(root.querySelector('.remote-input'));
    click();
    expect(inputs()).toHaveLength(3);
  });

  test('a delayed pointer click after the next short arrow tap cannot add a second step', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const up = keyButton(root, 'up');
    const inputs = () => parsedMessages(socket).filter((m) => m.t === 'input');
    const click = () => up.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 1 }));
    up.dispatchEvent(pointerEvent('pointerdown', 20, 20));
    vi.advanceTimersByTime(400);
    up.dispatchEvent(pointerEvent('pointerup', 20, 20));
    expect(inputs()).toHaveLength(1);
    up.dispatchEvent(pointerEvent('pointerdown', 20, 20, 2));
    up.dispatchEvent(pointerEvent('pointerup', 20, 20, 2));
    click();
    expect(inputs()).toHaveLength(2);
    vi.advanceTimersByTime(300);
    click();
    expect(inputs()).toHaveLength(2);
    up.dispatchEvent(pointerEvent('pointerdown', 20, 20, 3));
    up.dispatchEvent(pointerEvent('pointerup', 20, 20, 3));
    click();
    expect(inputs()).toHaveLength(3);
  });

  test('a second touch on a held arrow cannot restart the delay or release it', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const up = keyButton(root, 'up');
    const inputs = () => parsedMessages(socket).filter((m) => m.t === 'input');
    const touch = (type: string, id: number) => {
      const event = pointerEvent(type, 20, 20, id);
      Object.defineProperties(event, { pointerType: { value: 'touch' }, isPrimary: { value: id === 1 } });
      up.dispatchEvent(event);
    };
    touch('pointerdown', 1);
    vi.advanceTimersByTime(400);
    touch('pointerdown', 2);
    touch('pointerup', 2);
    touch('pointerleave', 2);
    vi.advanceTimersByTime(80);
    expect(inputs()).toHaveLength(2);
    touch('pointerup', 1);
    up.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 1 }));
    vi.advanceTimersByTime(400);
    expect(inputs()).toHaveLength(2);
  });

  test('the next press does not release a delayed swipe click before its own pointerup', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    openPaneSheet(root, socket);
    const next = actionButton(root, 'next-pane');
    const selects = () => parsedMessages(socket).filter((m) => m.t === 'select').map(({ t, pane }) => ({ t, pane }));
    const click = () => next.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 1 }));
    next.dispatchEvent(pointerEvent('pointerdown', 220, 20));
    next.dispatchEvent(pointerEvent('pointerup', 150, 20));
    next.dispatchEvent(pointerEvent('pointerdown', 120, 20, 2));
    await vi.advanceTimersByTimeAsync(300);
    click();
    expect(selects()).toEqual([{ t: 'select', pane: '2' }]);
    next.dispatchEvent(pointerEvent('pointerup', 120, 20, 2));
    click();
    expect(selects()).toHaveLength(2);
  });

  for (const withPointers of [false, true]) {
    test(`a completed swipe cancels touch click synthesis but a tap still works (pointers: ${withPointers})`, async () => {
      const { root, socket } = await goLive();
      openPaneSheet(root, socket);
      const next = actionButton(root, 'next-pane');
      const touch = (endX: number) => {
        if (withPointers) next.dispatchEvent(pointerEvent('pointerdown', 200, 20));
        next.dispatchEvent(touchSwipeEvent('touchstart', [[200, 20]]));
        if (withPointers) next.dispatchEvent(pointerEvent('pointerup', endX, 20));
        return next.dispatchEvent(touchSwipeEvent('touchend', [[endX, 20]]));
      };
      expect(touch(140)).toBe(false);
      expect(touch(200)).toBe(true);
      next.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 1 }));
      expect(parsedMessages(socket).filter((m) => m.t === 'select').map((m) => m.pane)).toEqual(['2', '1']);
    });
  }

  test('a delayed touch click after a top-bar swipe does not advance twice', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    socket.message(panesMessage({
      items: [
        { id: '1', title: 'shell', agent: false, exited: false },
        { id: '2', title: 'build', agent: false, exited: false },
      ],
    }));
    const next = actionButton(root, 'next-pane');
    const selects = () => parsedMessages(socket).filter((message) => message.t === 'select').map(({ t, pane }) => ({ t, pane }));
    const click = () => next.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 1 }));
    next.dispatchEvent(touchSwipeEvent('touchstart', [[220, 20]]));
    next.dispatchEvent(touchSwipeEvent('touchend', [[150, 20]]));
    await vi.advanceTimersByTimeAsync(300);
    click();
    expect(selects()).toEqual([{ t: 'select', pane: '2' }]);
    next.dispatchEvent(pointerEvent('pointerdown', 100, 20));
    next.dispatchEvent(pointerEvent('pointerup', 100, 20));
    click();
    expect(selects()).toHaveLength(2);
  });

  test('a wake lets a stalled connection attempt time out and resume the normal backoff', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    socket.closeFromServer();
    await vi.advanceTimersByTimeAsync(1000);
    const stalled = FakeSocket.instances[1];
    await wakeVisible();
    await vi.advanceTimersByTimeAsync(9999);
    expect(stalled.closed).toBe(false);
    await vi.advanceTimersByTimeAsync(1);
    expect(stalled.closed).toBe(true);
    stalled.open();
    expect(stalled.sent).toEqual([]);
    expect(FakeSocket.instances).toHaveLength(2);
    await vi.advanceTimersByTimeAsync(2000);
    const current = FakeSocket.instances[2];
    current.open();
    current.message({ t: 'resumed' });
    expect(root.dataset.state).toBe('live');
  });

  for (const state of [2, 3]) {
    test(`wake replaces a closing or closed resume socket before its close event (state ${state})`, async () => {
      vi.useFakeTimers();
      const { socket, root } = await goLive();
      socket.closeFromServer();
      await vi.advanceTimersByTimeAsync(1000);
      const previous = FakeSocket.instances[1];
      previous.open();
      previous.readyState = state;
      await wakeVisible();
      await wakeVisible();
      expect(previous.closed).toBe(true);
      expect(FakeSocket.instances).toHaveLength(3);
      previous.closeFromServer();
      const current = FakeSocket.instances[2];
      current.open();
      current.message({ t: 'resumed' });
      expect(root.dataset.state).toBe('live');
      expect(parsedMessages(current).map((m) => m.t)).toEqual(['hello']);
    });
  }

  test('a pending connection that opens during the wake grace period is kept', async () => {
    vi.useFakeTimers();
    const { socket } = await goLive();
    socket.closeFromServer();
    await vi.advanceTimersByTimeAsync(1000);
    const current = FakeSocket.instances[1];
    await wakeVisible();
    await vi.advanceTimersByTimeAsync(2000);
    current.open();
    await vi.advanceTimersByTimeAsync(12000);
    expect(current.closed).toBe(false);
    expect(FakeSocket.instances).toHaveLength(2);
    expect(parsedMessages(current).map((m) => m.t)).toEqual(['hello']);
  });

  test('top bar is hidden before live, shows the title and disables Fit at zoom 1', async () => {
    const { root } = setup();
    await flush();
    const topbar = root.querySelector<HTMLElement>('.remote-topbar')!;
    expect(topbar.hidden).toBe(true);
    const socket = FakeSocket.instances[0];
    socket.open();
    socket.message(panesMessage({ items: [{ id: '1', title: 'my shell', agent: false, exited: false }] }));
    socket.message(screenMessage({ title: 'my shell' }));
    expect(topbar.hidden).toBe(false);
    const titleButton = root.querySelector<HTMLButtonElement>('.remote-title')!;
    expect(titleButton.tagName).toBe('BUTTON');
    expect(titleButton.getAttribute('aria-haspopup')).toBe('dialog');
    expect(titleButton.textContent).toBe('my shell');
    expect(titleButton.disabled).toBe(true);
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
    socket.message(panesMessage());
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
    socket.message(panesMessage());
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
    socket.message(panesMessage());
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

  test('zoomed cursor tracking keeps the first column inside the phone safe area', async () => {
    const { root, socket } = await goLive();
    const stage = root.querySelector<HTMLElement>('.remote-stage')!;
    const canvas = root.querySelector('canvas')!;
    stage.style.paddingLeft = '20px';
    setStageSize(stage, 300);
    vi.spyOn(canvas, 'getBoundingClientRect').mockImplementation(() => new DOMRect(20 - stage.scrollLeft, 0));
    socket.message(screenMessage({ seq: 8, cols: 40, lines: [] }));
    stage.dispatchEvent(touchEvent('touchstart', [[30, 50], [130, 50]]));
    stage.dispatchEvent(touchEvent('touchmove', [[0, 50], [160, 50]]));
    stage.dispatchEvent(touchEvent('touchend', []));
    await nextFrame();
    stage.scrollLeft = 10;
    const now = Date.now();
    vi.spyOn(Date, 'now').mockReturnValue(now + 4000);
    socket.message(screenMessage({ seq: 9, cols: 40, lines: [], cursor: { row: 0, col: 0, visible: true } }));
    expect(stage.scrollLeft).toBe(0);
  });

  test('scaled pinch compensation uses the rendered canvas height ratio', async () => {
    const { root, socket } = await goLive();
    const stage = root.querySelector<HTMLElement>('.remote-stage')!;
    const canvas = root.querySelector<HTMLCanvasElement>('canvas')!;
    setStageSize(stage, 300);
    vi.spyOn(stage, 'getBoundingClientRect').mockImplementation(() => new DOMRect(0, 0, 300, 300));
    let canvasHeight = 100;
    vi.spyOn(canvas, 'getBoundingClientRect').mockImplementation(() => new DOMRect(0, -stage.scrollTop, 300, canvasHeight));
    socket.message(screenMessage({ cols: 300, rows: 100, lines: [] }));
    expect(stage.dataset.scaled).toBe('true');
    stage.dispatchEvent(touchEvent('touchstart', [[50, 25], [150, 75]]));
    stage.dispatchEvent(touchEvent('touchmove', [[0, 25], [125, 75]]));
    canvasHeight = 150;
    await nextFrame();
    expect(stage.scrollTop).toBe(25);
  });

  test('Fit resets horizontal scroll and keeps the cursor row visible programmatically', async () => {
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    socket.message(panesMessage());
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
    expect(requests()).toEqual([{ t: 'history', pane: '1', historyId: 1 }]);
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

    socket.message({ t: 'history', pane: '1', text: 'unsolicited' });
    expect(overlay.hidden).toBe(true);
    expect(pre.textContent).toBe('');
    expect(history.disabled).toBe(false);
    history.click();
    await vi.advanceTimersByTimeAsync(5000);
    socket.message({ t: 'history', pane: '1', historyId: 1, text: 'late' });
    socket.message({ t: 'notice', historyId: 1, text: 'History is not available.' });
    expect(overlay.hidden).toBe(true);
    expect(pre.textContent).toBe('');
    expect(history.disabled).toBe(false);
    expect(notice.textContent).toBe('Could not load history. Try again.');

    history.click();
    expect(notice.hidden).toBe(true);
    expect(parsedMessages(socket).filter((m) => m.t === 'history')).toHaveLength(2);
    socket.message({ t: 'history', pane: '1', historyId: 2, text: 'requested' });
    expect(overlay.hidden).toBe(false);
    expect(pre.textContent).toBe('requested');
    socket.message({ t: 'history', pane: '1', historyId: 2, text: 'duplicate' });
    expect(pre.textContent).toBe('requested');
    actionButton(root, 'done').click();
    socket.message({ t: 'history', pane: '1', historyId: 2, text: 'extra' });
    expect(overlay.hidden).toBe(true);
    expect(pre.textContent).toBe('requested');
  });

  test('Done cancels a refresh without reopening History or reporting a stale timeout', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const history = actionButton(root, 'history');
    const overlay = root.querySelector<HTMLElement>('.remote-history')!;
    history.click();
    socket.message({ t: 'history', pane: '1', historyId: 1, text: 'shown' });
    await vi.advanceTimersByTimeAsync(2000);
    history.click();
    expect(history.textContent).toBe('Loading…');
    actionButton(root, 'done').click();
    expect(overlay.hidden).toBe(true);
    expect(history.textContent).toBe('History');
    expect(history.disabled).toBe(true);

    socket.message({ t: 'history', pane: '1', historyId: 2, text: 'late refresh' });
    socket.message({ t: 'notice', historyId: 2, text: 'History is not available.' });
    expect(overlay.hidden).toBe(true);
    expect(root.querySelector('.remote-history-text')?.textContent).toBe('shown');
    await vi.advanceTimersByTimeAsync(2000);
    expect(history.disabled).toBe(false);
    await vi.advanceTimersByTimeAsync(3000);
    expect(root.querySelector<HTMLElement>('.remote-notice')?.hidden).toBe(true);

    history.click();
    socket.message({ t: 'history', pane: '1', historyId: 2, text: 'cancelled refresh' });
    expect(overlay.hidden).toBe(true);
    expect(history.textContent).toBe('Loading…');
    socket.message({ t: 'history', pane: '1', historyId: 3, text: 'new' });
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
    socket.message({ t: 'history', pane: '1', historyId: 1, text: 'previous' });
    socket.message({ t: 'notice', historyId: 1, text: 'History is not available.' });
    socket.message({ t: 'history', pane: '1', text: 'untagged' });
    expect(overlay.hidden).toBe(true);
    expect(notice.hidden).toBe(true);
    expect(history.textContent).toBe('Loading…');
    expect(parsedMessages(socket).filter((m) => m.t === 'history')).toEqual([
      { t: 'history', pane: '1', historyId: 1 }, { t: 'history', pane: '1', historyId: 2 },
    ]);
    socket.message({ t: 'history', pane: '1', historyId: 2, text: 'fresh' });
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

    socket.message({ t: 'history', pane: '1', historyId: 2, text: 'one' });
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
    socket.message({ t: 'history', pane: '1', historyId: 1, text: 'one' });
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
    socket.message({ t: 'history', pane: '1', historyId: 1, text: 'one' });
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
    socket.message({ t: 'history', pane: '1', historyId: 1, text: 'one' });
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
    socket.message({ t: 'history', pane: '1', historyId: 1, text });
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
    socket.message({ t: 'history', pane: '1', historyId: 2, text: 'again' });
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
    socket.message({ t: 'history', pane: '1', historyId: 1, text });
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
    socket.message({ t: 'history', pane: '1', historyId: 1, text: 'abc' });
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
    socket.message({ t: 'history', pane: '1', historyId: 1, text: 'abc' });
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
    socket.message({ t: 'history', pane: '1', historyId: 1, text: 'abc' });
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
    socket.message({ t: 'history', pane: '1', historyId: 1, text: 'abc' });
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
    expect(parsedMessages(socket)).toContainEqual({ t: 'paste', data: 'ls -la', pane: '1' });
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
    expect(parsedMessages(socket)).toContainEqual({ t: 'paste', data: 'echo one\nrm -rf /', pane: '1' });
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
    expect(parsedMessages(socket)).toContainEqual({ t: 'paste', data: 'ab\tc', pane: '1' });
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
    expect(parsedMessages(socket)).toContainEqual({ t: 'paste', data: 'pwd', pane: '1' });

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
    expect(parsedMessages(socket)).toContainEqual({ t: 'paste', data: 'echo one\necho two', pane: '1' });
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
    expect(sent).toContainEqual({ t: 'paste', data: 'echo hi', pane: '1' });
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
      { t: 'paste', data: 'echo hi', pane: '1' },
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
    expect(sent).toContainEqual({ t: 'paste', data: 'echo yo', pane: '1' });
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
    expect(parsedMessages(socket).filter((message) => message.t === 'paste')).toEqual([{ t: 'paste', data: 'echo hi', pane: '1' }]);

    await vi.advanceTimersByTimeAsync(0);
    const later = new Event('beforeinput', { cancelable: true });
    Object.defineProperty(later, 'inputType', { value: 'insertFromPaste' });
    Object.defineProperty(later, 'data', { value: 'echo yo' });
    textarea.dispatchEvent(later);
    expect(parsedMessages(socket).filter((message) => message.t === 'paste')).toEqual([
      { t: 'paste', data: 'echo hi', pane: '1' },
      { t: 'paste', data: 'echo yo', pane: '1' },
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
    const paneSheet = openPaneSheet(root, socket);
    const overlay = root.querySelector<HTMLElement>('.remote-history')!;
    const pre = root.querySelector<HTMLElement>('.remote-history-text')!;
    const sheet = root.querySelector<HTMLElement>('.remote-paste')!;
    const area = root.querySelector<HTMLTextAreaElement>('.remote-paste-text')!;
    actionButton(root, 'history').click();
    socket.message({ t: 'history', pane: '1', historyId: 1, text: 'history text' });
    expect(overlay.hidden).toBe(false);
    actionButton(root, 'paste').click();
    await flush();
    expect(sheet.hidden).toBe(false);
    area.value = 'draft';
    socket.message({ t: 'end', reason: 'stopped' });
    expect(overlay.hidden).toBe(true);
    expect(pre.textContent).toBe('');
    expect(sheet.hidden).toBe(true);
    expect(paneSheet.hidden).toBe(true);
    expect(area.value).toBe('');
  });

  test('a socket error closes and clears the history overlay and paste sheet', async () => {
    setClipboard(undefined);
    const { root, socket } = await goLive();
    const paneSheet = openPaneSheet(root, socket);
    const overlay = root.querySelector<HTMLElement>('.remote-history')!;
    const pre = root.querySelector<HTMLElement>('.remote-history-text')!;
    const sheet = root.querySelector<HTMLElement>('.remote-paste')!;
    actionButton(root, 'history').click();
    socket.message({ t: 'history', pane: '1', historyId: 1, text: 'history text' });
    actionButton(root, 'paste').click();
    await flush();
    socket.onerror?.();
    expect(root.dataset.state).toBe('reconnecting');
    expect(root.textContent).toContain('Reconnecting…');
    expect(overlay.hidden).toBe(true);
    expect(pre.textContent).toBe('');
    expect(sheet.hidden).toBe(true);
    expect(paneSheet.hidden).toBe(true);
  });

  test('dispose closes and clears the history overlay and paste sheet', async () => {
    setClipboard(undefined);
    const { root, socket, handle } = await goLive();
    const paneSheet = openPaneSheet(root, socket);
    const overlay = root.querySelector<HTMLElement>('.remote-history')!;
    const pre = root.querySelector<HTMLElement>('.remote-history-text')!;
    const sheet = root.querySelector<HTMLElement>('.remote-paste')!;
    const area = root.querySelector<HTMLTextAreaElement>('.remote-paste-text')!;
    actionButton(root, 'history').click();
    socket.message({ t: 'history', pane: '1', historyId: 1, text: 'history text' });
    actionButton(root, 'paste').click();
    await flush();
    area.value = 'draft';
    handle.dispose();
    expect(overlay.hidden).toBe(true);
    expect(pre.textContent).toBe('');
    expect(sheet.hidden).toBe(true);
    expect(paneSheet.hidden).toBe(true);
    expect(area.value).toBe('');
  });

  test('shows the pane count in the title and lists panes in the sheet', async () => {
    const { root, socket } = await goLive();
    const items = [
      { id: '1', title: 'zsh', agent: false, exited: false },
      { id: '2', title: '', agent: true, exited: true },
    ];
    socket.message(panesMessage({ active: '1', items }));
    const title = root.querySelector<HTMLButtonElement>('.remote-title')!;
    expect(title.textContent).toBe('zsh ▾ 1/2');
    expect(title.disabled).toBe(false);
    title.click();
    const sheet = root.querySelector<HTMLElement>('.remote-panes')!;
    expect(sheet.hidden).toBe(false);
    expect(sheet.getAttribute('role')).toBe('dialog');
    expect(sheet.getAttribute('aria-label')).toBe('Panes');
    const buttons = Array.from(sheet.querySelectorAll<HTMLButtonElement>('button[data-pane]'));
    expect(buttons.map((button) => button.dataset.pane)).toEqual(['1', '2']);
    expect(buttons[0].getAttribute('aria-current')).toBe('true');
    expect(buttons[1].getAttribute('aria-current')).toBeNull();
    expect(buttons[0].textContent).toContain('zsh');
    expect(buttons[1].textContent).toContain('Terminal 2');
    expect(buttons[1].textContent).toContain('Agent');
    expect(buttons[1].textContent).toContain('Exited');
    actionButton(root, 'close-panes').click();
    expect(sheet.hidden).toBe(true);
  });

  test('picking a pane in the sheet selects it and routes input and history to that pane', async () => {
    const { root, socket } = await goLive();
    const items = [
      { id: '1', title: 'zsh', agent: false, exited: false },
      { id: '2', title: 'build', agent: false, exited: false },
    ];
    socket.message(panesMessage({ active: '1', items }));
    root.querySelector<HTMLButtonElement>('.remote-title')!.click();
    const sheet = root.querySelector<HTMLElement>('.remote-panes')!;
    expect(sheet.hidden).toBe(false);
    sheet.querySelector<HTMLButtonElement>('button[data-pane="2"]')!.click();
    expect(sheet.hidden).toBe(true);
    expect(parsedMessages(socket)).toContainEqual({ t: 'select', pane: '2', request: 1 });
    expect(root.querySelector('.remote-title')!.textContent).toBe('build ▾ 2/2');

    const textarea = root.querySelector('textarea')!;
    textarea.dispatchEvent(new Event('compositionstart'));
    const commit = new Event('compositionend');
    Object.defineProperty(commit, 'data', { value: 'x' });
    textarea.dispatchEvent(commit);
    expect(parsedMessages(socket).filter((message) => message.t === 'input')).toEqual([
      { t: 'input', data: 'x', pane: '2' },
    ]);

    actionButton(root, 'history').click();
    expect(parsedMessages(socket).filter((message) => message.t === 'history')).toEqual([
      { t: 'history', pane: '2', historyId: 1 },
    ]);
  });

  test('picking the already active pane in the sheet only closes the sheet', async () => {
    const { root, socket } = await goLive();
    const items = [
      { id: '1', title: 'zsh', agent: false, exited: false },
      { id: '2', title: 'build', agent: false, exited: false },
    ];
    socket.message(panesMessage({ active: '1', items }));
    root.querySelector<HTMLButtonElement>('.remote-title')!.click();
    const sheet = root.querySelector<HTMLElement>('.remote-panes')!;
    expect(sheet.hidden).toBe(false);
    const selectsBefore = parsedMessages(socket).filter((message) => message.t === 'select').length;
    sheet.querySelector<HTMLButtonElement>('button[data-pane="1"]')!.click();
    expect(sheet.hidden).toBe(true);
    expect(parsedMessages(socket).filter((message) => message.t === 'select')).toHaveLength(selectsBefore);
  });

  test('switching panes clears the canvas before the new pane frame arrives', async () => {
    let context: any = null;
    const originalGetContext = HTMLCanvasElement.prototype.getContext;
    vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockImplementation(function (this: HTMLCanvasElement, type: string, options?: any) {
      const result = (originalGetContext as any).call(this, type, options);
      if (type === '2d' && this.className === 'remote-canvas') context = result;
      return result;
    } as any);
    const { root, socket } = await goLive();
    expect(context).not.toBeNull();
    const clearRect = vi.spyOn(context, 'clearRect');
    const items = [
      { id: '1', title: 'zsh', agent: false, exited: false },
      { id: '2', title: 'build', agent: false, exited: false },
    ];
    socket.message(panesMessage({ active: '1', items }));
    root.querySelector<HTMLButtonElement>('.remote-title')!.click();
    clearRect.mockClear();
    root.querySelector<HTMLButtonElement>('button[data-pane="2"]')!.click();
    expect(clearRect).toHaveBeenCalled();
  });

  test('ignores screens for the old pane after a switch until the new pane frame arrives', async () => {
    const { root, socket } = await goLive();
    const items = [
      { id: '1', title: 'zsh', agent: false, exited: false },
      { id: '2', title: 'build', agent: false, exited: false },
    ];
    socket.message(panesMessage({ active: '1', items }));
    root.querySelector<HTMLButtonElement>('.remote-title')!.click();
    root.querySelector<HTMLButtonElement>('button[data-pane="2"]')!.click();
    const before = socket.sent.length;
    socket.message(screenMessage({ pane: '1', seq: 8, base: 0 }));
    expect(socket.sent.slice(before).map((data) => JSON.parse(data))).toEqual([]);
    expect(root.dataset.state).toBe('live');
    socket.message(screenMessage({ pane: '2', seq: 9, base: 0 }));
    expect(parsedMessages(socket)).toContainEqual({ t: 'ack', seq: 9 });
  });

  test('a stale selection reply cannot move input back to an older pane', async () => {
    const { root, socket } = await goLive();
    const items = ['1', '2', '3'].map(id => ({ id, title: id, agent: false, exited: false }));
    socket.message(panesMessage({ active: '1', items }));
    for (const id of ['2', '3']) {
      root.querySelector<HTMLButtonElement>('.remote-title')!.click();
      root.querySelector<HTMLButtonElement>(`button[data-pane="${id}"]`)!.click();
    }
    expect(parsedMessages(socket).filter(message => message.t === 'select')).toEqual([
      { t: 'select', pane: '2', request: 1 },
      { t: 'select', pane: '3', request: 2 },
    ]);
    socket.message(panesMessage({ active: '2', items, request: 1 }));
    fireBeforeInput(root.querySelector<HTMLTextAreaElement>('.remote-input')!, 'insertText', 'x');
    expect(parsedMessages(socket).filter(message => message.t === 'input')).toEqual([{ t: 'input', data: 'x', pane: '3' }]);
    socket.message(panesMessage({ active: '3', items, request: 2 }));
    expect(root.querySelector('.remote-title')!.textContent).toBe('3 ▾ 3/3');
  });

  test('unnumbered metadata cannot overtake a selection on an ack-capable connection', async () => {
    const { root, socket } = await goLive();
    const items = ['1', '2'].map(id => ({ id, title: id, agent: false, exited: false }));
    socket.message(panesMessage({ active: '1', items, requests: true }));
    root.querySelector<HTMLButtonElement>('.remote-title')!.click();
    root.querySelector<HTMLButtonElement>('button[data-pane="2"]')!.click();
    socket.message(panesMessage({ active: '1', items, requests: true }));
    fireBeforeInput(root.querySelector<HTMLTextAreaElement>('.remote-input')!, 'insertText', 'x');
    expect(parsedMessages(socket).filter(message => message.t === 'input')).toEqual([{ t: 'input', data: 'x', pane: '2' }]);
  });

  test('resume clears the old selection ordering before accepting server state', async () => {
    const { root, socket } = await goLive();
    const items = ['1', '2', '3'].map(id => ({ id, title: id, agent: false, exited: false }));
    socket.message(panesMessage({ active: '1', items, requests: true }));
    for (const id of ['2', '3']) {
      root.querySelector<HTMLButtonElement>('.remote-title')!.click();
      root.querySelector<HTMLButtonElement>(`button[data-pane="${id}"]`)!.click();
    }
    socket.message({ t: 'resumed' });
    socket.message(panesMessage({ active: '2', items, request: 1, requests: true }));
    fireBeforeInput(root.querySelector<HTMLTextAreaElement>('.remote-input')!, 'insertText', 'x');
    expect(parsedMessages(socket).filter(message => message.t === 'input')).toEqual([{ t: 'input', data: 'x', pane: '2' }]);
  });

  test('a rejected latest selection restores the server pane', async () => {
    const { root, socket } = await goLive();
    const items = ['1', '2'].map(id => ({ id, title: id, agent: false, exited: false }));
    socket.message(panesMessage({ active: '1', items }));
    root.querySelector<HTMLButtonElement>('.remote-title')!.click();
    root.querySelector<HTMLButtonElement>('button[data-pane="2"]')!.click();
    socket.message(panesMessage({ active: '1', items, request: 1 }));
    fireBeforeInput(root.querySelector<HTMLTextAreaElement>('.remote-input')!, 'insertText', 'x');
    expect(parsedMessages(socket).filter(message => message.t === 'input')).toEqual([{ t: 'input', data: 'x', pane: '1' }]);
  });

  test('a panes active change resets the buffer and renders the next full frame', async () => {
    const { root, socket } = await goLive();
    const items = [
      { id: '1', title: 'zsh', agent: false, exited: false },
      { id: '2', title: 'build', agent: false, exited: false },
    ];
    const selectBefore = parsedMessages(socket).filter((message) => message.t === 'select');
    socket.message(panesMessage({ active: '2', items }));
    expect(parsedMessages(socket).filter((message) => message.t === 'select')).toEqual(selectBefore);
    expect(root.querySelector('.remote-title')!.textContent).toBe('build ▾ 2/2');

    const before = socket.sent.length;
    socket.message(screenMessage({
      pane: '2',
      seq: 8,
      base: 7,
      changed: [0],
      lines: ['ab'],
      cells: [[0, 0, 'Z', 0xffffff, 0x000000, 0]],
    }));
    expect(socket.sent.slice(before).map((data) => JSON.parse(data))).toEqual([{ t: 'resync' }]);

    const afterResync = socket.sent.length;
    socket.message(screenMessage({
      pane: '2',
      seq: 9,
      base: 0,
      cols: 3,
      rows: 1,
      title: 'build',
      cursor: { row: 0, col: 2, visible: true },
      lines: [],
      cells: [[0, 0, 'B', 0xffffff, 0x000000, 0]],
    }));
    expect(socket.sent.slice(afterResync).map((data) => JSON.parse(data))).toEqual([{ t: 'ack', seq: 9 }]);
    const canvas = root.querySelector<HTMLCanvasElement>('canvas')!;
    expect(canvas.width).toBeGreaterThan(0);
  });

  test('ignores history for a previous request or a different pane after switching', async () => {
    const { root, socket } = await goLive();
    const items = [
      { id: '1', title: 'zsh', agent: false, exited: false },
      { id: '2', title: 'build', agent: false, exited: false },
    ];
    const history = actionButton(root, 'history');
    history.click();
    socket.message(panesMessage({ active: '2', items }));
    history.click();
    expect(parsedMessages(socket).filter((message) => message.t === 'history')).toEqual([
      { t: 'history', pane: '1', historyId: 1 },
      { t: 'history', pane: '2', historyId: 2 },
    ]);
    socket.message({ t: 'notice', historyId: 1, text: 'History is not available.' });
    socket.message({ t: 'history', pane: '1', historyId: 1, text: 'old request' });
    socket.message({ t: 'history', pane: '1', historyId: 2, text: 'wrong pane' });
    const overlay = root.querySelector<HTMLElement>('.remote-history')!;
    expect(overlay.hidden).toBe(true);
    expect(root.querySelector<HTMLElement>('.remote-notice')?.hidden).toBe(true);
    expect(history.textContent).toBe('Loading…');
    socket.message({ t: 'history', pane: '2', historyId: 2, text: 'new pane' });
    expect(overlay.hidden).toBe(false);
    expect(root.querySelector('.remote-history-text')!.textContent).toBe('new pane');
    expect(history.textContent).toBe('History');
  });

  test('a pinch suppresses accidental taps only in the pane that was zoomed', async () => {
    const { root, socket } = await goLive();
    const stage = root.querySelector<HTMLElement>('.remote-stage')!;
    const input = root.querySelector<HTMLTextAreaElement>('.remote-input')!;
    const items = ['1', '2'].map(id => ({ id, title: id, agent: false, exited: false }));
    socket.message(panesMessage({ active: '1', items }));
    stage.dispatchEvent(touchEvent('touchstart', [[50, 100], [150, 100]]));
    stage.dispatchEvent(touchEvent('touchend', []));
    stage.click();
    expect(document.activeElement === input).toBe(false);
    root.querySelector<HTMLButtonElement>('.remote-title')!.click();
    root.querySelector<HTMLButtonElement>('button[data-pane="2"]')!.click();
    socket.message(screenMessage({ pane: '2', seq: 8, base: 0 }));
    stage.click();
    expect(document.activeElement === input).toBe(true);
  });

  test('a pinch immediately after switching does not use the previous pane zoom cap', async () => {
    const { root, socket } = await goLive();
    const stage = root.querySelector<HTMLElement>('.remote-stage')!;
    const canvas = root.querySelector<HTMLCanvasElement>('canvas')!;
    setStageSize(stage, 1000);
    const items = ['1', '2'].map(id => ({ id, title: id, agent: false, exited: false }));
    socket.message(panesMessage({ active: '1', items }));
    socket.message(screenMessage({ cols: 30, lines: ['ab', 'cd'] }));
    root.querySelector<HTMLButtonElement>('.remote-title')!.click();
    root.querySelector<HTMLButtonElement>('button[data-pane="2"]')!.click();
    stage.dispatchEvent(touchEvent('touchstart', [[50, 100], [150, 100]]));
    stage.dispatchEvent(touchEvent('touchmove', [[0, 100], [400, 100]]));
    stage.dispatchEvent(touchEvent('touchend', []));
    socket.message(screenMessage({ pane: '2', seq: 8, base: 0, cols: 300, lines: ['ab', 'cd'] }));
    await nextFrame();
    const immediateHeight = canvas.style.height;
    actionButton(root, 'fit').click();
    stage.dispatchEvent(touchEvent('touchstart', [[50, 100], [150, 100]]));
    stage.dispatchEvent(touchEvent('touchmove', [[0, 100], [400, 100]]));
    stage.dispatchEvent(touchEvent('touchend', []));
    await nextFrame();
    expect(canvas.style.height).toBe(immediateHeight);
  });

  test('remembers each pane zoom and restores it when switching back', async () => {
    const instance = setup();
    await flush();
    const root = instance.root;
    const socket = FakeSocket.instances[0];
    socket.open();
    const stage = root.querySelector<HTMLElement>('.remote-stage')!;
    setStageSize(stage, 1000);
    const items = [
      { id: '1', title: 'zsh', agent: false, exited: false },
      { id: '2', title: 'build', agent: false, exited: false },
    ];
    socket.message(panesMessage({ active: '1', items }));
    socket.message(screenMessage());
    const canvas = root.querySelector<HTMLCanvasElement>('canvas')!;
    const heightAtFit = canvas.style.height;
    stage.scrollLeft = 0;
    stage.scrollTop = 0;
    stage.dispatchEvent(touchEvent('touchstart', [[50, 100], [150, 100]]));
    stage.dispatchEvent(touchEvent('touchmove', [[0, 100], [200, 100]]));
    await nextFrame();
    expect(actionButton(root, 'fit').disabled).toBe(false);
    const zoomedHeight = canvas.style.height;
    expect(zoomedHeight).not.toBe(heightAtFit);

    root.querySelector<HTMLButtonElement>('.remote-title')!.click();
    root.querySelector<HTMLButtonElement>('button[data-pane="2"]')!.click();
    socket.message(screenMessage({ pane: '2', seq: 8, base: 0, title: 'build' }));
    expect(actionButton(root, 'fit').disabled).toBe(true);
    expect(canvas.style.height).toBe(heightAtFit);

    root.querySelector<HTMLButtonElement>('.remote-title')!.click();
    root.querySelector<HTMLButtonElement>('button[data-pane="1"]')!.click();
    socket.message(screenMessage({ pane: '1', seq: 9, base: 0 }));
    expect(actionButton(root, 'fit').disabled).toBe(false);
    expect(canvas.style.height).toBe(zoomedHeight);
  });

  test('pane step buttons appear only with multiple panes and wrap around in list order', async () => {
    const { root, socket } = await goLive();
    const prev = root.querySelector<HTMLButtonElement>('.remote-pane-step[data-action="prev-pane"]')!;
    const next = root.querySelector<HTMLButtonElement>('.remote-pane-step[data-action="next-pane"]')!;
    expect(prev.className).toBe('remote-key remote-pane-step');
    expect(next.className).toBe('remote-key remote-pane-step');
    expect(prev.getAttribute('aria-label')).toBe('Previous pane');
    expect(next.getAttribute('aria-label')).toBe('Next pane');
    expect(prev.textContent).toBe('\u2039');
    expect(next.textContent).toBe('\u203a');
    expect(prev.hidden).toBe(true);
    expect(next.hidden).toBe(true);

    const items = [
      { id: '1', title: 'zsh', agent: false, exited: false },
      { id: '2', title: 'build', agent: false, exited: false },
      { id: '3', title: 'logs', agent: false, exited: false },
    ];
    socket.message(panesMessage({ active: '1', items }));
    expect(prev.hidden).toBe(false);
    expect(next.hidden).toBe(false);
    const selects = () => parsedMessages(socket).filter((message) => message.t === 'select').map(({ t, pane }) => ({ t, pane }));

    next.click();
    expect(selects()).toEqual([{ t: 'select', pane: '2' }]);
    expect(root.querySelector('.remote-title')!.textContent).toBe('build \u25be 2/3');
    next.click();
    expect(selects()).toEqual([{ t: 'select', pane: '2' }, { t: 'select', pane: '3' }]);
    next.click();
    expect(selects()).toEqual([
      { t: 'select', pane: '2' },
      { t: 'select', pane: '3' },
      { t: 'select', pane: '1' },
    ]);
    prev.click();
    expect(selects().at(-1)).toEqual({ t: 'select', pane: '3' });

    socket.message(panesMessage({
      active: '3',
      items: [{ id: '3', title: 'logs', agent: false, exited: false }],
    }));
    expect(prev.hidden).toBe(true);
    expect(next.hidden).toBe(true);
  });

  test('a horizontal swipe on the top bar switches panes and ignores other gestures', async () => {
    const { root, socket } = await goLive();
    const items = [
      { id: '1', title: 'zsh', agent: false, exited: false },
      { id: '2', title: 'build', agent: false, exited: false },
    ];
    socket.message(panesMessage({ active: '1', items }));
    const topbar = root.querySelector<HTMLElement>('.remote-topbar')!;
    const selects = () => parsedMessages(socket).filter((message) => message.t === 'select').map(({ t, pane }) => ({ t, pane }));
    const swipe = (target: EventTarget, x1: number, y1: number, x2: number, y2: number): void => {
      target.dispatchEvent(pointerEvent('pointerdown', x1, y1));
      target.dispatchEvent(pointerEvent('pointerup', x2, y2));
    };

    swipe(topbar, 220, 20, 160, 22);
    expect(selects()).toEqual([{ t: 'select', pane: '2' }]);
    topbar.dispatchEvent(touchSwipeEvent('touchstart', [[80, 20]]));
    topbar.dispatchEvent(touchSwipeEvent('touchend', [[160, 20]]));
    expect(selects()).toEqual([{ t: 'select', pane: '2' }, { t: 'select', pane: '1' }]);
    swipe(topbar, 120, 20, 80, 20);
    expect(selects()).toEqual([
      { t: 'select', pane: '2' },
      { t: 'select', pane: '1' },
      { t: 'select', pane: '2' },
    ]);

    const before = selects().length;
    swipe(topbar, 100, 20, 129, 20);
    swipe(topbar, 100, 20, 160, 90);
    swipe(topbar, 100, 20, 140, 60);
    for (const action of ['fit', 'paste', 'history']) {
      const button = actionButton(root, action);
      button.dispatchEvent(pointerEvent('pointerdown', 220, 20));
      topbar.dispatchEvent(pointerEvent('pointerup', 100, 20));
    }
    const stage = root.querySelector<HTMLElement>('.remote-stage')!;
    swipe(stage, 220, 100, 100, 100);
    expect(selects()).toHaveLength(before);
  });

  test('a top-bar swipe suppresses the click it ends on', async () => {
    const { root, socket } = await goLive();
    const items = [
      { id: '1', title: 'zsh', agent: false, exited: false },
      { id: '2', title: 'build', agent: false, exited: false },
      { id: '3', title: 'logs', agent: false, exited: false },
    ];
    socket.message(panesMessage({ active: '1', items }));
    const topbar = root.querySelector<HTMLElement>('.remote-topbar')!;
    const title = root.querySelector<HTMLButtonElement>('.remote-title')!;
    const next = actionButton(root, 'next-pane');
    const sheet = root.querySelector<HTMLElement>('.remote-panes')!;
    const selects = () => parsedMessages(socket).filter((message) => message.t === 'select').map(({ t, pane }) => ({ t, pane }));

    title.dispatchEvent(pointerEvent('pointerdown', 220, 20));
    topbar.dispatchEvent(pointerEvent('pointerup', 160, 20));
    expect(selects()).toEqual([{ t: 'select', pane: '2' }]);
    title.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
    expect(sheet.hidden).toBe(true);
    expect(selects()).toEqual([{ t: 'select', pane: '2' }]);

    title.dispatchEvent(pointerEvent('pointerdown', 220, 20));
    next.dispatchEvent(pointerEvent('pointerup', 160, 20));
    next.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
    expect(selects()).toEqual([
      { t: 'select', pane: '2' },
      { t: 'select', pane: '3' },
    ]);
  });

  test('a stale top-bar swipe is replaced by the next pointerdown or touchstart', async () => {
    const { root, socket } = await goLive();
    const items = [
      { id: '1', title: 'zsh', agent: false, exited: false },
      { id: '2', title: 'build', agent: false, exited: false },
      { id: '3', title: 'logs', agent: false, exited: false },
    ];
    socket.message(panesMessage({ active: '1', items }));
    const topbar = root.querySelector<HTMLElement>('.remote-topbar')!;
    const stage = root.querySelector<HTMLElement>('.remote-stage')!;
    const selects = () => parsedMessages(socket).filter((message) => message.t === 'select').map(({ t, pane }) => ({ t, pane }));

    topbar.dispatchEvent(pointerEvent('pointerdown', 220, 20));
    stage.dispatchEvent(pointerEvent('pointerup', 220, 20));
    expect(selects()).toHaveLength(0);

    topbar.dispatchEvent(pointerEvent('pointerdown', 100, 20));
    topbar.dispatchEvent(pointerEvent('pointerup', 160, 20));
    expect(selects()).toEqual([{ t: 'select', pane: '3' }]);

    topbar.dispatchEvent(touchSwipeEvent('touchstart', [[220, 20]]));
    stage.dispatchEvent(touchSwipeEvent('touchend', [[220, 20]]));
    topbar.dispatchEvent(touchSwipeEvent('touchstart', [[100, 20]]));
    topbar.dispatchEvent(touchSwipeEvent('touchend', [[160, 20]]));
    expect(selects()).toEqual([
      { t: 'select', pane: '3' },
      { t: 'select', pane: '2' },
    ]);
  });

  test('access overrides the agent banner and blocks typing, repeats and paste while navigation works', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const banner = root.querySelector<HTMLElement>('.remote-agent')!;
    const input = root.querySelector<HTMLTextAreaElement>('.remote-input')!;
    const up = keyButton(root, 'up');
    const ctrl = keyButton(root, 'ctrl');
    const alt = keyButton(root, 'alt');
    socket.message(panesMessage({ items: [
      { id: '1', title: 'shell', agent: true, exited: false },
      { id: '2', title: 'build', agent: false, exited: false },
    ] }));
    const agent = banner.textContent;
    expect(banner.hidden).toBe(false);
    ctrl.click();
    alt.click();
    input.dispatchEvent(new Event('compositionstart'));
    up.dispatchEvent(pointerEvent('pointerdown', 0, 0));
    const before = socket.sent.length;
    socket.message({ t: 'access', input: false });
    expect(banner.hidden).toBe(false);
    expect(banner.textContent).toBe('Your Mac is locked. You can watch but not type.');
    expect(ctrl.getAttribute('aria-pressed')).toBe('false');
    expect(alt.getAttribute('aria-pressed')).toBe('false');
    fireBeforeInput(input, 'insertText', 'x');
    fireBeforeInput(input, 'insertFromPaste', 'paste');
    keyButton(root, 'esc').click();
    ctrl.click();
    actionButton(root, 'paste').click();
    expect(root.querySelector<HTMLElement>('.remote-paste')!.hidden).toBe(true);
    await vi.advanceTimersByTimeAsync(600);
    expect(socket.sent).toHaveLength(before);
    const view = actionButton(root, 'view');
    const original = view.textContent;
    view.click();
    expect(view.textContent).not.toBe(original);
    view.click();
    expect(view.textContent).toBe(original);
    actionButton(root, 'history').click();
    actionButton(root, 'next-pane').click();
    expect(parsedMessages(socket).slice(before).map(m => m.t)).toEqual(['history', 'select']);
    expect(banner.textContent).toContain('locked');
    socket.message({ t: 'access', input: true });
    expect(banner.hidden).toBe(true);
    fireCompositionEnd(input, 'old');
    vi.advanceTimersByTime(500);
    expect(socket.sent).toHaveLength(before + 2);
    fireBeforeInput(input, 'insertText', 'x');
    expect(parsedMessages(socket).at(-1)).toEqual({ t: 'input', pane: '2', data: 'x' });
    socket.message(panesMessage({ items: [{ id: '1', title: 'shell', agent: true, exited: false }] }));
    expect(banner.textContent).toBe(agent);
    expect(banner.hidden).toBe(false);
  });

  test('unlock restores the current agent banner and discards a pending clipboard read', async () => {
    const { root, socket } = await goLive();
    let resolve!: (value: string) => void;
    setClipboard({ readText: () => new Promise<string>(done => { resolve = done; }) });
    const banner = root.querySelector<HTMLElement>('.remote-agent')!;
    socket.message(panesMessage({ items: [{ id: '1', title: 'shell', agent: true, exited: false }] }));
    const agent = banner.textContent;
    const before = socket.sent.length;
    actionButton(root, 'paste').click();
    socket.message({ t: 'access', input: false });
    expect(banner.textContent).not.toBe(agent);
    socket.message({ t: 'access', input: true });
    expect(banner.textContent).toBe(agent);
    expect(banner.hidden).toBe(false);
    resolve('late');
    await flush();
    expect(socket.sent).toHaveLength(before);
  });

  test('resumed defaults to typing enabled until the Mac sends access again', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    socket.message({ t: 'access', input: false });
    socket.closeFromServer();
    await vi.advanceTimersByTimeAsync(1000);
    const next = FakeSocket.instances[1];
    next.open();
    next.message({ t: 'resumed' });
    keyButton(root, 'esc').click();
    expect(parsedMessages(next).at(-1)).toEqual({ t: 'input', pane: '1', data: '\x1b' });
    next.message({ t: 'access', input: false });
    expect(root.querySelector<HTMLElement>('.remote-agent')!.hidden).toBe(false);
    expect(keyButton(root, 'esc').disabled).toBe(true);
  });

  test('the agent banner follows the active pane and live state', async () => {
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    const banner = root.querySelector<HTMLElement>('.remote-agent')!;
    expect(banner.getAttribute('role')).toBe('status');
    expect(banner.textContent).toBe('An agent controls this pane. Typing is paused; approve on the Mac.');
    expect(banner.hidden).toBe(true);
    expect(banner.nextElementSibling?.className).toBe('remote-notice');

    const items = [
      { id: '1', title: 'zsh', agent: true, exited: false },
      { id: '2', title: 'build', agent: false, exited: false },
    ];
    socket.message(panesMessage({ active: '1', items }));
    expect(banner.hidden).toBe(true);
    socket.message(screenMessage({ agent: true }));
    expect(root.dataset.state).toBe('live');
    expect(banner.hidden).toBe(false);

    socket.message(screenMessage({
      seq: 8,
      base: 7,
      changed: [0],
      lines: ['ab'],
      cells: [[0, 0, 'Z', 0xffffff, 0x000000, 0]],
      agent: false,
    }));
    expect(banner.hidden).toBe(true);
    socket.message(screenMessage({
      seq: 9,
      base: 8,
      changed: [0],
      lines: ['ab'],
      cells: [[0, 0, 'Y', 0xffffff, 0x000000, 0]],
      agent: true,
    }));
    expect(banner.hidden).toBe(false);

    socket.message(panesMessage({ active: '2', items }));
    expect(banner.hidden).toBe(true);
    socket.message(screenMessage({ pane: '2', seq: 1, base: 0, agent: true }));
    expect(banner.hidden).toBe(false);
    socket.message({ t: 'end', reason: 'stopped' });
    expect(banner.hidden).toBe(true);
  });

  test('the agent banner reserves a CSS inset while visible and resets it to 0px when hidden', async () => {
    const { root, socket } = await goLive();
    const banner = root.querySelector<HTMLElement>('.remote-agent')!;
    vi.spyOn(banner, 'getBoundingClientRect').mockReturnValue(new DOMRect(0, 0, 320, 34));
    expect(root.style.getPropertyValue('--agent-inset')).toBe('0px');

    socket.message(screenMessage({
      seq: 8,
      base: 7,
      changed: [0],
      lines: ['ab'],
      cells: [[0, 0, 'Z', 0xffffff, 0x000000, 0]],
      agent: true,
    }));
    expect(banner.hidden).toBe(false);
    expect(root.style.getPropertyValue('--agent-inset')).toBe('34px');
    expect(document.documentElement.style.getPropertyValue('--agent-inset')).toBe('34px');

    socket.message(screenMessage({
      seq: 9,
      base: 8,
      changed: [0],
      lines: ['ab'],
      cells: [[0, 0, 'Y', 0xffffff, 0x000000, 0]],
      agent: false,
    }));
    expect(banner.hidden).toBe(true);
    expect(root.style.getPropertyValue('--agent-inset')).toBe('0px');
    expect(document.documentElement.style.getPropertyValue('--agent-inset')).toBe('0px');
  });

  test('ending, closing, failing or disposing clears the Ctrl and Alt latches', async () => {
    const paths: Array<[string, (socket: FakeSocket, handle: RemoteClientHandle) => void]> = [
      ['end', (socket) => socket.message({ t: 'end', reason: 'stopped' })],
      ['close', (socket) => socket.closeFromServer()],
      ['error', (socket) => socket.onerror?.()],
      ['dispose', (_socket, handle) => handle.dispose()],
    ];
    for (const [name, trigger] of paths) {
      FakeSocket.instances = [];
      const { root, handle } = await goLive();
      const socket = FakeSocket.instances[0];
      const ctrl = keyButton(root, 'ctrl');
      const alt = keyButton(root, 'alt');
      ctrl.click();
      alt.click();
      expect(ctrl.getAttribute('aria-pressed'), name).toBe('true');
      expect(alt.getAttribute('aria-pressed'), name).toBe('true');
      trigger(socket, handle);
      expect(ctrl.getAttribute('aria-pressed'), name).toBe('false');
      expect(alt.getAttribute('aria-pressed'), name).toBe('false');
      handle.dispose();
    }
  });

  for (const key of ['up', 'ctrl-c', 'ctrl']) {
    test(`pressing ${key} on another pane cannot send input or set a modifier here`, async () => {
      vi.useFakeTimers();
      const { root, socket } = await goLive();
      const items = [
        { id: '1', title: 'shell', agent: false, exited: false },
        { id: '2', title: 'build', agent: false, exited: false },
      ];
      socket.message(panesMessage({ items }));
      const button = keyButton(root, key);
      const click = () => button.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 1 }));
      const inputs = () => parsedMessages(socket).filter((m) => m.t === 'input' && m.pane === '2');
      button.dispatchEvent(pointerEvent('pointerdown', 20, 20));
      if (key === 'up') vi.advanceTimersByTime(400);
      socket.message(panesMessage({ active: '2', items }));
      button.dispatchEvent(pointerEvent('pointerup', 20, 20));
      click();
      expect(inputs()).toEqual([]);
      if (key === 'ctrl') expect(button.getAttribute('aria-pressed')).toBe('false');
      button.dispatchEvent(pointerEvent('pointerdown', 20, 20));
      button.dispatchEvent(pointerEvent('pointerup', 20, 20));
      click();
      if (key === 'ctrl') expect(button.getAttribute('aria-pressed')).toBe('true');
      else expect(inputs()).toHaveLength(1);
    });
  }

  test('a key-bar press cannot cross a reconnect on the same pane', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const button = keyButton(root, 'ctrl-c');
    button.dispatchEvent(pointerEvent('pointerdown', 20, 20));
    socket.closeFromServer();
    await vi.advanceTimersByTimeAsync(1000);
    const resumed = FakeSocket.instances[1];
    resumed.open();
    resumed.message({ t: 'resumed' });
    resumed.message(panesMessage());
    resumed.message(screenMessage({ seq: 8 }));
    button.dispatchEvent(pointerEvent('pointerup', 20, 20));
    button.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 1 }));
    const inputs = () => parsedMessages(resumed).filter((m) => m.t === 'input');
    expect(inputs()).toEqual([]);
    button.click();
    expect(inputs()).toEqual([{ t: 'input', data: '\x03', pane: '1' }]);
  });

  test('a click without pointer or keyboard events still works after leaving a held arrow', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const up = keyButton(root, 'up');
    const inputs = () => parsedMessages(socket).filter((message) => message.t === 'input');

    up.dispatchEvent(pointerEvent('pointerdown', 0, 0));
    vi.advanceTimersByTime(400);
    up.dispatchEvent(new Event('pointerleave'));
    expect(inputs()).toHaveLength(1);
    up.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 0 }));
    expect(inputs()).toHaveLength(2);
    up.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 1 }));
    expect(inputs()).toHaveLength(2);
  });

  test('a stale arrow hold suppression does not swallow the next keyboard or pointer activation', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const up = keyButton(root, 'up');
    const inputs = () => parsedMessages(socket).filter((message) => message.t === 'input');

    up.dispatchEvent(pointerEvent('pointerdown', 0, 0));
    vi.advanceTimersByTime(400);
    expect(inputs()).toEqual([{ t: 'input', data: '\x1b[A', pane: '1' }]);
    up.dispatchEvent(new Event('pointerleave'));
    vi.advanceTimersByTime(1000);
    expect(inputs()).toHaveLength(1);

    up.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter' }));
    up.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 0 }));
    expect(inputs()).toHaveLength(2);
    up.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 1 }));
    expect(inputs()).toHaveLength(2);
    expect(inputs().at(-1)).toEqual({ t: 'input', data: '\x1b[A', pane: '1' });

    up.dispatchEvent(pointerEvent('pointerdown', 0, 0));
    vi.advanceTimersByTime(400);
    expect(inputs()).toHaveLength(3);
    up.dispatchEvent(new Event('pointerleave'));
    vi.advanceTimersByTime(1000);
    expect(inputs()).toHaveLength(3);

    up.dispatchEvent(pointerEvent('pointerdown', 0, 0));
    up.dispatchEvent(new Event('pointerup'));
    up.dispatchEvent(new Event('click'));
    expect(inputs()).toHaveLength(4);
    expect(inputs().at(-1)).toEqual({ t: 'input', data: '\x1b[A', pane: '1' });
  });

  test('the key bar lists the extended keys in order and sends their bytes', async () => {
    const { root, socket } = await goLive();
    const keys = Array.from(root.querySelectorAll<HTMLButtonElement>('.remote-keybar .remote-key'));
    expect(keys.map((button) => button.dataset.key)).toEqual([
      'esc', 'tab', 'ctrl', 'alt', 'up', 'down', 'left', 'right', 'ctrl-c',
      'home', 'end', 'pgup', 'pgdn', 'pipe', 'tilde', 'slash', 'dash',
    ]);
    expect(keys.map((button) => button.textContent)).toEqual([
      'Esc', 'Tab', 'Ctrl', 'Alt', '\u2191', '\u2193', '\u2190', '\u2192', '^C',
      'Home', 'End', 'PgUp', 'PgDn', '|', '~', '/', '-',
    ]);
    const inputs = () => parsedMessages(socket).filter((message) => message.t === 'input');
    for (const key of ['home', 'end', 'pgup', 'pgdn', 'pipe', 'tilde', 'slash', 'dash']) {
      keyButton(root, key).click();
    }
    expect(inputs()).toEqual([
      { t: 'input', data: '\x1b[H', pane: '1' },
      { t: 'input', data: '\x1b[F', pane: '1' },
      { t: 'input', data: '\x1b[5~', pane: '1' },
      { t: 'input', data: '\x1b[6~', pane: '1' },
      { t: 'input', data: '|', pane: '1' },
      { t: 'input', data: '~', pane: '1' },
      { t: 'input', data: '/', pane: '1' },
      { t: 'input', data: '-', pane: '1' },
    ]);
  });

  test('Alt latches, prefixes ESC, combines with Ctrl and clears after one use', async () => {
    const { root, socket } = await goLive();
    const textarea = root.querySelector('textarea')!;
    const alt = keyButton(root, 'alt');
    const ctrl = keyButton(root, 'ctrl');
    const inputs = () => parsedMessages(socket).filter((message) => message.t === 'input');

    alt.click();
    expect(alt.getAttribute('aria-pressed')).toBe('true');
    expect(alt.classList.contains('active')).toBe(true);
    fireBeforeInput(textarea, 'insertText', 'x');
    expect(inputs()).toEqual([{ t: 'input', data: '\x1bx', pane: '1' }]);
    expect(alt.getAttribute('aria-pressed')).toBe('false');
    expect(alt.classList.contains('active')).toBe(false);
    fireBeforeInput(textarea, 'insertText', 'y');
    expect(inputs().at(-1)).toEqual({ t: 'input', data: 'y', pane: '1' });

    ctrl.click();
    alt.click();
    fireBeforeInput(textarea, 'insertText', 'c');
    expect(inputs().at(-1)).toEqual({ t: 'input', data: '\x1b\x03', pane: '1' });
    expect(ctrl.getAttribute('aria-pressed')).toBe('false');
    expect(alt.getAttribute('aria-pressed')).toBe('false');

    alt.click();
    keyButton(root, 'tilde').click();
    expect(inputs().at(-1)).toEqual({ t: 'input', data: '\x1b~', pane: '1' });
    expect(alt.getAttribute('aria-pressed')).toBe('false');

    alt.click();
    keyButton(root, 'up').click();
    expect(inputs().at(-1)).toEqual({ t: 'input', data: '\x1b\x1b[A', pane: '1' });
    expect(alt.getAttribute('aria-pressed')).toBe('false');

    ctrl.click();
    keyButton(root, 'pipe').click();
    expect(inputs().at(-1)).toEqual({ t: 'input', data: '|', pane: '1' });
    expect(ctrl.getAttribute('aria-pressed')).toBe('false');
  });

  test('switching panes clears the Ctrl and Alt latches', async () => {
    const { root, socket } = await goLive();
    socket.message(panesMessage({
      active: '1',
      items: [
        { id: '1', title: 'zsh', agent: false, exited: false },
        { id: '2', title: 'build', agent: false, exited: false },
      ],
    }));
    const ctrl = keyButton(root, 'ctrl');
    const alt = keyButton(root, 'alt');
    ctrl.click();
    alt.click();
    expect(ctrl.getAttribute('aria-pressed')).toBe('true');
    expect(alt.getAttribute('aria-pressed')).toBe('true');
    actionButton(root, 'next-pane').click();
    expect(ctrl.getAttribute('aria-pressed')).toBe('false');
    expect(alt.getAttribute('aria-pressed')).toBe('false');
    fireBeforeInput(root.querySelector('textarea')!, 'insertText', 'z');
    expect(parsedMessages(socket).filter((message) => message.t === 'input')).toEqual([
      { t: 'input', data: 'z', pane: '2' },
    ]);
  });

  test('holding an arrow key repeats after 400 ms then every 80 ms and suppresses the following click', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const up = keyButton(root, 'up');
    const inputs = () => parsedMessages(socket).filter((message) => message.t === 'input');

    up.dispatchEvent(pointerEvent('pointerdown', 0, 0));
    expect(inputs()).toHaveLength(0);
    vi.advanceTimersByTime(399);
    expect(inputs()).toHaveLength(0);
    vi.advanceTimersByTime(1);
    expect(inputs()).toEqual([{ t: 'input', data: '\x1b[A', pane: '1' }]);
    vi.advanceTimersByTime(79);
    expect(inputs()).toHaveLength(1);
    vi.advanceTimersByTime(1);
    expect(inputs()).toHaveLength(2);
    vi.advanceTimersByTime(160);
    expect(inputs()).toHaveLength(4);

    up.dispatchEvent(new Event('pointerup'));
    up.dispatchEvent(new Event('click'));
    expect(inputs()).toHaveLength(4);
    vi.advanceTimersByTime(1000);
    expect(inputs()).toHaveLength(4);
    up.click();
    expect(inputs()).toHaveLength(5);
  });

  test('only the four arrow keys repeat on hold', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const inputs = () => parsedMessages(socket).filter((message) => message.t === 'input');
    const home = keyButton(root, 'home');
    home.dispatchEvent(pointerEvent('pointerdown', 0, 0));
    expect(inputs()).toHaveLength(0);
    home.click();
    expect(inputs()).toEqual([{ t: 'input', data: '\x1b[H', pane: '1' }]);

    const arrows: Array<[string, string]> = [
      ['up', '\x1b[A'],
      ['down', '\x1b[B'],
      ['left', '\x1b[D'],
      ['right', '\x1b[C'],
    ];
    for (const [name, bytes] of arrows) {
      const button = keyButton(root, name);
      const before = inputs().length;
      button.dispatchEvent(pointerEvent('pointerdown', 0, 0));
      expect(inputs().slice(before)).toHaveLength(0);
      vi.advanceTimersByTime(400);
      expect(inputs().slice(before)).toEqual([{ t: 'input', data: bytes, pane: '1' }]);
      button.dispatchEvent(new Event('pointerup'));
      vi.advanceTimersByTime(1000);
      expect(inputs().slice(before)).toHaveLength(1);
    }
  });

  test('a held arrow stops on pointercancel, pointerleave, blur, pane switch and end', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const up = keyButton(root, 'up');
    const inputs = () => parsedMessages(socket).filter((message) => message.t === 'input');
    const start = (): void => { up.dispatchEvent(pointerEvent('pointerdown', 0, 0)); };

    start();
    expect(inputs()).toHaveLength(0);
    vi.advanceTimersByTime(400);
    expect(inputs()).toHaveLength(1);
    up.dispatchEvent(new Event('pointercancel'));
    vi.advanceTimersByTime(1000);
    expect(inputs()).toHaveLength(1);

    start();
    vi.advanceTimersByTime(400);
    expect(inputs()).toHaveLength(2);
    up.dispatchEvent(new Event('pointerleave'));
    vi.advanceTimersByTime(1000);
    expect(inputs()).toHaveLength(2);

    start();
    vi.advanceTimersByTime(400);
    expect(inputs()).toHaveLength(3);
    up.dispatchEvent(new Event('blur'));
    vi.advanceTimersByTime(1000);
    expect(inputs()).toHaveLength(3);

    start();
    vi.advanceTimersByTime(400);
    expect(inputs()).toHaveLength(4);
    window.dispatchEvent(new Event('blur'));
    vi.advanceTimersByTime(1000);
    expect(inputs()).toHaveLength(4);

    socket.message(panesMessage({
      active: '1',
      items: [
        { id: '1', title: 'zsh', agent: false, exited: false },
        { id: '2', title: 'build', agent: false, exited: false },
      ],
    }));
    start();
    vi.advanceTimersByTime(400);
    expect(inputs()).toHaveLength(5);
    actionButton(root, 'next-pane').click();
    vi.advanceTimersByTime(1000);
    expect(inputs()).toHaveLength(5);

    start();
    vi.advanceTimersByTime(400);
    expect(inputs()).toHaveLength(6);
    expect(inputs().at(-1)).toEqual({ t: 'input', data: '\x1b[A', pane: '2' });
    socket.message({ t: 'end', reason: 'stopped' });
    vi.advanceTimersByTime(1000);
    expect(inputs()).toHaveLength(6);
  });

  test('an arrow tap sends once through click and a cancelled scroll sends nothing', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const left = keyButton(root, 'left');
    const inputs = () => parsedMessages(socket).filter((message) => message.t === 'input');

    left.dispatchEvent(pointerEvent('pointerdown', 0, 0));
    expect(inputs()).toHaveLength(0);
    vi.advanceTimersByTime(100);
    left.dispatchEvent(new Event('pointerup'));
    left.dispatchEvent(new Event('click'));
    expect(inputs()).toEqual([{ t: 'input', data: '\x1b[D', pane: '1' }]);

    left.dispatchEvent(pointerEvent('pointerdown', 0, 0));
    left.dispatchEvent(new Event('pointercancel'));
    vi.advanceTimersByTime(1000);
    expect(inputs()).toHaveLength(1);
  });

  test('stores the resume token on resume and clears it on end', async () => {
    const { root, socket, storage } = await goLive();
    expect(storage.data.get('akitty-remote-resume')).toBe(RESUME_TOKEN);
    expect(storage.data.get('akitty-remote-secret')).toBe(SECRET);
    expect(Number(storage.data.get('akitty-remote-ends-at'))).toBeGreaterThanOrEqual(Date.now() + 119000);
    expect(storage.data.has('akitty-remote-grace')).toBe(false);
    expect(root.dataset.state).toBe('live');
    socket.message({ t: 'end', reason: 'stopped' });
    expect(root.dataset.state).toBe('ended');
    expect(storage.data.has('akitty-remote-resume')).toBe(false);
    expect(storage.data.size).toBe(0);
  });

  test('a URL pairing token clears any stored resume token and still pairs normally', async () => {
    const { root, calls, fetchCalls, storage } = setup({
      token: 'p'.repeat(42) + 'A',
      resumeToken: 'o'.repeat(43),
    });
    await flush();
    expect(storage.data.has('akitty-remote-resume')).toBe(false);
    expect(storage.data.size).toBe(0);
    expect(calls).toContain('fetch');
    expect(fetchCalls).toHaveLength(1);
    expect(fetchCalls[0].url).toBe('/pair');
    expect(root.textContent).toContain('Confirm on your Mac: 123456');
  });

  test.each(['', 'invalid'])('reload with a missing or invalid secret (%s) ends locally', (secret) => {
    const storage = memoryStorage({ 'akitty-remote-resume': RESUME_TOKEN, 'akitty-remote-secret': secret });
    const { root, fetchCalls } = setup({ noHash: true, storage });
    expect(root.dataset.state).toBe('ended');
    expect(root.textContent).toContain('Scan a new QR code on the Mac to reconnect.');
    expect(fetchCalls).toHaveLength(0);
    expect(FakeSocket.instances).toHaveLength(0);
    expect(storage.data.size).toBe(0);
  });

  test('the share end is measured from each resume, including when the limit is shortened', async () => {
    vi.useFakeTimers();
    const { root, socket, storage } = await goLive();
    const key = 'akitty-remote-ends-at';
    const now = Date.now();
    expect(storage.data.get(key)).toBe(String(now + 120000));
    vi.setSystemTime(now + 30000);
    socket.message({ t: 'resume', token: RESUME_TOKEN, grace: 3600 });
    expect(storage.data.get(key)).toBe(String(now + 3630000));
    vi.setSystemTime(now + 1800000);
    socket.message({ t: 'resume', token: RESUME_TOKEN, grace: 120 });
    expect(storage.data.get(key)).toBe(String(now + 1920000));
    vi.setSystemTime(now + 1919000);
    socket.closeFromServer();
    expect(storage.data.get(key)).toBe(String(now + 1920000));
    expect(storage.data.has('akitty-remote-reconnect-deadline')).toBe(false);
    await vi.advanceTimersByTimeAsync(999);
    expect(root.dataset.state).toBe('reconnecting');
    await vi.advanceTimersByTimeAsync(1);
    await expectLastTryThenEnd(root);
  });

  test.each(['garbage', '-1', 'Infinity', 'too far', ''])('reload bounds a bad saved end (%s) across reloads', async (bad) => {
    vi.useFakeTimers();
    const now = Date.now();
    const storage = memoryStorage({
      'akitty-remote-resume': RESUME_TOKEN,
      'akitty-remote-secret': SECRET,
      'akitty-remote-ends-at': bad === 'too far' ? String(now + 259200001) : bad,
      'akitty-remote-grace': '259200',
      'akitty-remote-reconnect-deadline': String(now + 99999999),
    });
    const first = setup({ noHash: true, storage });
    expect(storage.data.get('akitty-remote-ends-at')).toBe(String(now + 120000));
    expect(storage.data.size).toBe(3);
    first.handle.dispose();
    vi.setSystemTime(now + 119999);
    const { root } = setup({ noHash: true, storage });
    expect(root.dataset.state).toBe('reconnecting');
    await vi.advanceTimersByTimeAsync(1);
    await expectLastTryThenEnd(root);
  });

  test('a missing grace resets the limit and a wake past it tries once more', async () => {
    vi.useFakeTimers();
    const { root, socket, storage } = await goLive();
    socket.message({ t: 'resume', token: RESUME_TOKEN, grace: 3600 });
    vi.setSystemTime(Date.now() + 5000);
    socket.message({ t: 'resume', token: RESUME_TOKEN });
    expect(storage.data.get('akitty-remote-ends-at')).toBe(String(Date.now() + 120000));
    vi.setSystemTime(Date.now() + 120000);
    window.dispatchEvent(new Event('pageshow'));
    expect(FakeSocket.instances).toHaveLength(2);
    await expectLastTryThenEnd(root);
    expect(storage.data.size).toBe(0);
  });

  test('the long wait hint appears even with an open attempt and clears on resume', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    socket.message({ t: 'resume', token: RESUME_TOKEN, grace: 3600 });
    vi.setSystemTime(Date.now() + 600000);
    socket.closeFromServer();
    const detail = root.querySelector<HTMLElement>('.remote-detail')!;
    await vi.advanceTimersByTimeAsync(1000);
    const next = FakeSocket.instances[1];
    next.open();
    await vi.advanceTimersByTimeAsync(118999);
    expect(detail.hidden).toBe(true);
    await vi.advanceTimersByTimeAsync(1);
    expect(detail.hidden).toBe(false);
    expect(detail.textContent).toBe('Still trying. Check that your Mac is awake, online and still sharing.');
    next.message({ t: 'resumed' });
    expect(detail.hidden).toBe(true);
    expect(detail.textContent).toBe('');
    next.closeFromServer();
    expect(detail.hidden).toBe(true);
    await vi.advanceTimersByTimeAsync(1000);
    expect(FakeSocket.instances).toHaveLength(3);
  });

  test('updated grace survives reload, slows retries after two minutes and expires across sleep', async () => {
    vi.useFakeTimers();
    const { handle, socket, storage } = await goLive();
    socket.message({ t: 'resume', token: RESUME_TOKEN, grace: 600 });
    socket.message({ t: 'resume', token: RESUME_TOKEN, grace: 259200 });
    socket.message({ t: 'resume', token: RESUME_TOKEN, grace: 259201 });
    const drop = Date.now();
    socket.closeFromServer();
    handle.dispose();
    vi.setSystemTime(drop + 120000);
    const { root } = setup({ noHash: true, storage });
    expect(root.dataset.state).toBe('reconnecting');
    const detail = root.querySelector<HTMLElement>('.remote-detail')!;
    expect(detail.hidden).toBe(true);
    FakeSocket.instances[1].closeFromServer();
    await vi.advanceTimersByTimeAsync(999);
    expect(FakeSocket.instances).toHaveLength(2);
    await vi.advanceTimersByTimeAsync(1);
    expect(FakeSocket.instances).toHaveLength(3);
    vi.setSystemTime(drop + 240000);
    FakeSocket.instances[2].closeFromServer();
    expect(detail.hidden).toBe(false);
    await vi.advanceTimersByTimeAsync(29999);
    expect(FakeSocket.instances).toHaveLength(3);
    await vi.advanceTimersByTimeAsync(1);
    expect(FakeSocket.instances).toHaveLength(4);
    FakeSocket.instances[3].closeFromServer();
    window.dispatchEvent(new Event('online'));
    expect(FakeSocket.instances).toHaveLength(5);
    vi.setSystemTime(drop + 259200000);
    window.dispatchEvent(new Event('pageshow'));
    await expectLastTryThenEnd(root);
    expect(storage.data.size).toBe(0);
  });

  test('reload without a hash resumes from the stored token without pairing', async () => {
    const { root, calls, fetchCalls, storage } = setup({ noHash: true, resumeToken: RESUME_TOKEN });
    await flush();
    expect(calls).not.toContain('fetch');
    expect(fetchCalls).toHaveLength(0);
    expect(root.dataset.state).toBe('reconnecting');
    expect(root.textContent).toContain('Reconnecting…');
    expect(FakeSocket.instances).toHaveLength(1);
    const socket = FakeSocket.instances[0];
    socket.open();
    expect(parsedMessages(socket)).toEqual([{ t: 'hello', resume: RESUME_TOKEN, v: 2 }]);
    expect(root.dataset.state).toBe('reconnecting');

    socket.message({ t: 'resumed' });
    expect(root.dataset.state).toBe('live');
    expect(root.querySelector<HTMLElement>('.remote-status')!.hidden).toBe(true);
    socket.message(panesMessage());
    socket.message(screenMessage());
    expect(parsedMessages(socket)).toContainEqual({ t: 'ack', seq: 7 });
    expect(storage.data.get('akitty-remote-resume')).toBe(RESUME_TOKEN);
  });

  test('a close while live shows the reconnect overlay, blocks input, and backs off 1/2/4/8/8 s', async () => {
    vi.useFakeTimers();
    const { root, socket, storage } = await goLive();
    const items = [
      { id: '1', title: 'zsh', agent: false, exited: false },
      { id: '2', title: 'build', agent: false, exited: false },
    ];
    socket.message(panesMessage({ active: '1', items }));
    const textarea = root.querySelector<HTMLTextAreaElement>('.remote-input')!;
    const history = actionButton(root, 'history');
    const paste = actionButton(root, 'paste');
    const next = actionButton(root, 'next-pane');
    const oldSent = socket.sent.length;

    socket.closeFromServer();
    expect(root.dataset.state).toBe('reconnecting');
    expect(root.textContent).toContain('Reconnecting…');
    expect(root.querySelector<HTMLElement>('.remote-status')!.hidden).toBe(false);

    textarea.value = 'draft';
    fireBeforeInput(textarea, 'insertText', 'x');
    expect(textarea.value).toBe('');
    keyButton(root, 'esc').click();
    keyButton(root, 'ctrl').click();
    expect(keyButton(root, 'ctrl').getAttribute('aria-pressed')).toBe('false');
    history.click();
    next.click();
    paste.click();
    await flush();
    expect(socket.sent).toHaveLength(oldSent);

    expect(FakeSocket.instances).toHaveLength(1);
    await vi.advanceTimersByTimeAsync(999);
    expect(FakeSocket.instances).toHaveLength(1);
    await vi.advanceTimersByTimeAsync(1);
    expect(FakeSocket.instances).toHaveLength(2);

    let count = 2;
    for (const delay of [2000, 4000, 8000, 8000]) {
      FakeSocket.instances[count - 1].closeFromServer();
      await vi.advanceTimersByTimeAsync(delay - 1);
      expect(FakeSocket.instances).toHaveLength(count);
      await vi.advanceTimersByTimeAsync(1);
      count++;
      expect(FakeSocket.instances).toHaveLength(count);
    }
    expect(FakeSocket.instances).toHaveLength(6);
    expect(storage.data.get('akitty-remote-resume')).toBe(RESUME_TOKEN);
  });

  test('visibilitychange triggers one immediate reconnect attempt and ignores stale socket events', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    socket.closeFromServer();
    expect(root.dataset.state).toBe('reconnecting');
    expect(FakeSocket.instances).toHaveLength(1);

    document.dispatchEvent(new Event('visibilitychange'));
    expect(FakeSocket.instances).toHaveLength(2);
    document.dispatchEvent(new Event('visibilitychange'));
    expect(FakeSocket.instances).toHaveLength(2);

    socket.message(screenMessage({ seq: 99 }));
    socket.closeFromServer({ code: 1000, reason: 'replaced' });
    socket.onerror?.();
    expect(root.dataset.state).toBe('reconnecting');
    expect(FakeSocket.instances).toHaveLength(2);

    await vi.advanceTimersByTimeAsync(1000);
    expect(FakeSocket.instances).toHaveLength(2);
    expect(root.dataset.state).toBe('reconnecting');
  });

  test('resumed hides the overlay, keeps the buffer, and a full frame replaces it', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const textarea = root.querySelector<HTMLTextAreaElement>('.remote-input')!;
    socket.closeFromServer();
    textarea.value = 'draft';
    fireBeforeInput(textarea, 'insertText', 'queued?');
    await vi.advanceTimersByTimeAsync(1000);
    expect(FakeSocket.instances).toHaveLength(2);
    const resumedSocket = FakeSocket.instances[1];
    resumedSocket.open();
    expect(parsedMessages(resumedSocket)).toEqual([{ t: 'hello', resume: RESUME_TOKEN, v: 2 }]);
    resumedSocket.message({ t: 'resumed' });
    expect(root.dataset.state).toBe('live');
    expect(root.querySelector<HTMLElement>('.remote-status')!.hidden).toBe(true);
    expect(root.querySelector<HTMLElement>('.remote-topbar')!.hidden).toBe(false);

    const before = resumedSocket.sent.length;
    resumedSocket.message(screenMessage({
      pane: '1',
      seq: 8,
      base: 7,
      changed: [0],
      lines: ['ab'],
      cells: [[0, 0, 'Z', 0xffffff, 0x000000, 0]],
    }));
    expect(resumedSocket.sent.slice(before).map((data) => JSON.parse(data))).toEqual([{ t: 'ack', seq: 8 }]);

    const afterDelta = resumedSocket.sent.length;
    resumedSocket.message(screenMessage({
      pane: '1',
      seq: 9,
      base: 0,
      lines: ['new1', 'new2'],
      cells: [[0, 0, 'N', 0xffffff, 0x000000, 0]],
    }));
    expect(resumedSocket.sent.slice(afterDelta).map((data) => JSON.parse(data))).toEqual([{ t: 'ack', seq: 9 }]);
    const sent = parsedMessages(resumedSocket);
    expect(sent.filter((message) => message.t === 'input' || message.t === 'paste' || message.t === 'select')).toEqual([]);
    expect(root.dataset.state).toBe('live');
  });

  test('resumed keeps the previous screen when only a scrollback notice follows', async () => {
    vi.useFakeTimers();
    let context: any = null;
    const originalGetContext = HTMLCanvasElement.prototype.getContext;
    vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockImplementation(function (this: HTMLCanvasElement, type: string, options?: any) {
      const result = (originalGetContext as any).call(this, type, options);
      if (type === '2d' && this.className === 'remote-canvas') context = result;
      return result;
    } as any);
    const { root, socket } = await goLive();
    expect(context).not.toBeNull();
    const clearRect = vi.spyOn(context, 'clearRect');
    socket.closeFromServer();
    await vi.advanceTimersByTimeAsync(1000);
    const resumedSocket = FakeSocket.instances[1];
    resumedSocket.open();
    clearRect.mockClear();
    resumedSocket.message({ t: 'resumed' });
    resumedSocket.message({ t: 'notice', text: 'The Mac is showing scrollback. The phone view is paused.' });
    expect(root.dataset.state).toBe('live');
    expect(root.querySelector<HTMLElement>('.remote-notice')!.textContent).toContain('scrollback');
    expect(clearRect).not.toHaveBeenCalled();
    const before = resumedSocket.sent.length;
    resumedSocket.message(screenMessage({
      pane: '1',
      seq: 8,
      base: 7,
      changed: [0],
      lines: ['ab'],
      cells: [[0, 0, 'Z', 0xffffff, 0x000000, 0]],
    }));
    expect(resumedSocket.sent.slice(before).map((data) => JSON.parse(data))).toEqual([{ t: 'ack', seq: 8 }]);
  });

  test('a live screen lock follows interaction without resetting the idle timer on each event', async () => {
    const { request } = installScreenLock();
    const { socket, root } = await goLive();
    socket.message({ t: 'resume', token: RESUME_TOKEN, grace: 3600 });
    await flush();
    expect(request).toHaveBeenCalledWith('screen');
    const lock = await request.mock.results[0].value;
    await vi.advanceTimersByTimeAsync(300000);
    const element = root.querySelector('.remote-input')!;
    element.dispatchEvent(new Event('pointerdown', { bubbles: true }));
    const timers = vi.spyOn(globalThis, 'setTimeout');
    for (let i = 0; i < 100; i++) document.dispatchEvent(new Event('pointermove'));
    expect(timers).not.toHaveBeenCalled();
    timers.mockRestore();
    expect(request).toHaveBeenCalledOnce();
    await vi.advanceTimersByTimeAsync(599999);
    expect(lock.release).not.toHaveBeenCalled();
    await vi.advanceTimersByTimeAsync(1);
    expect(lock.release).toHaveBeenCalledOnce();
    document.dispatchEvent(new Event('keydown'));
    await flush();
    expect(request).toHaveBeenCalledTimes(2);
    const next = await request.mock.results[1].value;
    socket.closeFromServer();
    expect(next.release).toHaveBeenCalledOnce();
    document.dispatchEvent(new Event('pointerdown'));
    await vi.advanceTimersByTimeAsync(1000);
    expect(request).toHaveBeenCalledTimes(2);
    const resume = FakeSocket.instances[1];
    resume.open();
    resume.message({ t: 'resumed' });
    await flush();
    expect(request).toHaveBeenCalledTimes(3);
    const resumed = await request.mock.results[2].value;
    resume.message({ t: 'end', reason: 'stopped' });
    expect(resumed.release).toHaveBeenCalledOnce();
    document.dispatchEvent(new Event('keydown'));
    expect(request).toHaveBeenCalledTimes(3);
  });

  test('returning to the page after a long sleep holds the screen on again', async () => {
    const { request, visibility } = installScreenLock();
    const { socket } = await goLive();
    socket.message({ t: 'resume', token: RESUME_TOKEN, grace: 3600 });
    document.dispatchEvent(new Event('pointerdown'));
    await flush();
    visibility.mockReturnValue('hidden');
    await wakeVisible();
    vi.setSystemTime(Date.now() + 600000);
    visibility.mockReturnValue('visible');
    await wakeVisible();
    const next = FakeSocket.instances[1];
    next.open();
    next.message({ t: 'resumed' });
    await flush();
    const held = await request.mock.results.at(-1)!.value;
    expect(held.release).not.toHaveBeenCalled();
    await vi.advanceTimersByTimeAsync(600000);
    expect(held.release).toHaveBeenCalledOnce();
  });

  test('a visible active page reacquires once after hiding and releases on dispose', async () => {
    const { request, visibility } = installScreenLock();
    const { handle } = await goLive();
    document.dispatchEvent(new Event('keydown'));
    await flush();
    const first = await request.mock.results[0].value;
    visibility.mockReturnValue('hidden');
    await wakeVisible();
    expect(first.release).toHaveBeenCalledOnce();
    visibility.mockReturnValue('visible');
    await wakeVisible();
    window.dispatchEvent(new Event('pageshow'));
    expect(request).toHaveBeenCalledTimes(2);
    const second = await request.mock.results[1].value;
    handle.dispose();
    expect(second.release).toHaveBeenCalledOnce();
    document.dispatchEvent(new Event('pointerdown'));
    expect(request).toHaveBeenCalledTimes(2);
  });

  test.each(['dispose', 'hidden', 'idle', 'reconnect', 'end', 'hide and return'])(
    'releases a late screen lock after %s without overlapping requests', async (action) => {
      const { request, visibility, sentinel } = installScreenLock();
      const pending = Promise.withResolvers<ReturnType<typeof sentinel>>();
      const release = Promise.withResolvers<void>();
      request.mockReturnValueOnce(pending.promise);
      const { handle, socket } = await goLive();
      document.dispatchEvent(new Event('pointerdown'));
      document.dispatchEvent(new Event('keydown'));
      expect(request).toHaveBeenCalledOnce();
      if (action === 'dispose') handle.dispose();
      if (action === 'reconnect') socket.closeFromServer();
      if (action === 'end') socket.message({ t: 'end', reason: 'stopped' });
      if (action === 'idle') await vi.advanceTimersByTimeAsync(600000);
      if (action.startsWith('hid')) {
        visibility.mockReturnValue('hidden');
        await wakeVisible();
        if (action === 'hide and return') {
          visibility.mockReturnValue('visible');
          await wakeVisible();
        }
      }
      const lock = sentinel();
      lock.release.mockReturnValueOnce(release.promise);
      pending.resolve(lock);
      await flush();
      expect(lock.release).toHaveBeenCalledOnce();
      expect(request).toHaveBeenCalledOnce();
      release.resolve();
      await flush();
      expect(request).toHaveBeenCalledTimes(action === 'hide and return' ? 2 : 1);
    }
  );

  test.each(['missing', 'refused'])('typing stays available with a %s screen lock API', async kind => {
    const { request } = installScreenLock();
    if (kind === 'missing') Object.defineProperty(navigator, 'wakeLock', { configurable: true, value: undefined });
    else request.mockRejectedValue(new Error('permission denied'));
    const { root, socket } = await goLive();
    document.dispatchEvent(new Event('keydown'));
    await flush();
    expect(request).toHaveBeenCalledTimes(kind === 'missing' ? 0 : 1);
    keyButton(root, 'esc').click();
    expect(parsedMessages(socket).at(-1)).toEqual({ t: 'input', pane: '1', data: '\x1b' });
    expect(root.dataset.state).toBe('live');
  });

  test('thirty minutes asleep resumes immediately with fresh keys and the selected pane', async () => {
    vi.useFakeTimers();
    const { root, storage } = setup({ encrypted: true });
    await vi.waitFor(() => expect(FakeSocket.instances).toHaveLength(1));
    const socket = FakeSocket.instances[0];
    const first = mac(socket);
    first.send(panesMessage({ active: '2', items: [
      { id: '1', title: 'shell', agent: false, exited: false },
      { id: '2', title: 'build', agent: false, exited: false },
    ] }));
    first.send(screenMessage({ pane: '2', title: 'build' }));
    first.send({ t: 'resume', token: RESUME_TOKEN, grace: 3600 });
    await vi.waitFor(() => expect(storage.data.has('akitty-remote-ends-at')).toBe(true));
    const visible = vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('hidden');
    document.dispatchEvent(new Event('visibilitychange'));
    const sent = socket.sent.length;
    vi.setSystemTime(Date.now() + 1800000);
    visible.mockReturnValue('visible');
    document.dispatchEvent(new Event('visibilitychange'));
    expect(socket.closed).toBe(true);
    expect(socket.sent).toHaveLength(sent);
    expect(FakeSocket.instances).toHaveLength(2);
    const next = FakeSocket.instances[1];
    const second = mac(next);
    expect(second.nonce).not.toBe(first.nonce);
    await vi.waitFor(() => expect(next.sent).toHaveLength(2));
    expect(second.read(0)).toEqual({ t: 'hello', resume: RESUME_TOKEN, v: 2 });
    second.send({ t: 'resumed' });
    await vi.waitFor(() => expect(root.dataset.state).toBe('live'));
    expect(root.querySelector('.remote-title')!.textContent).toContain('build');
    keyButton(root, 'esc').click();
    await vi.waitFor(() => expect(next.sent).toHaveLength(3));
    expect(second.read(1)).toEqual({ t: 'input', pane: '2', data: '\x1b' });
  });

  test.each(['online', 'pageshow'])('%s uses the most recent frame and skips the ping at 45 seconds', async event => {
    vi.useFakeTimers();
    const { socket } = await goLive();
    vi.setSystemTime(Date.now() + 30000);
    socket.message({ t: 'notice', text: 'connected' });
    vi.setSystemTime(Date.now() + 44999);
    window.dispatchEvent(new Event(event));
    expect(parsedMessages(socket).at(-1)).toEqual({ t: 'ping' });
    const sent = socket.sent.length;
    vi.setSystemTime(Date.now() + 1);
    window.dispatchEvent(new Event(event));
    expect(socket.sent).toHaveLength(sent);
    expect(FakeSocket.instances).toHaveLength(2);
    window.dispatchEvent(new Event(event));
    expect(FakeSocket.instances).toHaveLength(2);
  });

  test('wake pings an open live socket and reconnects when no pong arrives within 3 s', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    const pings = () => parsedMessages(socket).filter((message) => message.t === 'ping');
    document.dispatchEvent(new Event('visibilitychange'));
    expect(pings()).toHaveLength(1);
    expect(FakeSocket.instances).toHaveLength(1);
    socket.message({ t: 'pong' });
    await vi.advanceTimersByTimeAsync(3000);
    expect(root.dataset.state).toBe('live');
    expect(FakeSocket.instances).toHaveLength(1);

    document.dispatchEvent(new Event('visibilitychange'));
    expect(pings()).toHaveLength(2);
    await vi.advanceTimersByTimeAsync(2999);
    expect(root.dataset.state).toBe('live');
    await vi.advanceTimersByTimeAsync(1);
    expect(root.dataset.state).toBe('reconnecting');
    expect(FakeSocket.instances).toHaveLength(2);
  });

  for (const event of ['wake connecting', 'wake open', 'open']) {
    test(`an overdue reconnect ends after one last try when ${event} runs before the deadline timer`, async () => {
      vi.useFakeTimers();
      const { root, socket, storage } = await goLive();
      socket.closeFromServer();
      await vi.advanceTimersByTimeAsync(1000);
      const resume = FakeSocket.instances[1];
      if (event === 'wake open') resume.open();
      vi.setSystemTime(Date.now() + 120000);
      if (event.startsWith('wake')) await wakeVisible();
      if (event === 'open') resume.open();
      await expectLastTryThenEnd(root);
      expect(storage.data.has('akitty-remote-resume')).toBe(false);
      const count = FakeSocket.instances.length;
      expect(FakeSocket.instances.slice(1).every((s) => s.closed)).toBe(true);
      await vi.advanceTimersByTimeAsync(120000);
      expect(FakeSocket.instances).toHaveLength(count);
    });
  }

  test('a phone asleep past its known end returns to a share the Mac extended meanwhile', async () => {
    const { visibility } = installScreenLock();
    const { root, socket, storage } = await goLive();
    socket.message({ t: 'resume', token: RESUME_TOKEN, grace: 3600 });
    visibility.mockReturnValue('hidden');
    await wakeVisible();
    socket.closeFromServer();
    await vi.advanceTimersByTimeAsync(2 * 3600000);
    expect(root.dataset.state).toBe('reconnecting');
    const before = FakeSocket.instances.length;
    visibility.mockReturnValue('visible');
    await wakeVisible();
    expect(FakeSocket.instances).toHaveLength(before + 1);
    const back = FakeSocket.instances[before];
    back.open();
    back.message({ t: 'resumed' });
    back.message({ t: 'resume', token: RESUME_TOKEN, grace: 6 * 3600 });
    expect(root.dataset.state).toBe('live');
    expect(storage.data.get('akitty-remote-ends-at')).toBe(String(Date.now() + 6 * 3600000));
    await vi.advanceTimersByTimeAsync(20000);
    expect(root.dataset.state).toBe('live');
  });

  test('gives up at the 120 s reconnect deadline, ends the session and clears the token', async () => {
    vi.useFakeTimers();
    const { root, storage } = await goLive();
    const socket = FakeSocket.instances[0];
    socket.closeFromServer();
    await vi.advanceTimersByTimeAsync(120000);
    await expectLastTryThenEnd(root);
    expect(root.textContent).toContain('Session ended');
    expect(root.textContent).toContain('Scan a new QR code on the Mac to reconnect.');
    expect(storage.data.has('akitty-remote-resume')).toBe(false);
    const attempts = FakeSocket.instances.length;
    expect(FakeSocket.instances.slice(1).every((s) => s.closed && s.sent.length === 0)).toBe(true);

    document.dispatchEvent(new Event('visibilitychange'));
    await vi.advanceTimersByTimeAsync(60000);
    expect(FakeSocket.instances).toHaveLength(attempts);
  });

  for (const elapsed of [90000, 121000]) {
    test(`reloading after ${elapsed} ms cannot extend the current reconnect window`, async () => {
      vi.useFakeTimers();
      const { socket, handle, storage } = await goLive();
      socket.closeFromServer();
      handle.dispose();
      vi.setSystemTime(Date.now() + elapsed);
      const { root } = setup({ noHash: true, storage });
      if (elapsed < 120000) {
        expect(root.dataset.state).toBe('reconnecting');
        await vi.advanceTimersByTimeAsync(120000 - elapsed - 1);
        expect(root.dataset.state).toBe('reconnecting');
        await vi.advanceTimersByTimeAsync(1);
      }
      await expectLastTryThenEnd(root);
      expect(storage.data.size).toBe(0);
    });
  }

  test('a successful resume preserves the share end until the Mac updates it', async () => {
    vi.useFakeTimers();
    const { socket, handle, storage } = await goLive();
    const expires = Date.now() + 120000;
    socket.closeFromServer();
    await vi.advanceTimersByTimeAsync(1000);
    const resume = FakeSocket.instances[1];
    resume.open();
    resume.message({ t: 'resumed' });
    expect(Number(storage.data.get('akitty-remote-ends-at'))).toBe(expires);
    handle.dispose();
    vi.setSystemTime(Date.now() + 125000);
    const { root } = setup({ noHash: true, storage });
    await expectLastTryThenEnd(root);
  });

  test('reload resume gives up at the deadline measured from page load', async () => {
    vi.useFakeTimers();
    const { root, storage } = setup({ noHash: true, resumeToken: RESUME_TOKEN });
    await flush();
    const socket = FakeSocket.instances[0];
    socket.closeFromServer();
    await vi.advanceTimersByTimeAsync(120000);
    await expectLastTryThenEnd(root);
    expect(root.textContent).toContain('Scan a new QR code on the Mac to reconnect.');
    expect(storage.data.has('akitty-remote-resume')).toBe(false);
  });

  test('a close with reason replaced ends immediately and clears the token', async () => {
    vi.useFakeTimers();
    const { root, storage } = await goLive();
    const socket = FakeSocket.instances[0];
    socket.closeFromServer({ code: 1000, reason: 'replaced' });
    expect(root.dataset.state).toBe('ended');
    expect(root.textContent).toContain('Session ended');
    expect(root.textContent).toContain('This page was replaced by another connection.');
    expect(storage.data.has('akitty-remote-resume')).toBe(false);
    await vi.advanceTimersByTimeAsync(1000);
    expect(FakeSocket.instances).toHaveLength(1);
  });

  test('a live 1008 protocol close ends the session instead of reconnecting', async () => {
    vi.useFakeTimers();
    const { root, socket, storage } = await goLive();
    socket.closeFromServer({ code: 1008, reason: 'malformed' });
    expect(root.dataset.state).toBe('ended');
    expect(root.textContent).toContain('Session ended');
    expect(storage.data.has('akitty-remote-resume')).toBe(false);
    await vi.advanceTimersByTimeAsync(5000);
    expect(FakeSocket.instances).toHaveLength(1);
  });

  test('a 1008 close during a resume attempt stays on the reconnect path', async () => {
    vi.useFakeTimers();
    const { root, socket, storage } = await goLive();
    socket.closeFromServer();
    await vi.advanceTimersByTimeAsync(1000);
    expect(FakeSocket.instances).toHaveLength(2);
    FakeSocket.instances[1].closeFromServer({ code: 1008, reason: 'hello required' });
    expect(root.dataset.state).toBe('reconnecting');
    expect(storage.data.get('akitty-remote-resume')).toBe(RESUME_TOKEN);
    await vi.advanceTimersByTimeAsync(2000);
    expect(FakeSocket.instances).toHaveLength(3);
  });

  test('a live close with no known resume token ends immediately', async () => {
    vi.useFakeTimers();
    const { root, storage } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    socket.message(panesMessage());
    socket.message(screenMessage());
    expect(root.dataset.state).toBe('live');
    expect(storage.data.has('akitty-remote-resume')).toBe(false);
    socket.closeFromServer();
    expect(root.dataset.state).toBe('ended');
    expect(root.textContent).toContain('Scan a new QR code on the Mac to reconnect.');
    expect(storage.data.has('akitty-remote-resume')).toBe(false);
    await vi.advanceTimersByTimeAsync(5000);
    expect(FakeSocket.instances).toHaveLength(1);
  });

  test('keeps the resume token in memory when storage throws', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive({ storageThrows: true });
    expect(root.dataset.state).toBe('live');
    socket.closeFromServer();
    await vi.advanceTimersByTimeAsync(1000);
    expect(FakeSocket.instances).toHaveLength(2);
    const resumedSocket = FakeSocket.instances[1];
    resumedSocket.open();
    expect(parsedMessages(resumedSocket)).toContainEqual({ t: 'hello', resume: RESUME_TOKEN, v: 2 });
  });
});

describe('remote page styles', () => {
  test('keeps pane step buttons narrow and the title flexible', () => {
    expect(remoteHtml).toMatch(/\.remote-topbar \.remote-pane-step \{[^}]*flex: 0 0 auto/);
    expect(remoteHtml).toMatch(/\.remote-topbar \.remote-pane-step \{[^}]*min-width: 36px/);
    expect(remoteHtml).toMatch(/\.remote-title \{[^}]*flex: 1/);
    expect(remoteHtml).toMatch(/\.remote-title \{[^}]*text-overflow: ellipsis/);
  });

  test('scrolls the key bar horizontally without a visible scrollbar', () => {
    expect(remoteHtml).toMatch(/\.remote-keybar \{[^}]*overflow-x: auto/);
    expect(remoteHtml).toMatch(/\.remote-keybar \{[^}]*scrollbar-width: none/);
    expect(remoteHtml).toMatch(/\.remote-keybar::-webkit-scrollbar \{[^}]*display: none/);
    expect(remoteHtml).toMatch(/\.remote-keybar \.remote-key \{[^}]*flex: 0 0 auto/);
    expect(remoteHtml).toMatch(/\.remote-keybar \.remote-key \{[^}]*min-width: 44px/);
  });

  test('stacks the agent banner above the key bar and the notice above it', () => {
    expect(remoteHtml).toMatch(
      /\.remote-agent \{[^}]*bottom: calc\(60px \+ var\(--keyboard-inset, 0px\) \+ env\(safe-area-inset-bottom\)\)/
    );
    expect(remoteHtml).toMatch(/\.remote-agent\[hidden\] \{[^}]*display: none/);
    expect(remoteHtml).toMatch(/\.remote-agent:not\(\[hidden\]\) \+ \.remote-notice \{[^}]*bottom: calc\(104px/);
    expect(remoteHtml).toMatch(/#app \{[^}]*var\(--agent-inset, 0px\)/);
    expect(remoteHtml).toMatch(/\.remote-history \{[^}]*var\(--agent-inset, 0px\)/);
    expect(remoteHtml).toMatch(/\.remote-panes \{[^}]*var\(--agent-inset, 0px\)/);
  });

  test('dims the stage and overlays text while reconnecting', () => {
    expect(remoteHtml).toMatch(/\.remote\[data-state="reconnecting"\] \.remote-stage \{[^}]*opacity:/);
    expect(remoteHtml).toMatch(/\.remote\[data-state="reconnecting"\] \.remote-status \{[^}]*background: transparent/);
  });
});

describe('phone layouts', () => {
  const items = ['1', '2'].map(id => ({ id, title: 'pane ' + id, agent: false, exited: false }));
  const panes = panesMessage({ items, previews: true });
  const previews = (socket: FakeSocket) => parsedMessages(socket).filter(m => m.t === 'preview');
  const choose = (root: HTMLElement, mode: string) => {
    root.querySelector<HTMLButtonElement>('.remote-title')!.click();
    root.querySelector<HTMLButtonElement>(`button[data-layout="${mode}"]`)!.click();
  };

  test('polls once per visible tile, skips unchanged screens and drops late replies on removal', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    socket.message(panesMessage({ items }));
    expect(root.querySelector<HTMLElement>('.remote-layout-picker')!.hidden).toBe(true);
    socket.message(panes);
    vi.advanceTimersByTime(800);
    expect(previews(socket)).toHaveLength(0);
    choose(root, 'Split');
    vi.advanceTimersByTime(1200);
    expect(previews(socket)).toEqual([{ t: 'preview', pane: '2', request: 1, version: 0 }]);
    const ready = { t: 'preview', pane: '2', request: 1, status: 'ready',
      screen: screenMessage({ lines: [], pane: '2', seq: 44 }) };
    socket.message({ ...ready, request: 9 });
    const canvas = root.querySelector<HTMLCanvasElement>('.remote-preview canvas')!;
    expect(canvas.hidden).toBe(true);
    socket.message(ready);
    expect(canvas.hidden).toBe(false);
    vi.advanceTimersByTime(400);
    expect(previews(socket)[1].version).toBe(44);
    socket.message({ t: 'preview', pane: '2', request: 2, status: 'paused' });
    expect(canvas.hidden).toBe(true);
    vi.advanceTimersByTime(400);
    expect(previews(socket)[2].version).toBe(0);
    socket.message(panesMessage());
    socket.message({ ...ready, request: 3 });
    vi.advanceTimersByTime(4000);
    expect(root.querySelectorAll('canvas')).toHaveLength(1);
    expect(previews(socket)).toHaveLength(3);
    expect(parsedMessages(socket).filter(m => m.t === 'ack' || m.t === 'select')).toEqual([{ t: 'ack', seq: 7 }]);
  });

  test('suspends previews while hidden, disconnected and in Single, restarting with a fresh version', async () => {
    vi.useFakeTimers();
    const { root, socket } = await goLive();
    socket.message(panes);
    choose(root, 'Split');
    vi.advanceTimersByTime(400);
    const visibility = vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('hidden');
    await wakeVisible();
    vi.advanceTimersByTime(4000);
    expect(previews(socket)).toHaveLength(1);
    visibility.mockReturnValue('visible');
    await wakeVisible();
    socket.message({ t: 'pong' });
    vi.advanceTimersByTime(400);
    expect(previews(socket)[1]).toMatchObject({ request: 2, version: 0 });
    socket.close();
    expect(root.querySelector('.remote-preview')).toBeNull();
    vi.advanceTimersByTime(1000);
    const resumed = FakeSocket.instances[1];
    resumed.open();
    resumed.message({ t: 'resumed' });
    resumed.message(panes);
    resumed.message(screenMessage());
    vi.advanceTimersByTime(400);
    expect(previews(resumed)[0]).toMatchObject({ request: 3, version: 0 });
    choose(root, 'Single');
    vi.advanceTimersByTime(4000);
    expect(previews(resumed)).toHaveLength(1);
    expect(root.querySelector('.remote-preview')).toBeNull();
  });
});

describe('text view', () => {
  const setViewport = (width: number, height: number): void => {
    vi.spyOn(window, 'innerWidth', 'get').mockReturnValue(width);
    vi.spyOn(window, 'innerHeight', 'get').mockReturnValue(height);
  };
  const phone = async () => {
    setViewport(390, 844);
    return goLive();
  };
  const stageOf = (root: HTMLElement): HTMLElement => root.querySelector<HTMLElement>('.remote-stage')!;
  const readerOf = (root: HTMLElement): HTMLElement => root.querySelector<HTMLElement>('.remote-reader')!;
  const canvasOf = (root: HTMLElement): HTMLCanvasElement => root.querySelector<HTMLCanvasElement>('.remote-canvas')!;

  test('defaults to Text on a 390x844 phone and offers a view toggle', async () => {
    const { root } = await phone();
    const stage = stageOf(root);
    const reader = readerOf(root);
    const canvas = canvasOf(root);
    const view = actionButton(root, 'view');
    expect(stage.dataset.view).toBe('Text');
    expect(canvas.hidden).toBe(true);
    expect(reader.hidden).toBe(false);
    expect(reader.style.fontSize).toBe('14px');
    expect(view.textContent).toBe('Screen');
    expect(reader.textContent).toContain('A');
    expect(actionButton(root, 'fit').disabled).toBe(true);
    expect(actionButton(root, 'fit').hidden).toBe(true);

    view.click();
    expect(stage.dataset.view).toBe('Screen');
    expect(canvas.hidden).toBe(false);
    expect(reader.hidden).toBe(true);
    expect(view.textContent).toBe('Text');
    expect(actionButton(root, 'fit').disabled).toBe(true);

    view.click();
    expect(stage.dataset.view).toBe('Text');
    expect(canvas.hidden).toBe(true);
    expect(reader.hidden).toBe(false);
    expect(view.textContent).toBe('Screen');
  });

  test('auto view stays in Text when the alternate screen opens', async () => {
    const { root, socket } = await phone();
    const stage = stageOf(root);
    expect(stage.dataset.view).toBe('Text');

    socket.message(screenMessage({ seq: 8, alternate: true }));
    expect(stage.dataset.view).toBe('Text');
    expect(canvasOf(root).hidden).toBe(true);
    expect(readerOf(root).hidden).toBe(false);
    expect(actionButton(root, 'view').textContent).toBe('Screen');

    socket.message(screenMessage({ seq: 9, alternate: false }));
    expect(stage.dataset.view).toBe('Text');
  });

  const setDevice = (platform: string, maxTouchPoints: number, coarse: boolean): void => {
    vi.spyOn(navigator, 'platform', 'get').mockReturnValue(platform);
    vi.spyOn(navigator, 'maxTouchPoints', 'get').mockReturnValue(maxTouchPoints);
    vi.spyOn(window, 'matchMedia').mockImplementation(query =>
      ({ matches: coarse && query === '(pointer: coarse)' }) as MediaQueryList);
  };

  test.each([
    ['an Android tablet', 'Linux armv8l', 5, true, 'Text'],
    ['an iPad with a trackpad', 'MacIntel', 5, false, 'Text'],
    ['a Mac', 'MacIntel', 0, false, 'Screen'],
    ['a touch-screen laptop', 'Win32', 10, false, 'Screen'],
  ])('%s at 1024x768 picks its default view', async (_name, platform, points, coarse, expected) => {
    setViewport(1024, 768);
    setDevice(platform, points, coarse);
    const { root, socket } = await goLive();
    expect(stageOf(root).dataset.view).toBe(expected);
    socket.message(screenMessage({ seq: 8, alternate: true }));
    expect(stageOf(root).dataset.view).toBe(expected);
  });

  test('a computer window follows the 600 px limit as it is resized', async () => {
    setDevice('MacIntel', 0, false);
    setViewport(1024, 768);
    const { root } = await goLive();
    expect(stageOf(root).dataset.view).toBe('Screen');
    setViewport(599, 768);
    window.dispatchEvent(new Event('resize'));
    expect(stageOf(root).dataset.view).toBe('Text');
    expect(readerOf(root).textContent).toContain('A');
    setViewport(600, 768);
    window.dispatchEvent(new Event('resize'));
    expect(stageOf(root).dataset.view).toBe('Screen');
  });

  test('Text follows the cursor of a full-screen program without a soft keyboard', async () => {
    const { root, socket } = await phone();
    const stage = stageOf(root);
    const reader = readerOf(root);
    Object.defineProperty(stage, 'clientHeight', { configurable: true, value: 300 });
    Object.defineProperty(stage, 'scrollHeight', { configurable: true, value: 1000 });
    vi.spyOn(stage, 'getBoundingClientRect').mockReturnValue(new DOMRect(0, 0, 390, 300));
    // The cursor row sits 100 px below the top of the reader.
    vi.spyOn(HTMLElement.prototype, 'getBoundingClientRect').mockImplementation(function (this: HTMLElement) {
      return this.classList.contains('remote-reader-cursor') ? new DOMRect(0, 100 - stage.scrollTop, 8, 20) : new DOMRect();
    });

    const cursor = { row: 0, col: 0, visible: true };
    socket.message(screenMessage({ seq: 8, alternate: true, cursor }));
    expect(reader.querySelector('.remote-reader-cursor')).not.toBeNull();
    expect(stage.scrollTop).toBe(100);
    stage.dispatchEvent(new Event('scroll'));
    expect(root.querySelector<HTMLElement>('.remote-latest')!.hidden).toBe(true);

    // A hidden cursor and the main screen both follow the bottom.
    socket.message(screenMessage({ seq: 9, alternate: true, cursor: { ...cursor, visible: false } }));
    expect(stage.scrollTop).toBe(700);
    socket.message(screenMessage({ seq: 10, alternate: false, cursor }));
    expect(stage.scrollTop).toBe(700);

    // Scrolling away holds the position until Latest is tapped.
    stage.scrollTop = 300;
    stage.dispatchEvent(new Event('scroll'));
    socket.message(screenMessage({ seq: 11, alternate: true, cursor }));
    expect(stage.scrollTop).toBe(300);
    root.querySelector<HTMLButtonElement>('.remote-latest')!.click();
    expect(stage.scrollTop).toBe(100);
  });

  test('an explicit view choice survives alternate screen changes', async () => {
    const { root, socket } = await phone();
    const stage = stageOf(root);
    const view = actionButton(root, 'view');

    view.click();
    expect(stage.dataset.view).toBe('Screen');
    socket.message(screenMessage({ seq: 8, alternate: true }));
    expect(stage.dataset.view).toBe('Screen');
    socket.message(screenMessage({ seq: 9, alternate: false }));
    expect(stage.dataset.view).toBe('Screen');

    view.click();
    expect(stage.dataset.view).toBe('Text');
    socket.message(screenMessage({ seq: 10, alternate: true }));
    expect(stage.dataset.view).toBe('Text');
    socket.message(screenMessage({ seq: 11, alternate: false }));
    expect(stage.dataset.view).toBe('Text');
  });

  test('per-pane view choices are remembered until the pane goes away', async () => {
    const { root, socket } = await phone();
    const stage = stageOf(root);
    const items = ['1', '2'].map(id => ({ id, title: 'pane ' + id, agent: false, exited: false }));
    socket.message(panesMessage({ active: '1', items }));
    actionButton(root, 'view').click();
    expect(stage.dataset.view).toBe('Screen');

    root.querySelector<HTMLButtonElement>('.remote-title')!.click();
    root.querySelector<HTMLButtonElement>('button[data-pane="2"]')!.click();
    socket.message(screenMessage({ pane: '2', seq: 8, base: 0 }));
    expect(stage.dataset.view).toBe('Text');

    socket.message(panesMessage({ active: '2', items: [items[1]] }));
    socket.message(panesMessage({ active: '2', items }));
    root.querySelector<HTMLButtonElement>('.remote-title')!.click();
    root.querySelector<HTMLButtonElement>('button[data-pane="1"]')!.click();
    socket.message(screenMessage({ pane: '1', seq: 9, base: 0 }));
    expect(stage.dataset.view).toBe('Text');
  });

  test('Split and Grid layouts always use Screen', async () => {
    const { root, socket } = await phone();
    const stage = stageOf(root);
    const reader = readerOf(root);
    const canvas = canvasOf(root);
    const items = ['1', '2', '3'].map(id => ({ id, title: 'pane ' + id, agent: false, exited: false }));
    socket.message(panesMessage({ active: '1', items, previews: true }));

    root.querySelector<HTMLButtonElement>('.remote-title')!.click();
    root.querySelector<HTMLButtonElement>('button[data-layout="Split"]')!.click();
    expect(stage.dataset.view).toBe('Screen');
    expect(canvas.hidden).toBe(false);
    expect(reader.hidden).toBe(true);

    root.querySelector<HTMLButtonElement>('.remote-title')!.click();
    root.querySelector<HTMLButtonElement>('button[data-layout="Grid"]')!.click();
    expect(stage.dataset.view).toBe('Screen');
    expect(reader.hidden).toBe(true);

    root.querySelector<HTMLButtonElement>('.remote-title')!.click();
    root.querySelector<HTMLButtonElement>('button[data-layout="Single"]')!.click();
    expect(stage.dataset.view).toBe('Text');
    expect(reader.hidden).toBe(false);
  });

  test('multiple panes hide the view toggle and preserve the single pane preference', async () => {
    const { root, socket } = await phone();
    const view = actionButton(root, 'view');
    view.click();
    const items = ['1', '2', '3'].map(id => ({ id, title: id, agent: false, exited: false }));
    socket.message(panesMessage({ active: '1', items, previews: true }));
    for (const mode of ['Split', 'Grid', 'Single']) {
      root.querySelector<HTMLButtonElement>('.remote-title')!.click();
      root.querySelector<HTMLButtonElement>(`button[data-layout="${mode}"]`)!.click();
      if (mode !== 'Single') {
        expect(view.hidden).toBe(true);
        view.click();
      }
    }
    expect(view.hidden).toBe(false);
    expect(stageOf(root).dataset.view).toBe('Screen');
  });

  test('measures the new agent banner before following text on the same frame', async () => {
    const { root, socket } = await phone();
    const stage = stageOf(root);
    const banner = root.querySelector<HTMLElement>('.remote-agent')!;
    Object.defineProperty(stage, 'scrollHeight', { configurable: true, value: 1000 });
    Object.defineProperty(stage, 'clientHeight', { configurable: true, get: () => banner.hidden ? 300 : 260 });
    vi.spyOn(banner, 'getBoundingClientRect').mockReturnValue(new DOMRect(0, 0, 390, 40));
    socket.message(screenMessage({ seq: 8, agent: true }));
    expect(stage.scrollTop).toBe(740);
    socket.message(screenMessage({ seq: 9, agent: false }));
    expect(stage.scrollTop).toBe(700);
  });

  test('resumes following deferred output when a text selection is released', async () => {
    const { root, socket } = await phone();
    const stage = stageOf(root);
    const reader = readerOf(root);
    Object.defineProperty(stage, 'clientHeight', { configurable: true, value: 300 });
    Object.defineProperty(stage, 'scrollHeight', {
      configurable: true, get: () => reader.textContent?.includes('GROWN') ? 1400 : 1000,
    });
    const selection = { isCollapsed: false, anchorNode: reader.querySelector('span')! };
    vi.spyOn(document, 'getSelection').mockReturnValue(selection as unknown as Selection);
    socket.message(screenMessage({ seq: 8, cells: [[0, 0, 'GROWN', 0xffffff, 0, 0]] }));
    expect(reader.textContent).toContain('A');
    selection.isCollapsed = true;
    document.dispatchEvent(new Event('selectionchange'));
    expect(reader.textContent).toContain('GROWN');
    expect(stage.scrollTop).toBe(1100);
  });

  test('follows the bottom, keeps reading position, and offers Latest', async () => {
    setViewport(390, 844);
    const { root } = setup();
    await flush();
    const socket = FakeSocket.instances[0];
    socket.open();
    socket.message(panesMessage());
    const stage = stageOf(root);
    const reader = readerOf(root);
    let scrollHeight = 1000;
    const clientHeight = 300;
    let scrollTop = 0;
    Object.defineProperty(stage, 'scrollHeight', { configurable: true, get: () => scrollHeight });
    Object.defineProperty(stage, 'clientHeight', { configurable: true, get: () => clientHeight });
    Object.defineProperty(stage, 'scrollTop', {
      configurable: true,
      get: () => scrollTop,
      set: (value: number) => {
        scrollTop = Math.max(0, Math.min(Math.max(0, stage.scrollHeight - clientHeight), value));
      },
    });
    socket.message(screenMessage());
    expect(stage.scrollTop).toBe(700);
    expect(actionButton(root, 'latest').hidden).toBe(true);

    scrollTop = 100;
    stage.dispatchEvent(new Event('scroll'));
    expect(actionButton(root, 'latest').hidden).toBe(false);
    expect(actionButton(root, 'latest').textContent).toBe('Latest');

    scrollHeight = 1400;
    socket.message(screenMessage({ seq: 8, cells: [[0, 0, 'B', 0xffffff, 0x000000, 0]] }));
    expect(stage.scrollTop).toBe(100);
    expect(actionButton(root, 'latest').hidden).toBe(false);

    actionButton(root, 'latest').click();
    expect(stage.scrollTop).toBe(1100);
    expect(actionButton(root, 'latest').hidden).toBe(true);

    scrollHeight = 1400;
    Object.defineProperty(stage, 'scrollHeight', {
      configurable: true,
      get: () => (reader.textContent?.includes('GROWN') ? 1600 : 1400),
    });
    socket.message(screenMessage({ seq: 9, cells: [[0, 0, 'GROWN', 0xffffff, 0x000000, 0]] }));
    expect(stage.scrollTop).toBe(1300);
    expect(actionButton(root, 'latest').hidden).toBe(true);
  });

  test('keeps following when the keyboard opens or the phone rotates, but not after scrolling up', async () => {
    const viewport = Object.assign(new EventTarget(), { height: 844, offsetTop: 0 });
    Object.defineProperty(window, 'visualViewport', { configurable: true, value: viewport });
    const { root, socket } = await phone();
    const stage = stageOf(root);
    let scrollHeight = 1000;
    let clientHeight = 700;
    let scrollTop = 0;
    Object.defineProperty(stage, 'scrollHeight', { configurable: true, get: () => scrollHeight });
    Object.defineProperty(stage, 'clientHeight', { configurable: true, get: () => clientHeight });
    Object.defineProperty(stage, 'scrollTop', {
      configurable: true,
      get: () => scrollTop,
      set: (value: number) => { scrollTop = Math.max(0, Math.min(scrollHeight - clientHeight, value)); },
    });
    socket.message(screenMessage({ seq: 8 }));
    expect(stage.scrollTop).toBe(300);

    // The keyboard takes 344 px from the stage. That is not the user leaving the bottom.
    clientHeight = 356;
    viewport.height = 500;
    viewport.dispatchEvent(new Event('resize'));
    expect(stage.scrollTop).toBe(644);
    expect(actionButton(root, 'latest').hidden).toBe(true);
    scrollHeight = 1200;
    socket.message(screenMessage({ seq: 9, cells: [[0, 0, 'B', 0xffffff, 0x000000, 0]] }));
    expect(stage.scrollTop).toBe(844);

    // Rotation changes how the text wraps.
    scrollHeight = 700;
    clientHeight = 250;
    window.dispatchEvent(new Event('resize'));
    expect(stage.scrollTop).toBe(450);
    expect(actionButton(root, 'latest').hidden).toBe(true);

    stage.scrollTop = 40;
    stage.dispatchEvent(new Event('scroll'));
    clientHeight = 600;
    scrollHeight = 1000;
    viewport.height = 844;
    viewport.dispatchEvent(new Event('resize'));
    window.dispatchEvent(new Event('resize'));
    expect(stage.scrollTop).toBe(40);
    expect(actionButton(root, 'latest').hidden).toBe(false);

    // With the keyboard open, new output leaves the reading position alone until the user types.
    root.querySelector('textarea')!.focus();
    viewport.height = 500;
    viewport.dispatchEvent(new Event('resize'));
    stage.scrollTop = 40;
    stage.dispatchEvent(new Event('scroll'));
    const later = Date.now() + 10_000;
    vi.spyOn(Date, 'now').mockReturnValue(later);
    socket.message(screenMessage({ seq: 10 }));
    expect(stage.scrollTop).toBe(40);
    root.querySelector<HTMLButtonElement>('[data-key="up"]')!.click();
    expect(stage.scrollTop).toBe(400);
    expect(actionButton(root, 'latest').hidden).toBe(true);
    stage.scrollTop = 40;
    stage.dispatchEvent(new Event('scroll'));

    // Coming back from Screen shows the newest output again.
    actionButton(root, 'view').click();
    actionButton(root, 'view').click();
    expect(stage.scrollTop).toBe(400);
    expect(actionButton(root, 'latest').hidden).toBe(true);
  });

  test('pinches text size between 10 and 24 px and Fit resets it', async () => {
    const { root, socket } = await phone();
    const stage = stageOf(root);
    const reader = readerOf(root);
    const fit = actionButton(root, 'fit');
    expect(reader.style.fontSize).toBe('14px');
    expect(fit.disabled).toBe(true);

    stage.dispatchEvent(touchEvent('touchstart', [[50, 100], [150, 100]]));
    stage.dispatchEvent(touchEvent('touchmove', [[-50, 100], [250, 100]]));
    stage.dispatchEvent(touchEvent('touchend', []));
    expect(reader.style.fontSize).toBe('24px');
    expect(fit.disabled).toBe(false);
    expect(fit.hidden).toBe(false);
    expect(stage.dataset.scaled).toBe('false');
    expect(stage.scrollLeft).toBe(0);

    const items = ['1', '2'].map(id => ({ id, title: id, agent: false, exited: false }));
    socket.message(panesMessage({ active: '2', items }));
    socket.message(screenMessage({ pane: '2', seq: 8, base: 0 }));
    expect(reader.style.fontSize).toBe('24px');

    stage.dispatchEvent(touchEvent('touchstart', [[0, 100], [400, 100]]));
    stage.dispatchEvent(touchEvent('touchmove', [[150, 100], [250, 100]]));
    stage.dispatchEvent(touchEvent('touchend', []));
    expect(reader.style.fontSize).toBe('10px');

    fit.click();
    expect(reader.style.fontSize).toBe('14px');
    expect(fit.disabled).toBe(true);
    expect(fit.hidden).toBe(true);
  });

  test('clears reader text on pane switch and session end', async () => {
    const { root, socket } = await phone();
    const reader = readerOf(root);
    expect(reader.textContent).toContain('A');
    const items = ['1', '2'].map(id => ({ id, title: 'pane ' + id, agent: false, exited: false }));
    socket.message(panesMessage({ active: '1', items }));
    root.querySelector<HTMLButtonElement>('.remote-title')!.click();
    root.querySelector<HTMLButtonElement>('button[data-pane="2"]')!.click();
    expect(reader.textContent).toBe('');

    socket.message(screenMessage({ pane: '2', seq: 8, base: 0, cells: [[0, 0, 'B', 0xffffff, 0x000000, 0]] }));
    expect(reader.textContent).toContain('B');
    socket.message({ t: 'end', reason: 'stopped' });
    expect(reader.textContent).toBe('');
    expect(actionButton(root, 'latest').hidden).toBe(true);
  });

  test('a tap in the text focuses input unless a selection is held', async () => {
    const { root } = await phone();
    const reader = readerOf(root);
    const input = root.querySelector<HTMLTextAreaElement>('.remote-input')!;
    input.blur();
    reader.click();
    expect(document.activeElement).toBe(input);

    input.blur();
    const span = reader.querySelector('span')!;
    vi.spyOn(document, 'getSelection').mockReturnValue({
      isCollapsed: false,
      anchorNode: span,
    } as unknown as Selection);
    reader.click();
    expect(document.activeElement).not.toBe(input);
  });

  test('defines reader styles in the remote page', () => {
    expect(remoteHtml).toMatch(/\.remote-reader \{[^}]*user-select: text/);
    expect(remoteHtml).toMatch(/\.remote-reader \{[^}]*font-size: 14px/);
    expect(remoteHtml).toMatch(/\.remote-reader-line \{[^}]*white-space: pre-wrap/);
    expect(remoteHtml).toMatch(/\.remote-reader-line \{[^}]*min-height:/);
    expect(remoteHtml).toMatch(/\.remote-reader-block \{[^}]*overflow-x: auto/);
    expect(remoteHtml).toMatch(/\.remote-latest \{[^}]*position: fixed/);
  });
});
