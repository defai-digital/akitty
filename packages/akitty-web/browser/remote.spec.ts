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
