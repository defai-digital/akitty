# Unreleased

- Remote Control can share up to 16 ordinary panes in one session. Choose
  them with the **Shared panes** checkboxes, switch between them with the
  title button, **‹** / **›** buttons or a top-bar swipe on the phone, and
  zoom each pane separately. The phone key bar scrolls and adds **Alt**,
  **Home**, **End**, **PgUp**, **PgDn** and symbols, with hold-to-repeat
  arrows; a slim bar shows when an agent controls the active pane. Starting
  Remote Control in another pane adds it to the current share.
- Remote Control reconnects an approved phone share by itself for up to
  2 minutes after a connection drop, such as when the phone locks, switches
  apps, changes networks, or reloads the page. The phone shows
  **Reconnecting…** and does not queue or send input while disconnected; the
  Mac panel shows it is waiting. If the phone does not return in time, or on
  Stop Sharing, Deny, sleep or lock, expiry, or a drop before Allow, sharing
  ends immediately.
- The phone ignores late History replies and errors after a timeout,
  after you tap **Done**, and while you wait for a newer request.
  Tap **History** again to retry.
- Quiet panes allocate PTY read buffers as output arrives. Each pane can
  still use all four buffers during a burst.
- The terminal keeps more of a program's final output during short reads
  and slow parsing. It can finish a partial terminal reply when a program
  resumes reading during shutdown.
- Switching a shared pane cancels unfinished input and resets panning.
  An interrupted arrow hold or delayed swipe click no longer sends an
  extra key or selects another pane. The phone stops waiting at the
  original reconnect deadline even after a reload during a retry.
- After an arrow hold, a delayed pointer click cannot add a step to
  the next tap. Keyboard and assistive clicks still work if you
  release outside the button.
