import type { output as ZodOutput, ZodType } from "zod";
import {
  ChromePatchSchema,
  ChromePatchSchema as ChromePatchSchemaType,
  ChromeSchema as ChromeSchemaType,
  MarkSchema as MarkSchemaType,
  ProgressSchema as ProgressSchemaType,
  SpriteSchema as SpriteSchemaType,
  StatusSchema as StatusSchemaType,
  parse,
  sanitizeText,
  SpriteAnimationSchema,
  SpriteSchema,
} from "./schema.js";

export {
  ChromePatchSchema,
  ChromeSchema,
  MarkSchema,
  ProgressSchema,
  SpriteSchema,
  StatusSchema,
} from "./schema.js";

export const SDK_VERSION = "0.3.0";
export const CHROME_CLEAR_SEQUENCE = '\x1b]771;{"clear":true}\x07';

export type Status = Readonly<{
  text: string;
  tone: "info" | "warn" | "error";
  expires?: number;
}>;
export type Mark = "idle" | "busy" | "error" | 0 | 1 | 2 | 3;
export type Progress = number | "indeterminate";
export type Sprite = Readonly<{
  w: number;
  h: number;
  frames: readonly string[];
}>;
export type Chrome = Readonly<{
  status?: Status;
  mark?: Mark;
  progress?: Progress;
  sprite?: Sprite;
}>;
export type ChromePatch = Readonly<{
  status?: Status | null;
  mark?: Mark | null;
  progress?: Progress | null;
  sprite?: Sprite | null;
}>;
export type Capabilities = Readonly<{ title: boolean; chrome: boolean }>;
export type Environment = Readonly<Record<string, string | undefined>>;
export type Scheduler = (tick: () => void, intervalMs: number) => () => void;
export type ClientOptions = Readonly<{
  /** True means accepted. Adapt Node stream.write's backpressure boolean at the host. */
  write: (sequence: string) => boolean;
  capabilities: Capabilities;
  reduceMotion?: boolean;
  schedule?: Scheduler;
  /** Animation write errors stop playback, then call this handler (or rethrow). */
  onError?: (error: unknown) => void;
}>;

/** Conservative host identity check, not a graphics probe or acknowledgement. */
export function detectCapabilities(
  env: Environment,
  isTTY: boolean,
): Capabilities {
  const nested = [
    "SSH_CONNECTION",
    "SSH_CLIENT",
    "SSH_TTY",
    "MOSH_CONNECTION",
    "TMUX",
    "TMUX_PANE",
    "STY",
    "ZELLIJ",
  ].some((key) => Boolean(env[key]?.trim()));
  const compatible = /^(?:dumb|linux|vt100)$|^(?:screen|tmux)(?:[.-]|$)/.test(
    env["TERM"] ?? "",
  );
  const title = isTTY && !nested && !compatible;
  return Object.freeze({
    title,
    chrome: title && env["TERM_PROGRAM"] === "Akitty",
  });
}

function text(value: string, replace: string): string {
  if (typeof value !== "string") throw new RangeError("text must be a string");
  return sanitizeText(value, replace);
}

function dimension(value: number) {
  if (!Number.isInteger(value) || value < 1 || value > 32)
    throw new RangeError("sprite edges must be 1..32");
}

function validateSprite(sprite: Sprite): Sprite {
  return parse(SpriteSchema, sprite);
}

/** Copy bounded RGBA8 frames into an immutable inline sprite; no native or image decoder dependency. */
export function createSprite(
  w: number,
  h: number,
  frames: readonly Uint8Array[],
): Sprite {
  dimension(w);
  dimension(h);
  if (!Array.isArray(frames) || frames.length < 1 || frames.length > 4)
    throw new RangeError("sprite needs 1..4 frames");
  return validateSprite({
    w,
    h,
    frames: Array.from(frames, (frame) => {
      if (!(frame instanceof Uint8Array) || frame.length !== w * h * 4)
        throw new RangeError("sprite frame does not match dimensions");
      return btoa(String.fromCharCode(...frame));
    }),
  });
}

