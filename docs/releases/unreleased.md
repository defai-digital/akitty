# Unreleased

- The SDK bounds shell working directories to 4096 characters and rejects
  control and invisible formatting characters. It also bounds status text
  before sanitizing it and rejects invisible formatting characters in actor names.
- Workspace output wakes the app through a read-only connection on current
  local and SSH helpers. Older helpers continue to use the polling timer.
- On macOS, opening many terminals or workspaces at once serializes PTY
  allocation to avoid intermittent failures during startup.
