import { readFile } from 'node:fs/promises';
import { expect, test } from 'vitest';
import { AkittyEngine } from './engine';
import type { TerminalConfig } from './types';

test('a constructor throw after create frees the core handle instead of leaking it', async () => {
  const engine = await AkittyEngine.load();
  // A non-array palette makes setTheme throw after akitty_vt_create already reserved a handle.
  const bad = { palette: {} } as unknown as TerminalConfig;
  for (let attempt = 0; attempt < 70; attempt++) {
    expect(() => engine.createTerminal(2, 1, bad)).toThrow();
  }
  // The core registry caps at 64 instances; leaked handles would exhaust it and block this create.
  const terminal = engine.createTerminal(2, 1);
  try { expect(terminal.cols).toBe(2); } finally { terminal.free(); }
});

test('the ABI guard rejects any missing binding export or a different version', async () => {
  const bytes = await readFile(new URL('../akitty-vt.wasm', new URL(import.meta.url)));
  const { instance } = await WebAssembly.instantiate(bytes);
  expect(() => new AkittyEngine(instance)).not.toThrow();

  for (const name of Object.keys(instance.exports)) {
    if (name !== 'memory' && !name.startsWith('akitty_vt_')) continue;
    const exports = { ...instance.exports };
    delete exports[name];
    expect(() => new AkittyEngine({ exports } as WebAssembly.Instance), name)
      .toThrow('Unsupported AkiTTY VT WASM ABI');
  }
  const exports = { ...instance.exports, akitty_vt_abi_version: () => 2 };
  expect(() => new AkittyEngine({ exports } as WebAssembly.Instance))
    .toThrow('Unsupported AkiTTY VT WASM ABI');
});
