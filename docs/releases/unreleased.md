# Unreleased

## Responsiveness

- A pane now reports its shell's exit within a few milliseconds. Before, it
  could take a quarter of a second.
- A synchronized update that a program leaves open is shown after 150 ms,
  and a timed status set by a program is cleared when it expires, instead of
  up to 100 ms later.
- Keys typed during heavy output are written to the shell before the next
  batch of output is parsed. Snapshots and keystrokes no longer wait behind
  consecutive parse batches.
- Synchronized output is applied 8–15% faster.
- Typing no longer draws an extra frame ahead of the program's echo. A title,
  bell or status change that leaves the grid as it was is not redrawn.
- A focused pane is woken once per poll during heavy output, not once per
  batch of parsed output.
- Clicking away from a selection also clears it in the terminal core, so
  scrolling output afterwards compares only the rows that changed.

## Hosts

- `select` accepts `clear: true` on its own to drop the selection. See
  [ABI.md](../ABI.md).
