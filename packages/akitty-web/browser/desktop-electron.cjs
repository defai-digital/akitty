// Main process of the disposable consumer. There is no preload, IPC bridge,
// shell or server. Only the trusted Desktop static asset handler is loaded.
const assert = require("node:assert/strict")
const { createHash } = require("node:crypto")
const { readFile } = require("node:fs/promises")
const { join } = require("node:path")
const { setTimeout: delay } = require("node:timers/promises")
const { app, BrowserWindow, Menu, protocol, session } = require("electron")
const host = require(process.env.AKITTY_DESKTOP_PROTOCOL)
const { asset, scenario, expected } = require("./package.json")
const origin = host.PACKAGED_RENDERER_ORIGIN
const errors = []
let documents = 0, engines = 0

app.disableHardwareAcceleration()
app.commandLine.appendSwitch("disable-background-networking")
app.commandLine.appendSwitch("disable-component-update")
app.setActivationPolicy("prohibited")
protocol.registerSchemesAsPrivileged(host.PACKAGED_RENDERER_PRIVILEGED_SCHEMES)

function registerHandler() {
  const directory = app.getAppPath()
  assert.ok(directory.endsWith("/app.asar"))
  const serve = host.createPackagedRendererProtocolHandler({
    webDistPath: join(directory, "web"), readFile,
    getApiOrigin: () => { throw new Error("Unexpected API access") },
    fetchImpl: async () => { throw new Error("Unexpected network access") },
  })
  protocol.handle(host.PACKAGED_RENDERER_SCHEME, async request => {
    try {
      const url = new URL(request.url)
      assert.ok(host.isPackagedRendererUrl(request.url))
      assert.ok(!host.isLoopbackApiPath(url.pathname))
      const response = await serve(request)
      if (url.pathname === "/" || url.pathname === "/index.html") {
        documents++
        const policy = response.headers.get("content-security-policy")
        assert.equal(policy, host.buildPackagedRendererCsp())
        assert.ok(policy.includes("'wasm-unsafe-eval'") && !policy.includes("'unsafe-eval'"))
      }
      if (url.pathname.endsWith(".wasm")) {
        engines++
        assert.equal(url.pathname, "/" + asset)
        assert.equal(response.status, scenario === "missing" ? 404 : 200)
        if (response.ok) {
          assert.equal(response.headers.get("content-type"), "application/wasm")
          const bytes = Buffer.from(await response.clone().arrayBuffer())
          assert.equal(createHash("sha256").update(bytes).digest("hex"), expected)
        }
      } else {
        assert.ok(response.ok)
      }
      return response
    } catch (error) {
      errors.push(error.message)
      return new Response("Invalid test asset", { status: 500 })
    }
  })
}

