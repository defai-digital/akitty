# Unreleased

## Added

- **Settings → Sessions → Performance** has a new **Terminal throughput** choice. **Standard** is the default and works as before. **Ultra** lets panes that print heavily take turns, so three or more busy panes finish sooner with less CPU. Larger redraws in other panes can appear a few milliseconds later meanwhile. Persistent workspaces always use Standard. See the [measurements](../PERFORMANCE.md#ultra-throughput-with-several-busy-sessions).

## Improved

- Text that keeps changing colour, such as animated agent status lines, takes less CPU to draw. With 16 visible windows of simulated agents, AkiTTY used 57% of a core instead of 71%. Text with fixed colours costs the same as before. See the [measurements](../PERFORMANCE.md#glyph-masks-shared-between-text-colours).
- Screen updates take less CPU to read. With 16 visible windows of simulated agents, AkiTTY used about 46% of a core instead of 49% when text colours were fixed, and about 48% instead of 56% when they kept changing. See the [measurements](../PERFORMANCE.md#reading-screen-updates-without-a-general-json-decoder).
- Several visible windows or panes now redraw together and share one graphics queue. With 16 visible windows of simulated agents, AkiTTY used 14% fewer CPU cycles, woke the processor about half as often, and used about 90 MiB less memory. A change in a pane without focus can appear up to 17 ms later than before; the pane you are typing in never waits. See the [measurements](../PERFORMANCE.md#panes-that-redraw-together).
