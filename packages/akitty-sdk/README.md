# AkiTTY terminal SDK

`@defai-digital/akitty-sdk` is a TypeScript/JavaScript client for programs
running **inside** a terminal, including AX Code TUI. It emits standard OSC 2/1
titles and AkiTTY's existing OSC 771 program chrome protocol. It does not load the
native library, create sessions, decode video, or render a terminal.

The C ABI remains the interface for hosts embedding the native terminal. AkiTTY
Web is a separate implementation; its identity alone does not establish OSC 771
support. Kitty graphics and ASCII/text animations in the terminal grid remain
with the application's existing renderer and graphics capability probes.

## Install

The package is published to GitHub Packages, which needs a token even to read.
Point the `@defai-digital` scope at it in the consumer's `.npmrc`, with a token that
has `read:packages` (in GitHub Actions, the workflow's `GITHUB_TOKEN` with
`packages: read`):

```ini
@defai-digital:registry=https://npm.pkg.github.com
//npm.pkg.github.com/:_authToken=${NODE_AUTH_TOKEN}
```

```sh
npm install @defai-digital/akitty-sdk
```

## Use

```ts
import { createSprite, createTerminalClient, detectCapabilities } from "@defai-digital/akitty-sdk"

const client = createTerminalClient({
  capabilities: detectCapabilities(process.env, process.stdout.isTTY === true),
  write(sequence) {
    // In a TUI, enqueue this whole string through its renderer's serialized writer.
    // Node's false return means queued backpressure, not rejection.
    process.stdout.write(sequence)
    return true
  },
  reduceMotion: false,
})

client.setTitle("AX Code")
client.setStatus({ text: "Working", tone: "info" })
client.setProgress("indeterminate")
const sprite = createSprite(1, 1, [
  new Uint8Array([255, 0, 0, 255]),
  new Uint8Array([0, 0, 255, 255]),
])
client.playSprite({ sprite, intervalMs: 150 })
// On component teardown or normal exit:
client.dispose()
```

The injected writer returns **true if accepted**, false if rejected, and may
throw. The host owns serialization, stream health, backpressure and drain; the
SDK creates no output queue. Failed writes do not commit client state. There is
no terminal acknowledgement: accepted bytes do not prove the host displayed them.
Capability detection conservatively disables output on pipes, SSH and multiplexers.
For an explicitly supported host, inject capabilities rather than relying on an
inherited environment marker. It never grants Kitty graphics capability.

## State and bounds

- `setStatus`, `setProgress`, `setMark`, `setSprite` and `updateChrome` merge into
  one immutable document and emit the complete replacement. Omitted patch fields
  preserve state; `null` removes a field. `clearChrome` clears the whole document.
- Status text longer than 65,536 characters is rejected before sanitizing.
  Sanitizing removes control characters and keeps at most 128 Unicode scalars.
  Title controls become spaces and titles are capped at 128 scalars. Status
  tones are `info`, `warn`, `error`; optional `expires` is Unix milliseconds.
- Progress is 0..1 or `indeterminate`. Marks are `idle`, `busy`, `error`, or a
  frame index 0..3. Sprite edges are 1..32 pixels, with 1..4 inline base64 RGBA8
  frames. Paths, URLs, unknown fields and malformed payloads are rejected.
- `playSprite` selects frame 0 immediately and cycles at an integer interval of
  50..60000 ms. Reduce motion and one-frame sprites never start a timer. Timers
  are unreferenced in Node. This is SDK-managed playback, not a native timeline.
- `stopSprite` leaves the last frame visible. Manual mark/sprite updates stop
  playback. Status/progress updates preserve playback. Replacement, clear and
  disposal invalidate already queued ticks. A failed animation write stops the
  timer; thrown errors go to `onError`, or rethrow if no handler was provided.
  If a custom scheduler runs a tick during setup, an unhandled tick error is
  rethrown after the scheduler returns and its timer is released.
- `dispose` is idempotent, stops playback and attempts to clear owned chrome and
  title. Subsequent client calls cannot emit. If a writer calls `dispose`
  during an update it accepts, the client clears that output when the writer
  returns. Hosts need a separate best-effort crash reset.