async function check() {
  Menu.setApplicationMenu(null)
  const local = session.defaultSession
  local.setPermissionRequestHandler((_contents, _permission, callback) => callback(false))
  local.setPermissionCheckHandler(() => false)
  local.webRequest.onBeforeRequest((request, done) => {
    const cancel = !host.isPackagedRendererUrl(request.url)
    if (cancel) errors.push("Unexpected request outside the temporary app")
    done({ cancel })
  })
  registerHandler()
  const window = new BrowserWindow({
    show: false, width: 900, height: 540,
    webPreferences: { sandbox: true, contextIsolation: true, nodeIntegration: false,
      webSecurity: true, backgroundThrottling: false, devTools: false },
  })
  const page = window.webContents
  page.setWindowOpenHandler(() => ({ action: "deny" }))
  page.on("will-navigate", event => { event.preventDefault(); errors.push("Unexpected navigation") })
  page.on("render-process-gone", () => errors.push("Unexpected renderer termination"))
  const evaluate = code => page.executeJavaScript(code)
  async function until(code, expectedValue) {
    const deadline = Date.now() + 5000
    do {
      assert.deepEqual(errors, [])
      const value = await evaluate(code)
      if (value === expectedValue) return
      if (Date.now() >= deadline) {
        console.error("Layout at timeout", await evaluate("({ grid: viewportTest.dimensions(), " +
          "host: document.querySelector('#size').textContent, width: document.getElementById('root').clientWidth })"))
        assert.equal(value, expectedValue, code)
      }
      await delay(25)
    } while (true)
  }
  const screen = "window.viewportTest.text()"
  const keys = "document.querySelector('#keys').textContent"
  const columns = "parseInt(document.querySelector('#size').textContent, 10)"
  const contents = "document.querySelector('#root canvas, #root textarea') === null"
  const errorText = "document.querySelector('#error').textContent"
  const type = (keyCode, modifiers = []) => {
    for (const type of ["keyDown", "keyUp"]) page.sendInputEvent({ type, keyCode, modifiers })
  }
  const hello = "AkiTTY 你好 世界"
  await window.loadURL(origin + "/index.html")
  assert.equal(await evaluate("typeof process === 'undefined' && typeof require === 'undefined'"), true)
  if (scenario !== "ready") {
    await until(errorText, scenario === "missing" ? "AkiTTY VT WASM load failed (404)" : "Unsupported AkiTTY VT WASM ABI")
    await until(contents, true)
    assert.equal(await evaluate(keys), "")
    await evaluate("window.viewportTest.unmount()")
  } else {
    await until(screen, hello)
    await until("document.activeElement === document.querySelector('#root textarea')", true)
    await until("Number.isInteger(" + columns + ") && " + columns + " > 0", true)
    const initial = await evaluate(columns)
    // Check drawn foreground pixels, independently of the buffer accessor.
    await until("(" + function painted() {
      const canvas = document.querySelector("#root canvas")
      if (!canvas?.width || !canvas.height) return false
      const context = canvas.getContext("2d")
      if (!context) return false
      const data = context.getImageData(0, 0, canvas.width, Math.min(canvas.height, 50)).data
      const columns = parseInt(window.viewportTest.dimensions(), 10)
      const paintedCells = new Set()
      for (let i = 0; i < data.length; i += 4) {
        if (data[i] > 100 && data[i + 3] > 0) paintedCells.add(Math.floor((i / 4 % canvas.width) * columns / canvas.width))
      }
      return paintedCells.size >= 6
    }.toString() + ")()", true)
    type("Q")
    type("Up")
    type("C", ["control"])
    await until(keys, "q\x1b[A\x03")
    await delay(200)
    await evaluate("window.viewportTest.narrowTwice()")
    await until("document.getElementById('root').clientWidth === 512 && parseInt(viewportTest.dimensions(), 10) < " + initial * .75, true)
    await until("viewportTest.dimensions() === document.querySelector('#size').textContent", true)
    await evaluate("window.viewportTest.append()")
    await until(screen, hello + "\n\nsecond line")
    await evaluate("window.viewportTest.alternate()")
    await until(screen, "alternate")
    await until("viewportTest.buffer()", "alternate")
    await until("viewportTest.text(true)", hello + "\n\nsecond line")
    await evaluate("window.viewportTest.resume()")
    await until(screen, hello + "\n\nsecond line\n\nrestored ✓")
    await until("viewportTest.buffer()", "normal")
    await evaluate("window.viewportTest.replace()")
    await until(screen, "other pane")
    await until("viewportTest.dimensions() === document.querySelector('#size').textContent", true)
    await until("document.activeElement === document.querySelector('#root textarea')", true)
    type("Z")
    await until(keys, "q\x1b[A\x03z")
    await evaluate("window.viewportTest.unmount()")
    await until(contents, true)
    const sent = await evaluate("viewportTest.trustedKeys()")
    type("X")
    await until("viewportTest.trustedKeys()", sent + 1)
    assert.equal(await evaluate(keys), "q\x1b[A\x03z")
    assert.equal(await evaluate(errorText), "")
  }
  assert.equal(documents, 1)
  assert.equal(engines, 1)
  assert.deepEqual(await evaluate("viewportTest.errors()"), [])
  assert.deepEqual(errors, [])
  const { electron, chrome } = process.versions
  process.stdout.write(JSON.stringify({ result: "pass", scenario, electron, chrome }) + "\n", () => app.exit(0))
}

app.whenReady().then(check).catch(error => {
  console.error("Electron viewport check failed", scenario, error, errors)
  app.exit(1)
})
