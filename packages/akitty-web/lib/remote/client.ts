/** Phone-side remote control client: pairing, WebSocket stream, renderer and input. */
import { CanvasRenderer } from '../renderer';
import { applyCtrl, keyBarBytes, softKeyboardBytes } from './key-bar';
import type { KeyBarKey } from './key-bar';
import { encodeInput, parseServerMessage } from './protocol';
import type { ClientMessage, ScreenMessage, ServerMessage } from './protocol';
import { RemoteScreenBuffer } from './screen-buffer';

export interface RemoteLocation {
  hash: string;
  pathname: string;
  host: string;
}

export interface RemoteHistory {
  replaceState(data: unknown, unused: string, url?: string | URL | null): void;
}

export interface RemoteFetchResponse {
  ok?: boolean;
  status?: number;
  json?: () => Promise<unknown>;
}

export type RemoteFetch = (input: string, init?: RequestInit) => Promise<RemoteFetchResponse>;

export interface RemoteSocket {
  readyState?: number;
  onopen?: ((event?: unknown) => void) | null;
  onmessage?: ((event: { data?: unknown }) => void) | null;
  onclose?: ((event?: unknown) => void) | null;
  onerror?: ((event?: unknown) => void) | null;
  addEventListener?(type: string, listener: (event: any) => void): void;
  send(data: string): void;
  close(): void;
}

export interface RemoteWebSocketConstructor {
  new (url: string): RemoteSocket;
  OPEN?: number;
}

export interface RemoteClientDeps {
  location?: RemoteLocation;
  history?: RemoteHistory;
  fetch?: RemoteFetch;
  WebSocket?: RemoteWebSocketConstructor;
}

export interface RemoteClientHandle {
  dispose(): void;
}

const PING_INTERVAL = 20000;
const NOTICE_DURATION = 4000;

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === 'object' && value !== null && !Array.isArray(value);

const hex = (color: number): string => `#${color.toString(16).padStart(6, '0')}`;

const fallbackError = (status: number | undefined): string => {
  if (status === 401) return 'invalid or expired';
  if (status === 429) return 'too many attempts';
  return 'pairing failed';
};

function listen(
  socket: RemoteSocket,
  type: 'open' | 'message' | 'close' | 'error',
  handler: (event: any) => void
): void {
  if (typeof socket.addEventListener === 'function') {
    socket.addEventListener(type, handler);
    return;
  }
  (socket as unknown as Record<string, unknown>)[`on${type}`] = handler;
}

