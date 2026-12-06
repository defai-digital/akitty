# Unreleased

- Changing Option during a mouse gesture preserves either local selection or
  the full press, drag, and release sent to the terminal program. Right and
  middle button drags now reach programs that request mouse motion.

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
