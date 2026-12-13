# Unreleased

- Reduced the work needed to scroll terminal output on macOS. AkiTTY reuses unchanged rows and writes less data to Metal when text changes.
- Fixed a selection highlight that could stay on the wrong row after part of the screen scrolled into history.
- Reduced macOS CPU use while scrolling output with mixed CJK text, common combining accents, flags and joined emoji.
