# Unreleased

- After an in-place app update, you can reconnect to a local workspace and
  review new requests even if the updater removed the running helper's
  original executable. The shell stays alive and each attachment starts
  with reviews off.
- The SDK bounds shell working directories to 4096 characters and rejects
  control and invisible formatting characters. It also bounds status text
  before sanitizing it and rejects invisible formatting characters in actor names.
