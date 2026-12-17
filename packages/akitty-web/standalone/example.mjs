import { FitAddon, init, Terminal, TerminalReader } from "./esm/akitty.mjs"

const status = document.querySelector("#status")
let terminal
let closed = false

function closePreview() {
  closed = true
  const active = terminal
  terminal = undefined
  active?.dispose()
}

async function start() {
  status.textContent = "Loading engine…"
  await init()
  if (closed) return
  terminal = new Terminal({
    fontSize: 15, lineHeight: 1.3, cursorBlink: false, scrollback: 100,
    theme: { background: "#090e16", foreground: "#ecf0f8", cursor: "#8ee7c2" },
  })
  terminal.open(document.querySelector("#terminal"))
  const fit = new FitAddon()
  terminal.loadAddon(fit)
  const reader = new TerminalReader(terminal)
  function update() {
    if (closed) return
    document.querySelector("#size").textContent = terminal.cols + " × " + terminal.rows
    document.querySelector("#screen").textContent = reader.readScreen().lines[0]?.trim() ?? ""
  }
  fit.fit()
  fit.observeResize()
  terminal.onResize(update)
  terminal.onData(data => {
    // Display a bounded preview without sending bytes to a shell or the network.
    const bytes = new TextEncoder().encode(data.slice(0, 32))
    const preview = Array.from(bytes.slice(0, 16), byte => byte.toString(16).padStart(2, "0"))
    document.querySelector("#input").textContent = preview.join(" ") + (bytes.length > 16 ? " …" : "")
  })
  await terminal.writeAsync([
    "\x1b[1mHello 你好\x1b[0m",
    "",
    "\x1b[38;2;142;231;194m✓\x1b[0m  WebAssembly loaded",
    "\x1b[38;2;142;231;194m✓\x1b[0m  Canvas connected",
    "",
    "Resize to fit the grid.",
    "",
    "\x1b[38;2;152;183;255m❯\x1b[0m ",
  ].join("\r\n"))
  if (closed) return
  update()
  status.textContent = "AkiTTY VT · ready"
  terminal.focus()
}

window.addEventListener("pagehide", event => {
  if (!event.persisted) closePreview()
})
start().catch(() => {
  if (closed) return
  closePreview()
  status.textContent = "Could not open the terminal. Serve the complete folder over HTTP."
})
