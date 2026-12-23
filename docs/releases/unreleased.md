# Unreleased

## Agent Overview

- See who last reported activity and how long ago it arrived. When you
  answer a waiting agent or send an interrupt, a separate hint shows what
  the terminal accepted while the original report keeps its timestamp.
- See the time left on the open approval sheet, even when an older command
  is still waiting for input control in the same pane.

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
- Dragging a window edge no longer rebuilds the fonts and the glyph atlas on
  every frame. They are rebuilt when the font, its size or the display scale
  changes.
- A poll that changes one row of a full 200 by 50 colour screen takes about
  75 µs instead of about 237 µs. Cell colours are stored inline, so merging
  the row copies the held cells without touching reference counts.
- A partial snapshot carries only the hyperlink targets added since the last
  one, not the whole table, and a program's status sprite is encoded once.
- Clicking away from a selection also clears it in the terminal core, so
  scrolling output afterwards compares only the rows that changed.

## Hosts

- `snapshot` accepts `links_delta: true`. A partial snapshot then carries
  `links_base` and only the targets after it. See [ABI.md](../ABI.md).
- `select` accepts `clear: true` on its own to drop the selection. See
  [ABI.md](../ABI.md).
