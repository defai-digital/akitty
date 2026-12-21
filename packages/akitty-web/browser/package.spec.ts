import { expect, test } from "@playwright/test"
import { execFileSync } from "node:child_process"
import { createHash } from "node:crypto"
import { cpSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { fileURLToPath } from "node:url"
import { build, preview } from "vite"

const root = fileURLToPath(new URL("../", import.meta.url))

test("an offline package consumer can render with default and explicit WASM URLs", async ({ page }) => {
  test.setTimeout(90_000)
  const directory = mkdtempSync(join(tmpdir(), "akitty-web-consumer-"))
  try {
    const cli = process.env.npm_execpath
    if (!cli) throw new Error("Run this test with npm run test:browser")
    function npm(cwd: string, ...args: string[]) {
      return execFileSync(process.execPath, [cli!, ...args, "--offline", "--ignore-scripts", "--no-audit", "--no-fund"],
        { cwd, encoding: "utf8", timeout: 20_000 })
    }

    const [archive] = JSON.parse(npm(root, "pack", "--json", "--pack-destination", directory))
    const files = archive.files.map(({ path }: { path: string }) => path) as string[]
    expect(files).toEqual(expect.arrayContaining(["LICENSE", "LICENSE-GHOSTTY", "ENGINE_LICENSES.txt", "PROVENANCE.md",
      "lib/index.ts", "lib/renderer.ts", "types/index.d.ts", "akitty-vt.wasm", "wasm-provenance.json"]))
    expect(files.filter(path => /(^|\/)(test|browser|remote|playwright-report|test-results)\/|\.test\.ts$|test-helpers/.test(path))).toEqual([])
    cpSync(join(root, "test/consumer"), directory, { recursive: true })
    writeFileSync(join(directory, "package.json"), JSON.stringify({
      name: "isolated-web-host", private: true, type: "module",
      dependencies: { "@ax-code/akitty-web": "file:./" + archive.filename },
    }))
    npm(directory, "install", "--package-lock-only")
    npm(directory, "ci")
    const installed = join(directory, "node_modules/@ax-code/akitty-web")
    expect(JSON.parse(readFileSync(join(installed, "package.json"), "utf8")).private).toBe(true)
    const expected = JSON.parse(readFileSync(join(root, "wasm-provenance.json"), "utf8")).sha256
    expect(JSON.parse(readFileSync(join(installed, "wasm-provenance.json"), "utf8")).sha256).toBe(expected)
    execFileSync(process.execPath, [join(root, "node_modules/typescript/bin/tsc"), "--project", "."],
      { cwd: directory, stdio: "inherit", timeout: 20_000 })
    const config = { root: directory, configFile: false as const, base: "/embed/", logLevel: "error" as const }
    await build(config)
    const server = await preview({ ...config, preview: { host: "127.0.0.1", port: 0 } })
    try {
      const address = server.httpServer.address()
      if (!address || typeof address === "string") throw new Error("Missing consumer server address")
      for (const query of ["", "?explicit"]) {
        const [response] = await Promise.all([
          page.waitForResponse(r => new URL(r.url()).pathname.endsWith(".wasm"), { timeout: 10_000 }),
          page.goto("http://127.0.0.1:" + address.port + "/embed/" + query),
        ])
        expect(new URL(response.url()).search).toBe(query)
        expect(response.status(), query || "default").toBe(200)
        expect(createHash("sha256").update(await response.body()).digest("hex")).toBe(expected)
        await expect(page.locator("#screen")).toHaveText("Hello 你好")
        await expect(page.locator("#terminal canvas")).toBeVisible()
        await page.keyboard.type("x")
        await expect(page.locator("#input")).toHaveText("x")
      }
    } finally { await server.close() }
  } finally { rmSync(directory, { recursive: true, force: true }) }
})
