import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

type WasmApi = {
  readonly memory: WebAssembly.Memory;
  akitty_vt_abi_version(): number;
  akitty_vt_create(cols: number, rows: number, history: number): number;
  akitty_vt_alloc(length: number): number;
  akitty_vt_write(id: number, pointer: number, length: number, now: number): number;
  akitty_vt_line(id: number, row: number, pointer: number, capacity: number): number;
  akitty_vt_text(id: number, row: number, col: number, offset: number, pointer: number, capacity: number): number;
  akitty_vt_get(id: number, field: number): number;
  akitty_vt_replies(id: number, pointer: number, capacity: number): number;
  akitty_vt_tick(id: number, now: number): number;
  akitty_vt_resize(id: number, cols: number, rows: number): number;
  akitty_vt_color(id: number, index: number, value: number): void;
  akitty_vt_clean(id: number): void;
  akitty_vt_dirty(id: number, field: number): number;
  akitty_vt_destroy(id: number): number;
  akitty_vt_free(pointer: number, length: number): number;
  akitty_vt_key(id: number, row: number, col: number, modifiers: number, action: number, options: number, pointer: number, offset: number, keyPointer: number, capacity: number): number;
  akitty_vt_buffer_get(id: number, buffer: number, row: number): number;
  akitty_vt_buffer_line(id: number, buffer: number, row: number, pointer: number, capacity: number): number;
  akitty_vt_buffer_text(id: number, buffer: number, row: number, col: number, pointer: number, capacity: number): number;
  akitty_vt_buffer_wrapped(id: number, buffer: number, row: number): number;
  akitty_vt_deadline(id: number): number;
  akitty_vt_row_id(id: number, row: number): bigint;
  akitty_vt_find_row(id: number, row: bigint): number;
  akitty_vt_wrap_padding(id: number, row: number): number;
};

type Fixture = {
  readonly name: string;
  readonly input: string;
  readonly input_bytes?: readonly number[];
  readonly cols: number;
  readonly rows: number;
  readonly history_limit: number;
  readonly lines: readonly string[];
  readonly attributes?: readonly (readonly number[])[];
  readonly cursor: readonly number[];
  readonly history: number;
  readonly replies: string;
};

