import { afterEach, expect, test, vi } from 'vitest';
import { secureChannel } from './secure-channel';

const secret = 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8';
const phoneNonce = 'ERERERERERERERERERERERERERERERERERERERERERE';
const key = JSON.stringify({ t: 'key', v: 1, nonce: 'IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiI' });
const phone0 = '3e87e40d25019ec4237a001cfa5c66629f6d71dde6c6ae2d5d7fc89a';
const phone1 = '5ce8e31e6e434bcd8d3fc5f7fa5d1c9cfc0ebee93b221429aed03013';
const mac0 = 'e8eb7892f269415f5e489b58bc9296ca214a8dbdbc652b515a7587a2';
const mac1 = '0108497b0533d3905770b74360aa158a427b35d966a275baf30f486a';
const frame = (hex: string) => Uint8Array.from(Buffer.from(hex, 'hex')).buffer;

function handshake() {
  vi.spyOn(crypto, 'getRandomValues').mockImplementationOnce(() => new Uint8Array(32).fill(0x11));
  const events = { write: vi.fn(), ready: vi.fn(), message: vi.fn(), error: vi.fn() };
  const channel = secureChannel.connect(secret, events);
  channel.open();
  expect(JSON.parse(events.write.mock.calls[0][0])).toEqual({ t: 'key', v: 1, nonce: phoneNonce });
  channel.receive(key);
  return { channel, events };
}

afterEach(() => { vi.restoreAllMocks(); });

test('pair and both AES-GCM directions match the wire vectors at counters 0 and 1', async () => {
  expect(await secureChannel.pairToken(secret)).toBe('Q0NQ_LZ_-j6VaZDI0JTzko5hNv258apEYJ_pDYIPnV0');
  const { channel, events } = handshake();
  await vi.waitFor(() => expect(events.ready).toHaveBeenCalledOnce());
  channel.send('{"t":"ping"}');
  channel.send('{"t":"ping"}');
  await vi.waitFor(() => expect(events.write).toHaveBeenCalledTimes(3));
  expect(events.write.mock.calls.slice(1).map(([data]) => Buffer.from(data).toString('hex'))).toEqual([phone0, phone1]);
  channel.receive(frame(mac0));
  channel.receive(frame(mac1));
  await new Promise<void>(resolve => channel.finish(resolve));
  expect(events.message.mock.calls.map(([message]) => message)).toEqual([{ t: 'pong' }, { t: 'pong' }]);
  expect(events.error).not.toHaveBeenCalled();
});

test('rapid sends reach the socket in call order', async () => {
  const { channel, events } = handshake();
  await vi.waitFor(() => expect(events.ready).toHaveBeenCalledOnce());
  const messages = Array.from({ length: 12 }, (_, index) => JSON.stringify({ index }));
  for (const message of messages) channel.send(message);
  await vi.waitFor(() => expect(events.write).toHaveBeenCalledTimes(messages.length + 1));
  const key = await crypto.subtle.importKey('raw', Buffer.from(
    '5382baf0842d07a559a42ef30485325fbc238a721b733a0a08374d06d4515466', 'hex'
  ), 'AES-GCM', false, ['decrypt']);
  const texts = await Promise.all(events.write.mock.calls.slice(1).map(async ([data], index) => {
    const iv = new Uint8Array(12);
    iv[11] = index;
    return new TextDecoder().decode(await crypto.subtle.decrypt({ name: 'AES-GCM', iv }, key, data));
  }));
  expect(texts).toEqual(messages);
});

for (const [name, bad] of [
  ['plaintext', '{"t":"pong"}'],
  ['duplicate key', key],
  ['tampering', frame('00' + mac0.slice(2))],
  ['reordering', frame(mac1)],
  ['reflection', frame(phone0)],
] as const) {
  test('rejects ' + name + ' and drops subsequent frames', async () => {
    const { channel, events } = handshake();
    channel.receive(bad);
    channel.receive(frame(mac0));
    await vi.waitFor(() => expect(events.error).toHaveBeenCalledOnce());
    expect(events.message).not.toHaveBeenCalled();
  });
}

test.each([
  JSON.stringify({ t: 'key', v: 2, nonce: phoneNonce }),
  JSON.stringify({ t: 'key', v: 1, nonce: phoneNonce + '=' }),
  JSON.stringify({ t: 'key', v: 1, nonce: 'a'.repeat(43) }),
  JSON.stringify({ t: 'key', v: 1 }),
  '{"t":"pending"}',
  new ArrayBuffer(16),
])('rejects an invalid first frame %s before hello', async (bad) => {
  const events = { write: vi.fn(), ready: vi.fn(), message: vi.fn(), error: vi.fn() };
  const channel = secureChannel.connect(secret, events);
  channel.open();
  channel.receive(bad);
  channel.receive(key);
  await vi.waitFor(() => expect(events.error).toHaveBeenCalledOnce());
  expect(events.ready).not.toHaveBeenCalled();
  expect(events.write).toHaveBeenCalledOnce();
});

test('finish during asynchronous key derivation suppresses ready', async () => {
  const events = { write: vi.fn(), ready: vi.fn(), message: vi.fn(), error: vi.fn() };
  const channel = secureChannel.connect(secret, events);
  channel.receive(key);
  const finished = vi.fn();
  channel.finish(finished);
  await vi.waitFor(() => expect(finished).toHaveBeenCalledOnce());
  expect(events.ready).not.toHaveBeenCalled();
  expect(events.error).not.toHaveBeenCalled();
});

test('rejects a replay after a valid frame', async () => {
  const { channel, events } = handshake();
  channel.receive(frame(mac0));
  channel.receive(frame(mac0));
  await vi.waitFor(() => expect(events.error).toHaveBeenCalledOnce());
  expect(events.message.mock.calls.map(([message]) => message)).toEqual([{ t: 'pong' }]);
});
