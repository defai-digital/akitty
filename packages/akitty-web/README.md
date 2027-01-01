# AkiTTY Web

`@ax-code/akitty-web` is AX Code Desktop's Canvas terminal. Native and Web share
the independently authored AkiTTY Rust VT engine. The browser frontend is an
AkiTTY implementation with an xterm.js-style API. No Ghostty, Alacritty or VTE
engine is linked or bundled. Historical test origins remain documented in
[PROVENANCE.md](PROVENANCE.md).

## Platforms

AkiTTY Web is the Windows and Linux terminal in this project. The installable AkiTTY app is macOS-only
(Apple Silicon, macOS 27.3+). This package has no native Windows or Linux build because it does not need one:
it draws to an HTML canvas and parses terminal output with WebAssembly, so the same library runs in a browser
on Windows, Linux, and macOS.

What that covers:

- Rendering, VT parsing, selection, and keyboard input in the page. Ctrl, Alt, and Meta come from the browser.
  Ctrl+C is the interrupt on every platform. Command-click and Ctrl-click both open links.
  Backspace sends DEL by default and BS when a program sets DEC mode 67. Control reverses the choice.
  The browser terminal tracks the mode. Standalone `KeyEncoder` users can opt into this mapping with
  `encoder.setOption(KeyEncoderOption.BACKARROW_KEY, terminal.getMode(67))` before encoding Backspace.
  A link lookup that finishes after scrolling or new output moves that row away from the pointer is discarded.
  Committing input-method text from the terminal field leaves text owned by the embedding page in place.
- Loading `akitty-vt.wasm` from a Windows `file://` URL (`/C:/…` is normalized to `C:/…`) as well as from
  `fetch` in the browser.

What stays with the host:

- The shell. This package does not spawn a PTY. AX Code Desktop, or another host, starts the process on that
  operating system and writes its output with `term.write()`. Keystrokes leave through `term.onData()`.
- The PTY size. Send the initial `term.cols` and `term.rows` to each new session,
  even when replacing one session with another in the same view. Subscribe to
  `term.onResize(({ cols, rows }) => …)` for subsequent changes and dispose the
  subscription on teardown. `FitAddon.fit()` can defer a second resize for up
  to 50 ms plus event loop scheduling. Sampling the grid only when `fit()`
  returns can leave the shell wrapping lines at the previous width.
- There is no AkiTTY installer or `.exe` for Windows or Linux. People on those systems use AX Code Desktop,
  which embeds this terminal.

Checks in this repository type-check the package and run Vitest under Happy DOM. They run on the macOS CI job.
Playwright also checks real canvas pixels, keyboard input, reset, resize and disposal
in Chromium, Firefox and WebKit. It runs in the macOS gate, with additional Ubuntu
and Windows CI jobs. On local and self-hosted Macs, the Firefox probe and
browser use a temporary home for profile discovery. On GitHub-hosted Macs,
Firefox uses the job's disposable account. CI always requires all three browsers. Locally,
check for a warning if Firefox still cannot create a profile. This component
coverage does not establish packaged-host PTY behavior, physical IME or
every OS/font combination.

## Status

- Source version **0.6.39**. The package version moves independently of the native app.
- The package is **private** (`"private": true`) and is **not published** to npm or GitHub Packages. Consume it from
  source, for example through a workspace or Git dependency.
- It exports TypeScript source (`lib/index.ts`) and `akitty-vt.wasm`. A host can compile the source or use
  the standalone browser build below.
- It was first developed in `defai-digital/ax-code-desktop` (`desktop/packages/akitty-web`) and migrated here.
  Desktop's copy is not updated automatically, so the two can diverge until Desktop switches to this one.
- `akitty-vt.wasm` is built from this repository's Rust source with Rust 1.101.0.
  `wasm-provenance.json` binds the binary hash to its source/build inputs.

### Changes since 0.6.33

Re-enabling input after a read-only interval discards mouse presses and
partial alternate-screen wheel gestures from that interval.

### Changes since 0.6.32

Web 0.6.33 sizes rows from tall ASCII glyphs and descenders to reduce
clipping in fonts where brackets and bars extend above a capital M. Both
package exports and WASM ABI 1 are unchanged. Check row counts after a
resize when updating an existing host.

The Mac app builds its Remote Control phone page separately from
`remote/`. The private Web package and the Desktop source export include
the shared renderer. They exclude the phone client and its tests.

### Changes since 0.6.31

