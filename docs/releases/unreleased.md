# Unreleased

- Faster and steadier under heavy output. Hyperlinked listings such as
  `ls --hyperlink` snapshot about 2.5 times faster, truecolor
  syntax-highlighted output streams about 45% faster, and long OSC and Kitty
  graphics payloads parse about 2.3 times faster. Programs can no longer flood
  the reply channel with repeated palette queries or a huge clipboard
  selector, compressed Kitty graphics queries read only the image header, and
  unfinished chunked image transfers share one bounded memory budget across
  all tabs; the remaining chunks of a transfer that ran out are dropped rather
  than buffered again. Two graphics cases that evicted an image's own parent could crash
  the pane or skew its memory accounting; they now answer an error.
- Narrowing a pane with a long scrollback no longer spikes memory: dragging
  a split divider to the edge of a wide window with 20,000 lines of history
  took a quarter second and briefly used about 600 MB; it now takes a few
  milliseconds. Find also searches a long scrollback about twice as fast.
- Redrawing accented text written with combining marks (decomposed Latin or
  Vietnamese in an editor) is about 20% faster: the engine reuses the marks'
  memory instead of allocating it again for every cell.
- Fast-scrolling output (a build log, `cat` of a large file) costs the Mac app
  less than half as much per frame: GPU text frames skip font checks that
  plain ASCII cells never need, and moving the held screen up no longer
  copies every cell twice.
- Find highlighting stays cheap when a search matches almost everything on
  screen (a one-letter query over dense output): each frame marks the hits
  in linear time instead of rescanning every hit for every cell, about six
  times faster on a full 512-column screen.
- AkiTTY Web stops rescanning the scrollback on every frame while you read
  history, hashes each repainted row once instead of twice, and rings a flood
  of bells at most a few times instead of once per byte.
- The Mac app no longer clears a 2 MB GPU buffer it is about to overwrite on
  busy frames, keeps VoiceOver updates flowing during window drags and menu
  tracking, handles slow local agent clients without stalling other
  background work, and frees approval-sheet timers once a request is answered.
- AkiTTY Web keeps a drag with the selection or terminal program that received
  its press even when Shift changes, and reports the correct release for each
  button when several are held.