/** OSC 2 followed by OSC 1 preserves explicit tab titles on Apple Terminal. */
export function titleSequence(title: string): string {
  const clean = text(title, " ");
  return `\x1b]2;${clean}\x07\x1b]1;${clean}\x07`;
}

function normalize(patch: ChromePatch, previous: Chrome = {}): Chrome {
  const clean = parse(ChromePatchSchema, patch);
  const next: { -readonly [K in keyof Chrome]: Chrome[K] } = { ...previous };
  for (const key of ["status", "mark", "progress", "sprite"] as const) {
    const value = clean[key];
    if (value === null) delete next[key];
    else if (value !== undefined) (next as Record<string, unknown>)[key] = value;
  }
  return Object.freeze(next);
}

/** Encode a full replacement document. Use the client for field-preserving updates. */
export function chromeSequence(document: Chrome): string {
  const clean = normalize(document);
  if (!Object.keys(clean).length) return CHROME_CLEAR_SEQUENCE;
  return `\x1b]771;${JSON.stringify(clean)}\x07`;
}

function schedule(tick: () => void, intervalMs: number): () => void {
  const timer = setInterval(tick, intervalMs);
  // Browsers return a number; Node timers can avoid keeping a CLI alive.
  (timer as unknown as { unref?: () => void }).unref?.();
  return () => clearInterval(timer);
}

export interface TerminalClient {
  readonly chrome: Chrome;
  setTitle(title: string): boolean;
  updateChrome(patch: ChromePatch): boolean;
  setStatus(status: Status | null): boolean;
  setProgress(progress: Progress | null): boolean;
  setMark(mark: Mark | null): boolean;
  setSprite(sprite: Sprite | null): boolean;
  playSprite(input: Readonly<{ sprite: Sprite; intervalMs: number }>): boolean;
  stopSprite(): void;
  clearChrome(): boolean;
  dispose(): void;
}