0.6.32 keeps both package exports and WASM ABI 1. Upgrade the bindings and
WASM together. It adds the standalone browser build, supports browser projects
without Node type definitions and adds `KeyEncoderOption.BACKARROW_KEY` for
DEC mode 67. The default Backspace byte is still DEL. The native app's
version and the separately published program SDK do not select this engine.

### Reproduce a Desktop source import

From the AkiTTY repository root, select a reviewed full commit ID and the
matching Web version independently of the copy being checked. For example,
to stage the committed 0.6.39 tree in a new directory, run

```sh
revision=$(git rev-parse HEAD)
stage=$(mktemp -d)
python3 scripts/web-source.py export "$revision" 0.6.39 "$stage/web"
python3 scripts/web-source.py verify "$revision" 0.6.39 "$stage/web"
```

This reads local Git objects, checks the WASM digest and records the imported
files in `SOURCE.json`. It leaves the host untouched. For a release snapshot,
pass the same `--release-tag vX.Y.Z` to both commands. The tag must resolve
to the selected commit locally. This does not verify publisher identity.

In Desktop, review the staged changes under ADR-024. Preserve Desktop's
package scripts, dependency catalog, lockfile and verification hook. Update
its private package version and record the full upstream tree link and Web
version in `UPSTREAM.md`. To compare a completed import with the chosen
commit, run the following from AkiTTY, adding the release tag when applicable.

```sh
desktop="$PWD/../ax-code-desktop"
python3 scripts/web-source.py verify-desktop "$revision" 0.6.39 "$desktop/desktop/packages/akitty-web"
```

This compares the exact imported file set, bytes and manifest. Desktop
treats WASM as data, so only `scripts/build-wasm.sh` is executable in the
import. The tool checks the host's package identity and exports, provenance link
and presence of a nonempty verification hook. It skips installed dependencies
and never runs that hook. Run the Desktop verification and build separately.

To test a trusted Desktop checkout with its UI dependencies already installed,
install this package's test dependencies and Playwright browsers, then run

```sh
AKITTY_DESKTOP_CHECKOUT="$desktop" npm --prefix packages/akitty-web run test:browser -- browser/desktop.spec.ts
```

This opt-in test builds Desktop's `TerminalViewport` in temporary directories
against both its existing source copy and the AkiTTY working tree. The Chromium
project also compiles both packages with Desktop's TypeScript. The browser checks
the delivered WASM hash, CJK output, keyboard forwarding, a settled resize,
alternate screen transitions, session replacement and teardown.

On macOS, a second check uses Desktop's installed Electron, ASAR and Vite
dependencies. Run from the AkiTTY root with both the pinned AkiTTY release
tag and the candidate commit available locally.

```sh
AKITTY_DESKTOP_CHECKOUT="$desktop" node packages/akitty-web/scripts/test-desktop-electron.mjs
```

