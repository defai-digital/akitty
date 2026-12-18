import { cpSync, realpathSync } from "node:fs"
import { createRequire } from "node:module"
import { dirname, join } from "node:path"
import { fileURLToPath } from "node:url"

// The same minimal renderer exercises the host's real React component in
// browser and Electron tests. Keep its Vite output outside both checkouts.
export function desktopConsumer(directory, packages, web) {
  const ui = join(packages, "ui")
  const host = createRequire(join(ui, "package.json"))
  cpSync(fileURLToPath(new URL("./desktop/", import.meta.url)), directory, { recursive: true })
  return {
    root: realpathSync(directory), configFile: false, publicDir: false, envDir: false,
    logLevel: "error", build: { assetsInlineLimit: 0 },
    resolve: { alias: [
      { find: "@", replacement: join(ui, "src") },
      { find: "react", replacement: dirname(host.resolve("react/package.json")) },
      { find: "react-dom", replacement: dirname(host.resolve("react-dom/package.json")) },
      { find: /^@ax-code\/akitty-web$/, replacement: join(web, "lib/index.ts") },
      { find: "@ax-code/akitty-web", replacement: web },
    ] },
  }
}
