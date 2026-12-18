// Compiled only by the opt-in consumer test with the host's React dependencies.
import React from "react"
import { createRoot } from "react-dom/client"
import { Terminal } from "@ax-code/akitty-web"
import { TerminalViewport } from "@/components/terminal/TerminalViewport"
import { I18nProvider } from "@/lib/i18n"

const root = createRoot(document.getElementById("root")!)
const colors = [
  "foreground", "cursor", "cursorAccent", "selectionBackground", "black", "red", "green",
  "yellow", "blue", "magenta", "cyan", "white", "brightBlack", "brightRed", "brightGreen",
  "brightYellow", "brightBlue", "brightMagenta", "brightCyan", "brightWhite",
]
const theme = { ...Object.fromEntries(colors.map(key => [key, "#dddddd"])), background: "#000000" }
const open = Terminal.prototype.open
let terminal: Terminal | undefined
Terminal.prototype.open = function (element) {
  terminal = this
  return open.call(this, element)
}

function render(sessionKey: string, lines: string[]) {
  root.render(<I18nProvider>
    <TerminalViewport sessionKey={sessionKey} chunks={lines.map((data, index) => ({ id: index + 1, data }))}
      onInput={(value: string) => { document.getElementById("keys")!.textContent += value }}
      onResize={(cols: number, rows: number) => { document.getElementById("size")!.textContent = cols + "×" + rows }}
      onInitializeError={(error: Error) => { document.getElementById("error")!.textContent = error.message }}
      theme={theme} fontFamily="monospace" fontSize={14} autoFocus />
  </I18nProvider>)
}

function screenText() {
  if (!terminal) return ""
  const { rows, buffer } = terminal
  return Array.from({ length: rows }, (_, row) =>
    buffer.active.getLine(row + buffer.active.baseY)?.translateToString(true)).join("\n").replace(/\n+$/, "")
}

const hello = "AkiTTY 你好 世界"
Object.assign(window, {
  viewportTest: {
    text: screenText,
    append: () => render("first", [hello, "\r\n\r\nsecond line"]),
    replace: () => render("second", ["other pane"]),
    unmount: () => root.unmount(),
  },
})
render("first", [hello])
