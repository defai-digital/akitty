# AkiTTY Web for a browser host

This private build contains an ES module and the matching WebAssembly
terminal engine. The browser needs no package manager or TypeScript compiler.
Keep the folder structure intact. Serve the folder on a loopback address
to try the example.

```sh
python3 -m http.server 8000 --bind 127.0.0.1
```

Open [the preview](http://127.0.0.1:8000/), select the terminal and type a
key. The page displays the latest input as hexadecimal bytes. It has no
shell, server-side command handler or model connection. Stop the local
server with Control-C.

## Embed

Serve `esm/akitty.mjs` as JavaScript and `akitty-vt.wasm` as
`application/wasm`. The sample assumes an HTML element with ID `terminal`
and a host-provided PTY connection.

```js
import { init, Terminal } from "./esm/akitty.mjs"

export async function mount(host) {
  await init()
  const terminal = new Terminal({ cols: 80, rows: 24 })
  terminal.open(document.querySelector("#terminal"))
  const input = terminal.onData(data => host.sendInput(data))
  const output = host.subscribeOutput(bytes => terminal.writeAsync(bytes))
  return () => {
    output.dispose()
    input.dispose()
    terminal.dispose()
  }
}
```

The host must sequence output, honor backpressure and authorize input.
Treat screen text and reported status as untrusted. The terminal library
does not open a PTY or expose the native approval service. To use a
separate engine location, pass its URL to the first `init(url)` call.

The manifest records the private package version, runtime exports and
SHA-256 of each payload file. Compare it with a trusted copy. It is not a
signature. Keep the engine provenance and license files with the bundle.
