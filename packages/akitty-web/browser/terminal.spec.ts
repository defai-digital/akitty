import { expect, test } from '@playwright/test'

// Assertions inspect real canvas pixels, so they work across OS font rasterizers
// without accepting an unreviewed platform screenshot as a golden baseline.
test.beforeEach(async ({ page }) => {
  await page.goto('/browser/')
  await page.waitForFunction(() => 'fixture' in window)
})

test('IME input in the terminal textarea preserves text owned by the host page', async ({ page }) => {
  const result = await page.evaluate(() => {
    const fixture = (window as any).fixture
    const host = fixture.terminal.element as HTMLElement
    const textarea = host.querySelector('textarea')!
    const label = document.createTextNode('Host label')
    host.appendChild(label)
    fixture.input.length = 0
    textarea.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }))
    const update = document.createTextNode('Host update')
    host.appendChild(update)
    textarea.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true, data: '你好' }))
    return { input: fixture.input, label: host.contains(label), update: host.contains(update) }
  })
  expect(result).toEqual({ input: ['你好'], label: true, update: true })
})

test('dirty rows repaint when the underline changes between default and black', async ({ page }) => {
  const pixels = await page.evaluate(async () => {
    const { CanvasRenderer } = await import('/lib/renderer.ts')
    const { CellFlags } = await import('/lib/types.ts')
    const canvas = document.createElement('canvas')
    const renderer = new CanvasRenderer(canvas, { devicePixelRatio: 1 })
    const cell = {
      codepoint: 32, flags: CellFlags.UNDERLINE, width: 1,
      fg_r: 255, fg_g: 255, fg_b: 255, bg_r: 64, bg_g: 64, bg_b: 64,
      hyperlink_id: 0, grapheme_len: 0, underline_color: undefined as number | undefined,
    }
    const buffer = {
      getLine: () => [cell],
      getCursor: () => ({ x: 0, y: 0, visible: false }),
      getDimensions: () => ({ cols: 1, rows: 1 }),
      isRowDirty: () => true,
      clearDirty: () => {},
    }
    const { height, baseline } = renderer.getMetrics()
    const underlinePixel = () => canvas.getContext('2d')!.getImageData(0, Math.min(height - 1, baseline + 2), 1, 1).data[0]
    renderer.render(buffer)
    const initial = underlinePixel()
    cell.underline_color = 0
    renderer.render(buffer)
    const black = underlinePixel()
    cell.underline_color = undefined
    renderer.render(buffer)
    return [initial, black, underlinePixel()]
  })
  expect(pixels).toEqual([255, 0, 255])
})

test('partial redraws keep the translucent scrollbar at the same opacity', async ({ page }) => {
  const pixels = await page.evaluate(async () => {
    const { CanvasRenderer } = await import('/lib/renderer.ts')
    const canvas = document.createElement('canvas')
    const renderer = new CanvasRenderer(canvas, { devicePixelRatio: 1 })
    const buffer = {
      getLine: () => null,
      getCursor: () => ({ x: 0, y: 0, visible: false }),
      getDimensions: () => ({ cols: 12, rows: 8 }),
      isRowDirty: (row: number) => row === 0,
      clearDirty: () => {},
    }
    const history = { getScrollbackLength: () => 24, getScrollbackLine: () => null }
    const sample = () => canvas.getContext('2d')!.getImageData(canvas.width - 5, canvas.height - 3, 1, 1).data[0]
    renderer.render(buffer, true, 0, history, 1)
    const first = sample()
    renderer.render(buffer, false, 0, history, 1)
    return { first, second: sample() }
  })
  expect(pixels.first).toBeGreaterThan(30)
  expect(pixels.second).toBe(pixels.first)
})

test('large asynchronous output yields while preserving UTF-8, replies and final canvas state', async ({ page }) => {
  const errors: string[] = []
  page.on('pageerror', error => errors.push(error.message))
  const result = await page.evaluate(async () => {
    const f = (window as any).fixture
    f.input.length = 0
    let turns = 0
    const timer = setInterval(() => { turns++ }, 0)
    try {
      const pattern = '\x1b[?1049h\x1b[H\x1b[2Jalternate 中\x1b[?1049lmain\r\n'
      await f.terminal.writeAsync(pattern.repeat(12000))
      await f.terminal.writeAsync('\x1b[2J\x1b[H\x1b[?25lASYNC_DONE 中 e\u0301\x1b[6n')
      await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))
      return { turns, lines: f.lines(), input: f.input.join(''), pixels: f.pixels() }
    } finally { clearInterval(timer) }
  })
  expect(result.turns).toBeGreaterThan(0)
  expect(result.lines[0]).toBe('ASYNC_DONE 中 é')
  expect(result.input).toMatch(/^\x1b\[1;\d+R$/)
  expect(result.pixels.white).toBeGreaterThan(30)
  expect(errors).toEqual([])
})

