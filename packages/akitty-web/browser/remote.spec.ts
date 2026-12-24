import { expect, test, type WebSocketRoute } from "@playwright/test"
import { readFileSync } from "node:fs"

test.use({ viewport: { width: 390, height: 844 }, hasTouch: true })

test("a shared pane cancels unfinished input on switch and repeats a held arrow until release", async ({ page, browserName }) => {
  // Keep the native page layout and browser click sequence. Only the Mac is simulated.
  const template = new URL("../../../macos/Sources/AkittyKit/Resources/remote/index.html", import.meta.url)
  const body = readFileSync(template, "utf8").replace('src="/remote.js" defer', 'type="module" src="/remote/main.ts"')
  await page.route("**/phone", route => route.fulfill({ contentType: "text/html", body }))
  await page.route("**/pair", route => route.fulfill({ json: { ticket: "t".repeat(43), code: "123456" } }))
  const items = ["1", "2"].map(id => ({ id, title: "shell " + id, agent: false, exited: false }))
  const inputs: unknown[] = []
  let socket: WebSocketRoute
  let seq = 0
  const show = (pane: string) => {
    socket.send(JSON.stringify({ t: "panes", active: pane, items }))
    socket.send(JSON.stringify({
      t: "screen", pane, seq: ++seq, base: 0, cols: 24, rows: 48, title: "shell " + pane,
      cursor: { row: 1, col: 2, visible: true }, fg: 0xcccccc, bg: 0x101010, cursorColor: 0xffffff,
      agent: false, exited: false, lines: [], cells: [[0, 0, pane, 0xffffff, 0, 0]],
    }))
  }
  await page.routeWebSocket("**/ws", ws => {
    socket = ws
    ws.onMessage(raw => {
      const message = JSON.parse(String(raw))
      if (message.t === "hello") show("1")
      if (message.t === "input") inputs.push(message)
    })
  })
  await page.goto("/phone#" + "a".repeat(43))
  const title = page.locator(".remote-title")
  await expect(title).toContainText("shell 1")

  const interrupt = page.locator('.remote-keybar [data-key="ctrl-c"]')
  await interrupt.scrollIntoViewIfNeeded()
  const box = (await interrupt.boundingBox())!
  await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2)
  await page.mouse.down()
  show("2")
  await expect(title).toContainText("shell 2")
  await page.mouse.up()
  await interrupt.tap()
  await expect.poll(() => inputs.slice()).toEqual([{ t: "input", pane: "2", data: "\x03" }])

  const input = page.locator(".remote-input")
  await input.evaluate((el: HTMLTextAreaElement) => {
    el.dispatchEvent(new CompositionEvent("compositionstart"))
    el.value = "にほ"
  })
  show("1")
  await expect(title).toContainText("shell 1")
  await expect(input).toHaveValue("")
  await input.evaluate(el => {
    el.dispatchEvent(new InputEvent("beforeinput", { inputType: "deleteContentBackward", isComposing: true }))
    el.dispatchEvent(new CompositionEvent("compositionend", { data: "日本" }))
    el.dispatchEvent(new CompositionEvent("compositionstart"))
    el.dispatchEvent(new CompositionEvent("compositionend", { data: "中文" }))
  })
  await expect.poll(() => inputs.slice(1)).toEqual([{ t: "input", pane: "1", data: "中文" }])

  const up = page.locator('.remote-keybar [data-key="up"]')
  const arrow = { t: "input", pane: "1", data: "\x1b[A" }
  await up.tap()
  await expect.poll(() => inputs.slice(2)).toEqual([arrow])
  await expect(input).toBeFocused()
  await up.click()
  await expect.poll(() => inputs.slice(2)).toEqual([arrow, arrow])
  await expect(input).toBeFocused()
  await up.focus()
  await up.hover()
  await page.mouse.down()
  try {
    await expect.poll(() => inputs.length).toBeGreaterThanOrEqual(6)
  } finally {
    await page.mouse.up()
  }
  await expect(input).toBeFocused()
  if (browserName === "chromium") {
    // Playwright's touchscreen exposes tap only. Hold an emulated touch across the repeat delay.
    await up.focus()
    const session = await page.context().newCDPSession(page)
    const rect = (await up.boundingBox())!
    const start = inputs.length
    await session.send("Input.dispatchTouchEvent", {
      type: "touchStart", touchPoints: [{ x: rect.x + rect.width / 2, y: rect.y + rect.height / 2 }],
    })
    try {
      await expect.poll(() => inputs.length).toBeGreaterThanOrEqual(start + 2)
    } finally {
      await session.send("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] })
      await session.detach()
    }
    await expect(input).toBeFocused()
  }
  for (const message of inputs.slice(2)) expect(message).toEqual(arrow)
})

