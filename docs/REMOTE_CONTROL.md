# Remote Control with Cloudflare

Remote Control lets you use one AkiTTY terminal pane from your phone's web
browser. Scan a QR code, check that a 6-digit code matches, and click
**Allow** on the Mac. The phone needs no app, and it does not have to be on
the same Wi-Fi network as the Mac. The connection goes through a temporary
Cloudflare quick tunnel that AkiTTY starts and stops for you.

**Before you start, know who can see the session.** Cloudflare terminates the
tunnel's HTTPS, so Cloudflare can read the screen, the History text and
everything you type while the pane is shared. Do not share a pane that shows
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
| Pane | An ordinary terminal pane. Persistent workspaces cannot be shared yet |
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

**Option B: install it with Homebrew.** A Homebrew copy is used before the
downloaded one, and Homebrew keeps it up to date. **Copy** in the panel copies
this command; run it in a terminal, then click **Retry**.

```sh
brew install cloudflared
```

## Share a pane

1. Click in the terminal pane you want to use from the phone.
2. Press **⇧⌘P** to open the command palette, type `remote` (or `phone`, `qr`
   or `cloudflare`), and choose **Remote Control…**.
3. Wait for the QR code. The panel shows **Starting a Cloudflare tunnel… This
   can take up to a minute.** AkiTTY shows the QR code only after the new
   tunnel address resolves and answers, so a scanned code opens right away.
4. Scan the QR code with the phone's camera and open the link. The code works
   once and expires after 5 minutes.
5. Compare codes. The phone shows **Confirm on your Mac:** with a 6-digit code,
   and the panel shows its own code. If they are the same, click **Allow**. If
   they differ, or you did not just scan the code, click **Deny**.
6. The panel reads **Phone connected.** The phone now shows the pane live.

Only one pane can be shared at a time. If you start Remote Control in another
pane while one is shared, AkiTTY asks whether to stop that share and share
the new pane instead (**Stop and Share**).

## Use the pane on your phone

The page fits the pane's full width to the phone screen. The top bar shows the
terminal title and three buttons: **Fit**, **Paste** and **History**.

### Type

Tap the screen to bring up the phone keyboard and type as usual. The key bar
above the keyboard adds keys that phone keyboards lack:

| Key | Sends |
| --- | --- |
| **Esc** | Escape |
| **Tab** | Tab, for shell completion |
| **Ctrl** | Applies Control to the next key you type. Tap **Ctrl**, then `d` to send Ctrl-D |
| **↑ ↓ → ←** | Arrow keys, for history and editors |
| **^C** | Ctrl-C, to interrupt a program |

### Zoom and move around

- **Pinch** with two fingers to zoom up to 4×. The point between your fingers
  stays in place.
- **Drag** to pan while zoomed in.
- The view follows the cursor while zoomed in or typing with the on-screen
  keyboard, unless you panned within the last 3 seconds.
- **Fit** returns to the full-width view.

### Read and copy earlier output

Tap **History** to see up to the last 200 lines of the pane, as plain text
without colours (at most 16 KB). Long-press to select and copy part of it, or
tap **Copy All**. Tap **History** again to refresh the text, at most once
every 2 seconds. **Done** returns to the live screen and stops waiting for
any refresh in progress.

If nothing arrives within 5 seconds, tap **History** again to retry. A late
reply cannot open the view while you are no longer waiting. A retry shows
the first reply that arrives, which may be from the previous request.

### Paste

Tap **Paste** to send the phone clipboard to the pane. The browser may ask for
permission or show its own Paste button first. If it does not allow reading the
clipboard, a paste sheet opens: long-press in it, choose **Paste**, then tap
**Send**. With a hardware keyboard, ⌘V or Ctrl-V also pastes.

Text with line breaks or control characters can run commands, so the phone
asks you to confirm it first. Pastes use the pane's bracketed paste and are
limited to 16 KB and 2 per second.

### When an agent controls the pane

If an agent holds control of the terminal, the phone keeps showing the screen
but typing and pasting are not sent. The phone shows **An agent controls this
terminal. Input was not sent.** Approvals stay on the Mac.

## Stop sharing

Sharing stops, and the tunnel and `cloudflared` are shut down, when any of
these happens:

- You click **Stop Sharing** or close the Remote Control panel.
- You click **Deny**.
- The shared pane closes or its shell exits.
- The Mac sleeps, its display sleeps, the screen locks, or you switch users.
- You quit AkiTTY.
- The phone disconnects, or the QR code expires before it is scanned.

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

**Not end-to-end encrypted.** Cloudflare decrypts the traffic at its edge, so
it can read the session. End-to-end encryption is planned but not available.

## Limits

| | Limit |
| --- | --- |
| Panes shared at once | 1, an ordinary pane only |
| Phones per share | 1 |
| QR code | One use, valid for 5 minutes |
| History | Last 200 lines, at most 16 KB, once every 2 seconds |
| Paste | 16 KB, 2 per second |
| Typing | 64 inputs per second |
| Not available from the phone | Approvals, resizing the pane, live scrollback beyond History, persistent workspaces |

The pane keeps its size on the Mac, so a wide pane appears small on the phone
until you zoom. Making the pane narrower on the Mac makes the text larger on
the phone.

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
| **The Mac is showing scrollback. The phone view is paused.** | Someone scrolled the pane back on the Mac. Scroll to the bottom on the Mac to resume. |
| **Input is arriving too fast; some input was dropped.** | Typing or pasting exceeded the limits above. Send it again more slowly. |
| Text is too small on the phone | Pinch to zoom, or make the pane narrower on the Mac. |
| Paste does nothing | Allow clipboard access when the browser asks, or use the paste sheet. |

For how Remote Control is built and tested, see
[Architecture: Remote Control](ARCHITECTURE.md#remote-control).