test('ANSI backgrounds, Unicode glyphs and erase reach the actual canvas', async ({ page }, info) => {
  const errors: string[] = []
  page.on('pageerror', error => errors.push(error.message))
  await page.evaluate(async () => {
    const f = (window as any).fixture
    await f.write('\x1b[?25l\x1b[48;2;255;0;0m        \x1b[0m\r\n\x1b[48;2;0;0;255m        \x1b[0m\r\nASCII 中 e\u0301 😀')
  })
  await expect.poll(() => page.evaluate(() => (window as any).fixture.pixels())).toMatchObject({ red: expect.any(Number) })
  const pixels = await page.evaluate(() => (window as any).fixture.pixels())
  expect(pixels.red).toBeGreaterThan(1000)
  expect(pixels.blue).toBeGreaterThan(1000)
  expect(pixels.white).toBeGreaterThan(50)
  expect((await page.evaluate(() => (window as any).fixture.lines())).join('\n')).toContain('ASCII 中')
  await info.attach('unicode-and-colors', { body: await page.locator('canvas').screenshot(), contentType: 'image/png' })
  await page.evaluate(() => (window as any).fixture.write('\x1b[0m\x1b[2J\x1b[H'))
  await expect.poll(() => page.evaluate(() => (window as any).fixture.pixels())).toMatchObject({ red: 0, blue: 0, white: 0 })
  await page.evaluate(() => (window as any).fixture.write('\x1b[?5h'))
  await expect.poll(() => page.evaluate(() => {
    const pixels = (window as any).fixture.pixels()
    return pixels.white / (pixels.width * pixels.height)
  })).toBeGreaterThan(0.95)
  await page.evaluate(() => (window as any).fixture.write('\x1b[?5l'))
  await expect.poll(() => page.evaluate(() => (window as any).fixture.pixels().white)).toBe(0)
  expect(errors).toEqual([])
})

test('keyboard input and resize survive repeated reset and disposal', async ({ page }, info) => {
  const errors: string[] = []
  page.on('pageerror', error => errors.push(error.message))
  for (let round = 0; round < 12; round++) {
    await page.evaluate(async () => {
      const f = (window as any).fixture
      f.recreate(); f.terminal.resize(40, 10)
      await f.write('\x1b[?25lready 中')
      f.terminal.reset()
      await f.write('\x1b[?25lfresh')
      f.input.length = 0; f.terminal.focus()
    })
    await page.keyboard.type('hello')
    await expect.poll(() => page.evaluate(() => (window as any).fixture.input.join(''))).toBe('hello')
    expect(await page.locator('canvas').count()).toBe(1)
    expect((await page.evaluate(() => (window as any).fixture.lines()))[0]).toBe('fresh')
    expect((await page.evaluate(() => (window as any).fixture.pixels())).white).toBeGreaterThan(30)
  }
  await info.attach('after-lifecycle-cycles', { body: await page.locator('canvas').screenshot(), contentType: 'image/png' })
  expect(errors).toEqual([])
})

test('Backspace follows DEC mode 67 through the active terminal and WASM encoder', async ({ page }) => {
  await page.evaluate(() => {
    const f = (window as any).fixture
    f.input.length = 0
    f.terminal.focus()
  })
  for (const change of ['', '\x1b[?67h', '\x1b[?67l']) {
    if (change) await page.evaluate(text => (window as any).fixture.write(text), change)
    await page.keyboard.press('Backspace')
    await page.keyboard.press('Control+Backspace')
  }
  expect(await page.evaluate(() => (window as any).fixture.input)).toEqual(['\x7f', '\x08', '\x08', '\x7f', '\x7f', '\x08'])
})

