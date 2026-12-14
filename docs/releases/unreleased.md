# Unreleased

- The SDK bounds shell working directories to 4096 characters and rejects
  control and invisible formatting characters. It also bounds status text
  before sanitizing it and rejects invisible formatting characters in actor names.
- Create named terminal workspaces on this Mac or on a Linux host over SSH.
  Close the window or quit AkiTTY to detach, then attach to the same live shell
  from the Shell menu.