/** The host owns the output queue and capabilities. No PTY, native library or process-global writer is created. */
export function createTerminalClient(options: ClientOptions): TerminalClient {
  const { write, reduceMotion = false, onError } = options;
  const capabilities = Object.freeze({ ...options.capabilities });
  const scheduler = options.schedule ?? schedule;
  let chrome: Chrome = Object.freeze({});
  let disposed = false;
  let titleOwned = false;
  let titleRevision = 0;
  let cancel: (() => void) | undefined;
  let generation = 0;

  function stopSprite() {
    const token = ++generation;
    const previous = cancel;
    cancel = undefined;
    previous?.();
    return token;
  }

  function send(next: Chrome): boolean {
    if (disposed || !capabilities.chrome) return false;
    const previous = chrome;
    const sequence = chromeSequence(next);
    if (!write(sequence)) return false;
    // A just-accepted write can finish after its callback closed the client.
    // Clear that output now, or preserve any newer commit made during an open write.
    if (disposed) {
      if (sequence !== CHROME_CLEAR_SEQUENCE) clearOwned(CHROME_CLEAR_SEQUENCE, "chrome");
    } else if (chrome === previous) chrome = next;
    return true;
  }

  function clearOwned(sequence: string, kind: "chrome" | "title") {
    if (!write(sequence)) throw new Error(`${kind} cleanup write was rejected`);
  }

  function updateChrome(patch: ChromePatch): boolean {
    const next = normalize(patch, chrome);
    const manual = patch.sprite !== undefined || patch.mark !== undefined;
    const token = generation;
    if (!send(next)) return false;
    // Stop only after an accepted write: a rejected or throwing manual update
    // must not freeze the running animation while leaving chrome unchanged.
    if (manual && chrome === next && token === generation) stopSprite();
    return true;
  }

  function clearChrome(): boolean {
    if (!Object.keys(chrome).length) return false;
    const token = generation;
    const next = Object.freeze({});
    if (!send(next)) return false;
    // Same rule as manual updates: keep animating unless the clear was accepted.
    if (chrome === next && token === generation) stopSprite();
    return true;
  }

  return Object.freeze({
    get chrome() {
      return chrome;
    },
    setTitle(title: string) {
      const sequence = titleSequence(title);
      const revision = titleRevision;
      if (disposed || !capabilities.title || !write(sequence)) return false;
      if (disposed) {
        if (title.length) clearOwned(titleSequence(""), "title");
      } else if (titleRevision === revision) {
        titleOwned = title.length > 0;
        titleRevision++;
      }
      return true;
    },
    updateChrome,
    setStatus: (status: Status | null) => updateChrome({ status }),
    setProgress: (progress: Progress | null) => updateChrome({ progress }),
    setMark: (mark: Mark | null) => updateChrome({ mark }),
    setSprite: (sprite: Sprite | null) => updateChrome({ sprite }),
    playSprite(input: Readonly<{ sprite: Sprite; intervalMs: number }>) {
      const { intervalMs } = parse(SpriteAnimationSchema, input);
      const sprite = validateSprite(input.sprite);
      // Commit the first frame before releasing the previous scheduler: a
      // rejected or throwing replacement write must leave the old animation
      // running instead of freezing it without the new sprite.
      const previous = generation;
      const next = normalize({ sprite, mark: 0 }, chrome);
      if (!send(next)) return false;
      if (chrome !== next || previous !== generation) return true;
      const token = stopSprite();
      if (token !== generation || reduceMotion || sprite.frames.length === 1) return true;
      let frame = 0;
      const tick = () => {
        if (token !== generation) return;
        frame = (frame + 1) % sprite.frames.length;
        try {
          if (!send(normalize({ mark: frame as Mark }, chrome)) && token === generation) stopSprite();
        } catch (error) {
          if (token === generation) stopSprite();
          if (onError) onError(error);
          else throw error;
        }
      };
      let registering = true;
      let initialFailure: { error: unknown } | undefined;
      try {
        const release = scheduler(() => {
          try { tick(); }
          catch (error) {
            if (!registering) throw error;
            // Let a synchronous scheduler return its disposer before propagating the error.
            initialFailure = { error };
          }
        }, intervalMs);
        // A custom scheduler can run a tick or replace playback before returning.
        if (token === generation) cancel = release;
        else release();
      } catch (error) {
        if (token === generation) stopSprite();
        if (initialFailure) throw new AggregateError([initialFailure.error, error], "sprite scheduler setup failed");
        throw error;
      } finally {
        registering = false;
      }
      if (initialFailure) throw initialFailure.error;
      return true;
    },
    stopSprite() { stopSprite(); },
    clearChrome,
    dispose() {
      if (disposed) return;
      // Close before calling host cleanup, which can throw or reenter the client.
      disposed = true
      const errors: unknown[] = []
      try {
        stopSprite()
      } catch (error) {
        errors.push(error)
      }
      // Attempt every cleanup; preserve cancellation, chrome, then title errors.
      // A rejected write is a teardown failure too: surface it instead of
      // reporting success while owned terminal state is left in place.
      const ownsChrome = Object.keys(chrome).length > 0;
      try {
        if (ownsChrome) clearOwned(CHROME_CLEAR_SEQUENCE, "chrome");
      } catch (error) {
        errors.push(error);
      } finally {
        chrome = Object.freeze({});
      }
      if (titleOwned) {
        // Release ownership before writing, so a throwing writer cannot leave it claimed.
        titleOwned = false;
        try {
          clearOwned(titleSequence(""), "title");
        } catch (error) {
          errors.push(error);
        }
      }
      if (errors.length === 1) throw errors[0];
      if (errors.length > 1)
        throw new AggregateError(errors, "terminal client dispose failed");
    },
  });
}

// Compile-time guard: the published types and the runtime schemas must describe the same shapes.
type Same<A, B> = [A] extends [B] ? ([B] extends [A] ? true : false) : false;
type Output<T extends ZodType> = ZodOutput<T>;
const schemasMatchTypes: [
  Same<Output<typeof StatusSchemaType>, Status>,
  Same<Output<typeof MarkSchemaType>, Mark>,
  Same<Output<typeof ProgressSchemaType>, Progress>,
  Same<Output<typeof SpriteSchemaType>, Sprite>,
  Same<Output<typeof ChromeSchemaType>, Chrome>,
  Same<Output<typeof ChromePatchSchemaType>, ChromePatch>,
] = [true, true, true, true, true, true];
void schemasMatchTypes;