test('Home, End and Alt input follow the terminal modes and preserve shifted text', async ({ page }) => {
  await page.evaluate(async () => {
    const f = (window as any).fixture
    await f.write('\x1b[?1h\x1b[?1036h')
    f.input.length = 0
    f.terminal.focus()
  })
  await page.keyboard.press('Home')
  await page.keyboard.press('End')
  await page.keyboard.press('Alt+Shift+KeyA')
  expect(await page.evaluate(() => (window as any).fixture.input)).toEqual(['\x1bOH', '\x1bOF', '\x1bA'])

  await page.evaluate(async () => {
    const f = (window as any).fixture
    await f.write('\x1b[?1l\x1b[?1036l')
    f.input.length = 0
  })
  await page.keyboard.press('Home')
  await page.keyboard.press('End')
  await page.keyboard.press('Alt+KeyA')
  expect(await page.evaluate(() => (window as any).fixture.input)).toEqual(['\x1b[H', '\x1b[F', 'a'])
})


test('hidden synchronized output flushes title and replies on the host deadline', async ({ page }) => {
  await page.locator('#terminal').evaluate(element => { (element as HTMLElement).style.display = 'none' })
  await expect(page.locator('#terminal')).toBeHidden()
  await page.evaluate(() => {
    const f = (window as any).fixture
    f.input.length = 0
    f.terminal.write('\x1b[?2026;25hhidden\x1b]2;pending\x07\x1b[6n')
    if (f.terminal.title !== '' || f.input.length !== 0) throw new Error('synchronized output escaped early')
  })
  await expect.poll(() => page.evaluate(() => (window as any).fixture.input)).toEqual(['\x1b[1;7R'])
  expect(await page.evaluate(() => (window as any).fixture.terminal.title)).toBe('pending')
  await page.locator('#terminal').evaluate(element => { (element as HTMLElement).style.display = '' })
  await expect.poll(() => page.evaluate(() => (window as any).fixture.pixels().white)).toBeGreaterThan(30)
  expect((await page.evaluate(() => (window as any).fixture.lines()))[0]).toBe('hidden')
})

test('resetting from an output callback preserves the replacement viewport', async ({ page }) => {
  const errors: string[] = []
  page.on('pageerror', error => errors.push(error.message))
  const result = await page.evaluate(async () => {
    const f = (window as any).fixture
    let restored = 0
    f.terminal.onBell(() => {
      f.terminal.reset()
      f.terminal.write(Array.from({ length: 24 }, (_, row) => `restored ${row}\r\n`).join(''))
      f.terminal.scrollToTop()
      restored = f.terminal.getViewportY()
    })
    await f.write('\x07')
    const t = f.terminal, viewport = t.getViewportY()
    return { restored, viewport, history: t.getScrollbackLength(),
      top: t.buffer.active.getLine(t.buffer.active.baseY - Math.floor(viewport))?.translateToString(true),
      white: f.pixels().white }
  })
  expect(result.restored).toBeGreaterThan(0)
  expect(result.viewport).toBe(result.restored)
  expect(result.viewport).toBe(result.history)
  expect(result.top).toBe('restored 0')
  expect(result.white).toBeGreaterThan(30)
  expect(errors).toEqual([])
})

test('selection callbacks can replace or dispose a resetting terminal', async ({ page }) => {
  const errors: string[] = []
  page.on('pageerror', error => errors.push(error.message))
  const result = await page.evaluate(async () => {
    const f = (window as any).fixture, t = f.terminal
    t.write('selected'); t.select(0, 0, 3)
    let nested: unknown
    const subscription = t.onSelectionChange(() => {
      subscription.dispose(); t.reset(); t.write('replacement'); nested = t.wasmTerm
    })
    t.reset()
    const preserved = t.wasmTerm === nested, lines = f.lines()
    t.select(0, 0, 3)
    t.onSelectionChange(() => t.dispose())
    t.reset()
    await new Promise(resolve => requestAnimationFrame(resolve))
    return { preserved, lines, disposed: t.wasmTerm === undefined }
  })
  expect(result.preserved).toBe(true)
  expect(result.lines[0]).toBe('replacement')
  expect(result.disposed).toBe(true)
  expect(errors).toEqual([])
})

