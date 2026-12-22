# Remote Control with Cloudflare

Remote Control lets you use up to 16 AkiTTY terminal panes from your phone's
web browser. Scan a QR code, check that a 6-digit code matches, and click
**Allow** on the Mac. One share uses one Cloudflare quick tunnel, one pairing
and one phone session; you tick the panes to include in the Remote Control
panel and switch between them on the phone. The phone needs no app, and it
does not have to be on the same Wi-Fi network as the Mac. The connection goes
through a temporary Cloudflare quick tunnel that AkiTTY starts and stops for
you.

**Before you start, know who can see the session.** Cloudflare terminates the
tunnel's HTTPS, so Cloudflare can read the screen, the History text and
everything you type while panes are shared. Do not share a pane that shows
secrets you would not send through Cloudflare.

## Contents

- [What you need](#what-you-need)
- [Install cloudflared](#install-cloudflared)
- [Share a pane](#share-a-pane)
- [Use the pane on your phone](#use-the-pane-on-your-phone)
- [Stop sharing](#stop-sharing)
- [How the connection is protected](#how-the-connection-is-protected)
- [Limits](#limits)
- [Troubleshooting](#troubleshooting)

## What you need

| | Requirement |
| --- | --- |
| Mac | AkiTTY on macOS 27.2 or later, with an internet connection |
| Phone | A current browser, such as Safari on iPhone or Chrome on Android, with a camera to scan the QR code |
| Tunnel | `cloudflared`, Cloudflare's tunnel program. AkiTTY can download it for you |
| Panes | Up to 16 ordinary terminal panes. Persistent workspaces cannot be shared yet |
| Account | None. Quick tunnels need no Cloudflare account or domain |

## Install cloudflared

AkiTTY looks for `cloudflared` in this order:

1. `/opt/homebrew/bin/cloudflared`
2. `/usr/local/bin/cloudflared`
3. Each folder on your `PATH`
4. The copy AkiTTY downloaded

**Option A: let AkiTTY download it.** If `cloudflared` is missing, the Remote
Control panel shows **Download cloudflared**. Click it to fetch Cloudflare's
signed cloudflared 2026.12.2 (about 20 MB) from GitHub. AkiTTY checks the
file against a pinned SHA-256 and Cloudflare's Developer ID signature, saves
it at

```text
~/Library/Application Support/Akitty/cloudflared/2026.12.2/cloudflared
```

and then starts sharing. It checks the signature again before every launch.
If the download fails, click **Retry download**.

To prepare before you share, open **Settings → Remote Control**. It shows which
copy AkiTTY will use, with its source, path and version, and can download it.
**Remove Downloaded Copy** deletes only AkiTTY's own copy, including older
versions. It is unavailable while a share uses that copy.

**Option B: install it with Homebrew.** A Homebrew copy is used before the
downloaded one, and Homebrew keeps it up to date. **Copy** in the panel copies
this command; run it in a terminal, then click **Retry**.

```sh
brew install cloudflared
```

## Share a pane

1. Click in the terminal pane you want to use from the phone.
2. Choose **Shell → Share Pane to Phone…**. You can also press **⇧⌘P**, type
   `remote` (or `phone`, `qr` or `cloudflare`), and choose **Remote Control…**.
3. Wait for the QR code. The panel shows **Starting a Cloudflare tunnel… This
   can take up to a minute.** AkiTTY shows the QR code only after the new
   tunnel address resolves and answers, so a scanned code opens right away.
4. Scan the QR code with the phone's camera and open the link. The code works
   once and expires after 5 minutes.
5. Compare codes. The phone shows **Confirm on your Mac:** with a 6-digit code,
   and the panel shows its own code. If they are the same, click **Allow**. If
   they differ, or you did not just scan the code, click **Deny**. The panel
   says **Check that your phone shows the same code. Allowing lets the phone
   see the checked panes and their last 200 lines, and type or paste into
   them.**
6. The panel reads **Phone connected. It can see the checked panes and their
   last 200 lines, and type or paste into them.** The phone now shows the
   first shared pane live.

Use **Shared panes** in the panel to choose which ordinary panes the phone can
see. Each pane has a checkbox labelled with its current title (**Terminal**
when it has none). Tick a pane to add it to the share; untick it to remove it
and revoke access immediately. The checkbox of the only remaining shared pane
is disabled; use **Stop Sharing** to end the share instead. When 16 panes are
shared, unchecked boxes are disabled. The phone starts on the first pane you
added and receives the screen of the selected pane only.

While a share is active, the Shell menu changes:

- **Add Pane to Phone Share** gives the phone the focused pane. It is disabled
  if the pane is already shared, 16 panes are shared, or the pane belongs to a
  persistent workspace. The command palette has the same command.
- **Show Remote Control…** opens the panel and never adds a pane. The palette's
  **Remote Control…** does the same during a share.
- **Stop Sharing** ends the share.

### See what is shared

Closing the panel hides it; **sharing continues**. While a share is active:

- A phone icon stays in the menu bar. Its menu shows the state and the number
  of shared panes, and has **Show Remote Control…** and **Stop Sharing**.
- Each shared pane has a phone mark in its top-left corner, and its tab has a
  phone badge. VoiceOver reads both.
- The panel opens again by itself when a phone waits for your approval or the
  share fails. Closing it while a phone waits is the same as **Deny**.

## Use the pane on your phone

The page fits the selected pane's full width to the phone screen. The top bar
shows the selected pane's title and three buttons: **Fit**, **Paste** and
**History**.

### Switch panes

When more than one pane is shared, the title button ends with **▾ 1/3**. A
pane without a title is shown as **Terminal 2** (its number). Tap the title
button to open the pane list. Each row shows the pane's title and, when they
apply, **Agent** and **Exited** badges; the current pane is marked. Pick a
different pane to switch, pick the current pane to just close the list, or
tap **Close**. With only one pane shared, the title is not a button.

When more than one pane is shared, narrow **‹** and **›** buttons appear on
either side of the title. They switch to the previous or next pane in list
order, wrapping around. A horizontal swipe across the top bar also switches:
swipe left for the next pane, right for the previous one. Swipes that start on
**Fit**, **Paste**, or **History** are ignored, and the terminal screen keeps
its own pan and zoom gestures.

Switching panes restores that pane's zoom and resets the pan position.
It closes History and the paste sheet, cancels pending clipboard reads
and clears **Ctrl** and **Alt**. Finish composing text before switching.
The phone discards unfinished text and stops held keys when the pane
changes or the connection drops.

You can switch up to 4 times per second. If the phone shows **Switching
panes too fast.**, it returns to the last accepted pane. Wait a moment
before switching again.

### Type

Tap the screen to bring up the phone keyboard and type as usual. The key bar
above the keyboard adds keys that phone keyboards lack:

| Key | Sends |
| --- | --- |
| **Esc** | Escape |
| **Tab** | Tab, for shell completion |
| **Ctrl** | Applies Control to the next key you type. Tap **Ctrl**, then `d` to send Ctrl-D |
| **Alt** | Prefixes the next typed text or key-bar key with ESC; combines with **Ctrl** |
| **↑ ↓ ← →** | Arrow keys, for history and editors. Press and hold to repeat |
| **^C** | Ctrl-C, to interrupt a program |
| **Home** | Start of line |
| **End** | End of line |
| **PgUp** | Page up |
| **PgDn** | Page down |
| **\| ~ / -** | Type those symbols directly |

The key bar scrolls sideways to reach every key. **Alt** stays latched until
the next typed text or key-bar key, prefixing it with ESC; with **Ctrl** also
latched, the control code follows ESC. Both latches clear after one key and
when you switch panes. Press and hold **↑**, **↓**, **←**, or **→** to
repeat: the first repeat comes after 400 ms, then every 80 ms. Releasing the
key or switching panes stops the repeat.

### Zoom and move around

- **Pinch** with two fingers to zoom up to 4×. The point between your fingers
  stays in place.
- **Drag** to pan while zoomed in.
- The view follows the cursor while zoomed in or typing with the on-screen
  keyboard, unless you panned within the last 3 seconds.
- **Fit** returns to the full-width view.
- Switching panes restores the zoom you last used on that pane.

### Read and copy earlier output

Tap **History** to see up to the last 200 lines of the selected pane, as plain
text without colours (at most 16 KB). Long-press to select and copy part of
it, or tap **Copy All**. Tap **History** again to refresh the text, at most
once every 2 seconds across all shared panes. **Done** returns to the live screen and stops waiting for
any refresh in progress.

If nothing arrives within 5 seconds, tap **History** again to retry.
The phone ignores replies and errors from earlier requests, including
refreshes you dismissed with **Done**.

### Paste

Tap **Paste** to send the phone clipboard to the selected pane. The browser
may ask for permission or show its own Paste button first. If it does not
allow reading the clipboard, a paste sheet opens: long-press in it, choose
**Paste**, then tap **Send**. With a hardware keyboard, ⌘V or Ctrl-V also
pastes.

Text with line breaks or control characters can run commands, so the phone
asks you to confirm it first. Pastes use the pane's bracketed paste and are
limited to 16 KB and 2 per second.

### When an agent controls the pane

If an agent holds control of the selected pane, the phone keeps showing the
screen but typing and pasting are not sent. A slim bar just above the key bar
stays visible while the session is live and the agent controls the active
pane: **An agent controls this pane. Typing is paused; approve on the Mac.**
The phone also shows **An agent controls this terminal. Input was not sent.**
when it refuses input. Approvals stay on the Mac.

### Reconnect after a drop

After you approve a share, the phone reconnects by itself for up to 2
minutes if its connection drops, for example when the phone locks, you
switch apps, the network changes, or Safari reloads the page. The tunnel
stays open while it waits. If a retry takes more than 10 seconds to open
the connection, the phone makes another attempt after a short delay.
Retries share the same 2-minute limit.

The phone keeps the last screen visible but dimmed and shows
**Reconnecting…**. Typing, Paste, History and pane switching are blocked
until the connection returns. Nothing typed while disconnected is queued or
sent later. The Mac panel shows **Phone disconnected. Waiting up to 2
minutes for it to reconnect.**, with **Stop Sharing** and the shared pane
list still usable. A successful reconnect restores the live screen and the
panel's normal live message. No new QR code or approval is needed.

If the phone does not reconnect within 2 minutes, the share ends and the
phone shows **Session ended**. If the connection drops before you approve
it, the share also ends at once. To share again, choose **Remote Control…**
for a new QR code.

## Stop sharing

Sharing stops, and the tunnel and `cloudflared` are shut down, when any of
these happens:

- You choose **Stop Sharing** in the panel, the Shell menu or the menu bar icon,
  or **Stop Remote Control** in the Dock menu. Closing the panel does not stop
  sharing.
- You click **Deny**, or close the panel while a phone waits for approval.
- The last shared pane closes or its shell exits. Closing one shared pane
  removes it from the share; sharing ends only when none remain.
- The Mac sleeps, its display sleeps, the screen locks, or you switch users.
- You quit AkiTTY.
- The phone disconnects before you approve it, or sends an invalid message.
- The phone does not reconnect within 2 minutes of an approved share
  disconnecting.
- The QR code expires before it is scanned, or the session reaches its
  5-minute idle or 60-minute total limit.

The phone then shows **Session ended**. To share again, choose
**Remote Control…** again: every share uses a new tunnel address and a new
QR code.

## How the connection is protected

```text
Phone browser ──HTTPS──▶ Cloudflare edge ──tunnel──▶ cloudflared on the Mac ──▶ 127.0.0.1 (AkiTTY)
```

- **No open port.** AkiTTY listens on `127.0.0.1` only, and only while
  sharing. `cloudflared` makes an outbound connection to Cloudflare, so
  nothing on your network can reach the Mac directly.
- **A new random address each time.** Each share gets its own
  `*.trycloudflare.com` address, which stops working when sharing ends.
- **One-use pairing secret.** The secret is after `#` in the QR link, so
  browsers do not send it in requests or `Referer` headers. It works once and
  expires after 5 minutes.
- **Your approval.** The phone can see or type nothing until you compare the
  6-digit code and click **Allow** on the Mac.
- **Browser protections.** The session cookie is `Secure`, `HttpOnly` and
  `SameSite=Strict`. Every request must name the exact tunnel host, and every
  form post and WebSocket must come from that exact origin. The page has a
  strict content security policy.
- **Reconnecting safely.** After **Allow**, AkiTTY gives the phone a random
  resume token. The phone keeps it in `sessionStorage` only, and AkiTTY
  accepts it only with the still-valid `HttpOnly`, `Secure`, `SameSite=Strict`
  cookie and the existing host and origin checks. It cannot be used before
  **Allow** and is revoked when sharing ends. A successful reconnect counts
  as activity for the 5-minute idle limit; failed attempts and the time
  disconnected do not. The 60-minute total limit is never extended. After
  approval, a connection silent for 45 seconds is closed; one candidate
  connection may replace it only by sending the token and cookie within 10
  seconds.

**Not end-to-end encrypted.** Cloudflare decrypts the traffic at its edge, so
it can read the session. End-to-end encryption is planned but not available.

## Limits

| | Limit |
| --- | --- |
| Panes shared at once | Up to 16 ordinary panes chosen on the Mac |
| Phones per share | 1 |
| QR code | One use, valid for 5 minutes |
| History | Last 200 lines of the selected pane, at most 16 KB, once every 2 seconds across all panes |
| Paste | 16 KB, 2 per second |
| Typing | 64 inputs per second |
| Pane switches | At most 4 per second |
| Reconnect | Up to 2 minutes after an approved share drops; nothing typed while disconnected is sent later |
| Not available from the phone | Approvals, resizing the pane, live scrollback beyond History, persistent workspaces |

Each shared pane keeps its size on the Mac, so a wide pane appears small on
the phone until you zoom. Making the pane narrower on the Mac makes the text
larger on the phone.

## Troubleshooting

| What you see | What to do |
| --- | --- |
| **Remote Control uses cloudflared to create a Cloudflare tunnel…** | `cloudflared` was not found. Click **Download cloudflared**, or run `brew install cloudflared` and click **Retry**. |
| **The cloudflared download failed its Cloudflare signature check** or **…is damaged or does not match the pinned release** | The download was not the expected file. Click **Retry download**, or install with Homebrew. |
| **Cloudflare did not publish the tunnel address in time. Try again.** | Check the Mac's internet connection and click **Retry**. Networks that block outbound connections to Cloudflare stop quick tunnels. |
| **The Cloudflare tunnel stopped. Try again.** | `cloudflared` exited, often because the network dropped. Click **Retry**. |
| **Remote Control does not support persistent workspaces yet.** | Use an ordinary pane (**⌘T** or **⌘D**) instead of a workspace pane. |
| The phone shows **Error: invalid or expired** | The QR code was already used or is older than 5 minutes. Stop sharing and start again for a new code. |
| The phone shows **Error: too many attempts** | Wait a moment, then start a new share. |
| The phone shows **Reconnecting…** | The phone locked, switched apps, changed networks, or reloaded the page. Keep the page open; AkiTTY retries for up to 2 minutes and Safari reloads reconnect without a new QR code. |
| The phone shows **Session ended** with **Scan a new QR code on the Mac to reconnect.** | The phone did not reconnect within 2 minutes. Choose **Remote Control…** on the Mac and scan a new code. |
| The phone shows **This page was replaced by another connection.** | Another page replaced this connection. Continue in that page, or stop sharing and start a new share. |
| **Phone disconnected. Waiting up to 2 minutes for it to reconnect.** on the Mac panel | The phone lost its connection. Wait for it to reconnect, or click **Stop Sharing** to end the share now. |
| **The Mac is showing scrollback. The phone view is paused.** | Someone scrolled the pane back on the Mac. Scroll to the bottom on the Mac to resume. |
| **Input is arriving too fast; some input was dropped.** | Typing or pasting exceeded the limits above. Send it again more slowly. |
| **Switching panes too fast.** | Wait a moment, then pick the pane again. The phone stays on the current pane. |
| Text is too small on the phone | Pinch to zoom, or make the pane narrower on the Mac. |
| Paste does nothing | Allow clipboard access when the browser asks, or use the paste sheet. |

For how Remote Control is built and tested, see
[Architecture: Remote Control](ARCHITECTURE.md#remote-control).