test("Split and Grid show independent screens and only the focused pane accepts input", async ({ page }) => {
  const template = new URL("../../../macos/Sources/AkittyKit/Resources/remote/index.html", import.meta.url)
  const body = readFileSync(template, "utf8").replace('src="/remote.js" defer', 'type="module" src="/remote/main.ts"')
  await page.route("**/phone", route => route.fulfill({ contentType: "text/html", body }))
  await page.route("**/pair", route => route.fulfill({ json: { ticket: "t".repeat(43), code: "123456" } }))
  const items = ["1", "2", "3", "4", "5"].map(id => ({ id, title: "shell " + id, agent: false, exited: false }))
  const inputs: unknown[] = []
  let seq = 0
  const screen = (pane: string) => ({
    t: "screen", pane, seq: ++seq, base: 0, cols: pane === "2" ? 300 : 80, rows: 24, title: "shell " + pane,
    cursor: { row: 23, col: 2, visible: true }, fg: 0xcccccc, bg: 0x101010, cursorColor: 0xffffff,
    agent: false, exited: false, lines: [],
    cells: Array.from("$ job " + pane + " · " + seq, (ch, i) => [0, i, ch, 0x99eebb, 0x101010, 0]),
  })
  await page.routeWebSocket("**/ws", ws => {
    ws.onMessage(raw => {
      const message = JSON.parse(String(raw))
      if (message.t === "hello" || message.t === "select") {
        const active = message.pane || "1"
        ws.send(JSON.stringify({ t: "panes", active, items, previews: true }))
        ws.send(JSON.stringify(screen(active)))
      }
      if (message.t === "preview") {
        ws.send(JSON.stringify({ ...message, status: "ready", screen: screen(message.pane) }))
      }
      if (message.t === "input") inputs.push(message)
    })
  })
  await page.goto("/phone#" + "a".repeat(43))
  const title = page.locator(".remote-title")
  const focus = page.locator(".remote-focused")
  const preview = page.locator(".remote-preview")
  const choose = async (mode: string) => {
    await title.tap()
    await page.locator(`.remote-layout-picker [data-layout="${mode}"]`).tap()
  }
  await expect(title).toContainText("shell 1")
  const view = page.locator('[data-action="view"]')
  await expect(view).toBeVisible()
  await choose("Split")
  await expect(view).toBeHidden()
  await expect(preview.locator("canvas")).toBeVisible()
  expect((await preview.boundingBox())!.y).toBeGreaterThan((await focus.boundingBox())!.y)
  const pixels = () => preview.locator("canvas").evaluate((el: HTMLCanvasElement) => el.toDataURL())
  const initial = await pixels()
  await expect.poll(pixels).not.toBe(initial)
  await page.setViewportSize({ width: 844, height: 390 })
  await expect.poll(async () => (await preview.boundingBox())!.x).toBeGreaterThan(390)
  await choose("Grid")
  await expect(view).toBeHidden()
  await expect(preview.locator("canvas:visible")).toHaveCount(3)
  await expect.poll(() => page.locator(".remote-stage").evaluate(el => el.scrollTop)).toBeGreaterThan(0)
  await page.setViewportSize({ width: 390, height: 844 })
  const images = await page.locator("canvas").evaluateAll(els => els.map(el => (el as HTMLCanvasElement).toDataURL()))
  expect(new Set(images).size).toBe(4)
  await page.locator('.remote-preview[data-pane="3"]').tap()
  await expect(title).toContainText("shell 3")
  const interrupt = page.locator('.remote-keybar [data-key="ctrl-c"]')
  await interrupt.tap()
  await expect.poll(() => inputs.slice()).toEqual([{ t: "input", pane: "3", data: "\x03" }])
  await title.tap()
  await page.locator('.remote-panes [data-pane="5"]').tap()
  await expect(title).toContainText("shell 5")
  await expect(page.locator('.remote-preview[data-pane="1"]')).toHaveCount(0)
  await expect(preview).toHaveCount(3)
  const box = (await page.locator('.remote-preview[data-pane="2"]').boundingBox())!
  for (let i = 0; i < 2; i++) await page.touchscreen.tap(box.x + 50, box.y + 60)
  await expect(title).toContainText("shell 2")
  await expect(preview).toHaveCount(0)
  await expect(view).toBeVisible()
  // Even the smallest font is wider than the phone for this pane.
  const stage = page.locator(".remote-stage")
  await expect.poll(() => stage.evaluate(el => el.scrollWidth - el.clientWidth)).toBe(0)
})

