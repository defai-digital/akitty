import { createScreenLock } from './screen-lock';
/** Phone-side remote control client: pairing, WebSocket stream, renderer and input. */
import { PhonePaneLayout, hex, paneDisplayTitle } from './pane-layout';
import { CanvasRenderer } from '../lib/renderer';
import { applyCtrl, keyBarBytes, softKeyboardBytes } from './key-bar';
import type { KeyBarKey } from './key-bar';
import { DEFAULT_GRACE, MAX_GRACE, MAX_PASTE_BYTES, MAX_RESUME_TOKEN, encodeHello, encodeInput, encodePaste, encodeSelect, parseServerValue } from './protocol';
import type { ClientMessage, PanesMessage, RemotePaneItem, ScreenMessage, ServerMessage } from './protocol';
import { hasSelectionInside, ReaderView } from './reader';
import { secureChannel, validSecret } from './secure-channel';
import type { Channel, ChannelFactory } from './secure-channel';
import { RemoteScreenBuffer } from './screen-buffer';
import { effectiveFontSize, fitFontSize, keyboardInset, maxZoomForFit, pinchZoom } from './viewport';

type ViewChoice = 'auto' | 'text' | 'screen';
type ActiveView = 'text' | 'screen';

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
  binaryType?: BinaryType;
  send(data: string | ArrayBuffer): void;
  close(): void;
}

export interface RemoteWebSocketConstructor {
  new (url: string): RemoteSocket;
  OPEN?: number;
}

export interface RemoteStorage {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem(key: string): void;
}

export interface RemoteClientDeps {
  location?: RemoteLocation;
  history?: RemoteHistory;
  fetch?: RemoteFetch;
  WebSocket?: RemoteWebSocketConstructor;
  storage?: RemoteStorage;
  channel?: ChannelFactory;
}

export interface RemoteClientHandle {
  dispose(): void;
}

const PING_INTERVAL = 20000;
const RESUME_STORAGE_KEY = 'akitty-remote-resume';
const ENDS_AT_KEY = 'akitty-remote-ends-at';
const SECRET_KEY = 'akitty-remote-secret';
const STALE_SOCKET_AFTER = 45000;
const LONG_RETRY_AFTER = 120000;
const LAST_TRY = 15000;
const RESUME_OPEN_TIMEOUT = 10000;
const RECONNECT_BACKOFF = [1000, 2000, 4000, 8000, 8000] as const;
const WAKE_PING_TIMEOUT = 3000;
const NOTICE_DURATION = 4000;
const HISTORY_TIMEOUT = 5000;
const HISTORY_TIMEOUT_NOTICE = 'Could not load history. Try again.';
const HISTORY_COOLDOWN = 2000;
const CLIPBOARD_TIMEOUT = 10000;
const MAX_FONT_SIZE = 40;
const FOLLOW_PAUSE = 3000;
const PINCH_TAP_GUARD = 600;
const PASTE_CONFIRM = 'Paste text with line breaks or control characters? It can run commands.';
const AGENT_BANNER = 'An agent controls this pane. Typing is paused; approve on the Mac.';
const TOPBAR_SWIPE_MIN = 40;
const REPEAT_DELAY = 400;
const REPEAT_INTERVAL = 80;
const TEXT_FONT_SIZE = 14;
const TEXT_FONT_MIN = 10;
const TEXT_FONT_MAX = 24;
const TEXT_FOLLOW_SLOP = 24;
const PHONE_MAX_SIDE = 600;

/** A phone or tablet, not a laptop that also has a touch screen. */
const isTouchFirst = (): boolean =>
  window.matchMedia?.('(pointer: coarse)').matches === true
  // An iPad reports itself as a Mac and may have a trackpad attached. No Mac has a touch screen.
  || (navigator.maxTouchPoints > 1 && /^(Mac|iPad)/.test(navigator.platform));

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === 'object' && value !== null && !Array.isArray(value);

const fallbackError = (status: number | undefined): string => {
  if (status === 401) return 'invalid or expired';
  if (status === 429) return 'too many attempts';
  return 'pairing failed';
};

const defaultStorage = (): RemoteStorage | undefined => {
  try {
    return typeof window === 'undefined' ? undefined : window.sessionStorage;
  } catch {
    return undefined;
  }
};

const utf8Encoder = new TextEncoder();

