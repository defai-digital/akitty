# Unreleased

- Settings pages scroll when their content is taller than the window, and the
  Settings window can be resized. **Sessions** keeps **Alerts** (including
  **Silent mode**) at the top of the tab.
- Alternate-screen applications repaint correctly after shrinking and restoring
  the terminal before the next frame. Kitty image placements also follow their
  anchor rows through column reflow, including snapshots that commit late.
- Approved commands containing `!` now reach bash and zsh exactly as approved,
  without interactive history expansion rewriting them.
- Dropped paths are quoted safely for POSIX shells and fish, including names
  containing backslashes or a quote followed by a combining mark.
- Ctrl+Option key chords retain their Escape prefix when **Use Option as Alt** is
  enabled.
- A malformed saved preference now resets only that field instead of discarding
  all other settings and profiles.
