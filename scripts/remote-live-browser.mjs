// Plays the phone for RemoteLiveTunnelTests: opens the QR URL in mobile WebKit, checks the
// pairing code against the Mac's, checks Text and Screen, opens History, pastes through the
// paste sheet, types a command and waits for the end.
// Usage: node scripts/remote-live-browser.mjs <dir shared with AKITTY_REMOTE_LIVE_DIR> [screenshot dir]
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { existsSync, readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';

const require = createRequire(resolve('packages/akitty-web/package.json'));
const { webkit, devices } = require('playwright');

const dir = process.argv[2];
const shots = process.argv[3] ?? dir;
if (!dir) throw new Error('usage: remote-live-browser.mjs <dir> [screenshots]');

const waitForFile = async (name, timeout) => {
  const path = join(dir, name);
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (existsSync(path)) return readFileSync(path, 'utf8').trim();
    await new Promise((done) => setTimeout(done, 200));
  }
  throw new Error(`timed out waiting for ${name}`);
};

const url = await waitForFile('url', 90_000);
console.log('tunnel host:', new URL(url).host);
const browser = await webkit.launch();
try {
  const context = await browser.newContext({ ...devices['iPhone 15'] });
  // Without the async clipboard API the Paste button falls back to the paste sheet, which needs no permission.
  await context.addInitScript(() => {
    if (navigator.clipboard) Object.defineProperty(navigator.clipboard, 'readText', { value: undefined });
  });
  const page = await context.newPage();
  const requests = [];
  page.on('request', (request) => requests.push(request.url()));
  await page.goto(url);
  // The token must leave the address bar before anything else happens.
  await page.waitForFunction(() => location.hash === '');
  await page.waitForSelector('#app[data-state="pending"]', { timeout: 30_000 });
  const shown = (await page.textContent('.remote-code'))?.trim();
  const code = await waitForFile('code', 30_000);
  if (shown !== code) throw new Error(`phone shows ${shown}, Mac shows ${code}`);
  console.log('codes match:', code);
  await page.screenshot({ path: join(shots, 'phone-pending.png') });

  await page.waitForSelector('#app[data-state="live"]', { timeout: 30_000 });
  const textStage = page.locator('.remote-stage[data-view="text" i]');
  const reader = textStage.locator('.remote-reader');
  const view = page.locator('[data-action="view"]');
  await reader.waitFor({ state: 'visible' });
  assert.match(await reader.innerText(), /LIVE-OK from the Mac/);
  const { scrollWidth, clientWidth } = await textStage.evaluate((stage) => ({
    scrollWidth: stage.scrollWidth, clientWidth: stage.clientWidth,
  }));
  assert.ok(scrollWidth <= clientWidth, `Text scrolls sideways: ${scrollWidth}px in ${clientWidth}px`);
  assert.equal(await view.innerText(), 'Screen');
  await page.screenshot({ path: join(shots, 'phone-text.png') });

  await view.tap();
  await page.waitForSelector('.remote-stage[data-view="screen" i] .remote-canvas', { state: 'visible' });
  assert.equal(await view.innerText(), 'Text');
  await page.screenshot({ path: join(shots, 'phone-screen.png') });
  await view.tap();
  await reader.waitFor({ state: 'visible' });
  console.log('Text shown by default, switched to Screen and back');

  await page.click('[data-action="history"]');
  await page.waitForSelector('.remote-history:not([hidden])', { timeout: 15_000 });
  const history = await page.textContent('.remote-history-text');
  if (!history?.includes('HISTORY-LINE-1')) throw new Error(`history view shows ${JSON.stringify(history)}`);
  await page.screenshot({ path: join(shots, 'phone-history.png') });
  await page.click('[data-action="done"]');
  console.log('history shown');

  await page.click('[data-action="paste"]');
  await page.waitForSelector('.remote-paste:not([hidden])', { timeout: 5_000 });
  await page.fill('.remote-paste-text', 'pasted-from-phone');
  await page.click('[data-action="send-paste"]');
  console.log('pasted');

  await textStage.tap();
  await page.keyboard.type('echo phone');
  await page.keyboard.press('Enter');
  console.log('typed input');

  await page.waitForSelector('#app[data-state="ended"]', { timeout: 60_000 });
  console.log('ended:', (await page.textContent('.remote-detail'))?.trim());
  await page.screenshot({ path: join(shots, 'phone-ended.png') });
  const leaked = requests.filter((request) => request.includes('#') || /token=/.test(request));
  if (leaked.length) throw new Error(`token appeared in a request: ${leaked.join(', ')}`);
  console.log('requests:', requests.map((request) => new URL(request).pathname).join(' '));
} finally {
  await browser.close();
}