test("a 390x844 phone reflows a 160-column screen as 14 px text and scrolls a wide table in its block", async ({ page }) => {
  const template = new URL("../../../macos/Sources/AkittyKit/Resources/remote/index.html", import.meta.url)
  const body = readFileSync(template, "utf8").replace('src="/remote.js" defer', 'type="module" src="/remote/main.ts"')
  await page.route("**/phone", route => route.fulfill({ contentType: "text/html", body }))
  await page.route("**/pair", route => route.fulfill({ json: { ticket: "t".repeat(43), code: "123456" } }))
  const plain = "$ " + "abcdefghij".repeat(15) + " end"
  const tableRow = "│" + "x".repeat(158) + "│"
  const cells = [
    ...Array.from(plain, (ch, col) => [0, col, ch, 0xcccccc, 0x101010, 0]),
    ...Array.from("├" + "─".repeat(158) + "┤", (ch, col) => [2, col, ch, 0xcccccc, 0x101010, 0]),
    ...Array.from(tableRow, (ch, col) => [3, col, ch, 0xcccccc, 0x101010, 0]),
    ...Array.from("└" + "─".repeat(158) + "┘", (ch, col) => [4, col, ch, 0xcccccc, 0x101010, 0]),
  ]
  await page.routeWebSocket("**/ws", ws => {
    ws.onMessage(raw => {
      const message = JSON.parse(String(raw))
      if (message.t !== "hello") return
      ws.send(JSON.stringify({ t: "panes", active: "1", items: [{ id: "1", title: "shell", agent: false, exited: false }] }))
      ws.send(JSON.stringify({
        t: "screen", pane: "1", seq: 1, base: 0, cols: 160, rows: 24, title: "shell",
        cursor: { row: 5, col: 0, visible: true }, fg: 0xcccccc, bg: 0x101010, cursorColor: 0xffffff,
        agent: false, exited: false, lines: [], cells,
      }))
    })
  })
  await page.goto("/phone#" + "a".repeat(43))
  const stage = page.locator(".remote-stage")
  const reader = page.locator(".remote-reader")
  await expect(stage).toHaveAttribute("data-view", "Text")
  await expect(reader).toBeVisible()
  await expect(page.locator(".remote-canvas")).toBeHidden()
  await expect(reader).toContainText("abcdefghij")
  await expect.poll(() => reader.evaluate(el => getComputedStyle(el).fontSize)).toBe("14px")
  await expect.poll(() => page.locator(".remote-reader-line").first().evaluate(el => getComputedStyle(el).fontSize)).toBe("14px")
  await expect.poll(() => stage.evaluate(el => el.scrollWidth <= el.clientWidth)).toBe(true)
  const block = page.locator(".remote-reader-block")
  await expect(block).toHaveCount(1)
  await expect.poll(() => block.evaluate(el => el.scrollWidth > el.clientWidth)).toBe(true)
})