const wasmPath = process.argv[2] ?? new URL('../build/akitty-vt.wasm', import.meta.url);
const module = await WebAssembly.compile((await readFile(wasmPath)) as unknown as BufferSource);
assert.deepEqual(WebAssembly.Module.imports(module), [], 'portable VT must require no OS imports');
const instance = await WebAssembly.instantiate(module);
const api = instance.exports as unknown as WasmApi;
assert.equal(api.akitty_vt_abi_version(), 1);
const id = api.akitty_vt_create(12, 3, 10);
assert.ok(id);
const length = 4096;
const pointer = api.akitty_vt_alloc(length);
assert.ok(pointer);
const malformedCsi = [0xe0, 0x9b, 0x36, 0x6e];
new Uint8Array(api.memory.buffer, pointer, malformedCsi.length).set(malformedCsi);
assert.equal(api.akitty_vt_write(id, pointer, malformedCsi.length, 0), 1);
let c1ReplySize = api.akitty_vt_replies(id, pointer, length);
assert.equal(new TextDecoder().decode(new Uint8Array(api.memory.buffer, pointer, c1ReplySize)), '\x1b[1;2R');
const write = (text: string, now = 0): void => {
  const bytes = new TextEncoder().encode(text);
  new Uint8Array(api.memory.buffer, pointer, bytes.length).set(bytes);
  assert.equal(api.akitty_vt_write(id, pointer, bytes.length, now), 1);
};
const line = (row: number): string => {
  const size = api.akitty_vt_line(id, row, pointer, length);
  const data = new DataView(api.memory.buffer, pointer, size);
  return Array.from({ length: size / 32 }, (_, col) => data.getUint32(col * 32 + 20, true) === 0 ? '' : String.fromCodePoint(data.getUint32(col * 32, true) || 32)).join('');
};
write('\x1bc');
write('ab中e\u0301\x1b[2;3H\x1b[38;2;1;2;3mZ\x1b[6n');
assert.equal(line(0), 'ab中e       ');
assert.equal(line(1), '  Z         ');
assert.equal(api.akitty_vt_get(id, 2), 3);
assert.equal(api.akitty_vt_get(id, 3), 1);
let size = api.akitty_vt_replies(id, pointer, length);
assert.equal(new TextDecoder().decode(new Uint8Array(api.memory.buffer, pointer, size)), '\x1b[2;4R');
write('\x1b[>5u\x1b[?1049halt\x1b[?1049l');
assert.equal(api.akitty_vt_get(id, 8), 5);
write('\x1b[?2026h\x1b[6n', 100);
assert.equal(api.akitty_vt_get(id, 11), 0);
assert.equal(api.akitty_vt_tick(id, 251), 1);
assert.ok(api.akitty_vt_get(id, 11) > 0);
assert.equal(api.akitty_vt_tick(id, 300), 0);
assert.equal(api.akitty_vt_resize(id, 16, 4), 1);
assert.equal(api.akitty_vt_get(id, 0), 16);
assert.equal(api.akitty_vt_resize(id, 0, 4), 0);
api.akitty_vt_color(id, 256, 0x123456);
write('\x1b]10;#abcdef\x07');
assert.equal(api.akitty_vt_get(id, 9), 0xabcdef);
write('\x1b]110\x07');
assert.equal(api.akitty_vt_get(id, 9), 0x123456, 'OSC reset restores the configured theme');
write('\x1b]12;#654321\x07');
assert.equal(api.akitty_vt_get(id, 18), 0x654321);
assert.equal(api.akitty_vt_get(id, 9), 0x123456, 'cursor color must not change foreground');
write('\x1b]112\x07');
assert.equal(api.akitty_vt_get(id, 18) >>> 0, 0xffffffff);
api.akitty_vt_clean(id);
write('\x1b[?5h');
assert.equal(api.akitty_vt_dirty(id, 0), 1, 'reverse video invalidates unchanged cells');
api.akitty_vt_line(id, 0, pointer, length);
assert.equal(new DataView(api.memory.buffer, pointer, 32).getUint32(12, true) & 8, 8);
write('\x1bc');
assert.equal(api.akitty_vt_get(id, 9), 0x123456, 'RIS preserves the configured theme');
assert.equal(api.akitty_vt_destroy(id), 1);
assert.equal(api.akitty_vt_write(id, pointer, 1, 400), 0, 'stale handles stay invalid');
assert.equal(api.akitty_vt_free(pointer, length - 1), 0);
assert.equal(api.akitty_vt_free(pointer, length), 1);
assert.equal(api.akitty_vt_free(pointer, length), 0);
const keyPointer = api.akitty_vt_alloc(length);
const controlKeys: readonly (readonly [number, string])[] = [[9, '\t'], [13, '\r'], [27, '\x1b'], [127, '\x7f'], [57414, '\r']];
for (const [code, expected] of controlKeys) {
  const count = api.akitty_vt_key(code, 0, 0, 4, 1, 1024, keyPointer, 0, keyPointer, length);
  assert.equal(new TextDecoder().decode(new Uint8Array(api.memory.buffer, keyPointer, count)), expected, `Ctrl key ${code}`);
}
const enhanced: readonly (readonly [number, number, number, number, string])[] = [
  [127, 4, 1, 1 << 12, '\x08'],
  [127, 0, 1, (1 << 12) | (1 << 13), '\x08'],
  [127, 4, 2, (1 << 12) | (1 << 13), '\x7f'],
  [127, 4, 1, (1 << 12) | (1 << 13) | 1, '\x1b[127;5u'],
  [57350, 0, 3, 2, '\x1b[1;1:3D'],
  [57350, 0, 2, 2, '\x1b[1;1:2D'],
  [57366, 4, 1, 1, '\x1b[13;5~'],
  [9, 1, 1, 4, '\x1b[Z'],
  [99, 68, 1, 1, '\x1b[99;5u'],
  [13, 1, 3, 3, ''],
  [57414, 0, 1, 1, '\r'],
  [57441, 1, 1, 10, '\x1b[57441;2u'],
];
for (const [code, modifiers, action, options, expected] of enhanced) {
  const count = api.akitty_vt_key(code, 0, 0, modifiers, action, options, keyPointer, 0, keyPointer, length);
  assert.equal(new TextDecoder().decode(new Uint8Array(api.memory.buffer, keyPointer, count)), expected, `enhanced key ${code}`);
}
assert.equal(api.akitty_vt_free(keyPointer, length), 1);


