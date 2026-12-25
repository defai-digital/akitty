# Unreleased

## Added

- **Settings → Sessions → Performance** has a new **Terminal throughput** choice. **Standard** is the default and works as before. **Ultra** lets panes that print heavily take turns, so three or more busy panes finish sooner with less CPU. Larger redraws in other panes can appear a few milliseconds later meanwhile. Persistent workspaces always use Standard. See the [measurements](../PERFORMANCE.md#ultra-throughput-with-several-busy-sessions).

## Improved

- Text that keeps changing colour, such as animated agent status lines, takes less CPU to draw. With 16 visible windows of simulated agents, AkiTTY used 57% of a core instead of 71%. Text with fixed colours costs the same as before. See the [measurements](../PERFORMANCE.md#glyph-masks-shared-between-text-colours).
