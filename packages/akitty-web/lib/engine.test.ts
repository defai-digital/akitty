import { readFile } from 'node:fs/promises';
import { expect, test } from 'vitest';
import { AkittyEngine } from './engine';
import { Key, KeyAction, KeyEncoderOption, KittyKeyFlags, Mods } from './types';
import type { TerminalConfig } from './types';

test('standalone encoders preserve Ctrl+Backspace until the host supplies mode 67', async () => {
  const encoder = (await AkittyEngine.load()).createKeyEncoder();
  const key = (mods: Mods, action = KeyAction.PRESS) =>
    new TextDecoder().decode(encoder.encode({ action, key: Key.BACKSPACE, mods }));
  try {
    expect(key(Mods.CTRL)).toBe('\x7f');
    encoder.setOption(KeyEncoderOption.BACKARROW_KEY, false);
    expect(key(Mods.CTRL)).toBe('\x08');
    encoder.setOption(KeyEncoderOption.BACKARROW_KEY, true);
    expect(key(Mods.CTRL)).toBe('\x7f');
    expect(key(Mods.SHIFT)).toBe('\x08');
    expect(key(Mods.CTRL | Mods.SHIFT)).toBe('\x7f');
    encoder.setOption(KeyEncoderOption.MODIFY_OTHER_KEYS_STATE_2, true);
    expect(key(Mods.SHIFT)).toBe('\x1b[27;2;127~');
    encoder.setKittyFlags(KittyKeyFlags.DISAMBIGUATE | KittyKeyFlags.REPORT_EVENTS);
    expect(key(Mods.NONE, KeyAction.RELEASE)).toBe('');
    encoder.setKittyFlags(KittyKeyFlags.REPORT_ALL | KittyKeyFlags.REPORT_EVENTS);
    expect(key(Mods.NONE, KeyAction.RELEASE)).toBe('\x1b[127;1:3u');
  } finally { encoder.dispose(); }
});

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

test('readResponse does not drain queued replies for empty limits', async () => {
  const engine = await AkittyEngine.load();
  for (const limit of [0, -1, Number.NaN]) {
    const terminal = engine.createTerminal(20, 4);
    try {
      terminal.write('\x1b[c');
      expect(terminal.hasResponse()).toBe(true);
      expect(terminal.readResponse(limit)).toBeNull();
      expect(terminal.hasResponse()).toBe(true);
      expect(terminal.readResponse()).toMatch(/^\x1b\[\?/);
    } finally { terminal.free(); }
  }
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
