# Unreleased

- Remote Control can share with up to 4 phones at once. Each phone has its own
  QR code, code, approval, tunnel, panel and up to 16 panes, and a pane is on
  one phone at a time. Choose **Shell → Share Pane to Another Phone…** to start
  another share. Each phone runs its own `cloudflared` process.
- With several phones shared, **Add**, **Show** and **Stop** list **Phone 1**
  to **Phone 4**, and **Stop All Sharing** stops every phone. Panels are titled
  by phone, and **Return** no longer approves while several are open. Stopping
  one phone leaves the others running; sleep, screen lock, quit and the Dock's
  **Stop Remote Control** stop all. The panel's checkboxes and the Shell menu
  add panes when several phones are shared; the palette's **Add Pane to Phone
  Share** works with one phone only.
- Remote Control is in the Shell menu: **Share Pane to Phone…**, and during a
  share **Add Pane to Phone Share**, **Show Remote Control…** and **Stop
  Sharing**. Opening Remote Control during a share no longer adds the focused
  pane.
- Remote Control waits up to 30 minutes, instead of 90 seconds, for Cloudflare
  to publish a new tunnel address, and shows how long it has waited. It keeps
  the display awake during that wait, and a closed panel returns when the QR
  code is ready. It also works where one of the two DNS services it asks is
  blocked.
- If you have a domain on Cloudflare, **Settings → Remote Control → Your Own
  Address** gives one phone at a time a fixed address with no wait. The tunnel
  token is stored in your keychain.
- A phone now always sees that sharing ended when you stop it. Before, it could
  keep trying to reconnect.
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
