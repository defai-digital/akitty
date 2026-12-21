// Only a GitHub-hosted job already has a disposable macOS account.
// Local CI runs and self-hosted machines can share a real user's registry.
export function firefoxHome(platform: NodeJS.Platform, env: NodeJS.ProcessEnv) {
  if (platform !== 'darwin') return 'default'
  if (env.CI === 'true' && env.GITHUB_ACTIONS === 'true' && env.RUNNER_ENVIRONMENT === 'github-hosted') {
    return 'job'
  }
  return 'temporary'
}
