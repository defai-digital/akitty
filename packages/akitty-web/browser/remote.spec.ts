import type { ClientMessage } from "../remote/protocol"
import { expect, test, type Page } from "@playwright/test"
import { createCipheriv, createDecipheriv, hkdfSync, randomBytes } from "node:crypto"
import { readFileSync } from "node:fs"

const secret = Buffer.from(Array.from({ length: 32 }, (_, i) => i))
const fragment = secret.toString("base64url")
const derive = (salt: Buffer, purpose: string) =>
  Buffer.from(hkdfSync("sha256", secret, salt, "akitty-remote v1 " + purpose, 32))

function iv(counter: bigint) {
  const bytes = Buffer.alloc(12)
  bytes.writeBigUInt64BE(counter, 4)
  return bytes
}

async function phone(page: Page, receive: (message: ClientMessage, send: (text: string) => void) => void) {
  const template = new URL("../../../macos/Sources/AkittyKit/Resources/remote/index.html", import.meta.url)
  const body = readFileSync(template, "utf8").replace('src="/remote.js" defer', 'type="module" src="/remote/main.ts"')
  await page.route("**/phone", route => route.fulfill({ contentType: "text/html", body }))
  await page.route("**/pair", route => {
    expect(route.request().postDataJSON()).toEqual({ token: derive(Buffer.alloc(0), "pair").toString("base64url") })
    return route.fulfill({ json: { ticket: "t".repeat(43), code: "123456" } })
  })
  await page.routeWebSocket("**/ws", ws => {
    let phoneKey: Buffer | undefined
    let macKey: Buffer
    let incoming = 0n
    let outgoing = 0n
    const send = (text: string) => {
      const cipher = createCipheriv("aes-256-gcm", macKey, iv(outgoing++))
      ws.send(Buffer.concat([cipher.update(text), cipher.final(), cipher.getAuthTag()]))
    }
    ws.onMessage(raw => {
      if (typeof raw === "string") {
        expect(phoneKey).toBeUndefined()
        const key = JSON.parse(raw)
        expect(key).toEqual({ t: "key", v: 1, nonce: expect.stringMatching(/^[A-Za-z0-9_-]{43}$/) })
        expect(raw).not.toContain(fragment)
        const nonce = randomBytes(32)
        const salt = Buffer.concat([Buffer.from(key.nonce, "base64url"), nonce])
        phoneKey = derive(salt, "phone-to-mac")
        macKey = derive(salt, "mac-to-phone")
        ws.send(JSON.stringify({ t: "key", v: 1, nonce: nonce.toString("base64url") }))
        return
      }
      if (!phoneKey) throw new Error("ciphertext before key")
      const decipher = createDecipheriv("aes-256-gcm", phoneKey, iv(incoming++))
      decipher.setAuthTag(raw.subarray(-16))
      const text = Buffer.concat([decipher.update(raw.subarray(0, -16)), decipher.final()]).toString()
      const message = JSON.parse(text)
      if (incoming === 1n) expect(message).toEqual({ t: "hello", ticket: "t".repeat(43), v: 2 })
      receive(message, send)
    })
  })
  await page.goto("/phone#" + fragment)
  await expect(page).toHaveURL(/\/phone$/)
}

test.use({ viewport: { width: 390, height: 844 }, hasTouch: true })

test("a shared pane cancels unfinished input on switch and repeats a held arrow until release", async ({ page, browserName }) => {
  // Keep the native page layout and browser click sequence. Only the Mac is simulated.
  const items = ["1", "2"].map(id => ({ id, title: "shell " + id, agent: false, exited: false }))
  const inputs: unknown[] = []
  let send: (text: string) => void
  let seq = 0
  const show = (pane: string) => {
    send(JSON.stringify({ t: "panes", active: pane, items }))
    send(JSON.stringify({
      t: "screen", pane, seq: ++seq, base: 0, cols: 24, rows: 48, title: "shell " + pane,
      cursor: { row: 1, col: 2, visible: true }, fg: 0xcccccc, bg: 0x101010, cursorColor: 0xffffff,
      agent: false, exited: false, lines: [], cells: [[0, 0, pane, 0xffffff, 0, 0]],
    }))
  }
  await phone(page, (message, write) => {
    send = write
    if (message.t === "hello") show("1")
    if (message.t === "input") inputs.push(message)
  })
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
  const items = ["1", "2", "3", "4", "5"].map(id => ({ id, title: "shell " + id, agent: false, exited: false }))
  const inputs: unknown[] = []
  let seq = 0
  const screen = (pane: string) => ({
    t: "screen", pane, seq: ++seq, base: 0, cols: pane === "2" ? 300 : 80, rows: 24, title: "shell " + pane,
    cursor: { row: 23, col: 2, visible: true }, fg: 0xcccccc, bg: 0x101010, cursorColor: 0xffffff,
    agent: false, exited: false, lines: [],
    cells: Array.from("$ job " + pane + " · " + seq, (ch, i) => [0, i, ch, 0x99eebb, 0x101010, 0]),
  })
  await phone(page, (message, send) => {
    if (message.t === "hello" || message.t === "select") {
      const active = message.t === "select" ? message.pane : "1"
      send(JSON.stringify({ t: "panes", active, items, previews: true }))
      send(JSON.stringify(screen(active)))
    }
    if (message.t === "preview") {
      send(JSON.stringify({ ...message, status: "ready", screen: screen(message.pane) }))
    }
    if (message.t === "input") inputs.push(message)
  })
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
  const plain = "$ " + "abcdefghij".repeat(15) + " end"
  const tableRow = "│" + "x".repeat(158) + "│"
  const cells = [
    ...Array.from(plain, (ch, col) => [0, col, ch, 0xcccccc, 0x101010, 0]),
    ...Array.from("├" + "─".repeat(158) + "┤", (ch, col) => [2, col, ch, 0xcccccc, 0x101010, 0]),
    ...Array.from(tableRow, (ch, col) => [3, col, ch, 0xcccccc, 0x101010, 0]),
    ...Array.from("└" + "─".repeat(158) + "┘", (ch, col) => [4, col, ch, 0xcccccc, 0x101010, 0]),
  ]
  await phone(page, (message, send) => {
    if (message.t !== "hello") return
    send(JSON.stringify({ t: "panes", active: "1", items: [{ id: "1", title: "shell", agent: false, exited: false }] }))
    send(JSON.stringify({
      t: "screen", pane: "1", seq: 1, base: 0, cols: 160, rows: 24, title: "shell",
      cursor: { row: 5, col: 0, visible: true }, fg: 0xcccccc, bg: 0x101010, cursorColor: 0xffffff,
      agent: false, exited: false, lines: [], cells,
    }))
  })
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
