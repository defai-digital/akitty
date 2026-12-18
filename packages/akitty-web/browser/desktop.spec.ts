import { expect, test } from "@playwright/test"
import { execFileSync } from "node:child_process"
import { createHash } from "node:crypto"
import { mkdtempSync, readFileSync, rmSync } from "node:fs"
import { createRequire } from "node:module"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { fileURLToPath } from "node:url"
import { build, preview } from "vite"
import { desktopConsumer } from "./desktop-consumer.mjs"

declare global {
  interface Window {
    viewportTest: {
      text(normal?: boolean): string, buffer(): string, dimensions(): string, append(): void,
      errors(): string[], trustedKeys(): number,
      alternate(): void, resume(): void, replace(): void, unmount(): void,
    }
  }
}

// Only import host code when explicitly given a trusted, installed Desktop checkout.
const checkout = process.env.AKITTY_DESKTOP_CHECKOUT
const root = fileURLToPath(new URL("../", import.meta.url))
test.describe("Desktop integration", () => {
  test.skip(!checkout, "Set AKITTY_DESKTOP_CHECKOUT to a trusted local Desktop repository")
  for (const variant of ["pinned", "candidate"]) {
    test("Desktop TerminalViewport with the " + variant + " Web sources", async ({ page, browserName }) => {
      test.setTimeout(90_000)
      const packages = resolve(checkout!, "desktop/packages")
      const web = variant === "pinned" ? join(packages, "akitty-web") : root
      if (browserName === "chromium") {
        // Vite strips types. Also compile with the host's TypeScript version
        // and DOM declarations, which can differ from this package's compiler.
        const compiler = createRequire(join(packages, "akitty-web/package.json")).resolve("typescript/bin/tsc")
        execFileSync(process.execPath, [compiler, "--project", web, "--noEmit", "--incremental", "false"],
          { cwd: web, timeout: 30_000, stdio: "inherit" })
      }
      const wasm = JSON.parse(readFileSync(join(web, "wasm-provenance.json"), "utf8")).sha256
      if (variant === "pinned") {
        expect(wasm).toBe(JSON.parse(readFileSync(join(web, "SOURCE.json"), "utf8")).files["akitty-vt.wasm"])
      }
      const directory = mkdtempSync(join(tmpdir(), "akitty-desktop-consumer-"))
      try {
        const config = desktopConsumer(directory, packages, web)
        await build(config)
        const server = await preview({ ...config, preview: { host: "127.0.0.1", port: 0 } })
        try {
          const address = server.httpServer.address()
          if (!address || typeof address === "string") throw new Error("Missing preview address")
          const origin = "http://127.0.0.1:" + address.port
          const errors: string[] = []
          page.on("pageerror", error => errors.push(error.message))
          await page.route("**/*", route =>
            new URL(route.request().url()).origin === origin ? route.continue() : route.abort())
          const [response] = await Promise.all([
            page.waitForResponse(r => new URL(r.url()).pathname.endsWith(".wasm"), { timeout: 10_000 }),
            page.goto(origin),
          ])
          expect(response.status()).toBe(200)
          expect(createHash("sha256").update(await response.body()).digest("hex")).toBe(wasm)
          const screen = () => page.evaluate(() => window.viewportTest.text())
          await expect.poll(screen).toBe("AkiTTY 你好 世界")
          await expect(page.locator("#root canvas").first()).toBeVisible()
          await expect(page.locator("#root textarea")).toBeFocused()
          await page.keyboard.type("q")
          await expect(page.locator("#keys")).toHaveText("q")
          const size = page.locator("#size")
          await expect(size).toHaveText(/^[1-9]\d*×[1-9]\d*$/)
          const columns = async () => parseInt(await size.innerText(), 10)
          const initial = await columns()
          // The generic browser test covers a settled resize. The separate
          // Electron test also changes width again during a pending fit.
          await page.waitForTimeout(150)
          await page.locator("#root").evaluate(node => { node.style.width = "512px" })
          await expect.poll(columns).toBeLessThan(initial)
          await expect.poll(() => page.evaluate(() => window.viewportTest.dimensions() ===
            document.getElementById("size")!.textContent)).toBe(true)
          await page.evaluate(() => window.viewportTest.append())
          await expect.poll(screen).toBe("AkiTTY 你好 世界\n\nsecond line")
          await page.evaluate(() => window.viewportTest.alternate())
          await expect.poll(screen).toBe("alternate")
          expect(await page.evaluate(() => window.viewportTest.buffer())).toBe("alternate")
          expect(await page.evaluate(() => window.viewportTest.text(true))).toBe("AkiTTY 你好 世界\n\nsecond line")
          await page.evaluate(() => window.viewportTest.resume())
          await expect.poll(screen).toBe("AkiTTY 你好 世界\n\nsecond line\n\nrestored ✓")
          expect(await page.evaluate(() => window.viewportTest.buffer())).toBe("normal")
          await page.evaluate(() => window.viewportTest.replace())
          await expect.poll(screen).toBe("other pane")
          await expect(size).toHaveText(await page.evaluate(() => window.viewportTest.dimensions()))
          await expect(page.locator("#root textarea")).toBeFocused()
          await page.keyboard.type("z")
          await expect(page.locator("#keys")).toHaveText("qz")
          await page.evaluate(() => window.viewportTest.unmount())
          await expect(page.locator("#root canvas, #root textarea")).toHaveCount(0)
          const sent = await page.evaluate(() => window.viewportTest.trustedKeys())
          await page.keyboard.press("x")
          expect(await page.evaluate(() => window.viewportTest.trustedKeys())).toBe(sent + 1)
          await expect(page.locator("#error")).toHaveText("")
          await expect(page.locator("#keys")).toHaveText("qz")
          expect(await page.evaluate(() => window.viewportTest.errors())).toEqual([])
          expect(errors).toEqual([])
        } finally { await server.close() }
      } finally { rmSync(directory, { recursive: true, force: true }) }
    })
  }
})
