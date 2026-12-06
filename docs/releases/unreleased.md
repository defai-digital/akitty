# Unreleased

- Sound has its own **Settings → Sound** page (also **AkiTTY → Sound
  Settings…**): separate switches for the program bell and for error sounds,
  both off by default, with a sample playback that follows the system alert
  volume. The command palette finds it with `sound`, `bell` or `beep`. If
  **Silent mode** was on in an earlier version, both sounds stay off.
- Open terminals show which agents need you. With an agent's integration
  installed and Local Agent Requests on, tabs mark reported turn activity —
  working, waiting for you, and finished turns, plus failures where the agent
  reports them — for Claude Code, Grok, Kimi Code and AX Code. Finished and
  failed marks clear when you show the tab; a waiting tab bounces the Dock
  once while AkiTTY is in the background. Codex has no notification hook; its
  Bash permission prompts still appear as approval sheets. Integrations
  installed by an earlier version show **Reinstall**; after reinstalling the
  Codex hooks, run `/hooks` in Codex and trust the changed hooks.
- Faster and steadier under heavy output. Hyperlinked listings such as
  `ls --hyperlink` snapshot about 2.5 times faster, truecolor
  syntax-highlighted output streams about 45% faster, and long OSC and Kitty
  graphics payloads parse about 2.3 times faster. Programs can no longer flood
  the reply channel with repeated palette queries or a huge clipboard
  selector, compressed Kitty graphics queries read only the image header, and
  unfinished chunked image transfers share one bounded memory budget across
  all tabs. Two graphics cases that evicted an image's own parent could crash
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
