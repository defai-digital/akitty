// Opt-in Mac consumer test. The only Electron and Vite dependencies used
// here belong to the explicitly selected local Desktop checkout.
import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import { createHash } from "node:crypto"
import { cpSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs"
import { createRequire } from "node:module"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { fileURLToPath, pathToFileURL } from "node:url"
import { desktopConsumer } from "../browser/desktop-consumer.mjs"

const checkout = process.env.AKITTY_DESKTOP_CHECKOUT
if (!checkout || process.argv.length !== 2 || process.platform !== "darwin") {
  throw new Error("Set AKITTY_DESKTOP_CHECKOUT to a trusted local Desktop checkout on macOS.")
}
const root = fileURLToPath(new URL("../../../", import.meta.url))
const desktop = realpathSync(checkout)
const packages = join(desktop, "desktop/packages")
const load = path => JSON.parse(readFileSync(path, "utf8"))
const digest = data => createHash("sha256").update(data).digest("hex")
const git = (cwd, ...args) => execFileSync("git", ["--no-optional-locks", "--no-replace-objects", ...args],
  { cwd, encoding: "utf8", timeout: 15_000 }).trim()
const revision = cwd => git(cwd, "rev-parse", "HEAD")
const source = (...args) => execFileSync("python3", ["-IB", join(root, "scripts/web-source.py"), ...args],
  { cwd: root, encoding: "utf8", timeout: 45_000 })
const host = revision(desktop)
const modified = (cwd, ...paths) =>
  git(cwd, "status", "--porcelain", "--untracked-files=all", "--", ...paths) !== ""
const handler = join(packages, "electron/src/desktop-renderer-protocol.js")
// Desktop loads the files on disk, while the candidate always comes from
// the AkiTTY commit. Distinguish a local host fix from a clean checkout.
const inputs = () => ({
  desktop_commit: host,
  desktop_sources_modified: modified(desktop, "desktop", "package.json", "pnpm-lock.yaml"),
  viewport_sha256: digest(readFileSync(join(packages, "ui/src/components/terminal/TerminalViewport.tsx"))),
  static_protocol_sha256: digest(readFileSync(handler)),
  web_worktree_modified: modified(root, "packages/akitty-web"),
})
const before = inputs()
const candidate = revision(root)
const { version } = JSON.parse(git(root, "show", candidate + ":packages/akitty-web/package.json"))
const pinned = join(packages, "akitty-web")
const pin = load(join(pinned, "SOURCE.json"))
assert.match(pin.releaseTag, /^v\d+\.\d+\.\d+$/)
source("verify-desktop", pin.commit, pin.version, pinned, "--release-tag", pin.releaseTag)

const runtime = createRequire(join(packages, "electron/package.json"))
const web = createRequire(join(packages, "web/package.json"))
const asar = runtime("@electron/asar")
const electron = runtime("electron")
const vite = await import(pathToFileURL(web.resolve("vite")).href)
const fixtures = fileURLToPath(new URL("../browser/", import.meta.url))
const scenarios = ["ready", "missing", "wrong-abi"]
const emptyModule = Buffer.from([0, 97, 115, 109, 1, 0, 0, 0])

async function check(directory, variant, dependency) {
  const bundle = join(directory, variant)
  const manifest = load(join(dependency, "SOURCE.json"))
  const expected = manifest.files["akitty-vt.wasm"]
  // The export intentionally omits Desktop's host-owned package.json.
  const packageVersion = manifest.version
  assert.equal(packageVersion, variant === "pinned" ? pin.version : version)
  const built = await vite.build(desktopConsumer(bundle, packages, dependency))
  const wasm = built.output.filter(file => file.type === "asset" && file.fileName.endsWith(".wasm"))
  assert.equal(wasm.length, 1)
  const asset = wasm[0].fileName
  assert.match(asset, /^assets\/[A-Za-z0-9_-]+\.wasm$/)
  assert.equal(digest(wasm[0].source), expected)
  const reports = []
  for (const scenario of scenarios) {
    const test = join(directory, variant + "-" + scenario)
    const app = join(test, "app")
    const archive = join(test, "app.asar")
    const profile = join(test, "profile")
    mkdirSync(profile, { recursive: true })
    cpSync(join(bundle, "dist"), join(app, "web"), {
      recursive: true, filter: path => scenario !== "missing" || !path.endsWith(".wasm"),
    })
    if (scenario === "wrong-abi") writeFileSync(join(app, "web", asset), emptyModule)
    cpSync(join(fixtures, "desktop-electron.cjs"), join(app, "main.cjs"))
    writeFileSync(join(app, "package.json"), JSON.stringify({
      name: "akitty-viewport-check", version: "1.0.0", private: true, main: "main.cjs",
      scenario, asset, expected: scenario === "wrong-abi" ? digest(emptyModule) : expected,
    }))
    await asar.createPackage(app, archive)
    const contents = asar.listPackage(archive)
    assert.equal(contents.includes("/web/" + asset), scenario !== "missing")
    assert.ok(!contents.some(name => name.endsWith(".node")))
    // Delete the loose renderer so the run can only succeed using the archive.
    rmSync(app, { recursive: true })
    const output = execFileSync(electron, [archive, "--user-data-dir=" + profile], {
      cwd: test, timeout: 45_000, killSignal: "SIGKILL", encoding: "utf8", stdio: ["ignore", "pipe", "inherit"],
      env: { HOME: test, TMPDIR: test + "/", PATH: "/usr/bin:/bin", LANG: "en_US.UTF-8",
        AKITTY_DESKTOP_PROTOCOL: handler },
    })
    const result = JSON.parse(output)
    assert.equal(result.result, "pass")
    assert.equal(result.scenario, scenario)
    assert.equal(result.electron, runtime("electron/package.json").version)
    reports.push(result)
    process.stderr.write(variant + " " + packageVersion + " " + scenario + " passed\n")
  }
  return { version: packageVersion, commit: manifest.commit,
    source_manifest_sha256: digest(readFileSync(join(dependency, "SOURCE.json"))),
    wasm_sha256: expected, reports }
}

// macOS aliases /var to /private/var. Use the resolved root for both Vite
// and Rollup so the HTML entry stays inside the renderer build.
const directory = mkdtempSync(join(realpathSync(tmpdir()), "akitty-asar-"))
try {
  const staged = resolve(directory, "source")
  source("export", candidate, version, staged)
  source("verify", candidate, version, staged)
  const result = {
    schema: 1, ...before, vite: vite.version, asar: runtime("@electron/asar/package.json").version,
  }
  const failures = []
  for (const [variant, dependency] of Object.entries({ pinned, candidate: staged })) {
    try {
      result[variant] = await check(directory, variant, dependency)
    } catch (error) {
      failures.push(variant)
      console.error(variant + " failed", error.message)
    }
  }
  assert.equal(revision(root), candidate)
  assert.equal(revision(desktop), host)
  assert.deepEqual(inputs(), before, "Consumer sources changed during the test")
  source("verify-desktop", pin.commit, pin.version, pinned, "--release-tag", pin.releaseTag)
  assert.deepEqual(failures, [])
  console.log(JSON.stringify(result, null, 2))
} finally {
  rmSync(directory, { recursive: true, force: true })
}
