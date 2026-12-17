import { test, expect } from "@playwright/test"
import { execFileSync, spawnSync } from "node:child_process"
import { createHash } from "node:crypto"
import { mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs"
import { createServer } from "node:http"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { fileURLToPath } from "node:url"

const root = fileURLToPath(new URL("../", import.meta.url))
const sha256 = (bytes: Buffer) => createHash("sha256").update(bytes).digest("hex")

test("the private browser bundle works from a plain static subdirectory", async ({ page }) => {
  test.setTimeout(90_000)
  const scratch = mkdtempSync(join(tmpdir(), "akitty-browser-"))
  const bundle = join(scratch, "AkiTTY Web")
  const args = [join(root, "scripts/build-standalone.mjs"), bundle]
  const server = createServer()
  try {
    execFileSync(process.execPath, args, { cwd: scratch, timeout: 20_000 })
    const contents = (name: string) => readFileSync(join(bundle, name))
    const manifest = JSON.parse(contents("manifest.json").toString())
    const metadata = JSON.parse(readFileSync(join(root, "package.json"), "utf8"))
    expect(manifest).toMatchObject({ schema: 1, name: metadata.name, version: metadata.version,
      private: true, entry: "esm/akitty.mjs", engine: "akitty-vt.wasm" })
    const expected = ["ENGINE_LICENSES.txt", "LICENSE", "LICENSE-GHOSTTY", "PROVENANCE.md", "README.md",
      "akitty-vt.wasm", "esm/akitty.mjs", "example.mjs", "index.html", "wasm-provenance.json"]
    expect(Object.keys(manifest.sha256).sort()).toEqual(expected)
    expect(readdirSync(bundle).sort()).toEqual([...expected.filter(name => !name.includes("/")), "esm", "manifest.json"].sort())
    expect(readdirSync(join(bundle, "esm"))).toEqual(["akitty.mjs"])
    for (const name of expected) expect(sha256(contents(name)), name).toBe(manifest.sha256[name])
    const engineHash = JSON.parse(readFileSync(join(root, "wasm-provenance.json"), "utf8")).sha256
    expect(manifest.sha256[manifest.engine]).toBe(engineHash)
    const existing = spawnSync(process.execPath, args, { cwd: scratch, timeout: 20_000, encoding: "utf8" })
    expect(existing.status).not.toBe(0)
    expect(existing.stderr).toContain("EEXIST")
    const empty = spawnSync(process.execPath, [args[0], ""], { cwd: scratch, timeout: 5_000, encoding: "utf8" })
    expect(empty.status).not.toBe(0)
    expect(empty.stderr).toContain("Expected a new output directory")
    const second = join(scratch, "second")
    execFileSync(process.execPath, [args[0], second], { cwd: scratch, timeout: 20_000 })
    expect(readFileSync(join(second, "manifest.json"))).toEqual(contents("manifest.json"))
    await page.goto("/browser/")
    const sourceExports = await page.evaluate(async path => Object.keys(await import(path)).sort(), "/lib/index.ts")
    expect(manifest.exports).toEqual(sourceExports)

    // Serve literal bytes. No dev server, bundler transforms or CDN fallback.
    const types = new Map([
      ["index.html", "text/html; charset=utf-8"], ["example.mjs", "text/javascript"],
      ["esm/akitty.mjs", "text/javascript"], ["akitty-vt.wasm", "application/wasm"],
    ])
    const prefix = "/nested/preview/"
    server.on("request", (req, res) => {
      const path = req.url === prefix ? "index.html" : req.url?.startsWith(prefix) ? req.url.slice(prefix.length) : ""
      const type = types.get(path)
      if (!type) return res.writeHead(404).end()
      res.writeHead(200, { "Content-Type": type, "X-Content-Type-Options": "nosniff" }).end(contents(path))
    })
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject)
      server.listen(0, "127.0.0.1", resolve)
    })
    const address = server.address()
    if (!address || typeof address === "string") throw new Error("Missing static server address")
    const base = "http://127.0.0.1:" + address.port + prefix
    const requests = new Set<string>()
    page.on("request", request => requests.add(request.url()))
    const [response] = await Promise.all([
      page.waitForResponse(base + "akitty-vt.wasm", { timeout: 10_000 }),
      page.goto(base),
    ])
    expect(sha256(await response.body())).toBe(engineHash)
    await expect(page.locator("#status")).toContainText("ready")
    await expect(page.locator("#screen")).toHaveText("Hello 你好")
    await expect(page.locator("#terminal canvas")).toBeVisible()
    const exports = await page.evaluate(async path => Object.keys(await import(path)).sort(), base + manifest.entry)
    expect(exports).toEqual(manifest.exports)
    await page.evaluate(() => {
      window.dispatchEvent(new PageTransitionEvent("pagehide", { persisted: true }))
      window.dispatchEvent(new PageTransitionEvent("pageshow", { persisted: true }))
    })
    await page.keyboard.type("x")
    await expect(page.locator("#input")).toHaveText("78")
    await expect(page.locator("#screen")).toHaveText("Hello 你好")
    const size = await page.locator("#size").textContent()
    await page.setViewportSize({ width: 390, height: 700 })
    await expect(page.locator("#size")).not.toHaveText(size!)
    await expect(page.locator("#screen")).toHaveText("Hello 你好")
    expect(await page.evaluate(() => document.body.scrollWidth <= window.innerWidth)).toBe(true)
    expect([...requests].sort()).toEqual([base, base + manifest.engine, base + manifest.entry, base + "example.mjs"].sort())

    // Simulate final teardown while the engine is still in flight. Waiting on
    // the shared init promise lets the preview resume without a timing guess.
    await page.route(base + manifest.engine, async route => {
      await page.evaluate(() => window.dispatchEvent(new PageTransitionEvent("pagehide", { persisted: false })))
      await route.continue()
    })
    await page.goto(base + "index.html")
    await page.evaluate(async path => (await import(path)).init(), base + manifest.entry)
    await expect(page.locator("#terminal canvas")).toHaveCount(0)
    await expect(page.locator("#status")).not.toContainText("ready")
  } finally {
    server.closeAllConnections()
    server.close()
    rmSync(scratch, { recursive: true, force: true })
  }
})