This command runs code from the selected Desktop checkout. It compares
Desktop's verified source pin with a fresh export of the AkiTTY **HEAD**
commit. It records the host revision, local modification flags, source
digests and runtime versions. Each variant runs in a hidden Electron window
from a temporary `app.asar` through Desktop's static resource handler.
The test checks the drawn text, keyboard events, two rapid resizes,
alternate screen, replacement session and teardown. Missing WASM and
an unsupported ABI must both produce a visible initialization error.
The [trial results](../../docs/COMPATIBILITY.md#ax-code-desktop-web-trial)
describe a host resize issue that affects both versions.

Neither test starts Desktop's full application, a shell or a PTY. The
Electron test uses a disposable profile with no preload or API bridge.

## Build a standalone browser module

From this directory with Node 22.18 or newer, run

```sh
npm ci --ignore-scripts
npm run build:standalone
```

The last line names a new folder under `dist/`. To choose a destination,
use `npm run build:standalone -- preview` with a new folder name under an
existing directory. The builder checks the engine against its recorded digest, keeps
the runtime exports from `lib/index.ts` and writes a manifest of file hashes.
It never replaces an existing folder.

You can also invoke `node /path/to/akitty-web/scripts/build-standalone.mjs preview`
from another directory. A relative destination starts in the directory
where you run Node. Generated source comments use paths relative to the
Web package so that changing the launch directory preserves the manifest.

Change into the generated folder and run
`python3 -m http.server 8000 --bind 127.0.0.1`. Open
[the preview](http://127.0.0.1:8000/) to try keyboard input and resizing.
It displays the input bytes locally. No shell is connected. Stop the
server with Control-C.

For a static site, import `esm/akitty.mjs` and keep `akitty-vt.wasm` one
directory above it. See the included [host example](standalone/README.md).
The generated files need no bundler, TypeScript compiler or CDN.
`npm run test:browser -- browser/standalone.spec.ts` checks the built folder
under a nested URL, including engine loading, resizing and page teardown.

### Pin a reviewed browser build

Keep the package version and SHA-256 of the original manifest in the
host's reviewed dependency record. From an approved reference build,
record the version from the source package and hash the raw manifest bytes.

```sh
node -p 'require("./package.json").version'
shasum -a 256 reference/manifest.json
```

Before serving a separate build or copy, use the verifier from the trusted
source checkout. Supply both recorded values independently of the candidate.

```sh
npm run verify:standalone -- candidate "$WEB_VERSION" "$MANIFEST_SHA256"
```

Verification reads a fixed set of regular files without running the module
or WASM. It checks the private package identity, required exports listed in
the manifest, file digests and engine ABI metadata. It rejects extra entries,
links and incomplete bundles. The manifest limit is 16 KiB, the payload limit
is 1 MiB per file and the total limit is 2 MiB. Success prints byte counts
and hashes. Keep the verified directory immutable during use. The digest
checks a copy against your pin. It cannot authenticate the original build.
Run `npm run test:standalone` to compare two local builds and exercise failure cases.

## Verify a standalone browser host

After installing the development dependencies and Playwright browsers, run
`npm run test:browser -- browser/package.spec.ts` here. This packs the private
source package into a temporary directory and installs it offline in a separate
[browser project](test/consumer). That project compiles with ES2020 and DOM
types alone. Vite builds it under `/embed/` and Playwright checks the fetched
WASM digest, canvas, read-only screen output and keyboard input. The test
exercises both `init()` and a host-supplied URL imported with Vite's `?url`.

To try the same archive locally, run `npm pack --ignore-scripts --pack-destination`
with an existing destination directory, then reference the tarball as a file
dependency in a TypeScript-aware host. The host still owns the PTY. The package
stays private and this check makes no changes to AX Code Desktop.

## Migrating to 0.6

Ordinary `Terminal`, events, buffers, addons, selection and read-only agent APIs
remain supported. Engine-specific exports intentionally change:

- Use `AkittyEngine`, `AkittyTerminal`, `TerminalCell`, `getEngine()` and the
  `engine` constructor option instead of the former Ghostty names/option.
- Serve `@ax-code/akitty-web/akitty-vt.wasm`; the former WASM path and ABI are removed.
- `Key` identities follow Unicode/Kitty protocol numbers; consumers using the
  encoder should import the named constants rather than persisting old numbers.
- Dimensions are integers in 1..4096 with at most 1,048,576 cells in total.
  Scrollback is limited to 100,000 rows and a 64 MiB history budget per screen.
  Old requests for 4096 × 4096 grids now fail validation.
- `unicode.activeVersion` reports the width tables (18.0); grapheme boundaries
  use Unicode 17.0. Web enables streaming grapheme mode 2027 by default. Native
  keeps its existing scalar-width profile; shared fixtures qualify both profiles.
- Normal and alternate buffer objects expose their own cursor, retained text and
  wrapping even while inactive. Reads do not switch the active terminal buffer.
  Update TypeScript source and `akitty-vt.wasm` together: the loader requires the
  explicit buffer-read exports in addition to WASM ABI 1.
- Title/BEL events come from the common Rust parser. Theme colors survive RIS
  and OSC palette reset, and synchronized output deadlines flush even while hidden.

## Usage

```ts
import { init, Terminal } from "@ax-code/akitty-web"

await init() // loads akitty-vt.wasm once
const term = new Terminal({ fontSize: 14, lineHeight: 1.15 })
term.open(document.getElementById("terminal")!)
term.write("Hello\r\n")
term.onData((data) => {
  /* send keystrokes to the shell or PTY */
})
```

`@ax-code/akitty-web/akitty-vt.wasm` is also exported for hosts that need to serve the wasm file themselves.
Addons (such as `lib/addons/fit.ts`) follow the xterm.js addon interface.

For bulk PTY output, use `await term.writeAsync(chunk)` to let input and drawing run between parsing turns.
Each terminal admits at most 8 MiB of queued UTF-8 data and 1,024 pending writes; a write exceeding either
bound rejects without accepting any of its data. Await completion before admitting more output to apply
backpressure to the host transport. Accepted byte arrays are copied, so the host may reuse its receive buffer.
Completion means the bytes were parsed, not that they were painted. Parsing uses 8 KiB chunks with a 4 ms
cooperative turn budget; one parser call can exceed that budget on slow hardware or expensive input.

`write()` remains synchronous. Its optional completion callback runs asynchronously, even if you reset
the terminal after parsing. Disposing the terminal cancels pending callbacks.
While asynchronous output is pending, `write()`/`writeln()` reject attempts
to overtake it; use `writeAsync()` consistently or await all queued output first. Reset, disposal or a parsing
error rejects outstanding asynchronous writes. Reset permits a new output generation afterward.
After a parsing failure, reset or resynchronize the terminal before retrying; a prefix may already have been parsed.

Notable behavior:

- `lineHeight` sets the row height as a multiple of the glyph height.
- Empty, out-of-range and surrogate cell codepoints render as a space instead of throwing.
- A terminal whose container is off-screen (hidden tab or pane, per `IntersectionObserver`) stops drawing but keeps
  parsing output, then redraws fully when shown again. Without `IntersectionObserver` it always draws.
- A frame that throws is logged once and the next frame is a full redraw; the render loop keeps running.
- Sparse screen updates fetch only the rows needed for damage and cursor repair. Clean-row hashes and adjacent
  background fills are reused or batched; full redraws and large changes retain the bulk viewport path.
- Output callbacks observe current viewport data. Events from reentrant writes follow the already queued events;
  callback errors are rethrown after the batch is dispatched, and disposal stops further callbacks.

## Reading terminals from agents

Read-only access for programs that need the terminal's text rather than pixels (the canvas has no DOM text):

```ts
import { TerminalSessionRegistry, TerminalReader, createTerminalTools, registerWebMcpTools } from "@ax-code/akitty-web"

const reader = new TerminalReader(term)
reader.readScreen() // { rows' text, cursor, title, buffer: "normal" | "alternate", revision, ... }
reader.readOutput({ lines: 100 }) // newest text incl. scrollback; page back with nextOffset

const sessions = new TerminalSessionRegistry()
const remove = sessions.add("tab-1", term, "build") // the host picks stable ids

const tools = createTerminalTools(sessions) // list_sessions, read_screen, read_output, as plain JSON tools
const webmcp = await registerWebMcpTools(sessions) // optional; no-op unless document.modelContext exists
webmcp.dispose()
```

- Reads are bounded (at most 1000 rows and 100000 characters per call) and carry a `revision` that changes whenever
  the terminal is written to, so a caller can tell whether two reads saw the same state. Paging through history while
  output is still arriving is approximate.
- Every tool result includes a notice that terminal text is untrusted, and the tools are marked `readOnlyHint` and
  `untrustedContentHint`. Callers that give the text to a model must still treat it as data, not instructions.
- There are deliberately no tools for sending input or running commands. `term.write()` draws output; it does not
  execute anything. Execution needs the host's PTY service, an authorization check and a rule for who controls the
  terminal, and that has to be enforced by the host, not by tool descriptions.
- Command results (exit code, per-command output) need shell integration or backend events and are not provided.
- WebMCP is a new browser API (`document.modelContext`); the adapter feature-detects it, and the tools work without it.

## Development

Requires Node 22+. The package has its own `package-lock.json` and is installed separately from the repository root.

```sh
cd packages/akitty-web
npm ci --ignore-scripts
npm run type-check
npm test          # Vitest with Happy DOM; older bun:test files run through test/bun-test-shim.ts
```

From the repository root, `scripts/verify.sh` runs the same install, type-check and tests.
The browser timing probe is opt-in. Run
`AKITTY_BROWSER_PERF=1 npm run test:browser -- output.perf.spec.ts` in this package
to collect per-engine timing samples.

`npm run build:wasm` rebuilds `akitty-vt.wasm` from `crates/akitty-vt` using Rust
1.101.0. Install its `wasm32-unknown-unknown` target, or matching Rust sources and
`wasm-ld` for the distribution-toolchain fallback. No Zig compiler or upstream
source checkout is needed. After an intentional rebuild, run
`python3 scripts/vt-provenance.py --write` from the repository root and commit
both the artifact and manifest. The required gate checks the committed artifact
and runs the same fixtures against a fresh build. Cross-distribution binary
identity is not assumed.

## Licenses

MIT for AkiTTY production code and retained Coder-derived tests/helpers; see
[LICENSE](LICENSE). Ordinary engine dependency licenses are in
[ENGINE_LICENSES.txt](ENGINE_LICENSES.txt). [LICENSE-GHOSTTY](LICENSE-GHOSTTY) is
retained as a historical notice; the former engine implementation is removed.