test('ordinary clicks preserve the clipboard while explicit one-cell selections remain copyable', async ({ page }) => {
  await page.evaluate(async () => {
    const f = (window as any).fixture
    f.copied = []
    Object.defineProperty(navigator, 'clipboard', { configurable: true, value: {
      writeText: async (value: string) => { f.copied.push(value) },
    } })
    await f.write('ABC')
  })
  const canvas = await page.locator('canvas').boundingBox()
  if (!canvas) throw new Error('missing canvas')
  await page.mouse.click(canvas.x + canvas.width / 64, canvas.y + canvas.height / 16)
  expect(await page.evaluate(() => {
    const f = (window as any).fixture
    return { text: f.terminal.getSelection(), selected: f.terminal.hasSelection(),
      range: f.terminal.getSelectionPosition() ?? null, copied: f.copied }
  })).toEqual({ text: '', selected: false, range: null, copied: [] })
  await page.evaluate(() => (window as any).fixture.terminal.select(0, 0, 1))
  expect(await page.evaluate(() => {
    const t = (window as any).fixture.terminal
    return { text: t.getSelection(), selected: t.hasSelection() }
  })).toEqual({ text: 'A', selected: true })
  await page.evaluate(() => (window as any).fixture.terminal.select(0, 0, 0))
  expect(await page.evaluate(() => (window as any).fixture.terminal.hasSelection())).toBe(false)
})

test('SGR mouse down, drag and release preserve modifiers', async ({ page }) => {
  await page.evaluate(() => {
    const f = (window as any).fixture
    f.terminal.write('\x1b[?1002h\x1b[?1006h')
    f.input.length = 0
  })
  const canvas = await page.locator('canvas').boundingBox()
  if (!canvas) throw new Error('missing canvas')
  const x = canvas.x + canvas.width / 32 * 2.5
  const y = canvas.y + canvas.height / 8 * 1.5
  await page.mouse.move(x, y)
  await page.keyboard.down('Control')
  await page.mouse.down()
  await page.mouse.move(x + canvas.width / 32, y)
  await page.mouse.up()
  await page.keyboard.up('Control')
  const input = await page.evaluate(() => (window as any).fixture.input)
  expect(input).toEqual(['\x1b[<16;3;2M', '\x1b[<48;4;2M', '\x1b[<16;4;2m'])
})


test('mouse mode keeps a drag with the selection or program that received the press', async ({ page }) => {
  await page.evaluate(async () => {
    const f = (window as any).fixture
    await f.write('ABCD\x1b[?1002h\x1b[?1006h')
    f.input.length = 0
  })
  const canvas = await page.locator('canvas').boundingBox()
  if (!canvas) throw new Error('missing canvas')
  const cell = canvas.width / 32
  const x = canvas.x + cell / 2, y = canvas.y + canvas.height / 16
  await page.mouse.move(x, y)
  await page.keyboard.down('Shift')
  await page.mouse.down()
  await page.keyboard.up('Shift')
  await page.mouse.move(x + cell, y)
  await page.mouse.up()
  const local = await page.evaluate(() => {
    const f = (window as any).fixture
    return { input: f.input.splice(0), selection: f.terminal.getSelection() }
  })

  await page.mouse.move(x, y)
  await page.mouse.down()
  await page.keyboard.down('Shift')
  await page.mouse.move(x + cell, y)
  await page.mouse.up()
  await page.keyboard.up('Shift')
  const program = await page.evaluate(() => (window as any).fixture.input)
  expect({ local, program }).toEqual({
    local: { input: [], selection: 'AB' },
    program: ['\x1b[<0;1;1M', '\x1b[<36;2;1M', '\x1b[<4;2;1m'],
  })
})

test('mouse mode pairs each button release with its own press', async ({ page }) => {
  const input = await page.evaluate(() => {
    const f = (window as any).fixture
    f.terminal.write('\x1b[?1002h\x1b[?1006h')
    f.input.length = 0
    const canvas = document.querySelector('canvas')!
    const rect = canvas.getBoundingClientRect()
    const send = (type: string, button: number, buttons: number, col: number) => {
      canvas.dispatchEvent(new MouseEvent(type, {
        button, buttons, bubbles: true, cancelable: true,
        clientX: rect.left + rect.width / 32 * (col + 0.5), clientY: rect.top + rect.height / 16,
      }))
    }
    send('mousedown', 0, 1, 0)
    send('mousedown', 2, 3, 0)
    send('mouseup', 0, 2, 0)
    send('mousemove', 0, 2, 1)
    send('mouseup', 2, 0, 1)
    return f.input
  })
  expect(input).toEqual([
    '\x1b[<0;1;1M', '\x1b[<2;1;1M', '\x1b[<0;1;1m', '\x1b[<34;2;1M', '\x1b[<2;2;1m',
  ])
})