Invalid inputs throw `RangeError` before writing. Public state and nested values
are frozen. The package exports compiled ESM and explicit `.d.ts` declarations.
Its one runtime dependency is [Zod](https://zod.dev), pinned exactly; there are no
native binaries.

## Schemas

Validation is defined as Zod schemas, which the package exports so a program or
host can check a document before handing it to the client, or validate OSC 771
JSON it received:

- Main entry: `StatusSchema`, `MarkSchema`, `ProgressSchema`, `SpriteSchema`,
  `ChromeSchema` (a full document) and `ChromePatchSchema` (`null` removes a field).
- `/host` entry: `ShellStateSchema` and `DispatchReceiptSchema` for host responses.

```ts
import { ChromeSchema } from "@defai-digital/akitty-sdk"
const result = ChromeSchema.safeParse(JSON.parse(payload))
if (!result.success) console.error(result.error.issues)
```

Parsing returns the same normalized, frozen values the client sends: status text
has controls removed and is cut to 128 characters. The client still throws
`RangeError` with the first problem; the Zod error is its `cause`.

## Build and verify

```sh
npm ci --ignore-scripts
npm test
npm pack
```

Publishing: bump `version` in `package.json` and `SDK_VERSION` in `src/index.ts`,
merge to `main`, then push a tag `sdk-vX.Y.Z` at that commit. The `Publish SDK`
workflow checks that the tag, both versions and `main` agree, runs the tests and
publishes to GitHub Packages. A version can be published only once.

Tests include an isolated packed consumer with declaration checks. The repository's
`scripts/verify.sh` also feeds actual SDK output through the native C ABI/parser,
checks snapshots and cleanup, and verifies that OSC payloads never enter the grid.
See [the protocol contract](../../docs/ABI.md).

## Trusted host command management

The main import remains a program-side presentation client. It lets each program
show its own tab sprite/activity and background completion indicator, with text
and progress in the pane status line. Ordinary CLIs must integrate it explicitly.
It does not prove a command's execution or result.

A separate `@defai-digital/akitty-sdk/host` entry is for trusted embedding hosts:

```ts
import { createCommandHost } from "@defai-digital/akitty-sdk/host"

const host = createCommandHost({
  session: sessionId,
  // Return schema-1 data, after validating the ABI envelope. Transport and
  // caller authentication belong to your host, not the terminal output stream.
  request: requestNativeCore,
  approve: async request => showCommandApproval(request),
})
const receipt = await host.execute("coding-agent", "npm test")
// Poll history after receipt.afterCommandId, then read output by command id.
// Shell-reported completion and output are untrusted metadata.
const history = await host.history(receipt.afterCommandId)
// After reviewing completion, release explicitly; reclaim() is human takeover.
await host.release(receipt.lease)
```

The native `AgentCommandHost` offers the same policy boundary; the Mac view's
`runAgentCommand` presents a confirmation sheet. One exclusive agent lease blocks
human typing/paste/drop until release or **Agent → Reclaim Terminal Control**.
Approvals bind the exact command, session lease and displayed directory, expire
after 30 seconds and can be consumed only once. An integrated, unedited local
bash/zsh prompt is required. Shell completion never grants another approval.

`execute` rejects an actor name that is empty, longer than 64 UTF-8 bytes,
or contains a control or invisible formatting character. It rejects a command
on the same rules at 4,096 UTF-8 bytes. The shell working directory may be
null. When present it is at most 4,096 characters and cannot contain a
control or invisible formatting character.

The host policy callback can call an authenticated ax-trust adapter; none is
configured or deployed by this SDK. Never expose the transport directly to
terminal programs, remote agents or the read-only WebMCP tools. AkiTTY Web and
AX Code Desktop's PTY host must adopt/enforce their own integration separately.

`history`, `output` and `audit` return bounded pages. History retains 64 commands,
output the first 16 KiB per command (`output_base64`, `truncated`), and audit the
last 64 events with sequence cursors for loss detection. The host must persist
pages before eviction/close for durable auditing. Commands may contain secrets;
retention and access control belong to the host. A transport failure after dispatch
can mean the command already ran: do not blindly retry. See the complete
[host contract](../../docs/AGENT_WORKFLOWS.md) and [ABI](../../docs/ABI.md).

Source development preserves input ownership when dispatch throws or its receipt
is invalid: inspect and reclaim rather than retry. Native/SDK command helpers also
reject Unicode format controls that could conceal text in approval UI. The bundled
[`akitty-agent` request client](../../docs/AGENT_NATIVE.md) is a separate, opt-in
native transport; it does not expose this privileged host entry to terminal programs.
