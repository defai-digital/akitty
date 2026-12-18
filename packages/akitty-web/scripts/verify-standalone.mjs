// Verify a private standalone AkiTTY Web bundle without importing or executing it.
// The expected manifest digest is SHA-256 over the raw manifest.json bytes.
// Usage: node scripts/verify-standalone.mjs <bundle-directory> <expected-package-version> <expected-manifest-sha256>
import { createHash } from "node:crypto"
import {
  closeSync, constants, fstatSync, lstatSync, openSync, opendirSync, readSync,
} from "node:fs"
import { join, resolve } from "node:path"
import { fileURLToPath } from "node:url"

export const MAX_FILE_BYTES = 1024 * 1024
export const MAX_TOTAL_BYTES = 2 * 1024 * 1024

const PACKAGE_NAME = "@ax-code/akitty-web"
const ENTRY = "esm/akitty.mjs"
const ENGINE = "akitty-vt.wasm"
const MANIFEST = "manifest.json"
const PROVENANCE = "wasm-provenance.json"
const USAGE = "Usage: node scripts/verify-standalone.mjs <bundle-directory> <expected-package-version> <expected-manifest-sha256>"
const SHA256 = /^[0-9a-f]{64}$/
const VERSION = /^\d+\.\d+\.\d+$/
const EXPORT_NAME = /^[A-Za-z_$][A-Za-z0-9_$]*$/
const REQUIRED_EXPORTS = ["FitAddon", "Terminal", "TerminalReader", "init"]
const MANIFEST_KEYS = ["engine", "entry", "exports", "name", "private", "schema", "sha256", "version"]
const PAYLOAD_FILES = [
  "ENGINE_LICENSES.txt", "LICENSE", "LICENSE-GHOSTTY", "PROVENANCE.md", "README.md",
  "akitty-vt.wasm", "esm/akitty.mjs", "example.mjs", "index.html", "wasm-provenance.json",
]
const ROOT_ENTRIES = [...PAYLOAD_FILES.filter(name => !name.includes("/")), "esm", MANIFEST].sort()

const sha256 = bytes => createHash("sha256").update(bytes).digest("hex")
const json = bytes => JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes))
function check(condition, message) {
  if (!condition) throw new Error(message)
}

function exactKeys(value, keys) {
  return value !== null && typeof value === "object" && !Array.isArray(value) &&
    Object.keys(value).length === keys.length && keys.every(key => Object.hasOwn(value, key))
}

// Stop at the first unexpected entry instead of allocating an unbounded directory listing.
function checkDirectory(path, entries) {
  check(lstatSync(path).isDirectory(), "Expected a directory without a symbolic link")
  const directory = opendirSync(path)
  const remaining = new Set(entries)
  try {
    for (let item; (item = directory.readSync());) {
      check(remaining.delete(item.name), "Unexpected bundle entry")
    }
    check(!remaining.size, "Missing bundle files: " + [...remaining].join(", "))
  } finally {
    directory.closeSync()
  }
}

function readRegularFile(root, name, limit) {
  const path = join(root, name)
  const before = lstatSync(path)
  check(before.isFile(), "Expected a regular file: " + name)
  const fd = openSync(path, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0) | (constants.O_NONBLOCK ?? 0))
  try {
    const stat = fstatSync(fd)
    check(stat.isFile() && before.ino === stat.ino && before.dev === stat.dev, "File changed: " + name)
    check(stat.size > 0 && stat.size <= limit, "Outside size budget: " + name)
    const bytes = Buffer.alloc(stat.size)
    let offset = 0
    while (offset < bytes.length) {
      const count = readSync(fd, bytes, offset, bytes.length - offset, null)
      check(count > 0, "Short read: " + name)
      offset += count
    }
    const after = fstatSync(fd)
    check(after.size === stat.size && after.mtimeMs === stat.mtimeMs, "File changed: " + name)
    return bytes
  } finally {
    closeSync(fd)
  }
}

// The caller supplies both pins from a separately reviewed build. The manifest
// never selects a filesystem path or code to run.
export function verifyStandalone(directory, expectedVersion, expectedDigest) {
  check(typeof directory === "string" && directory.trim() &&
    typeof expectedVersion === "string" && expectedVersion.length <= 64 && VERSION.test(expectedVersion) &&
    typeof expectedDigest === "string" && SHA256.test(expectedDigest), USAGE)
  const root = resolve(directory)
  checkDirectory(root, ROOT_ENTRIES)
  checkDirectory(join(root, "esm"), ["akitty.mjs"])
  const raw = readRegularFile(root, MANIFEST, 16 * 1024)
  check(sha256(raw) === expectedDigest, "Manifest SHA-256 mismatch")
  const manifest = json(raw)
  check(exactKeys(manifest, MANIFEST_KEYS) && manifest.schema === 1 && manifest.name === PACKAGE_NAME &&
    manifest.private === true && manifest.version === expectedVersion && manifest.entry === ENTRY &&
    manifest.engine === ENGINE, "Unexpected standalone bundle identity or version")
  const names = manifest.exports
  check(Array.isArray(names) && names.length <= 256 &&
    names.every((name, i) => typeof name === "string" && EXPORT_NAME.test(name) && (!i || names[i - 1] < name)) &&
    REQUIRED_EXPORTS.every(name => names.includes(name)), "Unexpected runtime export list")
  check(exactKeys(manifest.sha256, PAYLOAD_FILES), "Unexpected manifest file list")

  let totalBytes = raw.length
  const sizes = {}
  for (const name of PAYLOAD_FILES) {
    const limit = Math.min(MAX_FILE_BYTES, MAX_TOTAL_BYTES - totalBytes)
    const bytes = readRegularFile(root, name, limit)
    check(sha256(bytes) === manifest.sha256[name], "SHA-256 mismatch: " + name)
    totalBytes += bytes.length
    sizes[name] = bytes.length
    if (name === PROVENANCE) {
      const p = json(bytes)
      check(p?.schema === 1 && p.engine === "akitty-vt" && p.artifact === ENGINE && p.abi === 1 &&
        p.sha256 === manifest.sha256[ENGINE], "Engine provenance or ABI mismatch")
    }
  }
  return { name: PACKAGE_NAME, version: expectedVersion, manifestSha256: expectedDigest,
    engineSha256: manifest.sha256[ENGINE], totalBytes, sizes }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    check(process.argv.length === 5, USAGE)
    console.log(JSON.stringify(verifyStandalone(...process.argv.slice(2)), null, 2))
  } catch (error) {
    console.error(error.message)
    process.exitCode = 1
  }
}
