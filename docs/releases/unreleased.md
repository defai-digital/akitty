# Unreleased

- The SDK bounds shell working directories to 4096 characters and rejects
  control and invisible formatting characters. It also bounds status text
  before sanitizing it and rejects invisible formatting characters in actor names.
- Output that is mostly escape sequences, such as truecolor logs, synchronized
  status lines and cursor-addressed redraws, is processed 9% to 37% faster
  and uses 5% to 18% less CPU. Plain text was already limited by the PTY.
