# Unreleased

## Changed

- Remote Control now opens a single pane on phones in **Text** by default. Selectable text wraps to the phone’s width. Tap **Screen** to see the Mac layout.
- Remote Control History now joins lines the terminal wrapped, so you can copy a long command without extra line breaks.

## Fixed

- Remote Control now acknowledges pane-selection requests, so delayed replies and reconnects cannot move keyboard input back to an older pane. Switching panes no longer applies the previous pane's zoom cap, scaled pinches keep the content under the fingers, and healthy long-lived shares can resync without hitting a lifetime disconnect limit.
- AX Code retries a failed conversation-start report without dropping newer activity. Out-of-order conversation reports also preserve the latest waiting or working state in Agent Overview and tab marks.
- Terminal parsing recovers C1 controls after malformed UTF-8 instead of swallowing them, and the OSC/APC prefilters honor the eight-bit string terminator so following output is not trapped in a control string.
- Workspace requests now finish with an error when their phone borrow is revoked instead of leaving callers and queue slots pending forever.