export function startRemoteClient(root: HTMLElement, deps: RemoteClientDeps = {}): RemoteClientHandle {
  const location = deps.location ?? (window.location as unknown as RemoteLocation);
  const history = deps.history ?? (window.history as unknown as RemoteHistory);
  const fetchImpl: RemoteFetch = deps.fetch ?? ((input, init) => window.fetch(input, init));
  const WebSocketImpl = deps.WebSocket ?? (window.WebSocket as unknown as RemoteWebSocketConstructor);
  const OPEN = WebSocketImpl.OPEN ?? 1;

  const rawHash = location.hash.startsWith('#') ? location.hash.slice(1) : location.hash;
  const token = rawHash;
  // The token must never remain in the address bar or history, even before pairing starts.
  history.replaceState(null, '', location.pathname);

  root.textContent = '';
  root.classList.add('remote');

  const stage = document.createElement('div');
  stage.className = 'remote-stage';
  const canvas = document.createElement('canvas');
  canvas.className = 'remote-canvas';
  stage.appendChild(canvas);

  const status = document.createElement('div');
  status.className = 'remote-status';
  status.setAttribute('role', 'status');
  status.setAttribute('aria-live', 'polite');
  const statusText = document.createElement('div');
  statusText.className = 'remote-status-text';
  const statusCode = document.createElement('div');
  statusCode.className = 'remote-code';
  const statusDetail = document.createElement('div');
  statusDetail.className = 'remote-detail';
  status.append(statusText, document.createTextNode(' '), statusCode, statusDetail);

  const notice = document.createElement('div');
  notice.className = 'remote-notice';
  notice.setAttribute('role', 'status');
  notice.setAttribute('aria-live', 'polite');
  notice.hidden = true;

  const keybar = document.createElement('div');
  keybar.className = 'remote-keybar';

  const input = document.createElement('textarea');
  input.className = 'remote-input';
  input.setAttribute('autocapitalize', 'off');
  input.setAttribute('autocomplete', 'off');
  input.setAttribute('autocorrect', 'off');
  input.setAttribute('spellcheck', 'false');
  input.setAttribute('aria-label', 'Terminal input');

  root.append(stage, status, notice, keybar, input);

  // The renderer sizes rows from the height of "M". The generic `monospace` face on Apple
  // platforms draws `|`, `{` and capitals taller than its "M", which clipped the top row, so name
  // real monospace faces and add a little leading.
  const renderer = new CanvasRenderer(canvas, {
    fontFamily: 'ui-monospace, Menlo, monospace',
    lineHeight: 1.15,
    theme: { background: '#000000', foreground: '#ffffff' },
  });
  const buffer = new RemoteScreenBuffer();

  const showPairing = (): void => {
    root.dataset.state = 'pairing';
    status.hidden = false;
    statusText.textContent = 'Pairing…';
    statusCode.hidden = true;
    statusCode.textContent = '';
    statusDetail.hidden = true;
    statusDetail.textContent = '';
  };
  const showPending = (code: string): void => {
    root.dataset.state = 'pending';
    status.hidden = false;
    statusText.textContent = 'Confirm on your Mac:';
    statusCode.hidden = false;
    statusCode.textContent = code;
    statusDetail.hidden = true;
    statusDetail.textContent = '';
  };
  const showLive = (): void => {
    root.dataset.state = 'live';
    status.hidden = true;
    statusText.textContent = '';
    statusCode.hidden = true;
    statusCode.textContent = '';
    statusDetail.hidden = true;
    statusDetail.textContent = '';
  };
  const showEnded = (reason: string): void => {
    root.dataset.state = 'ended';
    status.hidden = false;
    statusText.textContent = 'Session ended';
    statusCode.hidden = true;
    statusCode.textContent = '';
    statusDetail.hidden = false;
    statusDetail.textContent = reason;
  };
  const showError = (message: string): void => {
    root.dataset.state = 'error';
    status.hidden = false;
    statusText.textContent = `Error: ${message}`;
    statusCode.hidden = true;
    statusCode.textContent = '';
    statusDetail.hidden = true;
    statusDetail.textContent = '';
  };
  showPairing();

  let socket: RemoteSocket | null = null;
  let socketOpened = false;
  let ticket = '';
  let ended = false;
  let disposed = false;
  let helloSent = false;
  let pingTimer: ReturnType<typeof setInterval> | undefined;
  let noticeTimer: ReturnType<typeof setTimeout> | undefined;
  let ctrlLatched = false;
  let composing = false;
  let themeKey = '';

  const showNotice = (text: string): void => {
    notice.textContent = text;
    notice.hidden = false;
    if (noticeTimer !== undefined) clearTimeout(noticeTimer);
    noticeTimer = setTimeout(() => {
      noticeTimer = undefined;
      notice.textContent = '';
      notice.hidden = true;
    }, NOTICE_DURATION);
  };
  const hideNotice = (): void => {
    if (noticeTimer !== undefined) clearTimeout(noticeTimer);
    noticeTimer = undefined;
    notice.textContent = '';
    notice.hidden = true;
  };
  const stopTimers = (): void => {
    if (pingTimer !== undefined) clearInterval(pingTimer);
    pingTimer = undefined;
  };

  const sendMessage = (message: ClientMessage | string): void => {
    if (!socket || ended || disposed) return;
    if (!socketOpened && socket.readyState !== undefined && socket.readyState !== OPEN) return;
    try {
      socket.send(typeof message === 'string' ? message : JSON.stringify(message));
    } catch {
      // The socket can close between the ready check and send; the close event ends the UI.
    }
  };
  const sendInput = (data: string): void => {
    if (!data) return;
    const encoded = encodeInput(data);
    if (encoded === null) {
      showNotice('Input too long');
      return;
    }
    sendMessage(encoded);
  };

  const ctrlButton = document.createElement('button');
  ctrlButton.type = 'button';
  ctrlButton.className = 'remote-key';
  ctrlButton.dataset.key = 'ctrl';
  ctrlButton.textContent = 'Ctrl';
  ctrlButton.setAttribute('aria-pressed', 'false');
  const setCtrl = (latched: boolean): void => {
    ctrlLatched = latched;
    ctrlButton.dataset.active = latched ? 'true' : 'false';
    ctrlButton.setAttribute('aria-pressed', latched ? 'true' : 'false');
    ctrlButton.classList.toggle('active', latched);
  };
  const appendKey = (key: KeyBarKey, label: string): void => {
    const button = document.createElement('button');
    button.type = 'button';
    button.className = 'remote-key';
    button.dataset.key = key;
    button.textContent = label;
    button.addEventListener('click', () => {
      sendInput(keyBarBytes(key));
      input.focus();
    });
    keybar.appendChild(button);
  };
  appendKey('esc', 'Esc');
  appendKey('tab', 'Tab');
  ctrlButton.addEventListener('click', () => {
    setCtrl(!ctrlLatched);
    input.focus();
  });
  keybar.appendChild(ctrlButton);
  appendKey('up', '↑');
  appendKey('down', '↓');
  appendKey('right', '→');
  appendKey('left', '←');
  appendKey('ctrl-c', '^C');

  const focusInput = (): void => { input.focus(); };
  canvas.addEventListener('click', focusInput);
  canvas.addEventListener('pointerdown', focusInput);
  stage.addEventListener('click', focusInput);

  input.addEventListener('compositionstart', () => {
    composing = true;
  });
  input.addEventListener('compositionend', (rawEvent) => {
    composing = false;
    const event = rawEvent as CompositionEvent;
    const data = typeof event.data === 'string' ? event.data : '';
    input.value = '';
    sendInput(data);
  });
  input.addEventListener('beforeinput', (rawEvent) => {
    if (composing) return;
    const event = rawEvent as InputEvent;
    const inputType = typeof event.inputType === 'string' ? event.inputType : '';
    const data = typeof event.data === 'string' ? event.data : null;
    const bytes = softKeyboardBytes(inputType, data);
    if (bytes === null) return;
    event.preventDefault();
    if (bytes.length === 0) {
      input.value = '';
      return;
    }
    let output = bytes;
    if (ctrlLatched) {
      const mapped = applyCtrl(bytes);
      if (mapped !== bytes) {
        output = mapped;
        setCtrl(false);
      }
    }
    sendInput(output);
    input.value = '';
  });

  const fitCanvas = (): void => {
    canvas.style.display = 'block';
    canvas.style.width = '100%';
    canvas.style.height = 'auto';
    canvas.style.maxWidth = '100%';
  };
  fitCanvas();

  const handleScreen = (screen: ScreenMessage): void => {
    if (!buffer.apply(screen)) {
      sendMessage({ t: 'resync' });
      return;
    }
    const nextTheme = `${screen.fg}:${screen.bg}:${screen.cursorColor}`;
    if (nextTheme !== themeKey) {
      themeKey = nextTheme;
      const background = hex(screen.bg);
      renderer.setTheme({ foreground: hex(screen.fg), background, cursor: hex(screen.cursorColor) });
      root.style.backgroundColor = background;
      stage.style.backgroundColor = background;
    }
    renderer.render(buffer);
    fitCanvas();
    showLive();
    sendMessage({ t: 'ack', seq: screen.seq });
  };

  const handleEnd = (reason: string): void => {
    if (ended) return;
    ended = true;
    stopTimers();
    hideNotice();
    showEnded(reason);
    if (socket) {
      try { socket.close(); } catch { /* already closed */ }
    }
  };
  const handleClose = (): void => {
    if (ended || disposed) return;
    ended = true;
    stopTimers();
    hideNotice();
    showEnded('closed');
  };
  const handleError = (): void => {
    if (ended || disposed) return;
    ended = true;
    stopTimers();
    hideNotice();
    showError('connection failed');
    if (socket) {
      try { socket.close(); } catch { /* already closed */ }
    }
  };
  const handleServerMessage = (message: ServerMessage): void => {
    switch (message.t) {
      case 'pending': showPending(message.code); break;
      case 'screen': handleScreen(message); break;
      case 'notice': showNotice(message.text); break;
      case 'pong': break;
      case 'end': handleEnd(message.reason); break;
    }
  };

  const sendHello = (): void => {
    if (helloSent || ended || disposed) return;
    helloSent = true;
    sendMessage({ t: 'hello', ticket });
    if (pingTimer === undefined) {
      pingTimer = setInterval(() => { sendMessage({ t: 'ping' }); }, PING_INTERVAL);
    }
  };

  const connect = (nextTicket: string): void => {
    ticket = nextTicket;
    let nextSocket: RemoteSocket;
    try {
      nextSocket = new WebSocketImpl(`wss://${location.host}/ws`);
    } catch {
      ended = true;
      showError('connection failed');
      return;
    }
    socket = nextSocket;
    const onOpen = (): void => {
      if (ended || disposed) return;
      socketOpened = true;
      sendHello();
    };
    listen(nextSocket, 'open', onOpen);
    listen(nextSocket, 'message', (event: { data?: unknown }) => {
      if (ended || disposed) return;
      const data = event?.data;
      if (typeof data !== 'string') return;
      const message = parseServerMessage(data);
      if (!message) return;
      handleServerMessage(message);
    });
    listen(nextSocket, 'close', () => { handleClose(); });
    listen(nextSocket, 'error', () => { handleError(); });
    if (nextSocket.readyState === undefined || nextSocket.readyState === OPEN) onOpen();
  };

  const dispose = (): void => {
    if (disposed) return;
    disposed = true;
    ended = true;
    stopTimers();
    hideNotice();
    if (socket) {
      try { socket.close(); } catch { /* already closed */ }
    }
    renderer.dispose();
  };

  if (!token) {
    ended = true;
    showError('missing pairing token');
    return { dispose };
  }

  void (async (): Promise<void> => {
    try {
      const response = await fetchImpl('/pair', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'same-origin',
        body: JSON.stringify({ token }),
      });
      if (disposed) return;
      const ok = typeof response.ok === 'boolean'
        ? response.ok
        : typeof response.status === 'number'
          ? response.status >= 200 && response.status < 300
          : true;
      if (!ok) {
        let message = fallbackError(response.status);
        if (typeof response.json === 'function') {
          try {
            const body: unknown = await response.json();
            if (isRecord(body) && typeof body.error === 'string' && body.error.length > 0) {
              message = body.error.slice(0, 200);
            }
          } catch {
            // Keep the status-based fallback message.
          }
        }
        if (disposed) return;
        ended = true;
        showError(message);
        return;
      }
      let body: unknown = null;
      if (typeof response.json === 'function') {
        try { body = await response.json(); } catch { body = null; }
      }
      if (disposed) return;
      const record = isRecord(body) ? body : null;
      const nextTicket = record && typeof record.ticket === 'string' ? record.ticket : '';
      if (!nextTicket) {
        ended = true;
        showError('pairing failed');
        return;
      }
      if (record && typeof record.code === 'string' && record.code.length > 0 && record.code.length <= 64) {
        showPending(record.code);
      }
      connect(nextTicket);
    } catch {
      if (disposed) return;
      ended = true;
      showError('pairing failed');
    }
  })();

  return { dispose };
}