test('mouse tracking keeps a held button across an alternate screen switch', async ({ page }) => {
  await page.evaluate(() => (window as any).fixture.terminal.write('\x1b[?1002h\x1b[?1006h'))
  const canvas = await page.locator('canvas').boundingBox()
  if (!canvas) throw new Error('missing canvas')
  const cell = canvas.width / 32
  const x = canvas.x + cell / 2, y = canvas.y + canvas.height / 16
  await page.mouse.move(x, y)
  await page.mouse.down()
  await page.evaluate(() => (window as any).fixture.terminal.write('\x1b[?1049h'))
  await page.mouse.move(x + cell, y)
  await page.mouse.up()
  expect(await page.evaluate(() => (window as any).fixture.input)).toEqual([
    '\x1b[<0;1;1M', '\x1b[<32;2;1M', '\x1b[<0;2;1m',
  ])
})

test('mouse tracking drops a held button when tracking is disabled', async ({ page }) => {
  await page.evaluate(() => (window as any).fixture.terminal.write('\x1b[?1002h\x1b[?1006h'))
  const canvas = await page.locator('canvas').boundingBox()
  if (!canvas) throw new Error('missing canvas')
  const cell = canvas.width / 32
  const x = canvas.x + cell / 2, y = canvas.y + canvas.height / 16
  await page.mouse.move(x, y)
  await page.mouse.down()
  await page.evaluate(() => {
    const { terminal } = (window as any).fixture
    terminal.write('\x1b[?1002l')
    terminal.write('\x1b[?1002h')
  })
  await page.mouse.move(x + cell, y)
  await page.mouse.up()
  await page.mouse.click(x + cell, y)
  expect(await page.evaluate(() => (window as any).fixture.input)).toEqual([
    '\x1b[<0;1;1M', '\x1b[<0;2;1M', '\x1b[<0;2;1m',
  ])
})


test('runtime theme changes recolor the canvas and modified editing keys reach the host', async ({ page }, info) => {
  await page.evaluate(async () => {
    const f = (window as any).fixture
    await f.write('\x1b[?25l\x1b[31mred\x1b[0m\r\nplain')
    f.terminal.options.theme = { foreground: '#00ff00', background: '#0000ff', red: '#ff0000' }
    f.input.length = 0
    f.terminal.focus()
  })
  await expect.poll(() => page.evaluate(() => (window as any).fixture.pixels().blue)).toBeGreaterThan(1000)
  expect((await page.evaluate(() => (window as any).fixture.pixels())).red).toBeGreaterThan(10)
  expect((await page.evaluate(() => (window as any).fixture.lines())).slice(0, 2)).toEqual(['red', 'plain'])
  await page.keyboard.press('Control+Alt+KeyC')
  await page.keyboard.press('Control+Enter')
  expect(await page.evaluate(() => (window as any).fixture.input)).toEqual(['\x1b\x03', '\r'])
  await info.attach('runtime-theme', { body: await page.locator('canvas').screenshot(), contentType: 'image/png' })
})


test('idle cursor pixels stay stable and OSC cursor colors reach the canvas', async ({ page }) => {
  const sample = () => page.evaluate(() => {
    const canvas = document.querySelector('canvas')!
    return Array.from(canvas.getContext('2d')!.getImageData(1, 1, 1, 1).data).slice(0, 3)
  })
  const initial = await page.evaluate(() => {
    const t = (window as any).fixture.terminal
    t.write('\x1b[2J\x1b[H\x1b[?25h')
    t.renderer.render(t.wasmTerm, true, 0, t, 0)
    const canvas = document.querySelector('canvas')!
    return Array.from(canvas.getContext('2d')!.getImageData(1, 1, 1, 1).data).slice(0, 3)
  })
  await page.evaluate(async () => { for (let i = 0; i < 12; i++) await new Promise(requestAnimationFrame) })
  expect(await sample()).toEqual(initial)
  await page.evaluate(() => (window as any).fixture.write('\x1b[2;1HX\x1b[H'))
  expect(await sample()).toEqual(initial)
  await page.evaluate(() => (window as any).fixture.write('\x1b]12;#ff0000\x07'))
  await expect.poll(sample).toEqual([initial[0], 0, 0])
  await page.evaluate(() => (window as any).fixture.write('\x1b]112\x07'))
  await expect.poll(sample).toEqual(initial)
})


