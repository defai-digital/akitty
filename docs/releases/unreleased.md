# Unreleased

- Remote Control is in the Shell menu: **Share Pane to Phone…**, and during a
  share **Add Pane to Phone Share**, **Show Remote Control…** and **Stop
  Sharing**. Opening Remote Control during a share no longer adds the focused
  pane.
- Closing the Remote Control panel now hides it and **sharing continues**. A
  phone icon stays in the menu bar during a share, with **Stop Sharing**.
  Shared panes and their tabs are marked, and the Dock menu has **Stop Remote
  Control**.
- **Settings → Remote Control** shows which `cloudflared` AkiTTY uses, and can
  download it or remove the downloaded copy.
- Remote Control shows download errors in both Settings and the sharing panel.
  You can retry sharing after installing with Homebrew or download a fresh copy
  if the current one cannot run. Settings refreshes the installation after
  failed downloads and removals and protects older downloaded copies in use.
- Settings shows its tabs in the window at every size. They no longer collapse
  into an overflow button in the title bar.
- Agent commands moved from the AkiTTY, Shell, Edit and Window menus to a new
  **Agent** menu. Commands for the current workspace are in **Shell → Current
  Workspace**. **Toggle Quick Terminal** and **Window Layouts** are in the
  Window menu, and **Enter Full Screen** is in the View menu. Sound settings
  are in **Settings → Sound**. Shortcuts are unchanged. If you set a custom
  shortcut for a moved item in System Settings, check that it still works.
- Added the standard Undo, Redo, Services, Hide, Zoom and Bring All to Front
  menu items and Help links. **⌘H** now hides AkiTTY, so terminal programs no
  longer receive it. **⌘Z** and **⇧⌘Z** still reach them.
