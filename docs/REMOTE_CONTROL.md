# Remote Control with Cloudflare

Use a phone browser to check a running job, copy output, or type in the
same shell you use on your Mac. Start each share on the Mac. Keep it awake
and connected to the internet, even when the shell runs on an SSH host.
Locking the Mac ends a share unless you choose [Keep sharing for up to 72
hours](#keep-sharing-for-longer). The phone can use cellular data or a different Wi-Fi network.

**What you share** includes the live screen and up to 200 lines of earlier
output from each selected pane. An approved phone can type and paste into
those shells. The session is encrypted between the Mac and the phone, so
Cloudflare carries it without being able to read it. See [how the connection
is protected](#how-the-connection-is-protected) for what that does not cover.
Check for sensitive output before you select a pane.

<a id="contents"></a>

## Choose how to connect

| Where is the shell? | On the Mac | When you finish |
| --- | --- | --- |
| Open in a window, including an attached workspace | [Shell → Share Pane to Remote Control…](#share-a-pane) | **Stop Sharing** leaves the window open. Detaching removes that workspace’s panes from the phone. |
| Open in another pane for the same phone | [Shell → Add Pane to Remote Control](#choose-panes-and-phones) | Uncheck the pane in **Shared panes** to remove it. |
| Open in an unshared pane for a second phone | [Shell → Share Pane to New Remote Control Session…](#choose-panes-and-phones) | Stop one phone from the menu bar or choose **Stop All Sharing**. |
| Running in a detached workspace on this Mac or an SSH host | [Shell → Share Detached Workspace to Remote Control…](#share-a-detached-workspace) | **Stop Sharing** leaves the workspace detached. **Open on Mac** brings back all its panes. |

## First connection

1. On your Apple Silicon Mac running macOS 27.3 or later, open AkiTTY and
   choose the sharing command for your shell below. If prompted, click
   **Download cloudflared**. AkiTTY starts a temporary tunnel for you.
2. Scan the QR code with your phone camera. If you can’t scan it, click
   **Copy Link** on the Mac and transfer the full link privately to your
   device. Open it in a browser within five minutes. The QR code and the
   copied link share one pairing attempt. Keep both private.
3. Compare the six digits on both screens. Click **Allow** on your Mac
   only for your own matching request. Choose **Deny** for a mismatch or
   unexpected request.
4. Check the title on your phone. Tap the terminal to type. To check
   earlier output, tap **History**. Choose **Stop Sharing** from the
   Mac menu bar’s phone icon when you finish.

[Remote Control on the other device](#use-the-pane-on-your-phone) ·
[Reconnect](#reconnect-after-a-drop) · [Stop sharing](#stop-sharing) ·
[Limits](#limits) · [Troubleshooting](#troubleshooting)

## What you need

Each share uses one of two addresses. AkiTTY can download the tunnel program
when you first share. To prepare it in advance, see
[Install cloudflared](#install-cloudflared).

**Temporary address** is the default. AkiTTY asks Cloudflare for a new
`*.trycloudflare.com` name. You do not need a Cloudflare account. That name
works only for this share, and publishing it can take several minutes, up to
30 minutes. Restarting the share starts the wait again.

**Your own domain** is optional. If the domain is already on Cloudflare, set
it up once and later shares use that hostname and are ready at once. Nothing
answers there while you are not sharing. Only one phone uses that address at
a time; another phone gets a temporary address. See
[Use your own address](#use-your-own-address-optional).

[![Remote Control addresses. The default is a new trycloudflare.com name for each share, with no Cloudflare account. Your own domain is set up once and reused. Both go from AkiTTY through an outbound cloudflared tunnel and Cloudflare to the browser, and you still click Allow.](images/akitty-remote-addresses.svg)](images/akitty-remote-addresses.svg)

## Share a pane

1. Click in the terminal pane you want to use from the phone.
2. Choose **Shell → Share Pane to Remote Control…**. You can also press **⇧⌘P**, type
   `remote` (or `phone`, `qr` or `cloudflare`), and choose **Remote Control…**.
3. Wait for the QR code. AkiTTY checks the address before displaying it.
   Cloudflare can take up to 30 minutes to publish a temporary address.
   Restarting the share restarts the wait. You can close the panel
   while you wait. It reopens when the code is ready.
4. Check the panes listed under **Shared panes**. Scan the single-use QR
   code, or click **Copy Link** and open the link on the other device, within
   five minutes and compare the six digits as described in
   [First connection](#first-connection).
5. After approval, look for **Phone connected** on the Mac. The phone
   starts on the first pane you added. [Use the pane on your phone](#use-the-pane-on-your-phone).

## Choose panes and phones

When several phones are shared, each panel is titled with its phone, for
example **Remote Control — Phone 2**, and its buttons read **Allow Phone 2**
and **Deny Phone 2**. With one phone the panel reads **Allow** and **Deny**.
Approving takes a click: **Return** never approves a phone. Panels open
slightly offset from each other so you can see them all.

If a share fails, its panel keeps **Retry** for the panes it still holds.
Sharing its last pane elsewhere closes that panel. When all four phone
numbers are taken, a new share reuses an ended panel first. If only failed
panels are available, it replaces the lowest-numbered one.

Use **Shared panes** in the panel to choose which panes that phone can
see, up to 16. Each pane has a checkbox labelled with its current title
(**Terminal** when it has none). Tick a pane to add it to the share; untick it
to remove it and revoke access immediately. The checkbox of the only remaining
shared pane is disabled; use **Stop Sharing** to end that share instead. When
16 panes are shared on that phone, unchecked boxes are disabled. With several
phones shared, panes on another phone are listed unchecked and disabled, with
that phone's number after the title, for example **zsh — Phone 2**. A pane can
be on only one phone at a time, so you cannot tick a pane that is on another
active phone. The phone starts on the first pane you added.

For persistent workspaces, the Mac shows **Local** or **SSH**, the workspace
name and the pane number. Check the SSH destination on the Mac before sharing.
Hover over a truncated row to see the full label. The phone adds **SSH** to
the terminal title. The shell itself can show your account or host in the
title, output or History.

Share each pane explicitly. A split you create later
stays private until you add it. Sharing a persistent shell can expose output
from before you attached, including through **History**. Stopping the phone
share leaves the shell running. Detaching the Mac, losing its connection,
a stale screen or shell exit removes that pane. After reattaching or recovering,
add the pane again. The phone uses the Mac’s existing SSH connection and
cannot attach to a detached workspace or open its own SSH connection.

While a share is active, the Shell menu changes:

- **Share Pane to New Remote Control Session…** shares the focused pane with a
  different phone. The command is disabled if 4 phones are connected or the
  pane is already shared or unavailable.
- **Add Pane to Remote Control** gives the phone the focused pane. With one
  phone, it is disabled if the pane is already shared, 16 panes are shared, or
  the pane is unavailable for sharing. With several phones, **Add Pane to Remote Control**
  lists **Phone 1** to **Phone 4**; each entry adds the focused pane to that
  phone and is disabled when the pane is on a phone, that phone has 16 panes,
  or the pane is unavailable for sharing. The panel's checkboxes also
  add panes when several phones are shared. The palette's **Add Pane to Remote Control**
  works with one phone only.
- **Show Remote Control…** opens the panel and never adds a pane. With several
  phones, **Show Remote Control…** lists **Phone 1** to **Phone 4**; opening Remote Control
  shows every phone panel, and the first takes the keyboard. The palette's
  **Remote Control…** does the same during a share.
- **Stop Sharing** ends the share. With several phones, **Stop Sharing** lists **Phone
  1** to **Phone 4** to stop one phone, and **Stop All Sharing** stops every
  phone.

## Share a detached workspace

Use this when the workspace is running in the background with its window
closed. If the workspace is open, choose **Shell → Current Workspace → Detach Workspace**
first. Detaching removes its panes from an existing Remote Control session.

1. On the Mac, choose **Shell → Share Detached Workspace to Remote Control…**. Leave the
   SSH host blank for this Mac or enter the [SSH host](USER_GUIDE.md#use-an-ssh-host)
   where the workspace runs. Choose **List Workspaces**. For an SSH workspace, the Mac connects
   to the host and relays the selected panes to your phone.
2. Choose an available workspace and click **Choose Panes**. Busy and
   finished workspaces are omitted. The helper must support workspace IDs
   and layouts. The Mac reserves the entire workspace while you choose.
   Setup allows two minutes. Cancelling releases the reservation.
3. Check the tab and pane numbers you want the phone to access. Initially
   all are unchecked. Click **Start Pairing**. Scan the QR code, compare
   the codes and approve on the Mac. Only checked panes are available,
   including their recent output. The share cannot accept agent requests.
4. Use the **Background workspace** label in the panel or menu bar to check
   the destination. This share uses one phone slot. To change its pane list,
   stop and pair again. The workspace stays busy until you release it.

**Stop Sharing** disconnects the phone and leaves the workspace detached.
**Open on Mac** ends sharing first and opens the whole layout using the same
shells, including panes the phone could not see. If opening fails, use
**Attach Workspace…** to check the workspace and reconnect. AkiTTY does
not start a replacement shell. Losing the connection, a selected pane
exiting or a selected screen going stale ends the whole background share.
After sleep or quit you need to pair again, and also after a lock unless
[**Keep sharing for up to 72 hours**](#keep-sharing-for-longer) is checked.

## See what is shared

Closing the panel hides it; **sharing continues**. While a share is active:

- A phone icon stays in the menu bar. Its menu shows the state and the number
  of shared panes, and can show or stop each phone, or stop all sharing.
- Each shared pane in a terminal window has a phone mark in its top-left corner, and its tab has a
  phone badge. VoiceOver reads both.
- The panel opens again by itself when a phone waits for your approval or its
  share fails. It never takes the keyboard when it reopens. Closing a panel
  while its phone waits is the same as **Deny**.

## Use the pane on your phone

On a phone or tablet, the selected pane opens in **Text**. You can select
the text, and lines wrap to fit the screen. Tap **Screen** in the top bar to
see the exact layout on the Mac. Tap **Text** to switch back. The page
remembers your choice for each pane until you remove the pane or reload the
page.

A computer opens in **Screen**, even if it has a touch screen, unless the
shorter side of its browser window is under 600 CSS pixels. **Split** and **Grid**
always use **Screen**. Double-tap a tile to return to **Single** and use
the view button again.

**Text** stays selected when Vim, htop or a full-screen agent starts. These
programs draw a fixed layout that wrapping can break, so tap **Screen** when
the layout matters.

| To do this | On the phone |
| --- | --- |
| Follow two jobs | Tap the title, choose **Split**, and rotate to landscape for side-by-side views. |
| Check several jobs | Choose **Grid** with three or more panes shared. Tap the tile you want to control. |
| Read a wide line | Double-tap a tile to expand it. Use **Text** to wrap the line. Swipe sideways inside a wide table or box. |
| Copy a result | In **Text**, long-press a word to start selecting. For earlier output, tap **History**. |
| Send a command | Check the focused pane’s title, then tap the terminal to type or choose **Paste**. |

[Keyboard](#type) · [Zoom](#zoom-and-move-around) ·
[History](#read-and-copy-earlier-output) · [Paste](#paste) ·
[Agent control](#when-an-agent-controls-the-pane)

### Switch panes

When more than one pane is shared, the title button ends with **▾ 1/3**. A
pane without a title is shown as **Terminal 2** (its number). Tap the title
button to open the pane list. Each row shows the pane's title and, when they
apply, **Agent** and **Exited** badges; the current pane is marked. Pick a
different pane to switch, pick the current pane to just close the list, or
tap **Close**. With only one pane shared, the title is not a button.

Choose a layout in the pane list.

- **Single** fills the display with the focused pane. This is the default.
- **Split** shows two panes stacked in portrait or side by side in landscape.
- **Grid** appears with three or more panes and shows up to four at once.

Tap another tile to focus it. The blue border marks the pane that receives
keystrokes, Paste and History. Double-tap to expand a tile to Single, or tap
the focused tile’s title. Use the pane list to bring other panes into view.
The layout leaves terminal dimensions on the Mac unchanged. Background tiles
refresh in turn and stop updating when the page is hidden. **Mac scrolling**
means the Mac is viewing scrollback. **Tap to view** means the screen is
too large for a preview.

When more than one pane is shared, narrow **‹** and **›** buttons appear on
either side of the title. They switch to the previous or next pane in list
order, wrapping around. A horizontal swipe across the top bar also switches:
swipe left for the next pane, right for the previous one. Swipes that start on
**Fit**, the **Screen** or **Text** button, **Paste**, or **History** are ignored.

Switching panes restores that pane's **Screen** zoom and resets the pan position.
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

In **Text**, pinch to change the text size from 10 to 24 px. The text wraps
again as you pinch. **Fit** restores the starting size of 14 px.

**Text** joins lines that the terminal wrapped at the edge of the Mac pane.
It keeps line breaks the program printed. If an agent added its own line
breaks, paragraphs can look uneven. Tables and boxes keep their layout
and scroll sideways as a block.

**Text** shows only the live screen. At the bottom, it follows new output.
In a full-screen program, it follows the cursor when the program shows one.
Scroll up to stop following. A **Latest** button appears. Tap it, or type,
to follow new output again. While you select text, the phone holds updates.
Clear the selection to see the latest output. If you scrolled up, tap
**Latest** to resume following. Lines that leave the live screen move to History.

In **Screen**, pinch to zoom up to 4× around the point between your fingers.
Drag to pan. The view follows the cursor while zoomed in or typing with the
on-screen keyboard, unless you panned within the last 3 seconds. **Fit**
restores the full width.

In either view, **Fit** appears only when there is something to reset.

### Read and copy earlier output

Tap **History** in either view to see recent output as plain text without
colours. History joins lines the terminal wrapped and keeps line breaks the
program printed. It shows up to the last 200 lines of the selected pane
(at most 16 KB).

Long-press to select and copy part of the text, or tap **Copy All**. Tap
**History** again to refresh, at most once every 2 seconds across all shared
panes. **Done** returns to the live screen and stops waiting for any refresh.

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

If an SSH permission review is pending for the pane, the Mac also rejects
phone typing and pastes until the review is resolved. The phone receives a
notice. It cannot approve the request.

### Reconnect after a drop

After you approve a share, the phone can come back at any time until the
share ends. If it sleeps, or you switch apps, change networks or reload the
page, open the page again and it reconnects by itself. No new QR code or
approval is needed. The tunnel stays open while the Mac waits.

While you use the page, it asks the browser to keep the phone's screen on.
After 10 minutes without a touch or key press, the phone can sleep as usual.
Some browsers and power-saving modes refuse this request. The phone may then
sleep sooner, and it still reconnects when you wake it.

Until the connection returns, the phone keeps the last screen visible but
dimmed and shows **Reconnecting…**. Typing, Paste, History and pane switching
are blocked. Nothing typed while disconnected is queued or sent later. The Mac
panel shows **Phone disconnected or asleep. It reconnects by itself when the
page is open again.**, with **Stop Sharing** and the shared pane list still
usable.

If the share ended while the phone was away, the phone shows **Session
ended**. If the connection drops before you approve it, the share ends at
once. To share again, choose **Remote Control…** for a new QR code.

### Keep sharing for longer

A share ends 2 hours after pairing, or when the Mac locks or its display
sleeps. To follow a longer job, check **Keep sharing for up to 72 hours** in
that phone's panel. You can check it before or after you approve the phone,
and it applies only to that share.

While the option is on:

- The share can last 72 hours from pairing.
- AkiTTY stops the Mac from going to sleep when idle. The display can still
  turn off. Closing the lid of a laptop, choosing **Sleep**, or a flat battery
  still puts the Mac to sleep and ends the share.
- When the Mac locks or its display sleeps, the phone can watch, read History
  and switch panes, but cannot type or paste. The Mac refuses the input until
  you unlock it.

The phone can still see new output while the Mac is locked. Leave the option
off if the phone might be out of your hands. Turning it off again restores the
2-hour limit, so a share that is already older ends.

## Stop sharing

Stopping one phone leaves the other phone shares running. A phone's share
stops, and its tunnel and `cloudflared` process shut down, when any of these
happens:

- You choose **Stop Sharing** in that phone's panel, or that phone under
  **Stop** in the Shell menu or the menu bar icon. **Stop All Sharing** stops
  every phone. Closing a panel does not stop sharing.
- You click **Deny** on that phone, or close its panel while its phone waits
  for approval.
- In an ordinary share, the last shared pane on that phone closes or its shell
  exits. In a background workspace share, losing any selected pane stops
  the entire share. **Open on Mac** also stops that share.
- The Mac sleeps or you switch users. This stops every phone share.
- The Mac's display sleeps or its screen locks. This stops every phone share
  except an approved one with
  [**Keep sharing for up to 72 hours**](#keep-sharing-for-longer) checked.
- You quit AkiTTY. Every phone share stops together.
- **Stop Remote Control** in the Dock menu stops every phone share.
- That phone disconnects before you approve it, or sends an invalid message.
- The QR code expires before it is scanned, or that phone's session reaches its
  2-hour limit, or 72 hours if you extended it.

The phone then shows **Session ended**. To pair again, choose the command
for your pane or workspace on the Mac and scan the new QR code.

- **Shell → Share Pane to Remote Control…** for an open pane
- **Shell → Share Detached Workspace to Remote Control…** for a workspace running
  in the background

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
If the download fails, click **Retry download**. When an AkiTTY update needs a
newer version than the copy you downloaded, your next share downloads it by
itself. Remove the downloaded copy if you do not want that.

To prepare before you share, open **Settings → Remote Control**. Under
**cloudflared** it shows the installed version and its source, or offers the
download. **Details** has the path. **Remove Downloaded Copy** there deletes only AkiTTY's own copy, including older
versions. It is unavailable while any share uses that copy.

**Option B: install it with Homebrew.** A Homebrew copy is used before the
downloaded one, and you can update it with Homebrew. **Copy** in the panel copies
this command; run it in a terminal, then click **Retry**.

```sh
brew install cloudflared
```

## Use your own address (optional)

A temporary address needs no setup, but Cloudflare can still take many minutes
to publish it. If you have a domain on Cloudflare, you can set up a tunnel once
and use a fixed address that is ready at once.

**Automatic setup.** In **Settings → Remote Control**, under **Phone Address**,
click **Set Up Your Own Address…**. AkiTTY opens your browser so you can sign in
to Cloudflare and choose a domain. It then creates a tunnel and an address on
that domain. The browser sign-in grants cloudflared a certificate, which AkiTTY
deletes from this Mac when setup finishes, fails, or is cancelled. The matching
API token stays listed in the Cloudflare account until you delete it there.

**An existing tunnel.** Open **Use an Existing Tunnel**. In the
[Cloudflare dashboard](https://dash.cloudflare.com/?to=/:account/tunnels),
create a tunnel. Copy the install command it shows, but **do not run it**.
AkiTTY runs `cloudflared` itself, and only while you share. Enter the host name
you want, for example `terminal.example.com`, and paste the command or its token
into **Tunnel token**. Click **Save**. In the dashboard, open the tunnel's
**Routes** tab and add a **Published application** with that host name and the
service URL `http://127.0.0.1:47831`. Do not put Cloudflare Access in front of
it: it would block AkiTTY's own check and the phone. A tunnel AkiTTY created
with **Set Up Your Own Address…** needs no dashboard route or fixed port when set up in 3.0.9 or later.
When correcting a host name, leave the token blank to keep that setup.
Pasting a token switches to the dashboard configuration.

The next share uses this address. To go back to temporary addresses without
losing the setup, choose **Temporary address** under **Phone Address**. This keeps your saved address for later.

Only one phone can use your own address at a time. Other phones get temporary
addresses while it’s in use. If your address doesn’t answer, click **Retry**
to try it again or **Use Temporary Address** to switch for this share.
**Retry** then keeps using a temporary address.

While a temporary share is still waiting, the panel can offer **Set Up Your Own
Address…** or, if an address is already saved and no other share is using it,
**Use &lt;your address&gt; Now**. Sharing keeps waiting until you choose. A background
workspace share does not offer that button.

The token is stored in your keychain. Anyone who has it can answer at that
address, so treat it like a password. **Remove** in Settings deletes it from
the Mac. The tunnel and its DNS record stay in the Cloudflare account; delete
them in the dashboard to make the token useless. The host
name is the same for every share and can be found in public certificate logs.
Nothing answers there while you are not sharing, and each share still needs a
new QR code and your approval.

## How the connection is protected

```text
Phone browser ──HTTPS──▶ Cloudflare edge ──tunnel──▶ cloudflared on the Mac ──▶ 127.0.0.1 (AkiTTY)
```

- **No open port.** AkiTTY listens on `127.0.0.1` only, and only while
  sharing. `cloudflared` makes an outbound connection to Cloudflare, so
  nothing on your network can reach the Mac directly.
- **A new random address each time.** Each phone share gets its own
  `*.trycloudflare.com` address and its own `cloudflared` process, which stop
  working when that share ends. [Your own address](#use-your-own-address-optional)
  stays the same, but it answers only during a share.
- **Encrypted between the Mac and the phone.** The QR code carries a random
  secret after `#` in its link. Browsers do not send that part, and the phone
  page never sends it either. Both sides derive the keys from it with
  HKDF-SHA256 and encrypt the screen, History, pane titles, typing and pastes
  with AES-256-GCM. Every connection uses new keys. Cloudflare carries the
  encrypted data but does not have the keys.
- **One-use pairing.** To pair, the phone sends a token derived from the
  secret, which does not reveal the secret. The token works once and expires
  after 5 minutes.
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
  **Allow** and is revoked when sharing ends. The phone keeps the encryption
  secret in the same place, for the same time. Reconnecting never extends the
  session limit. After approval, a connection silent for 45 seconds is closed; one candidate
  connection may replace it only by sending the token and cookie within 10
  seconds.

**What encryption does not cover.** Cloudflare delivers the phone page to your
browser. Reading or logging the traffic does not reveal the session, but
someone able to change that page on Cloudflare's servers could make it leak
the secret. Cloudflare can also see the 6-digit code and pairing token, when
data is sent, and how much. Anyone with the QR code or copied
link can try to pair before you do. Avoid shared clipboards and public chats.
If you suspect the link was exposed, stop sharing and start again. Do not
share output you could not risk exposing.

## Limits

| | Limit |
| --- | --- |
| Panes shared at once | Up to 16 per phone, chosen on the Mac |
| Background workspace | One detached workspace per dedicated share, up to the workspace’s 8 panes |
| Phones at once | Up to 4, each with its own share |
| Phones per share | 1 |
| Pane on more than one phone | Not allowed. A pane is on one phone at a time |
| Session | Ends 2 hours after pairing, or 72 hours if you check **Keep sharing for up to 72 hours** |
| QR code or copied link | One use, valid for 5 minutes, per phone share |
| Text | Live screen only, 10–24 px (14 px by default) |
| Screen | Up to 4× zoom |
| History | Up to 200 lines after joining wrapped rows, at most 16 KB, once every 2 seconds across that phone's panes |
| Paste | 16 KB, 2 per second |
| Typing | 64 inputs per second |
| Pane switches | At most 4 per second |
| Reconnect | Any time before the session ends; nothing typed while disconnected is sent later |
| Not available from the phone | Approvals, resizing the pane, scrolling back beyond History, attaching a workspace |

Switching views does not resize the pane on the Mac or change what you share.
In **Screen**, a wide pane can make the text small on the phone.

## Troubleshooting

| What you see | What to do |
| --- | --- |
| **Remote Control uses cloudflared to create a Cloudflare tunnel…** | `cloudflared` was not found. Click **Download cloudflared**, or run `brew install cloudflared` and click **Retry**. |
| **The cloudflared download failed its Cloudflare signature check** or **…is damaged or does not match the pinned release** | The download was not the expected file. Click **Retry download**, or install with Homebrew. |
| **Waiting for Cloudflare to publish the address…** for several minutes | Cloudflare is publishing new addresses slowly. A temporary address can still take many minutes. Leave it waiting. Stopping and starting again gets a new address and restarts the wait. After 30 seconds AkiTTY offers **Set Up Your Own Address…** if you have a domain on Cloudflare. |
| **cloudflared can't connect to Cloudflare. A firewall or VPN may be blocking port 7844.** | cloudflared has not registered a connection to Cloudflare. Allow outbound UDP or TCP port 7844, or try another network. |
| **AkiTTY can't look up the address. A firewall or VPN may be blocking DNS lookups.** | AkiTTY could not reach the name servers or the public DNS resolvers. Allow DNS (UDP port 53, and HTTPS to 1.1.1.1 and dns.google). |
| **The address exists, but it doesn't reach this Mac yet.** | The name is in DNS, but this Mac's `/ready` check did not succeed. Leave it waiting, or check that a firewall is not blocking cloudflared. |
| **Cloudflare did not publish the tunnel address within 30 minutes. Try again.** | Check the Mac's internet connection and click **Retry**, or try again later. Networks that block outbound connections to Cloudflare stop quick tunnels. |
| **… did not answer. In the Cloudflare dashboard, check that this tunnel publishes it…** | Check the route's host name and service URL, and that Cloudflare Access is not in front of it. Click **Retry**, or **Use Temporary Address** to share now. |
| **Cloudflare did not accept the tunnel token…** | The token is wrong, or its tunnel was deleted. Copy the token again from the Cloudflare dashboard and save it in **Settings → Remote Control**. |
| **Port 47831 is in use by another app…** | Only a tunnel you set up in the Cloudflare dashboard, or with AkiTTY 3.0.8, needs this port. Quit the app that uses it, or click **Use Temporary Address**. To stop needing it, remove the address in Settings and click **Set Up Your Own Address…**. |
| **The Cloudflare tunnel stopped. Try again.** | `cloudflared` exited, often because the network dropped. Click **Retry**. |
| A workspace pane is missing | For a background share, check the selected panes and start a new share to change them. Otherwise attach on the Mac and wait for a live screen. If the SSH connection dropped, reconnect on the Mac and share the pane again. |
| History is unavailable for a workspace | Older running helpers may lack History. You can keep using the live pane. Upgrade the workspace helper when you can safely restart it. |
| You can’t scan the QR code | Click **Copy Link** next to the code. Open the complete link, including everything after `#`, in the other device’s browser. |
| The phone shows **Error: invalid or expired** | The pairing link was already used or is older than 5 minutes. Stop that phone share and start again for a new code. |
| The phone shows **Error: too many attempts** | Wait a moment, then stop that phone share and start a new one. |
| The phone shows **Reconnecting…** | The phone slept, switched apps, changed networks, or reloaded the page. Keep the page open; it reconnects without a new QR code. If it takes more than 2 minutes, check that the Mac is awake, online and still sharing. |
| The phone shows **Session ended** with **Scan a new QR code on the Mac to reconnect.** | The session reached its limit or ended while the phone was away. Choose **Remote Control…** on the Mac and scan a new code. |
| The phone shows **Your Mac is locked. You can watch but not type.** | Unlock the Mac to type from the phone again. |
| The phone shows **This page was replaced by another connection.** | Another page replaced this connection. Continue in that page, or stop that phone share and start a new share. |
| A pane cannot be added to a phone | The pane is on another active phone, that phone has 16 panes, or the pane is unavailable. Check the Mac connection and whether another phone owns the pane. |
| **Phone disconnected or asleep. It reconnects by itself when the page is open again.** on the Mac panel | Wake the phone and open the page, or click **Stop Sharing** to end that phone's share now. |
| **The Mac is showing scrollback. The phone view is paused.** | Someone scrolled the pane back on the Mac. Scroll to the bottom on the Mac to resume. |
| **Input is arriving too fast; some input was dropped.** | Typing or pasting exceeded the limits above. Send it again more slowly. |
| **Switching panes too fast.** | Wait a moment, then pick the pane again. The phone stays on the current pane. |
| Text is too small on the phone | Spread two fingers to enlarge the text. In **Screen**, tap **Text** to wrap lines to the phone’s width. |
| Paste does nothing | Allow clipboard access when the browser asks, or use the paste sheet. |

For how Remote Control is built and tested, see
[Architecture: Remote Control](ARCHITECTURE.md#remote-control).