test('Unicode URLs remain complete and activate from the trailing wide column', async ({ page }) => {
  const uri = 'https://example.test/中é😀'
  await page.evaluate(async value => {
    const f = (window as any).fixture
    ;(window as any).opened = []
    window.open = url => { (window as any).opened.push(String(url)); return null }
    await f.write('go ' + value + ' tail')
  }, uri)
  const point = await page.evaluate(() => {
    const t = (window as any).fixture.terminal
    const canvas = document.querySelector('canvas')!.getBoundingClientRect()
    const metrics = t.renderer.getMetrics()
    return { x: canvas.left + metrics.width * 28.5, y: canvas.top + metrics.height * 0.5 }
  })
  const modifier = process.platform === 'darwin' ? 'Meta' : 'Control'
  await page.keyboard.down(modifier)
  await page.mouse.click(point.x, point.y)
  await page.keyboard.up(modifier)
  await expect.poll(() => page.evaluate(() => (window as any).opened)).toEqual([uri])
})

test('dragging from a wide spacer copies and highlights the whole glyph', async ({ page }) => {
  const points = await page.evaluate(async () => {
    const f = (window as any).fixture, t = f.terminal
    t.resize(4, 3)
    t.options.theme = { background: '#000000', foreground: '#ffffff', selectionBackground: '#ff0000' }
    await f.write('\x1b[?25la中b')
    const bounds = document.querySelector('canvas')!.getBoundingClientRect(), metrics = t.renderer.getMetrics()
    return { start: { x: bounds.left + metrics.width * 2.5, y: bounds.top + metrics.height * 0.5 },
      end: { x: bounds.left + metrics.width * 3.5, y: bounds.top + metrics.height * 0.5 } }
  })
  await page.mouse.move(points.start.x, points.start.y)
  await page.mouse.down()
  await page.mouse.move(points.end.x, points.end.y)
  // Hold across multiple auto-scroll ticks at the scrollback boundary.
  await page.evaluate(() => new Promise(resolve => setTimeout(resolve, 150)))
  await page.mouse.up()
  expect(await page.evaluate(() => (window as any).fixture.terminal.getSelection())).toBe('中b')
  await expect.poll(() => page.evaluate(() => {
    const canvas = document.querySelector('canvas')!, context = canvas.getContext('2d')!
    return [1, 2].map(col => Array.from(context.getImageData(Math.floor(canvas.width / 4 * (col + 0.5)),
      Math.floor(canvas.height / 3 * 0.95), 1, 1).data).slice(0, 3))
  })).toEqual([[255, 0, 0], [255, 0, 0]])
  await page.evaluate(async () => {
    const f = (window as any).fixture
    f.terminal.reset()
    await f.write('ab  cd')
    f.terminal.select(0, 0, 6)
  })
  expect(await page.evaluate(() => (window as any).fixture.terminal.getSelection())).toBe('ab  cd')
})

test('keyboard event-only mode reports repeats and releases and F3 is unambiguous', async ({ page }) => {
  await page.evaluate(() => {
    const f = (window as any).fixture
    f.terminal.write('\x1b[=2u')
    f.input.length = 0
    f.terminal.focus()
  })
  await page.keyboard.down('ArrowLeft')
  await page.keyboard.down('ArrowLeft')
  await page.keyboard.up('ArrowLeft')
  expect(await page.evaluate(() => (window as any).fixture.input)).toEqual(['\x1b[D', '\x1b[1;1:2D', '\x1b[1;1:3D'])
  await page.evaluate(() => {
    const f = (window as any).fixture
    f.terminal.write('\x1b[=1u')
    f.input.length = 0
  })
  await page.keyboard.press('Control+F3')
  expect(await page.evaluate(() => (window as any).fixture.input)).toEqual(['\x1b[13;5~'])
  await page.evaluate(() => {
    const f = (window as any).fixture
    f.terminal.write('\x1b[=10u')
    f.input.length = 0
  })
  await page.keyboard.down('Shift')
  await page.keyboard.up('Shift')
  expect(await page.evaluate(() => (window as any).fixture.input)).toEqual(['\x1b[57441;2u', '\x1b[57441;1:3u'])
})

