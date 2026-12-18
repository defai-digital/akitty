// Compiled only by the opt-in consumer test with the host's React dependencies.
import React from "react"
import { createRoot } from "react-dom/client"
import { Terminal } from "@ax-code/akitty-web"
import { TerminalViewport } from "@/components/terminal/TerminalViewport"
import { I18nProvider } from "@/lib/i18n"

const root = createRoot(document.getElementById("root")!)
const errors: string[] = []
let trustedKeys = 0
window.addEventListener("error", event => { if (errors.length < 4) errors.push(event.message.slice(0, 240)) })
window.addEventListener("unhandledrejection", () => { if (errors.length < 4) errors.push("Unhandled rejection") })
document.addEventListener("keydown", event => { if (event.isTrusted) trustedKeys++ }, true)
const colors = [
  "foreground", "cursor", "cursorAccent", "selectionBackground", "black", "red", "green",
  "yellow", "blue", "magenta", "cyan", "white", "brightBlack", "brightRed", "brightGreen",
  "brightYellow", "brightBlue", "brightMagenta", "brightCyan", "brightWhite",
]
const theme = { ...Object.fromEntries(colors.map(key => [key, "#dddddd"])), background: "#000000" }
const open = Terminal.prototype.open
let terminal: Terminal | undefined
let requestShrink = false
Terminal.prototype.open = function (element) {
  terminal = this
  return open.call(this, element)
}

function render(sessionKey: string, lines: string[]) {
  root.render(<I18nProvider>
    <TerminalViewport sessionKey={sessionKey} chunks={lines.map((data, index) => ({ id: index + 1, data }))}
      onInput={(value: string) => { document.getElementById("keys")!.textContent += value }}
      onResize={(cols: number, rows: number) => {
        document.getElementById("size")!.textContent = cols + "×" + rows
        if (requestShrink) {
          requestShrink = false
          // Resize again on a new turn, outside ResizeObserver delivery.
          window.setTimeout(() => { document.getElementById("root")!.style.width = "512px" }, 0)
        }
      }}
      onInitializeError={(error: Error) => { document.getElementById("error")!.textContent = error.message }}
      theme={theme} fontFamily="monospace" fontSize={14} autoFocus />
  </I18nProvider>)
}

function screenText(normal = false) {
  if (!terminal) return ""
  const { rows, buffer } = terminal
  const content = normal ? buffer.normal : buffer.active
  return Array.from({ length: rows }, (_, row) =>
    content.getLine(row + content.baseY)?.translateToString(true)).join("\n").replace(/\n+$/, "")
}

const hello = "AkiTTY 你好 世界"
const primary = [hello, "\r\n\r\nsecond line"]
const alternateChunk = "\x1b[?1049h\x1b[2J\x1b[Halternate"
const resumeChunk = "\x1b[?1049l\r\n\r\nrestored ✓"
Object.assign(window, {
  viewportTest: {
    text: screenText,
    buffer: () => terminal?.buffer.active.type,
    errors: () => errors,
    trustedKeys: () => trustedKeys,
    dimensions: () => terminal ? terminal.cols + "×" + terminal.rows : "",
    narrowTwice: () => {
      requestShrink = true
      document.getElementById("root")!.style.width = "660px"
    },
    append: () => render("first", primary),
    alternate: () => render("first", [...primary, alternateChunk]),
    resume: () => render("first", [...primary, alternateChunk, resumeChunk]),
    replace: () => {
      // A replacement PTY needs its own size even if the grid stays fixed.
      document.getElementById("size")!.textContent = ""
      render("second", ["other pane"])
    },
    unmount: () => root.unmount(),
  },
})
render("first", [hello])
