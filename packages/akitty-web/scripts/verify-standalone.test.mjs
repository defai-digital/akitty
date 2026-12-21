import assert from "node:assert/strict"
import { execFileSync, spawnSync } from "node:child_process"
import { createHash } from "node:crypto"
import {
  cpSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, truncateSync, writeFileSync,
} from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { after, test } from "node:test"
import { fileURLToPath } from "node:url"
import { MAX_FILE_BYTES, MAX_TOTAL_BYTES, verifyStandalone } from "./verify-standalone.mjs"

const script = name => fileURLToPath(new URL(name, import.meta.url))
const packageRoot = script("../")
const version = JSON.parse(readFileSync(join(packageRoot, "package.json"), "utf8")).version
const sha256 = bytes => createHash("sha256").update(bytes).digest("hex")
const scratch = mkdtempSync(join(tmpdir(), "akitty-standalone-"))
after(() => rmSync(scratch, { recursive: true, force: true }))
const build = (cwd, destination) => execFileSync(process.execPath, [script("build-standalone.mjs"), destination],
  { cwd, timeout: 30_000, encoding: "utf8" }).trim()
const reviewed = build(packageRoot, join(scratch, "reviewed"))
const manifest = readFileSync(join(reviewed, "manifest.json"))
const digest = sha256(manifest)
const cli = (...args) => spawnSync(process.execPath, [script("verify-standalone.mjs"), ...args],
  { cwd: scratch, timeout: 10_000, encoding: "utf8" })

function fixture() {
  const path = mkdtempSync(join(scratch, "copy-"))
  cpSync(reviewed, path, { recursive: true })
  const spec = JSON.parse(manifest)
  function save(name, content) {
    writeFileSync(join(path, name), content)
    spec.sha256[name] = sha256(content)
  }
  function repin() {
    const raw = JSON.stringify(spec)
    writeFileSync(join(path, "manifest.json"), raw)
    return verifyStandalone(path, version, sha256(raw))
  }
  return { path, spec, save, repin }
}

test("building from another directory preserves the manifest pin and caller-relative destination", () => {
  const destination = "standalone with spaces"
  const second = build(scratch, destination)
  assert.equal(realpathSync(second), join(realpathSync(scratch), destination))
  assert.equal(sha256(readFileSync(join(second, "manifest.json"))), digest)
  const code = readFileSync(join(second, "esm/akitty.mjs"), "utf8").replaceAll("\\", "/")
  for (const directory of [packageRoot, scratch]) {
    assert.ok(!code.includes(realpathSync(directory).replaceAll("\\", "/")), "module contains a local build path")
  }
  const result = cli(second, version, digest)
  assert.equal(result.status, 0, result.stderr)
  const report = JSON.parse(result.stdout)
  assert.equal(report.version, version)
  assert.equal(report.manifestSha256, digest)
  assert.equal(report.engineSha256, JSON.parse(manifest).sha256["akitty-vt.wasm"])
  assert.equal(report.totalBytes, Object.values(report.sizes).reduce((a, b) => a + b, manifest.length))
  assert.ok(report.totalBytes < MAX_TOTAL_BYTES)
})

test("both host pins are required and checked independently", () => {
  assert.notEqual(cli(reviewed, version).status, 0)
  assert.notEqual(cli(reviewed, version, digest, "extra").status, 0)
  assert.throws(() => verifyStandalone(reviewed, version + ".0", digest), /Usage/)
  assert.throws(() => verifyStandalone(reviewed, version, "0".repeat(64)), /Manifest SHA-256/)
  assert.throws(() => verifyStandalone(reviewed, "999.0.0", digest), /version/)
})

test("hash every payload without executing it", () => {
  const { path, save, repin } = fixture()
  save("esm/akitty.mjs", 'throw new Error("not imported")')
  save("example.mjs", 'throw new Error("not run")')
  assert.equal(repin().version, version)
  for (const name of Object.keys(JSON.parse(manifest).sha256)) {
    const file = join(path, name)
    const original = readFileSync(file)
    writeFileSync(file, "changed")
    assert.throws(repin, /SHA-256 mismatch/)
    writeFileSync(file, original)
  }
})

test("require a private closed manifest, known exports and matching provenance", () => {
  for (const change of [
    { private: false }, { schema: 2 }, { extra: true }, { name: "other" }, { engine: "elsewhere" },
    { entry: "index.html" }, { exports: ["Terminal"] }, { exports: ["init", "init"] },
    { sha256: {} }, { sha256: { ...JSON.parse(manifest).sha256, "other.mjs": digest } },
  ]) {
    const { spec, repin } = fixture()
    Object.assign(spec, change)
    assert.throws(repin, /Unexpected/)
  }
  for (const change of [{ abi: 2 }, { engine: "other" }, { sha256: digest }]) {
    const { save, repin } = fixture()
    const data = JSON.parse(readFileSync(join(reviewed, "wasm-provenance.json")))
    save("wasm-provenance.json", JSON.stringify({ ...data, ...change }))
    assert.throws(repin, /provenance/)
  }
})

test("reject missing and unexpected files and directory links", () => {
  const { path } = fixture()
  const verify = () => verifyStandalone(path, version, digest)
  const extra = join(path, "esm/extra.mjs")
  writeFileSync(extra, "extra")
  assert.throws(verify, /Unexpected/)
  rmSync(extra)
  rmSync(join(path, "esm"), { recursive: true })
  assert.throws(verify, /Missing/)
  symlinkSync(join(reviewed, "esm"), join(path, "esm"), "junction")
  assert.throws(verify, /symbolic link/)
})

test("reject malformed manifests and a directory in place of a payload", () => {
  const { path } = fixture()
  for (const raw of [Buffer.from("{"), Buffer.from([0xff, 0xfe])]) {
    writeFileSync(join(path, "manifest.json"), raw)
    assert.throws(() => verifyStandalone(path, version, sha256(raw)))
  }
  writeFileSync(join(path, "manifest.json"), manifest)
  rmSync(join(path, "LICENSE"))
  cpSync(join(path, "esm"), join(path, "LICENSE"), { recursive: true })
  assert.throws(() => verifyStandalone(path, version, digest), /regular file/)
})

test("apply manifest, per-file and aggregate byte limits before reading excess bytes", () => {
  const { path, save, repin } = fixture()
  truncateSync(join(path, "manifest.json"), 16 * 1024 + 1)
  assert.throws(() => verifyStandalone(path, version, digest), /size budget/)
  save("LICENSE", Buffer.alloc(MAX_FILE_BYTES + 1))
  assert.throws(repin, /size budget/)
  save("LICENSE", Buffer.alloc(MAX_FILE_BYTES))
  save("ENGINE_LICENSES.txt", Buffer.alloc(MAX_FILE_BYTES))
  assert.throws(repin, /size budget/)
})
