// Produce a private, relocatable ES module for a host without a TS compiler.
import { createHash } from "node:crypto"
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { fileURLToPath } from "node:url"
import { build } from "vite"

const root = fileURLToPath(new URL("../", import.meta.url))
const read = name => readFileSync(join(root, name))
const sha256 = bytes => createHash("sha256").update(bytes).digest("hex")
const metadata = JSON.parse(read("package.json"))
const provenance = JSON.parse(read("wasm-provenance.json"))
const entry = "esm/akitty.mjs"
const engine = "akitty-vt.wasm"
if (process.argv.length > 3 || process.argv[2]?.trim() === "") throw new Error("Expected a new output directory or no arguments")
if (!metadata.private || metadata.name !== "@ax-code/akitty-web" || !/^\d+\.\d+\.\d+$/.test(metadata.version)) {
  throw new Error("Unexpected AkiTTY Web package identity")
}

// Keep all public exports and the exact WASM asset. The module is one level
// below the engine, matching both browser and local file URL resolution.
const { output } = await build({
  root, configFile: false, envDir: false, publicDir: false, base: "./", logLevel: "warn",
  build: {
    target: "es2020", write: false, modulePreload: false, minify: false, assetsInlineLimit: 0,
    rolldownOptions: {
      // Rolldown writes source paths relative to its cwd in module comments.
      // Keep them package-relative without changing the caller's destination.
      cwd: root, input: join(root, "lib/index.ts"), preserveEntrySignatures: "strict",
      output: { format: "es", entryFileNames: entry, assetFileNames: "[name][extname]" },
    },
  },
})
const module = output.find(file => file.type === "chunk" && file.fileName === entry)
const wasm = output.find(file => file.type === "asset" && file.fileName === engine)
if (output.length !== 2 || !module || !wasm || module.imports.length || module.dynamicImports.length ||
    !["init", "Terminal", "TerminalReader", "FitAddon"].every(name => module.exports.includes(name))) {
  throw new Error("Unexpected standalone module graph")
}
if (provenance.artifact !== engine || provenance.abi !== 1 || sha256(wasm.source) !== provenance.sha256) {
  throw new Error("Built WASM differs from the recorded AkiTTY VT artifact")
}

const files = new Map([[entry, module.code], [engine, wasm.source]])
for (const name of ["wasm-provenance.json", "ENGINE_LICENSES.txt", "LICENSE", "LICENSE-GHOSTTY", "PROVENANCE.md"]) {
  files.set(name, read(name))
}
for (const name of ["README.md", "index.html", "example.mjs"]) files.set(name, read("standalone/" + name))
const manifest = {
  schema: 1, name: metadata.name, version: metadata.version, private: true, entry, engine,
  exports: [...module.exports].sort(),
  sha256: Object.fromEntries(Array.from(files, ([name, content]) => [name, sha256(content)])),
}

// Never empty or overlay a host's existing project. The manifest is written
// last so an interrupted build cannot be mistaken for a complete bundle.
let destination
if (process.argv.length === 3) {
  destination = resolve(process.argv[2])
  mkdirSync(destination)
} else {
  const parent = join(root, "dist")
  mkdirSync(parent, { recursive: true })
  destination = mkdtempSync(join(parent, "akitty-web-" + metadata.version + "-"))
}
mkdirSync(join(destination, "esm"))
for (const [name, bytes] of files) writeFileSync(join(destination, name), bytes, { flag: "wx" })
writeFileSync(join(destination, "manifest.json"), JSON.stringify(manifest, null, 2) + "\n", { flag: "wx" })
console.log(destination)
