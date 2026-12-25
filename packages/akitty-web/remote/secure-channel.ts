const utf8 = new TextEncoder();

export interface ChannelEvents {
  write(frame: string | ArrayBuffer): void;
  ready(): void;
  message(value: unknown, receivedAt: number): void;
  error(): void;
}

export interface Channel {
  open(): void;
  send(text: string): void;
  receive(frame: unknown): void;
  finish(callback: () => void): void;
}

export interface ChannelFactory {
  pairToken(secret: string): Promise<string>;
  connect(secret: string, events: ChannelEvents): Channel;
}

const base64url = (bytes: Uint8Array): string =>
  btoa(String.fromCharCode(...bytes)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');

// A 32-byte value leaves two unused bits in the final base64url character.
export function validSecret(value: unknown): value is string {
  return typeof value === 'string' && value.length === 43 && /^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$/.test(value);
}

function decode(value: string): Uint8Array<ArrayBuffer> {
  if (!validSecret(value)) throw new Error('invalid key material');
  return Uint8Array.from(atob(value.replace(/-/g, '+').replace(/_/g, '/') + '='), c => c.charCodeAt(0));
}

function hkdf(salt: Uint8Array<ArrayBuffer>, purpose: string) {
  const info = utf8.encode('akitty-remote v1 ' + purpose);
  return { name: 'HKDF', hash: 'SHA-256', salt, info };
}

async function pairToken(secret: string): Promise<string> {
  const key = await crypto.subtle.importKey('raw', decode(secret), 'HKDF', false, ['deriveBits']);
  const token = await crypto.subtle.deriveBits(hkdf(new Uint8Array(), 'pair'), key, 256);
  return base64url(new Uint8Array(token));
}

type Transform = (data: BufferSource) => Promise<ArrayBuffer>;

async function direction(
  source: CryptoKey, salt: Uint8Array<ArrayBuffer>, purpose: string, usage: 'encrypt' | 'decrypt'
): Promise<Transform> {
  const key = await crypto.subtle.deriveKey(hkdf(salt, purpose), source, { name: 'AES-GCM', length: 256 }, false, [usage]);
  let counter = 0n;
  return (data: BufferSource): Promise<ArrayBuffer> => {
    if (counter >= 1n << 64n) throw new Error('counter exhausted');
    const iv = new Uint8Array(12);
    new DataView(iv.buffer).setBigUint64(4, counter++);
    return crypto.subtle[usage]({ name: 'AES-GCM', iv }, key, data);
  };
}

function connect(secret: string, events: ChannelEvents): Channel {
  const phone = crypto.getRandomValues(new Uint8Array(32));
  const decoder = new TextDecoder('utf-8', { fatal: true });
  let encrypt: Transform | undefined;
  let decrypt: Transform | undefined;
  let incoming = Promise.resolve();
  let outgoing = Promise.resolve();
  let draining = false;
  let stopped = false;
  // Keep asynchronous crypto from accumulating an unbounded backlog.
  let pendingReads = 0;
  let pendingWrites = 0;

  const fail = (): void => {
    if (stopped) return;
    stopped = true;
    events.error();
  };
  const finish = (callback: () => void): void => {
    if (stopped || draining) return;
    draining = true;
    // A final encrypted end may still be decrypting when the socket closes.
    incoming = incoming.then(() => {
      if (!stopped) callback();
      stopped = true;
    });
  };

  const receive = async (frame: unknown, receivedAt: number): Promise<void> => {
    if (stopped) return;
    if (!decrypt) {
      if (typeof frame !== 'string' || frame.length > 1024) throw new Error('expected key');
      const key = JSON.parse(frame);
      if (key?.t !== 'key' || key.v !== 1 || Object.keys(key).length !== 3) throw new Error('invalid key');
      const salt = new Uint8Array(64);
      salt.set(phone);
      salt.set(decode(key.nonce), 32);
      const source = await crypto.subtle.importKey('raw', decode(secret), 'HKDF', false, ['deriveKey']);
      [encrypt, decrypt] = await Promise.all([
        direction(source, salt, 'phone-to-mac', 'encrypt'),
        direction(source, salt, 'mac-to-phone', 'decrypt'),
      ]);
      if (stopped || draining) return;
      events.ready();
      return;
    }
    if (!(frame instanceof ArrayBuffer)) throw new Error('expected ciphertext');
    const payload = JSON.parse(decoder.decode(await decrypt(frame)));
    if (payload?.t === 'key') throw new Error('duplicate key');
    events.message(payload, receivedAt);
  };

  return {
    open() {
      events.write(JSON.stringify({ t: 'key', v: 1, nonce: base64url(phone) }));
    },
    send(text) {
      if (stopped || draining) return;
      if (++pendingWrites > 256) return finish(fail);
      outgoing = outgoing.then(async () => {
        pendingWrites--;
        if (stopped || draining || !encrypt) return;
        const frame = await encrypt(utf8.encode(text));
        if (!stopped && !draining) events.write(frame);
      }).catch(() => finish(fail));
    },
    receive(frame) {
      if (stopped || draining) return;
      if (++pendingReads > 256) return finish(fail);
      const receivedAt = Date.now();
      incoming = incoming.then(() => {
        pendingReads--;
        return receive(frame, receivedAt);
      }).catch(fail);
    },
    finish,
  };
}

export const secureChannel: ChannelFactory = { pairToken, connect };
