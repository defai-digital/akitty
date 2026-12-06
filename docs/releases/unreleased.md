# Unreleased

- Settings pages scroll when their content is taller than the window, and the
  Settings window can be resized. **Sessions** keeps **Alerts** (including
  **Silent mode**) at the top of the tab.
- Alternate-screen applications repaint correctly after shrinking and restoring
  the terminal before the next frame. Kitty image placements also follow their
  anchor rows through column reflow, including snapshots that commit late and
  images that straddle the oldest retained history row.
- Approved commands containing `!` now reach bash and zsh exactly as approved,
  without interactive history expansion rewriting them.
- Dropped paths are quoted safely for POSIX shells and fish, including names
  containing backslashes or a quote followed by a combining mark.
- Ctrl+Option key chords retain their Escape prefix when **Use Option as Alt** is
  enabled.
- A malformed saved preference now resets only that field instead of discarding
  all other settings and profiles.
- Focus-change reports no longer claim that a pane is focused while its window
  is inactive, and duplicate transitions are suppressed.
- The VT screen API rejects zero and oversized dimensions before changing state,
  and extreme negative scroll requests clamp safely to history.
- Switching mouse tracking modes stops the previous mode, so applications that
  switch to click tracking stop receiving motion events.
- Unsupported CSI prefixes are ignored by the standard mode, cursor-style, and
  soft-reset handlers.
