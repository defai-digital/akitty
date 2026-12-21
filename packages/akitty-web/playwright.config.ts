import { spawnSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { defineConfig, firefox } from '@playwright/test'
import { firefoxHome } from './test/firefox-home'

// On macOS Firefox looks up its profile registry through Core Foundation
// even with an explicit Playwright profile. HOME alone leaves that lookup
// in the user's account. Give only the probe and Firefox a disposable home.
function macFirefoxEnvironment() {
  const mode = firefoxHome(process.platform, process.env)
  if (mode === 'default') return undefined
  if (mode === 'job') {
    // Hosted Mac workers stalled on exit with the extra home and cleanup hooks.
    if (!process.env.TEST_WORKER_INDEX) console.log('[akitty-web] Firefox uses the disposable macOS runner account.')
    return undefined
  }
  const home = mkdtempSync(join(tmpdir(), 'akitty-firefox-home-'))
  const cleanup = () => rmSync(home, { recursive: true, force: true, maxRetries: 2 })
  process.once('exit', cleanup)
  // Playwright cleans up on Ctrl-C. A default SIGTERM bypasses Node's exit event.
  process.once('SIGTERM', () => {
    try { cleanup() } finally {
      if (process.listenerCount('SIGTERM') === 0) process.kill(process.pid, 'SIGTERM')
    }
  })
  // Create Downloads before macOS assigns its standard folder deletion restrictions.
  for (const dir of ['Downloads', 'Library/Application Support', 'Library/Caches']) {
    mkdirSync(join(home, dir), { recursive: true })
  }
  // Keep the locale without putting unrelated host variables in the test config.
  const env: Record<string, string> = { CFFIXED_USER_HOME: home, HOME: home, PATH: process.env.PATH || '/usr/bin:/bin', TMPDIR: tmpdir() }
  for (const key of ['LANG', 'LC_ALL', 'LC_CTYPE', 'TZ']) {
    const value = process.env[key]
    if (value !== undefined) env[key] = value
  }
  return env
}

const firefoxEnv = macFirefoxEnvironment()

/**
 * Playwright's patched Firefox build cannot start on some macOS releases: it exits with "Could not find profile
 * folder" before any page loads (it fails even to create a fresh profile, while a release Firefox works). Only that
 * exact failure skips the Firefox project, only outside CI, and always with a warning; any other Firefox problem,
 * and every CI run, still fails the gate.
 */
function firefoxCannotStartHere(): boolean {
  if (process.env.CI) return false
  const profile = mkdtempSync(join(tmpdir(), 'akitty-firefox-probe-'))
  try {
    const probe = spawnSync(firefox.executablePath(), ['-headless', '-no-remote', '-CreateProfile', `probe ${profile}`], {
      env: firefoxEnv,
      encoding: 'utf8',
      timeout: 20_000,
    })
    return `${probe.stdout}${probe.stderr}`.includes('Could not find profile folder')
  } catch {
    return false
  } finally {
    rmSync(profile, { recursive: true, force: true })
  }
}

const skipFirefox = firefoxCannotStartHere()
if (skipFirefox) {
  console.warn(
    '\n[akitty-web] WARNING: Playwright Firefox cannot start on this machine ("Could not find profile folder").' +
      '\n[akitty-web] Firefox browser tests are SKIPPED locally; they still run, and are required, in CI.\n'
  )
}

export default defineConfig({
  testDir: './browser',
  testIgnore: process.env.AKITTY_BROWSER_PERF === '1' ? [] : '**/output.perf.spec.ts',
  timeout: 30_000,
  retries: 0,
  reporter: [['list'], ['html', { open: 'never' }]],
  workers: 1,
  use: { baseURL: 'http://127.0.0.1:4179', viewport: { width: 800, height: 600 }, trace: 'retain-on-failure' },
  projects: [{ name: 'chromium', use: { browserName: 'chromium' } },
    ...(skipFirefox ? [] : [{
      name: 'firefox',
      use: { browserName: 'firefox' as const, ...(firefoxEnv && { launchOptions: { env: firefoxEnv } }) },
    }]),
    { name: 'webkit', use: { browserName: 'webkit' } }],
  webServer: { command: 'npm run browser:serve', url: 'http://127.0.0.1:4179/browser/', reuseExistingServer: false },
})