/** True when the text has a line break or other control character besides tab. */
const hasPasteControl = (text: string): boolean => {
  for (let index = 0; index < text.length; index++) {
    const code = text.charCodeAt(index);
    if ((code < 0x20 && code !== 0x09) || code === 0x7f || (code >= 0x80 && code <= 0x9f)) return true;
  }
  return false;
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
  const storage = deps.storage ?? defaultStorage();
  const pageLoadedAt = Date.now();
  const screenLock = createScreenLock();

  const factory = deps.channel ?? secureChannel;
  const readStored = (key: string): string => {
    try {
      const value = storage?.getItem(key);
      return typeof value === 'string' ? value : '';
    } catch {
      return '';
    }
  };
  let secret = location.hash.startsWith('#') ? location.hash.slice(1) : location.hash;
  const hasHash = secret.length > 0;
  history.replaceState(null, '', location.pathname);
  if (!hasHash) secret = readStored(SECRET_KEY);
  let resumeToken = hasHash ? '' : readStored(RESUME_STORAGE_KEY);
  if (resumeToken.length > MAX_RESUME_TOKEN) resumeToken = '';
  const storedEnd = hasHash ? '' : readStored(ENDS_AT_KEY);
  const savedEnd = /^\d{1,16}$/.test(storedEnd) ? Number(storedEnd) : 0;
  let endsAt = savedEnd > 0 && savedEnd <= pageLoadedAt + MAX_GRACE * 1000
    ? savedEnd : pageLoadedAt + DEFAULT_GRACE * 1000;

  const storeEnd = (): void => {
    try {
      storage?.setItem(ENDS_AT_KEY, String(endsAt));
    } catch {
      // The end time still applies in memory if sessionStorage is unavailable.
    }
  };
  const rememberResumeToken = (value: string, deadline: number): void => {
    resumeToken = value;
    endsAt = deadline;
    storeEnd();
    try {
      storage?.setItem(SECRET_KEY, secret);
      storage?.setItem(RESUME_STORAGE_KEY, value);
    } catch {
      // Storage is optional. This page still has the credentials in memory.
    }
    if (reconnecting) armReconnectDeadline();
  };
  const removeStored = (keys: string[]): void => {
    for (const key of keys) {
      try {
        storage?.removeItem(key);
      } catch {
        // Storage is optional.
      }
    }
  };
  removeStored(['akitty-remote-grace', 'akitty-remote-reconnect-deadline']);
  const clearStoredResume = (): void => removeStored([RESUME_STORAGE_KEY, SECRET_KEY, ENDS_AT_KEY]);
  if (hasHash) clearStoredResume();
  const clearResumeToken = (): void => {
    secret = '';
    resumeToken = '';
    endsAt = 0;
    clearStoredResume();
  };

  root.textContent = '';
  root.classList.add('remote');

  const stage = document.createElement('div');
  stage.className = 'remote-stage';
  const canvas = document.createElement('canvas');
  canvas.className = 'remote-canvas';
  const reader = new ReaderView(() => {
    if (currentView === 'text') settleText();
  });
  reader.element.hidden = true;
  stage.append(canvas, reader.element);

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

  const agentBar = document.createElement('div');
  agentBar.className = 'remote-agent';
  agentBar.setAttribute('role', 'status');
  agentBar.setAttribute('aria-live', 'polite');
  let inputAllowed = true;
  agentBar.hidden = true;
  let agentControlsActive = false;
  let agentInsetPx = 0;
  const updateAgentBanner = (): void => {
    const banner = inputAllowed ? AGENT_BANNER : 'Your Mac is locked. You can watch but not type.';
    if (agentBar.textContent !== banner) agentBar.textContent = banner;
    agentBar.hidden = root.dataset.state !== 'live' || (inputAllowed && !agentControlsActive);
    const height = agentBar.hidden ? 0 : Math.max(0, Math.round(agentBar.getBoundingClientRect().height));
    agentInsetPx = height;
    const value = `${height}px`;
    root.style.setProperty('--agent-inset', value);
    document.documentElement.style.setProperty('--agent-inset', value);
  };

  const keybar = document.createElement('div');
  keybar.className = 'remote-keybar';

  const input = document.createElement('textarea');
  input.className = 'remote-input';
  input.setAttribute('autocapitalize', 'off');
  input.setAttribute('autocomplete', 'off');
  input.setAttribute('autocorrect', 'off');
  input.setAttribute('spellcheck', 'false');
  input.setAttribute('aria-label', 'Terminal input');

  const makeActionButton = (label: string, action: string): HTMLButtonElement => {
    const button = document.createElement('button');
    button.type = 'button';
    button.className = 'remote-key';
    button.dataset.action = action;
    button.textContent = label;
    return button;
  };

  const topbar = document.createElement('div');
  topbar.className = 'remote-topbar';
  topbar.hidden = true;
  const prevPaneButton = document.createElement('button');
  prevPaneButton.type = 'button';
  prevPaneButton.className = 'remote-key remote-pane-step';
  prevPaneButton.dataset.action = 'prev-pane';
  prevPaneButton.textContent = '\u2039';
  prevPaneButton.setAttribute('aria-label', 'Previous pane');
  prevPaneButton.hidden = true;
  const title = document.createElement('button');
  title.type = 'button';
  title.className = 'remote-title';
  title.setAttribute('aria-haspopup', 'dialog');
  title.disabled = true;
  const nextPaneButton = document.createElement('button');
  nextPaneButton.type = 'button';
  nextPaneButton.className = 'remote-key remote-pane-step';
  nextPaneButton.dataset.action = 'next-pane';
  nextPaneButton.textContent = '\u203a';
  nextPaneButton.setAttribute('aria-label', 'Next pane');
  nextPaneButton.hidden = true;
  const fitButton = makeActionButton('Fit', 'fit');
  fitButton.disabled = true;
  fitButton.hidden = true;
  const viewButton = makeActionButton('Text', 'view');
  const pasteButton = makeActionButton('Paste', 'paste');
  const historyButton = makeActionButton('History', 'history');
  topbar.append(prevPaneButton, title, nextPaneButton, fitButton, viewButton, pasteButton, historyButton);
  const latestButton = makeActionButton('Latest', 'latest');
  latestButton.classList.add('remote-latest');
  latestButton.hidden = true;

  const historyOverlay = document.createElement('div');
  historyOverlay.className = 'remote-history';
  historyOverlay.setAttribute('role', 'dialog');
  historyOverlay.setAttribute('aria-label', 'History');
  historyOverlay.hidden = true;
  const historyHeader = document.createElement('div');
  historyHeader.className = 'remote-history-header';
  const copyAllButton = makeActionButton('Copy All', 'copy-all');
  const doneButton = makeActionButton('Done', 'done');
  historyHeader.append(copyAllButton, doneButton);
  const historyText = document.createElement('pre');
  historyText.className = 'remote-history-text';
  historyOverlay.append(historyHeader, historyText);

  const pasteSheet = document.createElement('div');
  pasteSheet.className = 'remote-paste';
  pasteSheet.setAttribute('role', 'dialog');
  pasteSheet.setAttribute('aria-label', 'Paste');
  pasteSheet.hidden = true;
  const pasteHint = document.createElement('div');
  pasteHint.className = 'remote-paste-hint';
  pasteHint.textContent = 'Long-press and choose Paste, then Send.';
  const pasteInput = document.createElement('textarea');
  pasteInput.className = 'remote-paste-text';
  pasteInput.setAttribute('aria-label', 'Paste text');
  pasteInput.setAttribute('autocapitalize', 'off');
  pasteInput.setAttribute('autocomplete', 'off');
  pasteInput.setAttribute('autocorrect', 'off');
  pasteInput.setAttribute('spellcheck', 'false');
  const pasteActions = document.createElement('div');
  pasteActions.className = 'remote-paste-actions';
  const sendPasteButton = makeActionButton('Send', 'send-paste');
  const cancelPasteButton = makeActionButton('Cancel', 'cancel-paste');
  pasteActions.append(sendPasteButton, cancelPasteButton);
  pasteSheet.append(pasteHint, pasteInput, pasteActions);

  const paneSheet = document.createElement('div');
  paneSheet.className = 'remote-panes';
  paneSheet.setAttribute('role', 'dialog');
  paneSheet.setAttribute('aria-label', 'Panes');
  paneSheet.hidden = true;
  const paneSheetHeader = document.createElement('div');
  paneSheetHeader.className = 'remote-panes-header';
  const paneSheetHeading = document.createElement('div');
  paneSheetHeading.className = 'remote-panes-heading';
  paneSheetHeading.textContent = 'Panes';
  const closePanesButton = makeActionButton('Close', 'close-panes');
  paneSheetHeader.append(paneSheetHeading, closePanesButton);
  const paneSheetList = document.createElement('div');
  paneSheetList.className = 'remote-panes-list';
  paneSheet.append(paneSheetHeader, paneSheetList);

  // The hidden terminal input comes before the paste sheet so `querySelector('textarea')`
  // still finds the terminal input.
  root.append(stage, latestButton, topbar, historyOverlay, status, agentBar, notice, keybar, input, pasteSheet, paneSheet);

  // The renderer sizes rows from the height of "M". The generic `monospace` face on Apple
  // platforms draws `|`, `{` and capitals taller than its "M", which clipped the top row, so name
  // real monospace faces and add a little leading.
  const renderer = new CanvasRenderer(canvas, {
    fontFamily: 'ui-monospace, Menlo, monospace',
    lineHeight: 1.15,
    theme: { background: '#000000', foreground: '#ffffff' },
  });
  let buffer = new RemoteScreenBuffer();

  const showPairing = (): void => {
    root.dataset.state = 'pairing';
    topbar.hidden = true;
    historyOverlay.hidden = true;
    pasteSheet.hidden = true;
    paneSheet.hidden = true;
    status.hidden = false;
    statusText.textContent = 'Pairing…';
    statusCode.hidden = true;
    statusCode.textContent = '';
    statusDetail.hidden = true;
    statusDetail.textContent = '';
    updateAgentBanner();
  };
  const showPending = (code: string): void => {
    screenLock.live(false);
    root.dataset.state = 'pending';
    topbar.hidden = true;
    paneSheet.hidden = true;
    status.hidden = false;
    statusText.textContent = 'Confirm on your Mac:';
    statusCode.hidden = false;
    statusCode.textContent = code;
    statusDetail.hidden = true;
    statusDetail.textContent = '';
    updateAgentBanner();
  };
  const showLive = (): void => {
    const entering = root.dataset.state !== 'live';
    root.dataset.state = 'live';
    if (entering) screenLock.live(true);
    topbar.hidden = false;
    status.hidden = true;
    statusText.textContent = '';
    statusCode.hidden = true;
    statusCode.textContent = '';
    statusDetail.hidden = true;
    statusDetail.textContent = '';
    updateAgentBanner();
  };
  const showReconnecting = (): void => {
    root.dataset.state = 'reconnecting';
    historyOverlay.hidden = true;
    pasteSheet.hidden = true;
    paneSheet.hidden = true;
    status.hidden = false;
    statusText.textContent = 'Reconnecting…';
    statusCode.hidden = true;
    statusCode.textContent = '';
    statusDetail.hidden = true;
    statusDetail.textContent = '';
    updateAgentBanner();
  };
  const showEnded = (reason: string): void => {
    root.dataset.state = 'ended';
    topbar.hidden = true;
    historyOverlay.hidden = true;
    pasteSheet.hidden = true;
    paneSheet.hidden = true;
    status.hidden = false;
    statusText.textContent = 'Session ended';
    statusCode.hidden = true;
    statusCode.textContent = '';
    statusDetail.hidden = false;
    statusDetail.textContent = reason;
    updateAgentBanner();
  };
  const showError = (message: string): void => {
    root.dataset.state = 'error';
    topbar.hidden = true;
    historyOverlay.hidden = true;
    pasteSheet.hidden = true;
    paneSheet.hidden = true;
    status.hidden = false;
    statusText.textContent = `Error: ${message}`;
    statusCode.hidden = true;
    statusCode.textContent = '';
    statusDetail.hidden = true;
    statusDetail.textContent = '';
    updateAgentBanner();
  };
  showPairing();

  let socket: RemoteSocket | null = null;
  let socketOpened = false;
  let channel: Channel | null = null;
  let ended = false;
  let disposed = false;
  let reconnectStarted = 0;
  let lastTryUntil = 0;
  let reconnecting = false;
  let lastFrameAt = pageLoadedAt;
  let reconnectFailures = 0;
  let reconnectTimer: ReturnType<typeof setTimeout> | undefined;
  let openingTimer: ReturnType<typeof setTimeout> | undefined;
  let deadlineTimer: ReturnType<typeof setTimeout> | undefined;
  let wakePingTimer: ReturnType<typeof setTimeout> | undefined;
  let wakePingSocket: RemoteSocket | null = null;
  let pingTimer: ReturnType<typeof setInterval> | undefined;
  let noticeTimer: ReturnType<typeof setTimeout> | undefined;
  let ctrlLatched = false;
  let altLatched = false;
  let composing = false;
  let keyboardInsetPx = 0;
  let themeKey = '';
  let zoom = 1;
  let readerFontSize = TEXT_FONT_SIZE;
  let currentView: ActiveView | null = null;
  let canvasNeedsFullRedraw = true;
  // Whether Text follows new output. Only the reader's own scrolling turns it off: the keyboard,
  // a rotation and a text size change all move the bottom edge without any intent to leave it.
  let followText = true;
  let activePane: string | null = null;
  let selectionRequest = 0;
  let pendingSelection: number | null = null;
  let selectionAcks = false;
  let paneItems: RemotePaneItem[] = [];
  let topbarSwipe: { pointerId?: number; x: number; y: number; ignore: boolean } | null = null;
  let suppressTopbarClick = false;
  let suppressTopbarPointerClick = false;
  let suppressTopbarClickTimer: ReturnType<typeof setTimeout> | undefined;
  const repeatStops: Array<() => void> = [];
  const pressGenerations = new WeakMap<EventTarget, number>();
  let keyGeneration = 0;
  const cancelKeyPresses = (): void => {
    keyGeneration++;
    for (const stop of repeatStops) stop();
  };
  // A click can arrive after a held key was stopped by a pane change or reconnect.
  const secondaryTouch = (event: PointerEvent) => event.pointerType === 'touch' && !event.isPrimary;
  keybar.addEventListener('pointerdown', (event) => {
    if (secondaryTouch(event)) return;
    if (event.target) pressGenerations.set(event.target, reconnecting || !inputAllowed ? -1 : keyGeneration);
  }, true);
  keybar.addEventListener('click', (event) => {
    if (!event.target || event.detail === 0) return;
    const generation = pressGenerations.get(event.target);
    if (generation === undefined || generation === keyGeneration) return;
    pressGenerations.delete(event.target);
    event.preventDefault();
    event.stopPropagation();
  }, true);
  const clearTopbarSwipe = (): void => {
    topbarSwipe = null;
  };
  const clearTopbarClickSuppression = (): void => {
    suppressTopbarPointerClick = false;
    suppressTopbarClick = false;
    if (suppressTopbarClickTimer !== undefined) {
      clearTimeout(suppressTopbarClickTimer);
      suppressTopbarClickTimer = undefined;
    }
  };
  const suppressNextTopbarClick = (): void => {
    suppressTopbarClick = true;
    suppressTopbarPointerClick = true;
    if (suppressTopbarClickTimer !== undefined) clearTimeout(suppressTopbarClickTimer);
    suppressTopbarClickTimer = setTimeout(() => {
      suppressTopbarClickTimer = undefined;
      suppressTopbarClick = false;
    }, 0);
  };
  const zoomByPane = new Map<string, number>();
  const viewByPane = new Map<string, ViewChoice>();
  let fitSize = 0;
  let lastCols = 0;
  let historySequence = 0;
  let historyPending: number | undefined;
  let historyNotice = false;
  let historyTimer: ReturnType<typeof setTimeout> | undefined;
  let historyCoolingDown = false;
  let historyCooldownTimer: ReturnType<typeof setTimeout> | undefined;
  let historyBody = '';
  let pasteAttempt = 0;
  let clipboardTimer: ReturnType<typeof setTimeout> | undefined;
  let pasteHandled = false;
  let pasteHandledTimer: ReturnType<typeof setTimeout> | undefined;
  let zoomFrame: number | undefined;
  let pendingScrollLeft: number | null = null;
  let pendingScrollTop: number | null = null;
  let ignoreScrollLeft = 0;
  let ignoreScrollTop = 0;
  let lastInteractionAt = 0;
  let lastPinchAt = 0;
  let pinchActive = false;
  let pinchStartZoom = 1;
  let pinchStartFontSize = TEXT_FONT_SIZE;
  let pinchStartDistance = 0;
  let pinchPadLeft = 0;
  let pinchPadTop = 0;
  let pinchVertical: { clientY: number; fraction: number } | undefined;

  const clearHistoryPending = (): void => {
    historyPending = undefined;
    if (historyTimer !== undefined) {
      clearTimeout(historyTimer);
      historyTimer = undefined;
    }
    historyButton.textContent = 'History';
    historyButton.disabled = historyCoolingDown;
  };
  const clearHistoryCooldown = (): void => {
    historyCoolingDown = false;
    if (historyCooldownTimer !== undefined) {
      clearTimeout(historyCooldownTimer);
      historyCooldownTimer = undefined;
    }
    historyButton.disabled = false;
  };
  const startHistoryCooldown = (): void => {
    historyCoolingDown = true;
    historyButton.disabled = true;
    if (historyCooldownTimer !== undefined) clearTimeout(historyCooldownTimer);
    historyCooldownTimer = setTimeout(() => {
      historyCooldownTimer = undefined;
      historyCoolingDown = false;
      historyButton.disabled = false;
    }, HISTORY_COOLDOWN);
  };
  const finishHistoryRequest = (historyId: number | undefined): boolean => {
    if (historyPending === undefined || historyId !== historyPending) return false;
    clearHistoryPending();
    startHistoryCooldown();
    return true;
  };
  const cancelClipboardRead = (): void => {
    pasteAttempt++;
    if (clipboardTimer !== undefined) {
      clearTimeout(clipboardTimer);
      clipboardTimer = undefined;
    }
  };
  const showNotice = (text: string, fromHistory = false): void => {
    historyNotice = fromHistory;
    notice.textContent = text;
    notice.hidden = false;
    if (noticeTimer !== undefined) clearTimeout(noticeTimer);
    noticeTimer = setTimeout(hideNotice, NOTICE_DURATION);
  };
  const hideNotice = (): void => {
    historyNotice = false;
    if (noticeTimer !== undefined) clearTimeout(noticeTimer);
    noticeTimer = undefined;
    notice.textContent = '';
    notice.hidden = true;
  };
  const stopTimers = (): void => {
    if (pingTimer !== undefined) clearInterval(pingTimer);
    pingTimer = undefined;
    cancelKeyPresses();
    clearTopbarSwipe();
    clearTopbarClickSuppression();
    clearHistoryPending();
    clearHistoryCooldown();
    cancelClipboardRead();
    if (pasteHandledTimer !== undefined) {
      clearTimeout(pasteHandledTimer);
      pasteHandledTimer = undefined;
    }
    pasteHandled = false;
    setCtrl(false);
    setAlt(false);
  };

  const sendMessage = (message: ClientMessage | string): void => {
    if (!socket || !socketOpened || ended || disposed) return;
    channel?.send(typeof message === 'string' ? message : JSON.stringify(message));
  };
  const inputBlocked = (): boolean => !inputAllowed || ended || disposed || reconnecting;
  const sendInput = (data: string): void => {
    if (!data || activePane === null || inputBlocked()) return;
    const encoded = encodeInput(data, activePane);
    if (encoded === null) {
      showNotice('Input too long');
      return;
    }
    sendMessage(encoded);
    resumeFollowing();
  };

  const pasteText = (text: string): boolean => {
    if (inputBlocked() || activePane === null) return false;
    const cleaned = text.replace(/\u0000/g, '');
    if (cleaned.length === 0) return false;
    if (utf8Encoder.encode(cleaned).length > MAX_PASTE_BYTES) {
      showNotice('Paste is limited to 16 KB');
      return false;
    }
    if (hasPasteControl(cleaned) && !window.confirm(PASTE_CONFIRM)) return false;
    const encoded = encodePaste(cleaned, activePane);
    if (encoded === null) {
      showNotice('Paste is too large');
      return false;
    }
    sendMessage(encoded);
    resumeFollowing();
    return true;
  };
  const clipboardApi = (): Partial<Clipboard> | undefined => {
    if (typeof navigator === 'undefined') return undefined;
    return (navigator as Navigator & { clipboard?: Partial<Clipboard> }).clipboard;
  };
  const openHistory = (text: string): void => {
    historyBody = text;
    historyText.textContent = text;
    historyOverlay.hidden = false;
    historyText.scrollTop = historyText.scrollHeight;
  };
  const closeHistory = (): void => {
    historyOverlay.hidden = true;
  };
  const clearHistory = (): void => {
    closeHistory();
    historyBody = '';
    historyText.textContent = '';
  };
  const copyHistory = async (): Promise<void> => {
    const clipboard = clipboardApi();
    if (!clipboard || typeof clipboard.writeText !== 'function') {
      showNotice('Select text and choose Copy');
      return;
    }
    try {
      await clipboard.writeText(historyBody);
      if (ended || disposed) return;
      showNotice('Copied');
    } catch {
      if (ended || disposed) return;
      showNotice('Select text and choose Copy');
    }
  };
  const openPasteSheet = (): void => {
    if (inputBlocked()) return;
    cancelClipboardRead();
    pasteInput.value = '';
    pasteButton.disabled = true;
    pasteSheet.hidden = false;
  };
  const closePasteSheet = (): void => {
    pasteInput.value = '';
    pasteSheet.hidden = true;
    pasteButton.disabled = !inputAllowed;
  };
  const pasteFromClipboard = async (): Promise<void> => {
    if (inputBlocked() || !pasteSheet.hidden) return;
    cancelClipboardRead();
    const attempt = pasteAttempt;
    const clipboard = clipboardApi();
    if (!clipboard || typeof clipboard.readText !== 'function') {
      openPasteSheet();
      return;
    }
    const readText = clipboard.readText;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const timeout = new Promise<{ kind: 'timeout' }>((resolve) => {
      timer = setTimeout(() => {
        if (clipboardTimer === timer) clipboardTimer = undefined;
        resolve({ kind: 'timeout' });
      }, CLIPBOARD_TIMEOUT);
    });
    clipboardTimer = timer;
    let read: Promise<{ kind: 'text'; value: unknown } | { kind: 'error' }>;
    try {
      read = Promise.resolve(readText.call(clipboard)).then(
        (value): { kind: 'text'; value: unknown } => ({ kind: 'text', value }),
        (): { kind: 'error' } => ({ kind: 'error' })
      );
    } catch {
      clearTimeout(timer);
      if (clipboardTimer === timer) clipboardTimer = undefined;
      openPasteSheet();
      return;
    }
    const outcome = await Promise.race([read, timeout]);
    if (timer !== undefined) clearTimeout(timer);
    if (clipboardTimer === timer) clipboardTimer = undefined;
    if (outcome.kind === 'timeout') {
      if (pasteAttempt === attempt && !ended && !disposed) openPasteSheet();
      return;
    }
    if (pasteAttempt !== attempt || ended || disposed || !pasteSheet.hidden) return;
    if (outcome.kind === 'error') {
      openPasteSheet();
      return;
    }
    pasteText(typeof outcome.value === 'string' ? outcome.value : '');
  };

  copyAllButton.addEventListener('click', () => { void copyHistory(); });
  doneButton.addEventListener('click', () => {
    // The toolbar allows another request while the previous snapshot is visible.
    finishHistoryRequest(historyPending);
    closeHistory();
  });
  pasteButton.addEventListener('click', () => { void pasteFromClipboard(); });
  sendPasteButton.addEventListener('click', () => {
    const text = pasteInput.value;
    if (pasteText(text)) closePasteSheet();
  });
  cancelPasteButton.addEventListener('click', closePasteSheet);
  historyButton.addEventListener('click', () => {
    if (historyPending !== undefined || historyCoolingDown || ended || disposed || reconnecting || activePane === null) return;
    if (historyNotice) hideNotice();
    const historyId = ++historySequence;
    historyPending = historyId;
    historyButton.textContent = 'Loading…';
    historyButton.disabled = true;
    historyTimer = setTimeout(() => {
      if (historyPending !== historyId) return;
      clearHistoryPending();
      showNotice(HISTORY_TIMEOUT_NOTICE, true);
    }, HISTORY_TIMEOUT);
    sendMessage({ t: 'history', pane: activePane, historyId });
  });

  const ctrlButton = document.createElement('button');
  ctrlButton.type = 'button';
  ctrlButton.className = 'remote-key';
  ctrlButton.dataset.key = 'ctrl';
  ctrlButton.textContent = 'Ctrl';
  ctrlButton.setAttribute('aria-pressed', 'false');
  const altButton = document.createElement('button');
  altButton.type = 'button';
  altButton.className = 'remote-key';
  altButton.dataset.key = 'alt';
  altButton.textContent = 'Alt';
  altButton.setAttribute('aria-pressed', 'false');
  const setCtrl = (latched: boolean): void => {
    ctrlLatched = latched;
    ctrlButton.dataset.active = latched ? 'true' : 'false';
    ctrlButton.setAttribute('aria-pressed', latched ? 'true' : 'false');
    ctrlButton.classList.toggle('active', latched);
  };
  const setAlt = (latched: boolean): void => {
    altLatched = latched;
    altButton.dataset.active = latched ? 'true' : 'false';
    altButton.setAttribute('aria-pressed', latched ? 'true' : 'false');
    altButton.classList.toggle('active', latched);
  };
  const sendTypedInput = (text: string): void => {
    if (!text || inputBlocked()) return;
    const controlled = ctrlLatched ? applyCtrl(text) : text;
    const output = altLatched ? `\x1b${controlled}` : controlled;
    if (ctrlLatched) setCtrl(false);
    if (altLatched) setAlt(false);
    sendInput(output);
  };
  const pressKeyBarKey = (key: KeyBarKey, throughLatches: boolean): void => {
    if (inputBlocked()) return;
    const bytes = keyBarBytes(key);
    if (!bytes) return;
    if (throughLatches) {
      sendTypedInput(bytes);
      return;
    }
    const altUsed = altLatched;
    if (ctrlLatched) setCtrl(false);
    if (altLatched) setAlt(false);
    sendInput(altUsed ? `\x1b${bytes}` : bytes);
  };
  const appendKey = (
    key: KeyBarKey,
    label: string,
    options: { repeat?: boolean; symbols?: boolean } = {}
  ): HTMLButtonElement => {
    const button = document.createElement('button');
    button.type = 'button';
    button.className = 'remote-key';
    button.dataset.key = key;
    button.textContent = label;
    const press = (): void => {
      pressKeyBarKey(key, options.symbols === true);
    };
    if (options.repeat) {
      let holding = false;
      let delayTimer: ReturnType<typeof setTimeout> | undefined;
      let repeatTimer: ReturnType<typeof setInterval> | undefined;
      let suppressClick = false;
      const stop = (): void => {
        holding = false;
        if (delayTimer !== undefined) {
          clearTimeout(delayTimer);
          delayTimer = undefined;
        }
        if (repeatTimer !== undefined) {
          clearInterval(repeatTimer);
          repeatTimer = undefined;
        }
      };
      const stopAndReset = (): void => {
        stop();
        suppressClick = false;
      };
      button.addEventListener('pointerdown', (rawEvent) => {
        if (inputBlocked()) return;
        const event = rawEvent as PointerEvent;
        if (secondaryTouch(event) || (event.button !== undefined && event.button > 0)) return;
        // Prevent WebKit's mouse press from blurring a focused arrow. Cancelling
        // a touch press here would also suppress the click for a short tap.
        if (event.pointerType === 'mouse') event.preventDefault();
        suppressClick = false;
        stop();
        holding = true;
        delayTimer = setTimeout(() => {
          delayTimer = undefined;
          if (!holding) return;
          suppressClick = true;
          // Restoring input focus here would blur a focused arrow and stop its hold.
          press();
          repeatTimer = setInterval(() => {
            if (!holding) {
              stop();
              return;
            }
            press();
          }, REPEAT_INTERVAL);
        }, REPEAT_DELAY);
      });
      const release = (event: PointerEvent): void => {
        if (secondaryTouch(event)) return;
        if (event.type === 'pointercancel') {
          stopAndReset();
          return;
        }
        const repeated = repeatTimer !== undefined;
        stop();
        if (repeated && event.type === 'pointerup') input.focus();
      };
      button.addEventListener('pointerup', release);
      button.addEventListener('pointercancel', release);
      button.addEventListener('pointerleave', release);
      button.addEventListener('blur', stop);
      button.addEventListener('click', (event) => {
        // A pointer press gets one click or a stream of repeats. A delayed click
        // from an earlier hold must not add a step after the next tap.
        // Keyboard and assistive clicks have zero detail and work independently.
        if (event.detail !== 0) {
          if (holding) return;
          if (suppressClick) {
            input.focus();
            return;
          }
          suppressClick = pressGenerations.has(button);
        }
        press();
        input.focus();
      });
      repeatStops.push(stopAndReset);
    } else {
      button.addEventListener('click', () => {
        press();
        input.focus();
      });
    }
    keybar.appendChild(button);
    return button;
  };
  appendKey('esc', 'Esc');
  appendKey('tab', 'Tab');
  ctrlButton.addEventListener('click', () => {
    if (inputBlocked()) return;
    setCtrl(!ctrlLatched);
    input.focus();
  });
  keybar.appendChild(ctrlButton);
  altButton.addEventListener('click', () => {
    if (inputBlocked()) return;
    setAlt(!altLatched);
    input.focus();
  });
  keybar.appendChild(altButton);
  appendKey('up', '↑', { repeat: true });
  appendKey('down', '↓', { repeat: true });
  appendKey('left', '←', { repeat: true });
  appendKey('right', '→', { repeat: true });
  appendKey('ctrl-c', '^C');
  appendKey('home', 'Home');
  appendKey('end', 'End');
  appendKey('pgup', 'PgUp');
  appendKey('pgdn', 'PgDn');
  appendKey('pipe', '|', { symbols: true });
  appendKey('tilde', '~', { symbols: true });
  appendKey('slash', '/', { symbols: true });
  appendKey('dash', '-', { symbols: true });
  window.addEventListener('blur', cancelKeyPresses);

  const focusInput = (): void => {
    if (Date.now() - lastPinchAt < PINCH_TAP_GUARD) return;
    if (currentView === 'text' && hasSelectionInside(reader.element)) return;
    input.focus();
  };
  canvas.addEventListener('click', focusInput);
  canvas.addEventListener('pointerdown', (rawEvent) => {
    const event = rawEvent as PointerEvent;
    if (event.pointerType === 'touch') return;
    focusInput();
  });
  stage.addEventListener('click', focusInput);

  input.addEventListener('compositionstart', () => {
    if (inputBlocked()) {
      composing = false;
      input.value = '';
      return;
    }
    composing = true;
  });
  input.addEventListener('compositionend', (rawEvent) => {
    const event = rawEvent as CompositionEvent;
    const data = typeof event.data === 'string' ? event.data : '';
    const wasComposing = composing;
    composing = false;
    input.value = '';
    if (!wasComposing) return;
    sendTypedInput(data);
  });
  input.addEventListener('paste', (rawEvent) => {
    const event = rawEvent as ClipboardEvent;
    if (inputBlocked()) {
      event.preventDefault();
      input.value = '';
      return;
    }
    const text = event.clipboardData?.getData('text/plain') ?? '';
    if (text.length === 0) return;
    event.preventDefault();
    pasteHandled = true;
    if (pasteHandledTimer !== undefined) clearTimeout(pasteHandledTimer);
    pasteHandledTimer = setTimeout(() => {
      pasteHandledTimer = undefined;
      pasteHandled = false;
    }, 0);
    pasteText(text);
  });
  input.addEventListener('beforeinput', (rawEvent) => {
    const event = rawEvent as InputEvent;
    if (inputBlocked()) {
      event.preventDefault();
      input.value = '';
      return;
    }
    if (composing || event.isComposing) return;
    const inputType = typeof event.inputType === 'string' ? event.inputType : '';
    const data = typeof event.data === 'string' ? event.data : null;
    if (inputType === 'insertFromPaste') {
      if (pasteHandled) {
        event.preventDefault();
        input.value = '';
        return;
      }
      const pasted = data ?? '';
      if (pasted.length > 0) {
        event.preventDefault();
        input.value = '';
        pasteText(pasted);
      }
      return;
    }
    const bytes = softKeyboardBytes(inputType, data);
    if (bytes === null) return;
    event.preventDefault();
    sendTypedInput(bytes);
    input.value = '';
  });

  const effectiveView = (): ActiveView => {
    if (layout.multiple) return 'screen';
    const choice = activePane === null ? 'auto' : viewByPane.get(activePane) ?? 'auto';
    if (choice === 'text') return 'text';
    if (choice === 'screen') return 'screen';
    // Phones and tablets read wrapped text; a full-screen program does not change that.
    const narrow = Math.min(window.innerWidth, window.innerHeight) < PHONE_MAX_SIDE;
    return narrow || isTouchFirst() ? 'text' : 'screen';
  };
  const isAtBottom = (): boolean => stage.scrollHeight - stage.scrollTop - stage.clientHeight <= TEXT_FOLLOW_SLOP;
  const updateLatestButton = (): void => {
    latestButton.hidden = currentView !== 'text' || followText;
  };
  const scrollStageToBottom = (): void => {
    stage.scrollTop = Math.max(0, stage.scrollHeight - stage.clientHeight);
    ignoreScrollLeft = stage.scrollLeft;
    ignoreScrollTop = stage.scrollTop;
    updateLatestButton();
  };
  const updateFitButton = (view: ActiveView = effectiveView()): void => {
    fitButton.disabled = view === 'text' ? readerFontSize === TEXT_FONT_SIZE : zoom === 1;
    fitButton.hidden = fitButton.disabled;
  };
  const syncView = (): { view: ActiveView; changed: boolean } => {
    const view = effectiveView();
    const changed = currentView !== view;
    currentView = view;
    const text = view === 'text';
    stage.dataset.view = text ? 'Text' : 'Screen';
    canvas.hidden = text;
    reader.element.hidden = !text;
    reader.element.style.fontSize = `${readerFontSize}px`;
    viewButton.hidden = layout.multiple;
    viewButton.textContent = text ? 'Screen' : 'Text';
    if (text) {
      stage.dataset.scaled = 'false';
      if (changed) {
        stage.scrollLeft = 0;
        ignoreScrollLeft = 0;
      }
    }
    updateFitButton(view);
    updateLatestButton();
    return { view, changed };
  };
  /** Return to the bottom after a change in content or geometry, unless the user scrolled away. */
  const settleText = (): void => {
    if (followText) {
      scrollStageToBottom();
      // Following a long screen can leave the prompt above the fold while the keyboard is open.
      // A full-screen program can put its cursor on any row, so follow that instead of the bottom.
      const typingWithKeyboard = keyboardInsetPx > 0 && document.activeElement === input;
      const programCursor = buffer.isAlternate() && buffer.getCursor().visible;
      if (typingWithKeyboard || programCursor) scrollReaderCursorIntoView();
    }
    updateLatestButton();
  };
  /** Typing goes to the live prompt, so it returns there like any terminal. */
  const resumeFollowing = (): void => {
    if (currentView !== 'text' || followText) return;
    followText = true;
    settleText();
  };
  const renderReader = (): void => {
    reader.render(buffer);
    settleText();
  };
  const setReaderFontSize = (size: number): void => {
    const next = Math.min(TEXT_FONT_MAX, Math.max(TEXT_FONT_MIN, size));
    if (next === readerFontSize) return;
    readerFontSize = next;
    reader.element.style.fontSize = `${next}px`;
    updateFitButton();
    settleText();
  };
  const measureCharWidth = (size: number): number => {
    renderer.setFontSize(size);
    return renderer.getMetrics().width;
  };
  let leftInset = 0;
  let rightInset = 0;
  const applyLayout = (): void => {
    const dims = buffer.getDimensions();
    if (dims.cols <= 0 || dims.rows <= 0) {
      updateFitButton();
      return;
    }
    lastCols = dims.cols;
    if (effectiveView() === 'text') {
      stage.dataset.scaled = 'false';
      canvasNeedsFullRedraw = true;
      updateFitButton();
      return;
    }
    const style = window.getComputedStyle(stage);
    leftInset = Number.parseFloat(style.paddingLeft) || 0;
    rightInset = Number.parseFloat(style.paddingRight) || 0;
    const available = Math.max(0, stage.clientWidth - leftInset - rightInset);
    const base = fitFontSize(dims.cols, available, measureCharWidth);
    fitSize = base;
    const maxZoom = maxZoomForFit(base, MAX_FONT_SIZE);
    if (zoom > maxZoom) zoom = maxZoom;
    updateFitButton();
    const size = effectiveFontSize(base, zoom, MAX_FONT_SIZE);
    // A wide pane can overflow even at the minimum font. Scale from its
    // fitted width throughout a pinch so the first zoom step doesn't jump.
    const scaleCanvas = available > 0 && dims.cols * renderer.getMetrics().width > available;
    canvas.style.maxWidth = scaleCanvas ? `${zoom * 100}%` : '';
    stage.dataset.scaled = String(scaleCanvas);
    renderer.setFontSize(size);
    renderer.render(buffer, true);
    canvasNeedsFullRedraw = false;
  };
  const followCursor = (allowAtZoomOne = false, skipFollowPause = false): void => {
    const typingWithKeyboard = keyboardInsetPx > 0 && document.activeElement === input;
    if (zoom <= 1 && !allowAtZoomOne && !typingWithKeyboard && !layout.multiple) return;
    if (!skipFollowPause && Date.now() - lastInteractionAt < FOLLOW_PAUSE) return;
    const dims = buffer.getDimensions();
    if (dims.cols <= 0 || dims.rows <= 0) return;
    const cursor = buffer.getCursor();
    const stageRect = stage.getBoundingClientRect();
    const canvasRect = canvas.getBoundingClientRect();
    const metrics = stage.dataset.scaled === 'true'
      ? { width: canvasRect.width / dims.cols, height: canvasRect.height / dims.rows }
      : renderer.getMetrics();
    const topInset = topbar.hidden ? 0 : Math.max(0, topbar.getBoundingClientRect().bottom - stageRect.top);
    const cellLeft = canvasRect.left - stageRect.left + cursor.x * metrics.width;
    const cellTop = canvasRect.top - stageRect.top + cursor.y * metrics.height;
    let left = stage.scrollLeft;
    let top = stage.scrollTop;
    const rightLimit = stage.clientWidth - rightInset;
    if (cellLeft < leftInset) left += cellLeft - leftInset;
    else if (cellLeft + metrics.width > rightLimit) left += cellLeft + metrics.width - rightLimit;
    const bottomLimit = Math.max(0, stage.clientHeight - agentInsetPx);
    if (cellTop < topInset) top += cellTop - topInset;
    else if (cellTop + metrics.height > bottomLimit) top += cellTop + metrics.height - bottomLimit;
    const nextLeft = Math.max(0, left);
    const nextTop = Math.max(0, top);
    if (nextLeft === stage.scrollLeft && nextTop === stage.scrollTop) return;
    stage.scrollLeft = nextLeft;
    stage.scrollTop = nextTop;
    ignoreScrollLeft = stage.scrollLeft;
    ignoreScrollTop = stage.scrollTop;
  };
  const scrollReaderCursorIntoView = (): void => {
    if (currentView !== 'text') return;
    let target = reader.element.querySelector<HTMLElement>('.remote-reader-cursor');
    if (!target) {
      const cursor = buffer.getCursor();
      const lines = reader.element.querySelectorAll<HTMLElement>('.remote-reader-line');
      for (let index = 0; index < lines.length; index++) {
        const line = lines.item(index);
        const first = Number(line.dataset.firstRow);
        const last = Number(line.dataset.lastRow);
        if (Number.isFinite(first) && Number.isFinite(last) && cursor.y >= first && cursor.y <= last) {
          target = line;
          break;
        }
      }
    }
    if (!target) return;
    // A prompt drawn inside a wide box scrolls sideways with its block.
    const block = target.closest<HTMLElement>('.remote-reader-block');
    if (block && target.classList.contains('remote-reader-cursor')) {
      const cell = target.getBoundingClientRect();
      const frame = block.getBoundingClientRect();
      if (cell.right > frame.right) block.scrollLeft += cell.right - frame.right;
      else if (cell.left < frame.left) block.scrollLeft += cell.left - frame.left;
    }
    const rect = target.getBoundingClientRect();
    const stageRect = stage.getBoundingClientRect();
    const topInset = topbar.hidden ? 0 : Math.max(0, topbar.getBoundingClientRect().bottom - stageRect.top);
    const bottomLimit = Math.max(0, stage.clientHeight - agentInsetPx);
    const cellTop = rect.top - stageRect.top;
    const cellBottom = rect.bottom - stageRect.top;
    let top = stage.scrollTop;
    if (cellTop < topInset) top += cellTop - topInset;
    else if (cellBottom > bottomLimit) top += cellBottom - bottomLimit;
    const next = Math.max(0, top);
    if (next === stage.scrollTop) return;
    stage.scrollTop = next;
    ignoreScrollTop = stage.scrollTop;
    updateLatestButton();
  };
  const revealCursor = (): void => {
    if (currentView === 'text') scrollReaderCursorIntoView();
    else followCursor(true, true);
  };
  const scheduleZoomLayout = (): void => {
    if (disposed || zoomFrame !== undefined) return;
    zoomFrame = requestAnimationFrame(() => {
      zoomFrame = undefined;
      applyLayout();
      if (pinchVertical) {
        const after = canvas.getBoundingClientRect();
        if (after.height > 0) {
          pendingScrollTop = Math.max(0, stage.scrollTop + after.top + pinchVertical.fraction * after.height - pinchVertical.clientY);
        }
        pinchVertical = undefined;
      }
      if (pendingScrollLeft !== null || pendingScrollTop !== null) {
        const left = pendingScrollLeft ?? stage.scrollLeft;
        const top = pendingScrollTop ?? stage.scrollTop;
        pendingScrollLeft = null;
        pendingScrollTop = null;
        stage.scrollLeft = Math.max(0, left);
        stage.scrollTop = Math.max(0, top);
        ignoreScrollLeft = stage.scrollLeft;
        ignoreScrollTop = stage.scrollTop;
      }
      followCursor();
    });
  };
  const touchDistance = (touches: TouchList): number => {
    const first = touches[0];
    const second = touches[1];
    if (!first || !second) return 0;
    return Math.hypot(first.clientX - second.clientX, first.clientY - second.clientY);
  };
  const onTouchStart = (event: TouchEvent): void => {
    if (event.touches.length < 2) return;
    if (event.touches.length === 2) event.preventDefault();
    pinchActive = true;
    pinchVertical = undefined;
    pinchStartZoom = zoom;
    pinchStartFontSize = readerFontSize;
    pinchStartDistance = touchDistance(event.touches);
    const style = window.getComputedStyle(stage);
    pinchPadLeft = Number.parseFloat(style.paddingLeft) || 0;
    pinchPadTop = Number.parseFloat(style.paddingTop) || 0;
    lastPinchAt = Date.now();
    lastInteractionAt = lastPinchAt;
  };
  const onTouchMove = (event: TouchEvent): void => {
    if (!pinchActive || event.touches.length < 2) return;
    event.preventDefault();
    const touches = event.touches;
    const now = Date.now();
    if (effectiveView() === 'text') {
      lastPinchAt = now;
      lastInteractionAt = now;
      if (!(pinchStartDistance > 0)) return;
      setReaderFontSize(pinchStartFontSize * touchDistance(touches) / pinchStartDistance);
      return;
    }
    const rawZoom = pinchZoom(pinchStartZoom, pinchStartDistance, touchDistance(touches));
    const nextZoom = fitSize > 0 ? Math.min(rawZoom, maxZoomForFit(fitSize, MAX_FONT_SIZE)) : rawZoom;
    lastPinchAt = now;
    lastInteractionAt = now;
    if (nextZoom === zoom) return;
    const beforeSize = fitSize > 0 ? effectiveFontSize(fitSize, zoom, MAX_FONT_SIZE) : 0;
    const afterSize = fitSize > 0 ? effectiveFontSize(fitSize, nextZoom, MAX_FONT_SIZE) : 0;
    const ratio = beforeSize > 0 && afterSize > 0 ? afterSize / beforeSize : nextZoom / zoom;
    const first = touches[0];
    const second = touches[1];
    const clientY = (first.clientY + second.clientY) / 2;
    if (stage.dataset.scaled === 'true') {
      const before = canvas.getBoundingClientRect();
      pinchVertical = before.height > 0 ? { clientY, fraction: (clientY - before.top) / before.height } : undefined;
    } else {
      pinchVertical = undefined;
    }
    const rect = stage.getBoundingClientRect();
    const midX = (first.clientX + second.clientX) / 2 - rect.left - pinchPadLeft;
    const midY = clientY - rect.top - pinchPadTop;
    const baseLeft = pendingScrollLeft ?? stage.scrollLeft;
    const baseTop = pendingScrollTop ?? stage.scrollTop;
    pendingScrollLeft = (baseLeft + midX) * ratio - midX;
    pendingScrollTop = (baseTop + midY) * ratio - midY;
    zoom = nextZoom;
    updateFitButton();
    scheduleZoomLayout();
  };
  const onTouchEnd = (event: TouchEvent): void => {
    if (!pinchActive || event.touches.length >= 2) return;
    pinchActive = false;
    lastPinchAt = Date.now();
    lastInteractionAt = lastPinchAt;
  };
  const onStageScroll = (): void => {
    if (stage.scrollLeft === ignoreScrollLeft && stage.scrollTop === ignoreScrollTop) return;
    ignoreScrollLeft = stage.scrollLeft;
    ignoreScrollTop = stage.scrollTop;
    lastInteractionAt = Date.now();
    if (currentView === 'text') followText = isAtBottom();
    updateLatestButton();
  };
  fitButton.addEventListener('click', () => {
    if (effectiveView() === 'text') {
      if (readerFontSize === TEXT_FONT_SIZE) return;
      setReaderFontSize(TEXT_FONT_SIZE);
      return;
    }
    if (zoom === 1) return;
    zoom = 1;
    pinchVertical = undefined;
    pendingScrollLeft = null;
    pendingScrollTop = null;
    applyLayout();
    stage.scrollLeft = 0;
    ignoreScrollLeft = stage.scrollLeft;
    ignoreScrollTop = stage.scrollTop;
    followCursor(true, true);
    if (stage.scrollLeft !== 0) {
      stage.scrollLeft = 0;
      ignoreScrollLeft = stage.scrollLeft;
    }
  });
  viewButton.addEventListener('click', () => {
    if (ended || disposed || reconnecting || activePane === null || layout.multiple) return;
    viewByPane.set(activePane, effectiveView() === 'text' ? 'screen' : 'text');
    followText = true;
    const { view } = syncView();
    if (view === 'text') {
      renderReader();
    } else {
      canvasNeedsFullRedraw = true;
      applyLayout();
      followCursor(true, true);
    }
  });
  latestButton.addEventListener('click', () => {
    if (ended || disposed || reconnecting || currentView !== 'text') return;
    followText = true;
    settleText();
  });

  stage.addEventListener('scroll', onStageScroll);
  stage.addEventListener('touchstart', onTouchStart, { passive: false });
  stage.addEventListener('touchmove', onTouchMove, { passive: false });
  stage.addEventListener('touchend', onTouchEnd);
  stage.addEventListener('touchcancel', onTouchEnd);

  const handleResize = (): void => {
    const { view, changed } = syncView();
    if (view === 'text') {
      if (changed) renderReader();
      else settleText();
      return;
    }
    if (changed) canvasNeedsFullRedraw = true;
    applyLayout();
    // A rotation can clamp scrollTop and emit a scroll event before this resize.
    followCursor(false, layout.multiple && zoom === 1);
  };
  const visualViewport = window.visualViewport ?? null;
  const updateKeyboardInset = (): void => {
    if (!visualViewport) return;
    const inset = keyboardInset(window.innerHeight, visualViewport.height, visualViewport.offsetTop);
    const keyboardGrowing = inset > keyboardInsetPx;
    keyboardInsetPx = inset;
    const value = `${inset}px`;
    root.style.setProperty('--keyboard-inset', value);
    document.documentElement.style.setProperty('--keyboard-inset', value);
    if (currentView === 'text') settleText();
    if (keyboardGrowing && document.activeElement === input) revealCursor();
  };
  input.addEventListener('focus', () => {
    if (!ended && !disposed && keyboardInsetPx > 0) revealCursor();
  });

  const updateTitle = (): void => {
    const index = activePane === null ? -1 : paneItems.findIndex((item) => item.id === activePane);
    const multiple = paneItems.length > 1 && index >= 0;
    prevPaneButton.hidden = !multiple;
    nextPaneButton.hidden = !multiple;
    if (index < 0) {
      title.textContent = '';
      title.disabled = true;
      return;
    }
    const base = paneDisplayTitle(paneItems[index]);
    title.textContent = paneItems.length > 1 ? `${base} \u25be ${index + 1}/${paneItems.length}` : base;
    title.disabled = paneItems.length <= 1;
  };
  const refreshAgent = (): void => {
    const item = activePane === null ? undefined : paneItems.find((entry) => entry.id === activePane);
    agentControlsActive = item?.agent === true;
    updateAgentBanner();
  };
  const closePaneSheet = (): void => {
    paneSheet.hidden = true;
  };
  const switchPane = (paneId: string, userInitiated: boolean): void => {
    if (userInitiated && (ended || disposed || reconnecting)) return;
    clearTopbarSwipe();
    if (activePane !== null && paneItems.some((item) => item.id === activePane)) zoomByPane.set(activePane, zoom);
    // A late compositionend belongs to the previous pane, even after a round trip.
    composing = false;
    input.value = '';
    pinchActive = false;
    pinchVertical = undefined;
    lastPinchAt = 0;
    lastInteractionAt = 0;
    stage.scrollLeft = ignoreScrollLeft = 0;
    stage.scrollTop = ignoreScrollTop = 0;
    activePane = paneId;
    buffer = new RemoteScreenBuffer();
    renderer.clear();
    reader.clear();
    followText = true;
    canvasNeedsFullRedraw = true;
    clearHistory();
    clearHistoryPending();
    if (historyNotice) hideNotice();
    closePasteSheet();
    cancelClipboardRead();
    setCtrl(false);
    setAlt(false);
    cancelKeyPresses();
    closePaneSheet();
    zoom = zoomByPane.get(paneId) ?? 1;
    pendingScrollLeft = null;
    pendingScrollTop = null;
    fitSize = 0;
    lastCols = 0;
    updateFitButton();
    updateTitle();
    refreshAgent();
    layout.sync(paneItems, paneId, previews);
    syncView();
    if (userInitiated) {
      const request = ++selectionRequest;
      const encoded = encodeSelect(paneId, request);
      if (encoded !== null) {
        pendingSelection = request;
        sendMessage(encoded);
      }
    }
  };
  let previews = false;
  const layout = new PhonePaneLayout(stage, paneSheetList, {
    live: () => !disposed && !ended && !reconnecting && root.dataset.state === 'live',
    send: sendMessage,
    select: id => switchPane(id, true),
    resize: handleResize,
    closePicker: closePaneSheet,
  });
  syncView();
  const stepPane = (direction: number): boolean => {
    if (ended || disposed || reconnecting || activePane === null || paneItems.length <= 1) return false;
    const index = paneItems.findIndex((item) => item.id === activePane);
    if (index < 0) return false;
    const next = paneItems[(index + direction + paneItems.length) % paneItems.length];
    if (next.id === activePane) return false;
    switchPane(next.id, true);
    return true;
  };
  const startsOnTopbarAction = (target: EventTarget | null): boolean => {
    const element = target as Element | null;
    if (!element || typeof element.closest !== 'function') return false;
    return element.closest('[data-action="fit"], [data-action="view"], [data-action="paste"], [data-action="history"]') !== null;
  };
  const startTopbarSwipe = (target: EventTarget | null, x: number, y: number, pointerId?: number): void => {
    topbarSwipe = { pointerId, x, y, ignore: startsOnTopbarAction(target) };
  };
  const endTopbarSwipe = (x: number, y: number, pointerId?: number): void => {
    const swipe = topbarSwipe;
    topbarSwipe = null;
    if (!swipe) return;
    if (pointerId !== undefined && swipe.pointerId !== undefined && swipe.pointerId !== pointerId) return;
    clearTopbarClickSuppression();
    if (swipe.ignore) return;
    const dx = x - swipe.x;
    const dy = y - swipe.y;
    if (Math.abs(dx) < TOPBAR_SWIPE_MIN || Math.abs(dx) <= Math.abs(dy)) return;
    if (stepPane(dx < 0 ? 1 : -1)) suppressNextTopbarClick();
  };
  prevPaneButton.addEventListener('click', () => { stepPane(-1); });
  nextPaneButton.addEventListener('click', () => { stepPane(1); });
  topbar.addEventListener('click', (rawEvent) => {
    const event = rawEvent as MouseEvent;
    // Compatibility clicks can arrive during the next press. Its release
    // clears the guard. Keyboard and assistive clicks have zero detail.
    if (!suppressTopbarClick && !(suppressTopbarPointerClick && event.detail > 0)) return;
    clearTopbarClickSuppression();
    event.stopPropagation();
    event.preventDefault();
  }, true);
  topbar.addEventListener('pointerdown', (rawEvent) => {
    const event = rawEvent as PointerEvent;
    if (event.button !== undefined && event.button > 0) return;
    startTopbarSwipe(event.target, event.clientX, event.clientY, event.pointerId);
  });
  topbar.addEventListener('pointerup', (rawEvent) => {
    const event = rawEvent as PointerEvent;
    endTopbarSwipe(event.clientX, event.clientY, event.pointerId);
  });
  topbar.addEventListener('pointercancel', () => { clearTopbarSwipe(); });
  topbar.addEventListener('touchstart', (rawEvent) => {
    const event = rawEvent as TouchEvent;
    if (!event.touches || event.touches.length !== 1) {
      clearTopbarSwipe();
      return;
    }
    const touch = event.touches[0];
    startTopbarSwipe(event.target, touch.clientX, touch.clientY);
  });
  topbar.addEventListener('touchend', (rawEvent) => {
    const event = rawEvent as TouchEvent;
    const changed = event.changedTouches as TouchList | undefined;
    const touches = event.touches as TouchList | undefined;
    const touch = changed && changed.length > 0 ? changed[0] : touches?.[0];
    if (!touch) {
      clearTopbarSwipe();
      return;
    }
    endTopbarSwipe(touch.clientX, touch.clientY);
    // Cancel click synthesis at the source, including a swipe handled by pointerup.
    if (suppressTopbarPointerClick) event.preventDefault();
  }, { passive: false });
  topbar.addEventListener('touchcancel', () => { clearTopbarSwipe(); });
  const renderPaneSheet = (): void => {
    paneSheetList.textContent = '';
    for (const item of paneItems) {
      const button = document.createElement('button');
      button.type = 'button';
      button.className = 'remote-pane';
      button.dataset.pane = item.id;
      if (item.id === activePane) button.setAttribute('aria-current', 'true');
      const name = document.createElement('span');
      name.className = 'remote-pane-title';
      name.textContent = paneDisplayTitle(item);
      button.appendChild(name);
      if (item.agent) {
        const badge = document.createElement('span');
        badge.className = 'remote-pane-badge';
        badge.textContent = 'Agent';
        button.appendChild(badge);
      }
      if (item.exited) {
        const badge = document.createElement('span');
        badge.className = 'remote-pane-badge';
        badge.textContent = 'Exited';
        button.appendChild(badge);
      }
      button.addEventListener('click', () => {
        closePaneSheet();
        if (item.id === activePane) return;
        switchPane(item.id, true);
      });
      paneSheetList.appendChild(button);
    }
  };
  const handlePanes = (message: PanesMessage): void => {
    paneItems = message.items;
    previews = message.previews === true;
    selectionAcks ||= message.requests === true;
    for (const id of zoomByPane.keys()) {
      if (!paneItems.some((item) => item.id === id)) zoomByPane.delete(id);
    }
    for (const id of viewByPane.keys()) {
      if (!paneItems.some((item) => item.id === id)) viewByPane.delete(id);
    }
    const staleSelection = pendingSelection !== null
      && (message.request === undefined ? selectionAcks : message.request < pendingSelection)
      && activePane !== null && paneItems.some((item) => item.id === activePane);
    if (!staleSelection) {
      pendingSelection = null;
      if (message.active !== activePane) {
        switchPane(message.active, false);
        return;
      }
    }
    layout.sync(paneItems, activePane ?? message.active, previews);
    updateTitle();
    renderPaneSheet();
    refreshAgent();
  };
  title.addEventListener('click', () => {
    if (title.disabled || ended || disposed || reconnecting) return;
    if (paneItems.length <= 1 || activePane === null) return;
    renderPaneSheet();
    paneSheet.hidden = false;
  });
  closePanesButton.addEventListener('click', closePaneSheet);

  const handleScreen = (screen: ScreenMessage): void => {
    if (screen.pane !== activePane) return;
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
    // Measure the terminal after the agent banner has changed the available height.
    const item = paneItems.find((entry) => entry.id === activePane);
    if (item && item.agent !== screen.agent) item.agent = screen.agent;
    agentControlsActive = screen.agent;
    showLive();
    const { view, changed } = syncView();
    const dims = buffer.getDimensions();
    if (view === 'text') {
      lastCols = dims.cols;
      canvasNeedsFullRedraw = true;
      renderReader();
    } else if (dims.cols !== lastCols || changed || canvasNeedsFullRedraw) {
      applyLayout();
    } else {
      renderer.render(buffer);
    }
    sendMessage({ t: 'ack', seq: screen.seq });
    if (view === 'screen') followCursor();
  };

  const cancelOpeningTimer = (): void => {
    if (openingTimer !== undefined) clearTimeout(openingTimer);
    openingTimer = undefined;
  };

  const detachSocket = (): void => {
    cancelOpeningTimer();
    const current = socket;
    socket = null;
    channel = null;
    socketOpened = false;
    if (current) {
      try { current.close(); } catch { /* already closed */ }
    }
  };

  const clearWakePing = (): void => {
    if (wakePingTimer !== undefined) {
      clearTimeout(wakePingTimer);
      wakePingTimer = undefined;
    }
    wakePingSocket = null;
  };

  const clearReconnectTimers = (): void => {
    if (reconnectTimer !== undefined) {
      clearTimeout(reconnectTimer);
      reconnectTimer = undefined;
    }
    if (deadlineTimer !== undefined) {
      clearTimeout(deadlineTimer);
      deadlineTimer = undefined;
    }
    clearWakePing();
  };

  const cleanupSessionUi = (): void => {
    if (!ended) screenLock.live(false);
    layout.pause();
    composing = false;
    input.value = '';
    stopTimers();
    hideNotice();
    clearHistory();
    closePasteSheet();
    closePaneSheet();
  };

  const endSession = (detail: string): void => {
    if (ended || disposed) return;
    ended = true;
    screenLock.dispose();
    reconnecting = false;
    clearReconnectTimers();
    clearResumeToken();
    cleanupSessionUi();
    reader.clear();
    latestButton.hidden = true;
    showEnded(detail);
    detachSocket();
  };

  const failSession = (message: string): void => {
    if (ended || disposed) return;
    ended = true;
    screenLock.dispose();
    reconnecting = false;
    clearReconnectTimers();
    clearResumeToken();
    cleanupSessionUi();
    reader.clear();
    latestButton.hidden = true;
    showError(message);
    detachSocket();
  };

  const retryUntil = (): number => Math.max(endsAt, lastTryUntil);

  // On wake, browser events can run before the overdue deadline timer.
  const expireReconnect = (): boolean => {
    if (!reconnecting || Date.now() < retryUntil()) return false;
    // Decide when someone is looking; a wake runs this again.
    if (document.visibilityState === 'hidden') return true;
    if (lastTryUntil === 0) {
      // The Mac may have extended the share while this phone slept, so ask it before giving up.
      lastTryUntil = Date.now() + LAST_TRY;
      if (reconnectTimer !== undefined) {
        clearTimeout(reconnectTimer);
        reconnectTimer = undefined;
        scheduleReconnect(0);
      }
      armReconnectDeadline();
      return false;
    }
    endSession('Scan a new QR code on the Mac to reconnect.');
    return true;
  };

  const armReconnectDeadline = (): void => {
    if (ended || disposed || !reconnecting || expireReconnect()) return;
    clearTimeout(deadlineTimer);
    const now = Date.now();
    const hintAt = reconnectStarted + LONG_RETRY_AFTER;
    if (now >= hintAt) {
      statusDetail.textContent = 'Still trying. Check that your Mac is awake, online and still sharing.';
      statusDetail.hidden = false;
    }
    const next = now < hintAt ? Math.min(hintAt, retryUntil()) : retryUntil();
    deadlineTimer = setTimeout(armReconnectDeadline, Math.min(next - now, MAX_GRACE * 1000));
  };

  const nextReconnectDelay = (): number => {
    if (lastTryUntil === 0 && Date.now() - reconnectStarted >= LONG_RETRY_AFTER) return 30000;
    const index = Math.min(reconnectFailures, RECONNECT_BACKOFF.length - 1);
    reconnectFailures++;
    return RECONNECT_BACKOFF[index];
  };

  const handleEnd = (reason: string): void => {
    endSession(reason);
  };

  const setAccess = (allowed: boolean): void => {
    if (inputAllowed === allowed) return;
    inputAllowed = allowed;
    if (!allowed) {
      composing = false;
      input.value = '';
      cancelClipboardRead();
      closePasteSheet();
      setCtrl(false);
      setAlt(false);
      cancelKeyPresses();
    }
    input.disabled = !allowed;
    pasteButton.disabled = !allowed;
    keybar.querySelectorAll('button').forEach((button) => { button.disabled = !allowed; });
    updateAgentBanner();
  };

  const handleResumed = (): void => {
    if (ended || disposed) return;
    selectionRequest = 0;
    pendingSelection = null;
    reconnecting = false;
    reconnectFailures = 0;
    lastTryUntil = 0;
    setAccess(true);
    clearReconnectTimers();
    showLive();
  };

  const handlePong = (): void => {
    if (wakePingTimer !== undefined) clearWakePing();
  };

  const handleServerMessage = (message: ServerMessage, receivedAt: number): void => {
    switch (message.t) {
      case 'pending': showPending(message.code); break;
      case 'screen': handleScreen(message); break;
      case 'preview': layout.receive(message); break;
      case 'panes': handlePanes(message); break;
      case 'notice':
        if (message.historyId === undefined) showNotice(message.text);
        else if (finishHistoryRequest(message.historyId)) showNotice(message.text, true);
        break;
      case 'access': setAccess(message.input); break;
      case 'pong': handlePong(); break;
      case 'resume':
        rememberResumeToken(message.token, receivedAt + (message.grace ?? DEFAULT_GRACE) * 1000);
        break;
      case 'resumed': handleResumed(); break;
      case 'end': handleEnd(message.reason); break;
      case 'history':
        if (message.pane === activePane && finishHistoryRequest(message.historyId)) openHistory(message.text);
        break;
    }
  };

  const sendHello = (payload: string): void => {
    sendMessage(payload);
    if (pingTimer === undefined) {
      pingTimer = setInterval(() => {
        if (!expireReconnect()) sendMessage({ t: 'ping' });
      }, PING_INTERVAL);
    }
  };

  const scheduleReconnect = (delay: number): void => {
    if (ended || disposed || !reconnecting) return;
    if (reconnectTimer !== undefined) return;
    if (expireReconnect()) return;
    reconnectTimer = setTimeout(() => {
      reconnectTimer = undefined;
      if (ended || disposed || !reconnecting) return;
      openResumeSocket();
    }, delay);
  };

  const openResumeSocket = (): void => {
    if (ended || disposed || !reconnecting) return;
    if (expireReconnect() || socket !== null) return;
    if (!resumeToken) {
      endSession('Scan a new QR code on the Mac to reconnect.');
      return;
    }
    const payload = encodeHello({ resume: resumeToken });
    if (payload === null) return;
    createSocket(payload, true);
  };

  const handleReconnectAttemptFailed = (): void => {
    if (ended || disposed || !reconnecting) return;
    armReconnectDeadline();
    if (!ended) scheduleReconnect(nextReconnectDelay());
  };

  const beginReconnecting = (immediate: boolean): void => {
    if (ended || disposed) return;
    if (!resumeToken) {
      endSession('Scan a new QR code on the Mac to reconnect.');
      return;
    }
    if (!reconnecting) {
      reconnecting = true;
      reconnectFailures = 0;
      reconnectStarted = Date.now();
    }
    if (expireReconnect()) return;
    clearWakePing();
    cleanupSessionUi();
    showReconnecting();
    armReconnectDeadline();
    detachSocket();
    if (immediate) {
      if (reconnectTimer !== undefined) {
        clearTimeout(reconnectTimer);
        reconnectTimer = undefined;
      }
      openResumeSocket();
    } else {
      scheduleReconnect(nextReconnectDelay());
    }
  };

  const sendWakePing = (target: RemoteSocket): void => {
    clearWakePing();
    wakePingSocket = target;
    sendMessage({ t: 'ping' });
    wakePingTimer = setTimeout(() => {
      wakePingTimer = undefined;
      if (wakePingSocket !== target) return;
      wakePingSocket = null;
      if (ended || disposed) return;
      if (socket !== target) return;
      socket = null;
      channel = null;
      socketOpened = false;
      if (pingTimer !== undefined) {
        clearInterval(pingTimer);
        pingTimer = undefined;
      }
      try { target.close(); } catch { /* already closed */ }
      if (reconnecting) {
        handleReconnectAttemptFailed();
      } else if (root.dataset.state === 'live') {
        beginReconnecting(true);
      }
    }, WAKE_PING_TIMEOUT);
  };

  const handleWake = (): void => {
    if (ended || disposed) return;
    if (reconnecting) {
      armReconnectDeadline();
      if (ended) return;
    } else if (root.dataset.state !== 'live') return;
    if (socket && Date.now() - lastFrameAt >= STALE_SOCKET_AFTER) {
      beginReconnecting(true);
      return;
    }
    if (socket && (socket.readyState === undefined || socket.readyState === OPEN)) {
      screenLock.refresh();
      if (socketOpened) sendWakePing(socket);
      return;
    }
    // Keep a pending handshake. A closing socket may not have delivered its close event yet.
    if (reconnecting && socket?.readyState === 0) return;
    beginReconnecting(true);
  };

  const onVisibilityChange = (): void => {
    if (document.visibilityState === 'hidden') {
      screenLock.refresh();
      layout.pause();
      return;
    }
    handleWake();
    if (activePane && !reconnecting && !disposed && !ended) layout.sync(paneItems, activePane, previews);
  };

  const handleSocketClose = (socketRef: RemoteSocket, event?: unknown): void => {
    if (socket !== socketRef) return;
    cancelOpeningTimer();
    socket = null;
    channel = null;
    socketOpened = false;
    if (ended || disposed) return;
    if (pingTimer !== undefined) {
      clearInterval(pingTimer);
      pingTimer = undefined;
    }
    const reason = isRecord(event) && typeof event.reason === 'string' ? event.reason : '';
    const code = isRecord(event) && typeof event.code === 'number' ? event.code : 0;
    if (reason === 'replaced') {
      endSession('This page was replaced by another connection.');
      return;
    }
    if (reconnecting) {
      handleReconnectAttemptFailed();
      return;
    }
    if (root.dataset.state === 'live') {
      if (code === 1008) {
        endSession('closed');
        return;
      }
      beginReconnecting(false);
      return;
    }
    endSession('closed');
  };

  const handleSocketError = (socketRef: RemoteSocket): void => {
    if (socket !== socketRef) return;
    if (ended || disposed) return;
    cancelOpeningTimer();
    socket = null;
    channel = null;
    socketOpened = false;
    if (pingTimer !== undefined) {
      clearInterval(pingTimer);
      pingTimer = undefined;
    }
    try { socketRef.close(); } catch { /* already closed */ }
    if (reconnecting) {
      handleReconnectAttemptFailed();
      return;
    }
    if (root.dataset.state === 'live') {
      beginReconnecting(false);
      return;
    }
    failSession('connection failed');
  };

  const createSocket = (payload: string, resumeAttempt: boolean): void => {
    socketOpened = false;
    let nextSocket: RemoteSocket;
    try {
      nextSocket = new WebSocketImpl(`wss://${location.host}/ws`);
      nextSocket.binaryType = 'arraybuffer';
    } catch {
      if (resumeAttempt) {
        handleReconnectAttemptFailed();
      } else {
        failSession('connection failed');
      }
      return;
    }
    socket = nextSocket;
    lastFrameAt = Date.now();
    if (resumeAttempt) {
      // A network change can leave the browser connecting without an error event.
      // Bound this attempt independently of the original reconnect deadline.
      openingTimer = setTimeout(() => {
        if (socket !== nextSocket || socketOpened || !reconnecting) return;
        handleSocketError(nextSocket);
      }, RESUME_OPEN_TIMEOUT);
    }
    const current = (): boolean => socket === nextSocket && !ended && !disposed && !expireReconnect();
    const nextChannel = factory.connect(secret, {
      write(frame) {
        if (current() && (nextSocket.readyState === undefined || nextSocket.readyState === OPEN)) nextSocket.send(frame);
      },
      ready() {
        if (!current()) return;
        cancelOpeningTimer();
        socketOpened = true;
        sendHello(payload);
      },
      message(value, receivedAt) {
        if (!current()) return;
        const message = parseServerValue(value);
        if (message) handleServerMessage(message, receivedAt);
      },
      error() { handleSocketError(nextSocket); },
    });
    channel = nextChannel;
    let opened = false;
    const onOpen = (): void => {
      if (opened || !current()) return;
      opened = true;
      try { nextChannel.open(); } catch { handleSocketError(nextSocket); }
    };
    listen(nextSocket, 'open', onOpen);
    listen(nextSocket, 'message', (event: { data?: unknown }) => {
      if (!current()) return;
      lastFrameAt = Date.now();
      nextChannel.receive(event?.data);
    });
    listen(nextSocket, 'close', (event?: unknown) => {
      nextChannel.finish(() => handleSocketClose(nextSocket, event));
    });
    listen(nextSocket, 'error', () => {
      nextChannel.finish(() => handleSocketError(nextSocket));
    });
    if (nextSocket.readyState === undefined || nextSocket.readyState === OPEN) onOpen();
  };

  const dispose = (): void => {
    if (disposed) return;
    disposed = true;
    screenLock.dispose();
    ended = true;
    reconnecting = false;
    clearReconnectTimers();
    stopTimers();
    hideNotice();
    clearHistory();
    closePasteSheet();
    closePaneSheet();
    window.removeEventListener('resize', handleResize);
    window.removeEventListener('orientationchange', handleResize);
    window.removeEventListener('blur', cancelKeyPresses);
    document.removeEventListener('visibilitychange', onVisibilityChange);
    window.removeEventListener('pageshow', handleWake);
    window.removeEventListener('online', handleWake);
    if (visualViewport) {
      visualViewport.removeEventListener('resize', updateKeyboardInset);
      visualViewport.removeEventListener('scroll', updateKeyboardInset);
    }
    if (zoomFrame !== undefined) {
      cancelAnimationFrame(zoomFrame);
      zoomFrame = undefined;
    }
    detachSocket();
    layout.pause();
    reader.dispose();
    renderer.dispose();
  };

  if (!hasHash && resumeToken && !validSecret(secret)) {
    endSession('Scan a new QR code on the Mac to reconnect.');
    return { dispose };
  }
  if (!validSecret(secret) || (!hasHash && !resumeToken)) {
    ended = true;
    screenLock.dispose();
    clearResumeToken();
    showError('missing pairing token');
    return { dispose };
  }

  if (factory === secureChannel && !globalThis.crypto?.subtle) {
    failSession('Web Crypto is unavailable. Open this page in a secure browser context.');
    return { dispose };
  }

  window.addEventListener('resize', handleResize);
  window.addEventListener('orientationchange', handleResize);
  document.addEventListener('visibilitychange', onVisibilityChange);
  window.addEventListener('pageshow', handleWake);
  window.addEventListener('online', handleWake);
  if (visualViewport) {
    visualViewport.addEventListener('resize', updateKeyboardInset);
    visualViewport.addEventListener('scroll', updateKeyboardInset);
    updateKeyboardInset();
  }

  if (!hasHash) {
    storeEnd();
    beginReconnecting(true);
    return { dispose };
  }

  void (async (): Promise<void> => {
    try {
      const token = await factory.pairToken(secret);
      if (disposed) return;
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
        failSession(message);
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
        failSession('pairing failed');
        return;
      }
      if (record && typeof record.code === 'string' && record.code.length > 0 && record.code.length <= 64) {
        showPending(record.code);
      }
      const payload = encodeHello({ ticket: nextTicket });
      if (payload === null) {
        failSession('pairing failed');
        return;
      }
      createSocket(payload, false);
    } catch {
      if (disposed) return;
      failSession('pairing failed');
    }
  })();

  return { dispose };
}
