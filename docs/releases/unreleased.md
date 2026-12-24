# Unreleased

## Changed

- Remote Control now opens a single pane in **Text** on tablets as well as phones. It stays in **Text** when a full-screen program such as Vim or an agent starts. Tap **Screen** to see the Mac layout.
- In a full-screen program, **Text** keeps the program's visible cursor on screen instead of following the bottom line.
- Remote Control now encrypts the screen, History, typing and pastes between the Mac and the phone. Cloudflare carries the session without the keys. See [what encryption covers](../REMOTE_CONTROL.md#how-the-connection-is-protected).
- A phone that sleeps, switches apps or changes networks can now return at any time before the share ends. The 2-minute reconnect limit and 5-minute idle limit are gone. The phone page also keeps the screen on while you use it, if the browser allows it.
- **Keep sharing for up to 8 hours** is a new option in the Remote Control panel, off by default. It also keeps the share running while the Mac is locked. The phone can then watch but not type.
