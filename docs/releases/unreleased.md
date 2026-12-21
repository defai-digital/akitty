# Unreleased

- The phone ignores late History replies and errors after a timeout,
  after you tap **Done**, and while you wait for a newer request.
  Tap **History** again to retry.
- Quiet panes allocate PTY read buffers as output arrives. Each pane can
  still use all four buffers during a burst.
- The terminal keeps more of a program's final output during short reads
  and slow parsing. It can finish a partial terminal reply when a program
  resumes reading during shutdown.