const fixtures = JSON.parse(await readFile(new URL('../crates/akitty-vt/tests/fixtures/streams.json', import.meta.url), 'utf8')) as readonly Fixture[];
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const scratch = api.akitty_vt_alloc(length);
for (const fixture of fixtures) {
  const bytes = fixture.input_bytes ? Uint8Array.from(fixture.input_bytes) : encoder.encode(fixture.input);
  for (let split = 0; split <= bytes.length; split++) {
    const terminal = api.akitty_vt_create(fixture.cols, fixture.rows, fixture.history_limit);
    assert.ok(terminal);
    for (const chunk of [bytes.subarray(0, split), bytes.subarray(split)]) {
      new Uint8Array(api.memory.buffer, scratch, chunk.length).set(chunk);
      assert.equal(api.akitty_vt_write(terminal, scratch, chunk.length, 0), 1);
    }
    const lines: string[] = [];
    for (let row = 0; row < fixture.rows; row++) {
      const count = api.akitty_vt_line(terminal, row, scratch, length);
      const view = new DataView(api.memory.buffer, scratch, count);
      const widths = Array.from({ length: fixture.cols }, (_, col) => view.getUint32(col * 32 + 20, true));
      if (fixture.attributes) {
        const attributes = Array.from({ length: fixture.cols }, (_, col) => view.getUint32(col * 32 + 12, true));
        assert.deepEqual(attributes, fixture.attributes[row], `${fixture.name}, row ${row}, split ${split}`);
      }
      let text = '';
      for (let col = 0; col < fixture.cols; col++) {
        if (widths[col] === 0) continue;
        const count = api.akitty_vt_text(terminal, row, col, 0, scratch, length);
        text += decoder.decode(new Uint8Array(api.memory.buffer, scratch, count));
      }
      lines.push(text);
    }
    const context = `${fixture.name}, split ${split}`;
    assert.deepEqual(lines, fixture.lines, context);
    assert.deepEqual([api.akitty_vt_get(terminal, 2), api.akitty_vt_get(terminal, 3)], fixture.cursor, context);
    assert.equal(api.akitty_vt_get(terminal, 6), fixture.history, context);
    const count = api.akitty_vt_replies(terminal, scratch, length);
    assert.equal(decoder.decode(new Uint8Array(api.memory.buffer, scratch, count)), fixture.replies, context);
    assert.equal(api.akitty_vt_destroy(terminal), 1);
  }
}
// Explicit buffer inspection must preserve the active screen and pending events.
const feedTerminal = (handle: number, input: string): void => {
  const bytes = encoder.encode(input);
  new Uint8Array(api.memory.buffer, scratch, bytes.length).set(bytes);
  assert.equal(api.akitty_vt_write(handle, scratch, bytes.length, 0), 1);
};
const retained = api.akitty_vt_create(8, 2, 10);
feedTerminal(retained, 'a中é\r\nb\r\nc\x1b[?1049halt中éabcdefg');
const revision = api.akitty_vt_get(retained, 7);
assert.equal(api.akitty_vt_buffer_get(retained, 0, 6), 1);
assert.equal(api.akitty_vt_buffer_get(retained, 1, 6), 0);
assert.equal(api.akitty_vt_buffer_get(retained, 0, 2), 1);
assert.equal(api.akitty_vt_buffer_get(retained, 1, 2), 5);
assert.equal(api.akitty_vt_buffer_line(retained, 0, -1, scratch, length), 8 * 32);
assert.equal(new DataView(api.memory.buffer, scratch, 32).getUint32(0, true), 97);
let count = api.akitty_vt_buffer_text(retained, 0, -1, 3, scratch, length);
assert.equal(decoder.decode(new Uint8Array(api.memory.buffer, scratch, count)), 'é');
assert.equal(api.akitty_vt_buffer_wrapped(retained, 1, 1), 1);
assert.equal(api.akitty_vt_get(retained, 5), 1);
assert.equal(api.akitty_vt_get(retained, 7), revision);
feedTerminal(retained, '\x1b[?1049l');
assert.equal(api.akitty_vt_buffer_line(retained, 1, 0, scratch, length), 8 * 32);
assert.equal(api.akitty_vt_get(retained, 5), 0);
assert.equal(api.akitty_vt_buffer_line(retained, 2, 0, scratch, length), 0);
assert.equal(api.akitty_vt_buffer_line(retained, 0, -100, scratch, length), 0);
assert.equal(api.akitty_vt_buffer_text(retained, 0, 0, 999, scratch, length), 0);
assert.equal(api.akitty_vt_destroy(retained), 1);
assert.equal(api.akitty_vt_buffer_get(retained, 0, 6), 0);
const reflow = api.akitty_vt_create(8, 3, 10);
feedTerminal(reflow, 'ab中xyz\x1b[1;4H');
assert.equal(api.akitty_vt_resize(reflow, 3, 4), 1);
assert.deepEqual([api.akitty_vt_get(reflow, 2), api.akitty_vt_get(reflow, 3)], [1, 1]);
assert.equal(api.akitty_vt_destroy(reflow), 1);
const syncModes = api.akitty_vt_create(8, 2, 10);
feedTerminal(syncModes, '\x1b[?25l\x1b[?2026;25habc\x1b[6n');
assert.ok(api.akitty_vt_deadline(syncModes) >= 0);
assert.equal(api.akitty_vt_get(syncModes, 4), 0);
assert.equal(api.akitty_vt_get(syncModes, 11), 0);
assert.equal(api.akitty_vt_get(syncModes, 2), 0);
feedTerminal(syncModes, '\x1b[?2026;25l');
assert.equal(api.akitty_vt_get(syncModes, 4), 0);
assert.equal(api.akitty_vt_get(syncModes, 2), 3);
count = api.akitty_vt_replies(syncModes, scratch, length);
assert.equal(decoder.decode(new Uint8Array(api.memory.buffer, scratch, count)), '\x1b[1;4R');
assert.equal(api.akitty_vt_tick(syncModes, 999), 0);
assert.equal(api.akitty_vt_destroy(syncModes), 1);
const anchors = api.akitty_vt_create(4, 2, 2);
feedTerminal(anchors, 'abc中');
const anchoredRow = api.akitty_vt_row_id(anchors, 0);
assert.equal(typeof anchoredRow, 'bigint');
assert.equal(api.akitty_vt_find_row(anchors, anchoredRow), 1);
assert.equal(api.akitty_vt_wrap_padding(anchors, 0), 1);
assert.equal(api.akitty_vt_wrap_padding(anchors, 1), 0);
feedTerminal(anchors, '\r\nnext');
assert.equal(api.akitty_vt_row_id(anchors, -1), anchoredRow);
assert.equal(api.akitty_vt_wrap_padding(anchors, -1), 1);
feedTerminal(anchors, '\r\nlast\r\nmore');
assert.equal(api.akitty_vt_find_row(anchors, anchoredRow), 0, 'evicted anchors must not select replacement rows');
const normalRow = api.akitty_vt_row_id(anchors, 0);
feedTerminal(anchors, '\x1b[?1049h');
const alternateRow = api.akitty_vt_row_id(anchors, 0);
assert.notEqual(normalRow, alternateRow, '64-bit alternate row identities remain exact');
assert.equal(api.akitty_vt_find_row(anchors, normalRow), 0);
assert.equal(api.akitty_vt_find_row(anchors, alternateRow), 1);
assert.equal(api.akitty_vt_row_id(anchors, 100), 0n);
assert.equal(api.akitty_vt_destroy(anchors), 1);
assert.equal(api.akitty_vt_row_id(anchors, 0), 0n);
assert.equal(api.akitty_vt_find_row(anchors, alternateRow), 0);
const savedCursor = api.akitty_vt_create(4, 3, 10);
feedTerminal(savedCursor, 'abcd\x1b7');
assert.equal(api.akitty_vt_resize(savedCursor, 8, 3), 1);
feedTerminal(savedCursor, '\x1b8e');
assert.deepEqual([api.akitty_vt_get(savedCursor, 2), api.akitty_vt_get(savedCursor, 3)], [5, 0]);
assert.equal(api.akitty_vt_destroy(savedCursor), 1);
assert.equal(api.akitty_vt_free(scratch, length), 1);
console.log('Independent VT WASM: text, Unicode, replies, modes, synchronization, resize and lifecycle passed');
console.log(`Shared native/WASM contracts: ${fixtures.length} fixtures passed at every byte boundary`);
