# Unreleased

- Speed up scrolling logs, RGB text, repeated cursor and color changes, and
  synchronized screen updates in the shared terminal engine.
- The SDK bounds shell working directories to 4096 characters and rejects
  control and invisible formatting characters. It also bounds status text
  before sanitizing it and rejects invisible formatting characters in actor names.