test('host shortcuts and custom key handlers keep their releases out of enhanced terminal input', async ({ page }) => {
  await page.evaluate(() => {
    const f = (window as any).fixture
    f.terminal.write('\x1b[=10u')
    f.terminal.attachCustomKeyEventHandler((event: KeyboardEvent) => event.code === 'KeyP')
    f.input.length = 0
    f.terminal.focus()
    const input = document.querySelector('textarea')!
    for (const modifiers of [{ ctrlKey: true }, { metaKey: true }]) {
      input.dispatchEvent(new KeyboardEvent('keydown', { code: 'KeyV', key: 'v', bubbles: true, ...modifiers }))
      input.dispatchEvent(new KeyboardEvent('keyup', { code: 'KeyV', key: 'v', bubbles: true }))
    }
  })
  await page.keyboard.press('p')
  expect(await page.evaluate(() => (window as any).fixture.input)).toEqual([])
  await page.evaluate(() => {
    const f = (window as any).fixture
    f.terminal.write('\x1b[=1u')
  })
  await page.keyboard.press('Control+Alt+v')
  expect(await page.evaluate(() => (window as any).fixture.input)).toEqual(['\x1b[118;7u'])
})


test('selection click keeps textarea focus and emits only focus-in', async ({ page }) => {
  await page.evaluate(async () => {
    const f = (window as any).fixture
    await f.write('\x1b[?1004h')
    f.terminal.blur()
    f.input.length = 0
  })
  const canvas = await page.locator('canvas').boundingBox()
  if (!canvas) throw new Error('missing canvas')
  await page.mouse.click(canvas.x + 2, canvas.y + 2)
  expect(await page.evaluate(() => {
    const f = (window as any).fixture
    return { input: f.input, textarea: document.activeElement === f.terminal.textarea }
  })).toEqual({ input: ['\x1b[I'], textarea: true })
})

test('canvas clear covers every pixel below device pixel ratio one', async ({ page }) => {
  const opaque = await page.evaluate(async () => {
    const { CanvasRenderer } = await import('/lib/renderer.ts')
    const canvas = document.createElement('canvas')
    const renderer = new CanvasRenderer(canvas, { devicePixelRatio: 0.5 })
    renderer.resize(7, 3)
    const context = canvas.getContext('2d')!
    context.fillStyle = '#ff0000'
    context.fillRect(0, 0, canvas.width * 2, canvas.height * 2)
    renderer.clear()
    const pixels = context.getImageData(0, 0, canvas.width, canvas.height).data
    let remaining = 0
    for (let index = 3; index < pixels.length; index += 4) if (pixels[index] !== 0) remaining++
    renderer.dispose()
    return remaining
  })
  expect(opaque).toBe(0)
})

test('scroll reuse matches a full repaint with an unhashable fixed row', async ({ page }) => {
  const different = await page.evaluate(async () => {
    const { AkittyEngine } = await import('/lib/engine.ts')
    const { CanvasRenderer } = await import('/lib/renderer.ts')
    const terminal = (await AkittyEngine.load('/akitty-vt.wasm')).createTerminal(20, 24)
    const canvas = document.createElement('canvas')
    const renderer = new CanvasRenderer(canvas, { devicePixelRatio: 1 })
    renderer.resize(20, 24)
    try {
      terminal.write('\x1b[3;1H✓ Status\x1b[4;1HRow 3 ASCII')
      for (let row = 4; row < 24; row++) terminal.write(`\x1b[${row + 1};1HLine ${row}`)
      renderer.render(terminal, true)
      terminal.write('\x1b[5;24r\x1b[24;1H\r\nLine 24')
      renderer.render(terminal, false)
      const context = canvas.getContext('2d')!
      const reused = context.getImageData(0, 0, canvas.width, canvas.height).data
      renderer.render(terminal, true)
      const full = context.getImageData(0, 0, canvas.width, canvas.height).data
      for (let index = 0; index < full.length; index++) if (full[index] !== reused[index]) return true
      return false
    } finally {
      renderer.dispose()
      terminal.free()
    }
  })
  expect(different).toBe(false)
})
