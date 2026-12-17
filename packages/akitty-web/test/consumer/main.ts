import { init, Terminal, TerminalReader, type ITerminalOptions } from "@ax-code/akitty-web"
import engineURL from "@ax-code/akitty-web/akitty-vt.wasm?url"

async function open() {
  const explicit = new URLSearchParams(location.search).has("explicit")
  // Distinct URLs catch loaders that silently ignore the host override.
  await init(explicit ? engineURL + "?explicit" : undefined)
  const options: ITerminalOptions = { cols: 24, rows: 4, cursorBlink: false }
  const terminal = new Terminal(options)
  terminal.open(document.getElementById("terminal")!)
  terminal.onData(data => { document.getElementById("input")!.textContent = data })
  await terminal.writeAsync("\x1b[32mHello 你好\x1b[0m")
  const reader = new TerminalReader(terminal)
  document.getElementById("screen")!.textContent = reader.readScreen().lines[0]!.trim()
  terminal.focus()
  addEventListener("pagehide", () => terminal.dispose(), { once: true })
}

void open()
