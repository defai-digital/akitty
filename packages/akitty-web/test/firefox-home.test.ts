import { expect, test } from 'vitest'
import { firefoxHome } from './firefox-home'

const hosted = { CI: 'true', GITHUB_ACTIONS: 'true', RUNNER_ENVIRONMENT: 'github-hosted' }

test('only GitHub-hosted macOS jobs use the disposable runner account', () => {
  expect(firefoxHome('darwin', hosted)).toBe('job')
  expect(firefoxHome('darwin', {})).toBe('temporary')
  expect(firefoxHome('darwin', { CI: 'true' })).toBe('temporary')
  expect(firefoxHome('darwin', { ...hosted, RUNNER_ENVIRONMENT: 'self-hosted' })).toBe('temporary')
  for (const key of Object.keys(hosted)) {
    for (const value of [undefined, '', 'false', 'unknown']) {
      expect(firefoxHome('darwin', { ...hosted, [key]: value })).toBe('temporary')
    }
  }
})

test('other platforms retain the Playwright defaults', () => {
  for (const platform of ['linux', 'win32'] as const) {
    expect(firefoxHome(platform, hosted)).toBe('default')
    expect(firefoxHome(platform, {})).toBe('default')
  }
})
