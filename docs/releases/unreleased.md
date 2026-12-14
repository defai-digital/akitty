# Unreleased

- Reduced the work needed to scroll terminal output on macOS. AkiTTY reuses unchanged rows and writes less data to Metal when text changes.
- Fixed a selection highlight that could stay on the wrong row after part of the screen scrolled into history.
- Reduced macOS CPU use while scrolling output with mixed CJK text, common combining accents, flags and joined emoji.
- AkiTTY Web no longer leaks a core engine slot when terminal setup fails after
  allocation, so repeated setup errors cannot exhaust the engine's terminal limit.
- The AkiTTY Web engine binding rejects an incompatible WASM artifact up front
  with the clear "Unsupported AkiTTY VT WASM ABI" error instead of failing later.
- SDK: the shell working directory reported to the approval flow is now bounded
  to 4096 characters and screened for control and invisible formatting characters;
  status text input is bounded to the OSC body limit before sanitizing; actor
  names reject invisible formatting characters, as commands already did.
- The native child cleanup guard can only be created after reserving a slot.
