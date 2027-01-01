# AkiTTY architecture

AkiTTY's native macOS app combines the independently authored `akitty-vt` Rust
terminal engine, Rust PTY sessions, a Swift/AppKit interface, CoreText/Metal
rendering, and Rust command-palette ranking. Windows and Linux are reached
through the separate AkiTTY Web browser terminal. All of AkiTTY's own source is
MIT licensed.

The product focus is visible, human-controlled AI agent workflows:
program-reported identity, trusted-host execution approval, and observable
terminal sessions. These controls govern input through AkiTTY's host boundary,
not operating-system process permissions. The native app uses a bounded OSC 7501
record model, an opt-in same-user Unix socket, the bundled `akitty-agent`
client, and a private bounded event store. One per-pane approval queue serves
local command requests, Siri and Shortcuts, and supported Claude Code and Codex
permission prompts. The app owns the approval decision: approved command
requests queue exact terminal input, and hook integrations return an allow or
deny decision to the agent. An explicit **Always Allow** choice for a Bash hook
stores a fingerprint of the agent, command, and reported directory in app
preferences. [Agent contracts](AGENT_NATIVE.md) ·
[Shell integration and host control](AGENT_WORKFLOWS.md)

## Contents

- [Components](#components)
- [Design decisions](#design-decisions)
- [Terminal engine](#terminal-engine) · [PTY pipeline](#pty-pipeline) · [Persistent workspaces](#persistent-workspaces) · [Remote Control](#remote-control) · [Native rendering](#native-rendering) · [Kitty graphics](#kitty-graphics)
- [Compatibility scope](#compatibility-scope)
- [macOS app surface](#macos-app-surface) · [AkiTTY Web](#akitty-web) · [macOS folder opening](#macos-folder-opening)
- [Named window layouts](#named-window-layouts) · [zsh command history](#zsh-command-history) · [Selection and input state](#selection-and-input-state)
- [Known limitations](#known-limitations)
- [Verification boundaries](#verification-boundaries)

## Components

| Component | Technology |
| --- | --- |
| AkiTTY native Mac app | `akitty-vt` engine + Rust PTYs + Swift/AppKit/CoreText/Metal. Remote Control supports ordinary panes and attached local or SSH workspaces. |
| Persistent workspace helper | `akitty-workspace` in `akitty-core`: up to eight panes in a named workspace, a per-account daemon, a local socket, and an SSH stdio relay |
| AkiTTY Web | The same Rust engine compiled to WebAssembly + DOM/Canvas |

`akitty-core` composes `akitty-vt` with the shared protocols, authority
primitives, and Unix child cleanup in `akitty-agent-core`; the VT engine depends
on neither host crate. The [contributor guide](../CONTRIBUTING.md) maps these
components to their source, tests, build commands, and generated artifacts.

No Ghostty, Alacritty, or VTE implementation is compiled or bundled. Historical
notices and test origins are documented in the [provenance ledger](../third_party/TERMINAL_ENGINE.md).
The Linux and Windows Tauri desktops shipped experimentally in 1.3.5 were
discontinued and removed; git history retains them. Native and browser behavior
and performance are qualified separately; see [performance](PERFORMANCE.md).

## Design decisions

- **Engine:** `akitty-vt` owns the streaming parser, screens and history,
  protocol modes, mutation events, and keyboard encoder. It has no PTY,
  filesystem, or wall-clock access. [Details](#terminal-engine)
- **PTYs:** Rust owns PTY lifecycle, input backpressure, the grid, and terminal
  protocol events through a bounded two-stage pipeline. [Details](#pty-pipeline)
- **ABI:** v1 uses bounded UTF-8 JSON, integer session handles, explicit buffer freeing,
  version checks, errors and panic containment. Both sides validate dimensions.
- **Native UI:** Swift owns AppKit windows/tabs/splits, IME, text accessibility, pasteboard policy, CoreText rasterization and Metal presentation. A renderer failure switches to a visible software fallback. No GTK/OpenGL code is carried over. [Details](#native-rendering)
- **Window chrome:** stays out of the grid. Tabs share the title bar (full-size content view, hidden title text that
  remains set for the Window menu and accessibility), and the window takes the focused pane's theme background and
  matching light or dark appearance. Pane status is a floating capsule over the pane rather than a reserved row, so
  a status appearing or clearing never resizes the PTY. Its style comes from the message source in Swift: program
  reports are neutral and click-through, and only the core's control record produces the agent style.
- **Clipboard:** reads from terminal applications are denied. OSC 52 text writes need
  user approval by default; the prompt's Always allow choice (restorable in
  Settings) lets later writes through with a status capsule note. Images are
  unsupported, so confirmation never decodes images.
- **Command palette:** Rust ranks native commands through the bounded `command_palette` ABI operation.
  Swift validates the closed command IDs and dispatches native actions, falling back
  to its native catalog on failure. No Node runtime, JavaScript engine, shell bridge,
  dynamic plugin loading, or arbitrary user JavaScript is included.

## Terminal engine

`akitty-vt` owns the streaming parser, screens/history, protocol modes, mutation
events and keyboard encoder. It has no PTY, filesystem or wall-clock access;
hosts supply time and enforce clipboard/process policy. Unicode libraries and
other ordinary dependencies retain their own licenses.
The parser lends printable UTF-8 runs to the terminal, skipping whole eight-byte
words of printable ASCII where a run opens and after each multi-byte scalar. Plain
ASCII uses packed spans on rows or blank suffixes known to own no side records.
An ASCII prefix can wrap in bulk when the first byte cannot extend a grapheme.
With clustering off, a run of wide text can finish a long ASCII suffix in the
same write, stopping at the right margin or the next non-ASCII character.
Recycled rows release their records before a bulk overwrite. Only a single-line
scroll can defer the bottom row's blank fill, which finishes before the host
can read the screen. With clustering off, marks on freshly written plain cells
have private records whose storage is charged as they grow. Shared records
still count once per row.

Ordinary narrow and wide Unicode codepoints use batched cells with each grapheme
class carried into the next pair decision. Insert mode, character-set shifts,
contextual grapheme joins and wide-cell repair retain scalar handling.
A per-terminal 16-slot, fixed-key cache reuses exact cluster break/width analyses;
it has no unbounded map or per-key heap allocation. A synchronized frame whose
exact `?2026l` arrives in the same chunk as its `?2026h` is applied as it arrives,
which a host cannot tell from a replayed queue. Otherwise synchronized output retains
the same bounded action queue, holding printable text as runs in one shared buffer
that replay through the row writer when the queue flushes, and copying deferred
CSIs into recycled records; each item keeps its scalar-action charge against the
queue bound. A CSI whose introducer arrives whole has its ordinary body (prefix,
digits, `;`, final byte) collected in one loop before the byte machine resumes.
The eight-entry cache matches every byte of an ordinary body up to 24 bytes
long. A replacement with the same parameter count updates the values in place
and leaves the parser's scratch storage available for split sequences.

DEC private mode 67 (DECBKM) changes the bytes that the keyboard sends.
A soft reset preserves the mode. A full reset returns to DEL. Web passes
mode 67 to the stateless WASM key encoder in the options word. Bit 12
marks the mode as supplied and bit 13 carries its value. If the caller
omits bit 12, the standalone encoder retains its previous Ctrl+Backspace
mapping. macOS reads the mode from the latest snapshot.

Incoming Backspace and cursor-backward movement normally stop at the first column.
With autowrap enabled, private mode 45 can cross soft line breaks. Mode
1045 can also cross hard breaks and cycle inside the scrolling region.
Neither moves history into the visible screen. XTSAVE and XTRESTORE store
one value per supported private switch. Mouse tracking modes 1000, 1002 and
1003 share the selected event protocol. The saved values exclude screen transitions,
cursor saves and synchronized output, which have separate lifetimes.

DEC private mode 69 (DECLRMM) switches CSI s from cursor save to column
margin selection (DECSLRM). With origin mode enabled, cursor addresses
and reports start at the top left of the scrolling rectangle. By default
carriage return goes to the first physical column when origin mode is
off. Programs can change this with [XTMARGINS](https://invisible-island.net/xterm/ctlseqs/ctlseqs.html).
Resizing resets enabled column margins to the full width.

A partial-width scroll moves only cells in the rectangle. It leaves row
IDs, history, image anchors and the two side panels in place. A double-width
character spanning a cut is cleared as a unit. A wrap within those columns
does not join whole rows during selection or reflow. Whole-width scrolling
still uses the regular row and history path.

DEC status queries describe a virtual terminal with no printer, writable
user-defined keys, locator, macro storage or DEC multi-session support.
These replies do not inspect the host. The engine distinguishes fixed
ANSI modes from unknown modes in DECRQM replies. OSC palette and dynamic
colors use [X11 channel notation](https://xorg.freedesktop.org/archive/current/doc/libX11/libX11/libX11.html).
For example, `#f00` sets red to 240 and `rgb:f/0/0` sets it to 255.

## PTY pipeline

Rust owns PTY lifecycle, input backpressure, grid, and terminal protocol events.
Each PTY is a bounded two-stage pipeline. A reader thread owns every `read(2)`
and a worker thread owns the model, replies, writes, resize and child status, so
no read runs with the terminal state held and no parse waits on the kernel.
Each PTY has four read slots. The reader reserves a slot under the ring lock,
then allocates its 64 KiB buffer outside the lock on first use. Returned slots
keep their buffers for reuse. A quiet pane can use one buffer, and a sustained
burst can use all four. Ownership moves between stages without copying the
read. When the parser falls behind, the reader waits for a free slot.
The reader fills a slot with the bytes currently available. It publishes
the slot when full or on would-block, EOF or a read error. macOS hands a PTY master at most
1 KiB per read, so a slot holding less than 1 KiB is published on its first
would-block: a prompt, bell or query still arrives with the reads that produced
it. A saturated stream instead bridges the writer's refill gaps: 16 immediate
re-reads, then 1 ms polls while the parser still has published bytes, within
3 ms per slot. The parser interrupts a bridge through a ring-owned idle pipe the
moment it runs dry, and a stop or hangup publishes at once, so bridging only
overlaps parse time and never delays an idle terminal. Bytes gathered before a
failure are applied before it is reported.
With the Ultra throughput setting, a saturated reader also needs one of two
process-wide turns, first in, first out, for each 64 KiB slot (`turns.rs`).
It publishes what it has read before it waits, holds no ring slot while waiting
and gives the turn up before it sleeps in a bridge or for the parser. A stop or a
switch to Standard ends the wait within 10 ms, and after 50 ms it reads without a
turn. A turn that starts 200 µs late means other work competes for the CPU, so a
third reader is admitted for the next 25 ms. Exit and close drains never wait for a turn. [Measurements](PERFORMANCE.md#ultra-throughput-with-several-busy-sessions). The
worker applies at most one ring (256 KiB) per pass, with each model lock covering
at most 8 KiB, so input and resize keep their turn, and it wakes the host once
per applied batch rather than once per parsed chunk.
Session state is mutex protected; logical serialization does not assume
DispatchQueue calls stay on one OS thread. A close or child exit ends the reader
with a bounded drain, and a hangup or read failure still flushes its tail.
On Linux the slave can close between a readability notification and the
last read of a batch. If that read returns `EIO` without earlier evidence
of exit or hangup, the reader checks the same master for `POLLHUP` once
with a zero timeout. Without confirmation it reports the original error.
Shutdown sends HUP, then KILL if needed, with 300 ms and 700 ms
reaping deadlines. Each phase looks up the current foreground group again
in case a hangup handler switched jobs. It signals the foreground and
shell groups once each if distinct, excluding the host group. The worker targets the
child directly if neither group delivery covers it or its group is unknown.
A shell can print from a hangup handler after the reader has finished.
During explicit close the worker discards at most one 8 KiB nonblocking
read per reap poll. It checks the deadline between reads and waits up to
10 ms for a refill after a successful read. A timeout keeps the next
idle wait interruptible. A readiness event without data returns the
worker to a timed sleep, so a hung-up descriptor cannot keep it busy.
After eight consecutive reads the worker pauses for 1 ms to bound CPU
use. A refill wait of at least 1 ms ends the burst. Both waits use the
remaining grace period.

On natural exit the reader drains up to 2 MiB within 450 ms. Short reads
consume only the bytes they return. A busy parser can delay a read within
that deadline. The reader waits for two quiet intervals of 20 ms each,
allowing 100 ms per interval after a terminal reply reaches the PTY. Each
new reply resets the quiet count. The parser holds a read slot until it
finishes flushing that batch of replies. All final writes and waits share
the worker's 500 ms budget. A partial write resumes at the first unwritten
byte of the reply. The worker discards queued user input. Explicit close
stops further replies and has a separate 100 ms drain before child cleanup.

If macOS delays reaping, one shared reaper retains
ownership, with a 64-child limit including pending cleanup. Swift marks a
session closed before calling Rust cleanup and releases its lock, so late UI
events cannot block the main thread behind child termination. Repeated view
shutdown requests wait for the same cleanup. Close/quit confirmations are
guarded, asynchronous window sheets; Cancel and Escape preserve the session.

## Persistent workspaces

A named workspace owns a layout and one to eight `akitty-core::Session`
instances in a per-account daemon. Each pane has its own PTY, grid, scrollback,
input lease, revision and stable number for the lifetime of that workspace. The
macOS app starts the bundled helper locally or connects to a Linux helper
through OpenSSH stdio. The helper relays versioned, length-prefixed requests to
a Unix socket in a private user directory. The daemon verifies peer ownership
and reserves the socket with a process lock. Workspaces use the same VT and
native renderer as ordinary terminals.

`akitty-workspace --version` and `--capabilities` read the installed build
without resolving a socket, starting a service or looking up a workspace.
The latter reports the build's maximum capacities. The app reads the effective
limits from the running daemon's `hello` on each connection. That daemon may
predate the installed executable or have less capacity.

The daemon reserves capacity before starting each shell outside the registry
lock. The account limit includes pending launches and exited panes retained
for review. The daemon calculates it once at startup using the soft limit on
open files. It reserves 22 descriptors for standard streams, the lock, the
listener, an incoming connection and 16 extra clients. Each pane gets a
budget of 14 descriptors for the PTY, workers and up to four connections.
On macOS the helper also checks that it can allocate the last budgeted
descriptor before accepting clients. A low hard limit can leave fewer
usable descriptors than the reported allowance. The result is capped at
32 panes per account and eight per workspace.
The daemon allows one shell attempt even if the allowance is very low or
unreadable. These are upper bounds. Shell launch needs temporary descriptors
for standard streams and process creation. If open clients or concurrent
launches exhaust the allowance, the daemon refuses the new pane and leaves
existing shells in place.

For each real PTY the core reserves child cleanup and allocates all wake
pipes and both threads before spawning the shell. The reader starts with
both PTY ends open. The model worker waits for a single handoff and exits
if the launcher drops its sender. A failed launch releases the reservation.
A later user action can retry initialization if the shared child reaper
could not start. After a successful spawn, teardown joins the reader and
initiates child cleanup before closing the master. Startup files of earlier
shells can still have run when a multi-pane preset fails partway through.

New panes use the original shell, starting
directory, integration and scrollback settings. Terminal-reported paths
cannot change those launch settings. Each session drains its PTY and
handles terminal replies while detached.

The picker uses a random workspace ID for the lifetime of the group.
Closing a pane never changes that ID. A fresh group that reuses the name
must be selected again. The ID is independent of the per-pane identities
used for local approval and of the app's temporary Shortcuts references.
The picker reports the age of the last pane creation or output, regardless
of attachment. Snapshot reads and layout changes do not reset that age.

Agent Overview counts the panes in open windows. Its refresh timer never
lists detached workspaces. The explicit **Local Workspaces…** action opens
a separate connection to the existing local daemon. The app checks peer
ownership and verifies the running helper against the bundled build or the
distribution identity. This channel accepts only version 1 `hello` and `list`.
It cannot open sibling channels, start a daemon or contact an SSH host.
Selecting **Attach** uses the normal attachment and review checks and
preserves the last host preference. **Show Window** rechecks the window,
name and workspace ID before focusing it. If the window changed or closed,
the user must choose again.

From a disconnected window, the host confirms the original machine
before listing and filters to the original name and ID. The helper checks
the ID again at attachment. A legacy session without that ID uses the
general picker. An identified session never falls back to matching a name
alone. The picker clears local review on every selection change and checks
the current selection against the row it enabled. Shortcuts never offer
review. Only a successful mount or a matching live window retires the
corresponding last-screen copies. Showing a live window preserves its
existing review setting. Closing the source cancels an outstanding check.

The native app keeps up to 256 optional pane labels in memory, keyed by
host, workspace name, workspace ID and pane number. Labels survive a detach
within that launch and disappear on confirmed pane or workspace removal.
Only the tab chip, workspace bar and Agent Overview consume them. The
window title, session identity, approval dialogs, history, Shortcuts,
diagnostics and helper protocol remain independent of these labels.

The two optional named layouts reuse the same three- and five-shell
creation requests. The app checks temporary label capacity before launch,
then assigns all names together by stable pane number after a successful
mount. A concurrent edit or a change in capacity leaves the labels alone
and the shells open. A label failure cannot retry workspace creation.

An explicit choice in the label editor saves one label to the Mac.
The lookup key combines a SHA-256 digest of the host, workspace name
and lifetime ID with the pane number. The digest provides no authority.
The snapshot includes the user-entered text in plain text and an expiry
30 days after saving. It holds up to 256 entries and 128 KiB. Reads
ignore expired entries. Launch, edits and the running app's 30-second
maintenance timer remove them. The timer only schedules file work when
a saved label expires.

The label store and request archive share the bounded file primitives
in [PrivateMetadataFiles](../macos/Sources/AkittyKit/PrivateMetadataFiles.swift).
The label store uses a separate serial queue, writer lock and owner-only
directory under Application Support/Akitty/pane-labels. Neither loading an
empty store nor editing a temporary label creates a file. A committed
change replaces the snapshot atomically. A pending file left by an
interruption is discarded. Confirmed removal and edits share queue order.
Quit waits asynchronously for up to two seconds for user changes and
cancels before terminal shutdown if they stall.

Each workspace tab summarizes the host's pending review queues and
screen states by pane number. The same counts feed the workspace bar.
The hint has no action of its own and stays separate from program
sprites. On a disconnected tab the last-screen notice replaces every
count. Otherwise pending reviews take precedence over errors, stale
screens and exits. The tooltip and accessibility label retain the details.
Only current panes contribute program activity. An unseen completion
mark requires a still-live source, and one pane's completion report
cannot mask another pane's ongoing work.

One data connection owns the entire workspace. Requests name an explicit
pane after layout negotiation. The daemon validates that every live or
retained pane occurs exactly once, each tab has a focused pane, and the
selected pane is one of those focused panes. The app coalesces changes to
focus, tab order and divider positions over 150 ms and saves them on a serial
queue. It sends current geometry before adding or ending panes and flushes
pending geometry on a normal detach. A sudden disconnection can lose
unacknowledged changes. An interrupted structural edit is never retried.
Reattaching reads the authoritative layout and starts each pane with a
full snapshot before requesting revision-based updates.

Closing a workspace window or its last tab detaches the group. After
confirmation, closing a subset ends just those shells. **End Workspace**
removes the entire group. Exited shells retain their status and output for
review and resizing until the user removes the pane or workspace. An older
helper can still serve a single pane. An older client cannot attach to a
multi-pane workspace through the single-pane operations.

The native view admits up to 64 requests on its serial workspace input queue.
If the queue fills during a resize, the view remembers that a resize is due
and recomputes the grid and cell pixels when a slot opens. Input rejected
by the queue still reports an error and is never retried.

New local workspaces default to a single shell. A separate negotiated
operation offers three or five shells, all from the same trusted launch
settings. The registry reserves the name and the entire group against
the account limit in one lock acquisition. Shell launch runs outside
the lock. Each reservation counts toward the limit for other launches
and pane additions. A failed launch stops and joins the preceding PTY
workers before releasing the reservation. Side effects of shell startup
files cannot be rolled back. A successful launch does not imply an idle
prompt or even a still-running shell.

The app validates the returned geometry before binding any review
channels. Each reviewed pane has its own identity. A client that cannot
mount the complete group drops the writer, leaving any committed shells
available for manual attachment. The app never creates replacements,
automatically retries, or implicitly enables review.

Protocol 1 handles terminal rendering, interaction and per-pane find. Its
allowlist excludes agent control, shell identity, `notify_fd`, `find_matches`,
and `find_reveal`. SSH and terminal-only workspaces use this protocol.
For a group close, the daemon revokes the selected channels and wakes
every selected PTY worker before joining any of them. It holds the pane
slots through the last join and collects all cleanup warnings. After
`end` removes the workspace and revokes its attachment, it returns an
empty object or an object with a `cleanup_warning` string. The app closes
the workspace window and shows the warning if the daemon reported a
cleanup problem. The child reaper still owns any deferred cleanup.

An idle connection waits for the start of the next length prefix. The
first read takes up to four bytes, leaving any partial prefix and payload
on one separate transfer deadline. Nonblocking sockets and relay streams
wait for readiness again only when a transfer would block. Replies up to
256 bytes include the prefix in the same write buffer. A larger payload
uses its own buffer. Short writes advance through the same frame without
resending a request.

The Mac app starts local and SSH relays, CLI version checks and Git
helpers on background workers. `Process.forBackgroundLaunch()` installs
a termination handler with no captures. A worker can finish without
running a loop to deliver the [Foundation exit notification](https://developer.apple.com/documentation/foundation/process/didterminatenotification).
This lets the app release the process and streams when their owners
finish with them. Each caller still handles its own EOF, cancellation,
timeouts and status checks.

Current helpers can notify the app of terminal changes over a separate
read-only connection per pane. The data connection issues a single-use offer
scoped to the pane. For a terminal-only workspace on this Mac the app can
open that connection without starting another relay process. It requires
a same-user socket peer whose running code matches the exact valid helper
build on disk. If it cannot establish the match, it uses the ordinary
terminal relay. Neither path changes the writer. Local review workspaces
keep their separately verified sibling connection even when review is off
on the current attachment. SSH keeps its own relay.
The subscriber waits on the session's existing change pipe, with a bounded
heartbeat to keep the SSH relay responsive during silence. The notification
carries no terminal content or approval information. The Swift worker
drains its autorelease pool after each exchange, including idle heartbeats,
so temporary transport and JSON objects do not accumulate until detach.
The app coalesces hints into revision-based snapshots on the data connection.
After a change, the watcher waits until its view starts a snapshot before
asking for another hint. Further changes accumulate in the daemon's bounded
pipe. A one-second timeout lets the watcher check again if a view stalls.
Cancellation wakes a waiting watcher. The view, parser, data transport and
review connections never wait for this acknowledgement.
Detach or end revokes the offer and shuts down the notification connection. A 15-second
data poll is a backstop on an active subscription. Older helpers, or a
failed notification connection, use the existing 250 ms timer. The app
tries once to restore a subscription that had been active. After a Mac
wakes, a compatible watcher that exhausted its retry can subscribe again
on the existing attachment. An active watcher gets one fresh retry. The
retry delay is interruptible and a cancelled watcher cannot restart.

The first persistent pane registers one process-wide observer for Mac
wake notifications. On the main queue it takes a snapshot of weak
references to the attached panes, including tabs in the background.
Each pane checks its writer before resuming updates. Closing a pane or
losing its writer removes it from the group. No wake grants approval or
reattaches an ended session.

All panes observe the lifetime of the same data connection. Input, IME
composition, drops and pastes wait for the first screen. Once a live
screen exists, a failed refresh or a snapshot outstanding for two seconds
marks it stale. Each workspace pane reuses one main-queue timer. Bursts
share a scheduled wake that checks the current request's deadline.
An idle shell has no deadline. This warning leaves the writer and its
bounded input queue intact and triggers no retry. Late refresh errors
preserve a confirmed exit or terminal failure.

A successful revision check clears the warning, even when the screen
is unchanged. While stale, Agent
Overview hides old program reports and marks input ownership unknown.
Host queue counts remain live and a connected review channel can still
reclaim input. Shortcuts and the local pane listing indicate stale data.
Loss of the writer retires refresh sources and review activity across
every tab. The last snapshot remains visible with a disconnected label.
Late callbacks cannot restart polling or turn a lost connection into a
completed turn. Waking the Mac requests a fresh snapshot of each attached
pane and never resends input.

After disconnect the GUI retires unfinished composition, mouse reports
and selection requests. A pane dismisses only its own clipboard or paste
confirmation. Late answers cannot opt out of confirmation. The window
can still show a selectable plain-text sheet for the focused pane's last
visible rows. It uses the existing snapshot, with a 256 KiB UTF-8 limit
at a character boundary and a host-owned truncation notice outside the
text. Screen rows remain separate because snapshots omit soft-wrap
metadata. Only an explicit attach can recover the helper's scrollback.

Each persistent tab has one horizontal sequence of columns. Each column
holds either a pane or a vertical sequence of panes. This limits the
split tree to two levels, with up to eight leaves across all tabs. A
column with one remaining pane collapses in place. The helper owns the
[layout](ABI.md#workspace-layouts). A client without support for rows
cannot reserve the writer for a stacked workspace.

Each split keeps its last measurable divider shares with the ordered pane
IDs. New rows use the nearest integer to the mean height weight within
the column. New columns use the same rule for widths across the tab.
The app checks the committed layout before mounting the new pane. If
the user switched panes, opened Find or dragged a divider while waiting,
the app applies the structural change to the newer selection and shares.
The next layout save carries those edits without repeating the launch.
Hidden tabs can have zero width or height during layout. Their saved
shares apply once the split has room. A split records the lengths
AppKit assigned when applying the shares. If the lengths stay the
same, a later save reuses the exact weights so pixel rounding on one
display does not change a layout for another display. AppKit can also
round subviews to a new pixel grid without changing the tab's bounds.
Before resizing or changing backing properties, AkiTTY records new
divider positions on both axes, including edits still waiting for a
save. It ignores frames in a hidden column until the saved proportions
have been applied at least once. After AppKit lays out the new frame,
it restores the column widths and then each column's row heights. This
prevents repeated window resizing from shifting the dividers and keeps
width-only changes from undoing a row edit. PTY resize uses the settled
grid on the next main queue turn, so mounting siblings does not resize
a running shell to a temporary full-window grid.

On this Mac the writer can also retain the last normal window content
size in points with the layout. The app records a resize after a drag
settles and skips full-screen transitions and minimised windows. Before
mounting any panes it limits the saved size to the visible area of the
current display. This avoids an extra resize on reattach that can make
a shell redraw a wrapped prompt over earlier output. The helper keeps
the pair in memory and drops it when a legacy client saves a layout
without dimensions. There is no position, display ID or extra file.

With three or more panes an AppKit divider can redistribute space
across multiple siblings. During restoration each divider temporarily
lowers the holding priority of its two neighbors. The split reinstates
their original priorities before the user can drag a divider again.

Moving a pane between tabs uses the same layout save as a divider edit. The
Current Workspace menu captures the focused view and ordered groups of pane IDs.
Dispatch rechecks both, the writer, any modal review and any structural edit.
The main actor moves the existing pane and rebinds its tab callbacks. The pane
keeps its session, command lease, review channel and Find target. A new tab
appears immediately after the source. A receiving split appends the pane with
the nearest mean share. A nonempty source focuses the next neighbour, falling
back to the previous one. The helper still requires the exact set of existing
pane IDs. A crash before the save commits can leave the previous grouping
intact.

A definite refusal of a new pane leaves the current writer in place.
An invalid creation reply or an unexpected placement ends the attachment.
The next manual attach reads the daemon's committed layout. The client
never repeats the request to find out whether the first one succeeded.

The app discards workspace clipboard escape requests and ignores control claims
in snapshots outside an authenticated, review-enabled attachment.
[Open and attach workspaces](USER_GUIDE.md#keep-a-workspace-running)

### Local workspace approvals

An opted-in workspace starts a shell with the helper's bundled bash or zsh
integration. The signed app uses a local version 2 handshake directly on the
daemon socket. The app and helper verify each other's signing identity using
kernel audit tokens. A same-account connection alone cannot attach.

On each direct connection the app checks the live daemon and the bundled
executable separately. Both must have the `akitty-workspace` signing
identifier, AkiTTY's Developer ID team and the hardened runtime. Checking the
live task by its socket's audit token still works after an in-place update
removes the original executable. If either check fails, the app closes the
connection before sending a workspace request.

The macOS daemon permits three connections per account slot plus 16 extra
connections, up to 112 in total. Each group has one data
socket and up to one notification socket and one control socket per pane.
Even 32 separate reviewed workspaces leave room for listing, startup and
reconnection. On macOS the daemon raises its own
file descriptor soft limit to at most 768 when needed, within the existing
hard limit, before calculating capacity.

The data socket returns to the terminal operation allowlist after the
handshake. Each reviewed pane binds its own socket to the same app process
using a fresh attachment and single-use secret. It carries only review, decision,
reclaim, liveness, receipt and bounded audit requests. The app keeps it
separate from snapshot and image transfers. A terminal-only reattachment
does not bind that socket. Neither the local agent IPC service nor a remote
relay receives a bind secret or a control ticket.

The app shares one queue, review UI and event store across ordinary panes
and opted-in local workspaces. The daemon owns the pending command, input
lease and one-shot authorization. A decision names a fresh random ticket
and cannot replace the command. Identical request IDs and lease counters in
different panes still produce different tickets. At dispatch, the
daemon checks the deadline, socket liveness, original shell process and
executable, foreground process group,
terminal device, kernel directory identity and path, and the integrated
prompt under the model lock. The prompt and shell-reported path alone
confer no authority. A hook decision instead goes back to the calling agent
without PTY input.

Ending one pane revokes its control channel and lease without disconnecting
the other panes. Unexpected control loss ends the app's data attachment.
On data disconnect the daemon revokes all leases and notifications, then
frees the writer slot before closing the paired control sockets. A new attachment still competes
for the single writer. Reclaim also cancels queued requests in the app.
A late close or decision cannot revoke or use a newer lease. The daemon retains bounded
in-memory outcomes to reconcile lost replies. The app records queue
acceptance separately from untrusted completion reports.
Agent Request History shows the current launch's records. A user can
cancel one waiting local workspace request before window reservation,
audit preparation or lease acquisition. The main actor rechecks the
record generation, attachment and waiting state before marking the
request for cancellation. The waiting loop records the outcome. Saved
summaries remain read-only. A permission request can supply a known agent label for local
filtering. The label grants no authority and stays out of the archive.
The time filter uses the original receipt date. Selection uses an internal generation in addition to the
request ID so eviction and ID reuse cannot redirect a stale action. The
receipt lookup checks the original pane instance and validates the record and
control connection again after the asynchronous read.

The optional request archive holds up to 1,024 completions in a separate
snapshot capped at 512 KiB. Its presence records the user's opt-in.
Summaries expire 30 days after receipt. The recorder checks the next
expiry on its existing tick. Loading drops expired records and timestamps
over five minutes in the future before applying the capacity limit. A
late receipt cannot restore a removed summary.
The recorder's serial queue and writer lock protect the private file.
The archive coalesces replacements on a worker, flushes at ordinary quit
and drops unfinished replacements on load. The live record takes precedence
over its summary until eviction. Later receipts can update an existing
summary in place. Loading summaries never populates a request queue, IPC
status record, seen-ID set, approval rule, lease or receipt channel.

Disconnect shuts down the socket and drops the transport's handle. An active
exchange retains it until the last I/O operation returns. A retained pane
therefore cannot keep a detached writer blocked on an unread snapshot, and
no exchange can access a recycled descriptor.

[Layout protocol](ABI.md#workspace-layouts) ·
[Local protocol](ABI.md#local-workspace-control-protocol) ·
[Approval rules](AGENT_NATIVE.md#persistent-workspace-approvals)

### SSH workspace permission hooks

Each Linux pane can opt into a separate [permission channel](ABI.md#ssh-workspace-permission-protocol).
The user chooses a pane and confirms its SSH destination and workspace on
the Mac. The attached data writer prepares a short-lived offer. A second
OpenSSH relay to the same destination consumes it. The app checks the
returned instance and attachment against the writer's offer before
reading a request. The Linux daemon uses the inherited file limit. It permits
four connections per account slot plus 16 extra connections, up to 144 in
total, including room for one waiting hook per pane.

A hook uses the existing Unix socket on the Linux host. It cannot select
a target. The daemon reads the peer PID and account from the socket and
matches the Linux session leader to exactly one shell. A direct match
always takes precedence, including a pane with reviews off.

Claude Code and Codex can launch a hook in a new Linux session. In that
case the session leader's direct parent must still belong to the pane's
shell session. The daemon keeps the leader's and parent's
[procfs files](https://docs.kernel.org/filesystems/proc.html) open until
the review ends. It checks the original processes, their account and
their relationship while waiting and again when delivering the decision.
An unavailable process record or another session boundary ends this path.
Both paths require a live, attached pane with review enabled. The user
must trust the SSH host, account and helper. The daemon cannot attest the
remote executable, reported directory or command. Local signing checks
apply only to local approvals.

AkiTTY shows the remote request through the same human review queue and
records a command digest, a human choice and the delivery outcome separately.
Only a decision for the presented ticket returns to the original hook.
No terminal input, input lease, trusted client token or saved rule is involved.
Neither terminal bytes nor agent activity reports can open a review.
Losing the writer or control connection, detaching, ending the shell or
reclaiming control withdraws unanswered requests. Loss of an acknowledgement
after a choice is indeterminate. The same app launch can query the original
pane's receipt after a new opt-in without repeating the decision.

### Swift App Intents

The Siri settings counter belongs to the running app. Only
`ListTerminalsIntent.perform()` increments it after collecting the list, even
if empty. Entity queries leave it unchanged. It stores only a count in memory
and has no information about the caller or delivery of the reply.

Ordinary terminals use `TerminalEntity` for the ten default App Shortcuts.
The host derives `paneLocation` from the current AppKit window, tab and
split order. Quick terminals have a separate label. Lookups and approval
targets use the app instance and session ID even after a tab moves.
`TerminalReadiness` and `TerminalInputOwner` repeat two of its text properties as
fixed cases that a shortcut can compare. Two more actions wait for an idle prompt
and reclaim input. They run in the background and have no App Shortcut because an
app can declare only ten. Released builds adopt no `ToolIntent`: Apple offers
tools only to development and internal TestFlight builds, and a single tool makes
the App Shortcuts unavailable to Siri. `SiriPreviewTools.swift` adds them, with two
app skills, only when `AKITTY_SIRI_PREVIEW=1`. Reclaiming is never a tool because it has
no confirmation and could revoke an agent's lease by mistake. Tools and skills grant no
permission: the native approval sheet still decides every command.
Four additional App Intents expose workspace panes through
`WorkspacePaneEntity`. The two types have separate queries and identifier
namespaces. Only an ordinary terminal can be a **Request Command** target.
The workspace query lists up to 256 connected panes, using the app instance
and the current view's session ID. An ID expires even when the next
attachment restores the same daemon pane. Reading the last observed state
does not fetch a snapshot or start an SSH connection. Focusing brings the
existing window and tab forward. The foreground attach action accepts no
parameters. It opens the same host and workspace dialogs as the menu and
returns fresh pane references only for that window. It cannot enable agent
requests. See [Siri and Shortcuts](SIRI.md).

## Remote Control

Each command in the custom address setup drains stdout and stderr concurrently,
with a 1 MiB limit per stream. Setup rejects incomplete output. After the command
exits, the runner reads the queued bytes and closes both pipes so a browser
helper that inherited them cannot delay cleanup.

Choose **Shell → Share Pane to Remote Control…** or the palette's **Remote Control…** to
share up to 16 panes with a phone. Local and SSH workspaces require a current
screen and a connected writer whose host matches the target. For layouts,
the attachment also checks the target, writer object and live pane ID. The
Mac revokes sharing on disconnect, stale display, exit or detach. The phone
never opens an SSH connection. Only the Mac panel adds the destination and
workspace identifiers. The phone receives an SSH prefix on the pane title.
Titles and screen content remain shell-controlled.

**Shell → Share Detached Workspace to Remote Control…** starts a background
session on this Mac or an SSH host. `RemoteWorkspaceLease` attaches by workspace ID
with agent requests disabled. It retains the complete opening. Only reviewed
pane IDs get an offscreen terminal view and a screen reader. These views poll
without mounting a window, subscribing to workspace updates or writing sizes.
The pane list is fixed for the share. Every end path releases the writer,
including failure before pairing. A local takeover revokes the phone first,
retires the views and transfers the same opening to the ordinary window
controller. A failed mount discards the attachment. Shells remain in the
workspace daemon. The phone cannot initiate a new attachment.

Workspace History uses the serial input queue and the attached helper’s
bounded `recent_text` call. The reply requires the same socket, pane and
selection generation. Pending SSH permission reviews block phone typing and
paste on that pane. Review decisions remain on the Mac.

Up to four shares run at once, one phone each. A share has its own
Cloudflare quick tunnel, listener, pairing, approval, resume token and panel,
and a pane belongs to at most one share.

`RemoteShare` owns one share: its `RemoteShareSession`, panel, pane map and
tunnel. `RemoteControlController` owns the list of shares and every decision
that crosses them:

- **Numbers.** A new share takes the lowest free number from 1 to 4. A failed or
  ended share keeps its number while its panel is open, and is discarded first
  when no number is free, so Retry always has room.
- **Pane ownership.** Another active share is never robbed of a pane. A failed
  share gives up a pane that another share takes and never takes it back, and is
  discarded when none are left. Retry uses only the panes it still holds. A
  share clears the `TerminalView` callbacks only of panes in its own map.
- **Starting and adding.** Remote Control during a share only shows panels.
  **Share Pane to New Remote Control Session…** starts the next share.
  **Add Pane to Remote Control** needs a target when several shares are active,
  so the Shell menu lists the phones and the palette hides the command.
- **Stopping.** Stop, Deny, expiry and tunnel failure end one share. Sleep,
  session resign, quit, **Stop All Sharing** and the Dock's **Stop Remote
  Control** end all of them, including failed ones. Display sleep and screen
  lock end every share except an approved one with **Keep sharing for up to 72
  hours** on, which becomes view only (see below). Quit
  stops every tunnel in parallel before any terminal closes, so it waits about
  one second in total for `cloudflared` instead of one second per share.
- **cloudflared.** The downloaded copy cannot be removed while any active share
  runs it. A finished download retries every share that failed without it.

Within a share, each pane has an id assigned in insertion order (`1`, `2`, …,
never reused within the share, at most 16). Exactly one selected pane streams
`screen` frames; it starts as the first pane added. Nothing about the panes is
sent before the Mac user clicks **Allow**.

The panel offers every eligible terminal pane as a checkbox under **Shared
panes**. Ticking adds a pane; unticking removes it and revokes access
immediately. The checkbox of the only remaining pane is disabled, as are
unchecked boxes when 16 panes are shared and panes that belong to another
share, which are listed as `<title> — Phone 2`. The section is hidden when the
share fails or ends. While reconnecting, **Stop Sharing** and the list stay
available. Every open panel's list is rebuilt when any share changes.

When more than one panel exists, titles and buttons name the phone, as in
**Allow Phone 2**, and panels open 40 points apart. Allow never has a Return key
equivalent, so a stray key press cannot approve a phone. Closing a panel hides
it and keeps the share. It returns by itself, without taking the keyboard, when
its phone waits for approval or its share fails. `RemoteControlController` posts
`remoteControlChanged` when a phase, a share or a shared pane changes; the menu
bar status item, the pane markers and the tab badges follow it.

The Mac opens an HTTP/WebSocket listener on `127.0.0.1` only while a share is
active, including while `.reconnecting`; each share has its own listener. It
closes when that share stops, for any of the reasons above. The listener
accepts at most 16 connections, times out plain HTTP connections after 10
seconds, and serves one request per connection.
Every request must name the assigned `*.trycloudflare.com` host in `Host`;
`POST` and WebSocket upgrades must also carry the exact `https://` origin. `GET
/ready` is the readiness probe: it requires only the Host match, no origin or
cookie, and answers `204 No Content` with an empty body and the same headers.
Responses carry no-store and restrictive CSP headers; requests that fail the
allowlist receive a generic 403.

**Encryption.** The QR fragment is a random 32-byte secret, base64url encoded.
The phone never sends it. Both sides use HKDF-SHA256 with the secret as input:

| Output (32 bytes) | Salt | Info |
| --- | --- | --- |
| Pairing token | empty | `akitty-remote v1 pair` |
| Phone-to-Mac key | phone nonce, then Mac nonce | `akitty-remote v1 phone-to-mac` |
| Mac-to-phone key | phone nonce, then Mac nonce | `akitty-remote v1 mac-to-phone` |

Each WebSocket starts with one text frame from each side,
`{"t":"key","v":1,"nonce":"…"}`, phone first, with a fresh 32-byte nonce. Every
later message is a binary frame of AES-256-GCM ciphertext and its 16-byte tag.
The GCM nonce is four zero bytes and a 64-bit big-endian counter that starts at
0 for each direction and is not sent, so a dropped, repeated, reordered or
reflected frame fails to open. Fresh keys per socket mean a counter never
repeats under one key. There is no plaintext fallback: a frame that is
malformed or does not open closes that socket with 1002, and a live phone
reconnects with new keys. All messages below, including the hello, are the
encrypted content. `RemoteSecureChannel.swift` and `secure-channel.ts` are
tested with the same vectors.

Cloudflare terminates HTTPS, so it still sees `/pair` (the derived token, the
cookie, the ticket and the six digits), and frame sizes and times. It also
serves the page. An edge that altered the JavaScript could take the secret;
this design protects against reading and logging, not against that. There is no
Diffie-Hellman step: the secret never leaves the two devices, and a page that
could be altered could defeat it too. Someone who learns the secret later and
kept the traffic could decrypt it, so the Mac forgets the secret when the share
ends and the phone keeps it only in `sessionStorage` until then.

The pairing token is valid once, for 5 minutes. `POST /pair`
redeems it for an HttpOnly, Secure, SameSite=Strict cookie, a single-use
ticket and a six-digit code; pairing alone does not open approval. The
WebSocket at `/ws` requires that cookie and protocol v2. Before **Allow**, it
accepts one connection at a time. After approval it accepts one owner socket
plus, while live or reconnecting, at most one candidate socket (see below).
The phone's first message must be `{"t":"hello","ticket":"…","v":2}` or
`{"t":"hello","resume":"…","v":2}` within 10 seconds. A hello must carry
exactly one of `ticket` and `resume`; both or neither closes 1008 "hello
required". A hello without `v` as the number 2 is treated as an invalid hello
(close 1008 "hello required") and a ticket is not consumed. **Allow** appears
only after the phone's authenticated ticket hello; until the Mac user clicks
it, the phone only receives the six-digit code. On the first successful ticket
hello, the Mac clears `pairedAt`; the ticket-TTL check in `checkExpiry` tests
`!helloReceived`, so it cannot fire after pairing completes.

After **Allow** the session is `.live`. Only an approved share survives a
disconnect. Closing the owner socket, the liveness timeout below, or 60 seconds
without an acknowledgement moves a `.live` session to
`.reconnecting(deadline)`. The deadline is the end of the share: 2 hours after
pairing, or 72 hours with **Keep sharing for up to 72 hours**. Phones sleep
within a minute or two, so there is no shorter idle or reconnect limit. The
tunnel and listener keep running. The Mac clears `acked`, `inFlight`,
`unackedSince`, `lastPanesMessage` and every pane's `reported` state and
resets the rate-limit windows, so the 60-second acknowledgement give-up cannot
fire; per-pane screens keep updating in memory. `checkExpiry` ends the share
`.expired` at the deadline. A disconnect
before **Allow**, a Mac-initiated 1008 protocol close (`malformed`, `resync` or
`hello required`), **Stop**, **Deny**, sleep, quit, an empty pane
set or expiry ends that share immediately.

The Mac records `lastReceivedAt` for any message from the owner socket,
including `ping`. In `checkExpiry`, before the acknowledgement-timeout checks,
if the session is `.live` and `now - lastReceivedAt >= 45 s`, the Mac closes
the owner socket with code 1001 and reason `timeout` and enters
`.reconnecting`. The phone pings every 20 seconds, and `ping` still receives
`pong`.

Each share has one resume token generated with the same RNG and encoding as
Remote Pairing tokens: 32 random bytes encoded as 43 base64url characters.
When the session first becomes `.live` with a hello'd socket (after **Allow**,
or immediately in `afterHello` if already live), the Mac sends
`{"t":"resume","token":"…","grace":7200}`. `grace` is the number of seconds
until the share ends, 120–259,200. The Mac repeats the message with the same
token when the user changes the limit. The token stays the same for the
whole share (no rotation), lives in `SharedState` under the lock, is compared
in constant time, and is set to nil in `stopRuntime` and `revoke`. The
additive protocol v2 messages are Mac-to-phone `resume` (token 1–128
characters), `resumed` and `access`; a phone hello may carry `resume` instead of
`ticket`.

A WebSocket upgrade that passes the existing Host, Origin and cookie checks
may then send a resume hello within 10 seconds. A resume hello is accepted
only while the session is `.reconnecting` or `.live`, the token matches, and
`shared.authenticateStoredCookie()` still passes. On success the Mac
makes that socket the owner, sets `helloReceived = true`,
returns to `.live`, sends `{"t":"resumed"}`, force-sends `panes`, then sends a
full `screen` frame (`base:0`) of the selected pane, or its scrollback notice
if that pane is paused. No new approval is shown.

**Lock and display sleep.** `RemoteControlController` ends every share that the
user did not ask to keep, or whose phone is not approved yet. It sets
`viewOnly` on the others and sends `{"t":"access","input":false}`. The session
itself refuses `input` and `paste` while `viewOnly` is set, whatever the phone
sends; `select`, `history` and `resync` still work. Unlocking sends
`"input":true`. A display wake does not lift the limit if the Mac is locked. A
phone assumes input is allowed after `resumed`, and the Mac repeats `access`
when it is not. A `.userInitiated` activity prevents idle system sleep while
such a share exists; the display may still sleep.

While the session is `.live` or `.reconnecting`, one extra authenticated
upgrade (candidate) is allowed even if an owner socket exists; a second
concurrent candidate receives 409. Before **Allow**, only one socket is
allowed. A candidate must send a valid resume hello within 10 seconds or it
is closed 1008. On success, any previous owner is closed with code 1000 and
reason "replaced"; its later messages and close events are ignored because
they no longer match the owner id.

Right after **Allow**, before the first screen, the Mac sends
`{"t":"panes","previews":true,"active":"1","items":[{"id":"1","title":"zsh","agent":false,"exited":false},…]}`
and resends it whenever (while live and hello received) the pane set or
selected pane changes or a pane's title, agent flag or exited flag changes,
skipping messages identical to the last one sent on the connection. `items`
is in pane-id insertion order, 1–16 entries; titles are truncated to 1024
UTF-16 units and may be empty (the phone shows `Terminal <id>`). The phone
sends `{"t":"select","pane":"2"}` only while live; an unknown or
non-string pane counts as malformed (`select` is never sent for the pane that
is already active), selecting the already selected pane behaves like `resync`,
and at most 4 selects are accepted per rolling second. Extra selects are
ignored, one notice `Switching panes too fast.` is sent until a select is
accepted again, and the Mac force-resends `panes` after a rate-limited or
unknown-pane select so the phone stays on (returns to) the current pane. On a
switch, or when the selected pane is removed (`removePane` of the selected
pane selects the first remaining pane in insertion order; removing the last
pane ends the share with `.stopped`), the Mac sets the selected id, clears
`acked`, `inFlight` and `unackedSince`, clears the new pane's scrollback pause
notice flag, sends `panes`, and sends a full `screen` frame (`base:0`) of the
new pane, or its scrollback notice once if it is paused in scrollback.

Once live, the Mac streams `screen` frames for the selected pane, each
carrying its required `pane` id. It sends a full frame and then, with one
frame in flight until the phone acknowledges its sequence number, only the
rows that changed since the acknowledged frame; `seq` stays one global
counter per share. A frame not acknowledged after 15 seconds is resent as a
fresh full frame, 60 seconds without any acknowledgement closes the socket so
the phone reconnects, and a phone that cannot apply a delta sends `resync` and
receives a fresh full frame. Unselected panes store their latest snapshot
and appearance. A title, agent or exited change sends an updated `panes` message.

Full frames, deltas and previews carry the current screen’s line metadata.
`wrapped` lists the zero-based visible rows that continue on the next row,
in strictly increasing order. Its subset `wrapPadding` marks rows whose last
cell is padding before a wide character. This lets the reader keep a space
typed at the right margin. The Mac shifts both lists when cropping rows
and drops both when cropping columns. Each list defaults to empty.
`alternate` defaults to false and marks the alternate screen when true.
A metadata change alone triggers a frame, even when all cells look identical.

In `packages/akitty-web/remote/client.ts`, `effectiveView` always uses
Screen for Split and Grid. In Single it uses the per-pane choice until the
pane is removed or the page reloads. Without a choice it uses Text when
the primary pointer is coarse, the device is an iPad or the shorter window
side is under 600 CSS pixels. Otherwise it uses Screen. The alternate screen
does not change the view, but Text then follows a visible cursor instead of
the bottom line. In Text, `buildReaderLines` in
`reader.ts` joins soft-wrapped rows from the live screen buffer before
the browser wraps the text to fit. Screen draws the Mac grid on the canvas.

The optional `previews` capability enables Split and Grid in the v2 client.
The phone polls visible background tiles in turn at 400 ms intervals, with
one request outstanding and a three-second timeout. It sends
`{"t":"preview","pane":"2","request":1,"version":0}`, using the last displayed
version or zero. The Mac accepts up to four requests per second and encodes
one preview at a time. Replies identify the pane and request. Status is
`same`, `paused`, `waiting`, `large` or `ready`. Only `ready` includes a full
`screen` with empty `lines` and a per-pane version in `seq`. A preview has at
most 320 columns, 160 rows, 24,000 cells and 512 KiB. It never advances
the selected stream or requires an acknowledgment. Removing a tile, hiding
the page or losing the connection discards its preview state.

While the Mac
viewport of the selected pane shows scrollback, the phone view pauses and
receives one notice until the Mac returns to the live screen. Input is
bounded, rate limited per phone connection (64 inputs per second, 2 pastes
per second) and refused while an agent holds the input lease. `input`, `paste`
and `history` may carry `pane`; when absent it targets the selected pane,
when present and not equal to the selected id the message is dropped
silently, not counted as malformed (a non-string `pane` is malformed), and the
phone always sends it. `ack`, `resync` and
`ping` are unchanged. The phone can request the selected pane's recent text
with `history` and receives a `history` reply (with its required `pane` id)
at most once every 2 seconds across all panes of that share. In `akitty-core`,
`recent_text` joins soft-wrapped rows across scrollback and the live screen
before applying the 200-line and 16 KiB limits. It trims from the start at a
character boundary so the newest text survives. The bundled page sends a
positive safe integer `historyId`, which the Mac echoes on the reply or notice. Only the current
number can complete a request. Timeout, dismissal, pane switching and
disconnect clear it. If a stalled link delivers several retries together,
the Mac sends the first rate notice immediately and keeps at most one delayed
notice for the newest numbered retry. It never repeats a History read
automatically. Requests that omit the field receive unnumbered responses.
The phone can also send `paste` with up to 16 KiB of text
and no NUL; paste uses bracketed paste through the pane, shares the input
rate limit, is further limited to 2 pastes per second and is refused while an
agent controls the pane. The phone checks that an encoded paste stays under
the 64 KiB WebSocket frame limit. The phone client keeps `activePane`, ignores
`screen` and `history` messages for another pane, and on a selection change
resets its screen buffer, reader, canvas and pan position. It closes History and the
paste sheet, cancels clipboard reads, pinches and unfinished text composition,
clears both modifier latches and restores the selected pane's Screen zoom. It drops
zoom settings when panes leave the share. A key press that began before a
pane switch or disconnect cannot finish on the new target. The phone sends
`select` only for a user-initiated switch to
a different pane (picking the active pane just closes the sheet). The title is
a button showing `▾ <index>/<count>` when more than one pane is shared, and
opens a pane sheet with each pane's title and **Agent**/**Exited** badges.
Each pane keeps its latest snapshot and appearance, screen version, scrollback
pause state and last reported title/flags; the share keeps one `seq`, `acked`,
`inFlight`, `unackedSince`, malformed and resync counters, and the input, paste,
History and select rate limits.

The phone stores the resume token, the QR secret and the end of the share in
`sessionStorage` (`akitty-remote-resume`, `akitty-remote-secret` and
`akitty-remote-ends-at`), wrapping every access in `try`/`catch`; if storage
fails it keeps them in memory only. It clears all three on `end`, on a
pairing error and when the session is declared ended. On load, a pairing
token in the URL hash clears any stored token and runs normal pairing;
otherwise a stored token skips `/pair` and connects with a resume hello while
showing **Reconnecting…**. With neither token, it shows the existing missing
pairing token error. On a close
or error while live and not ended, the phone shows **Reconnecting…** in its
status element, keeps the last screen visible but dimmed
(`root.dataset.state = 'reconnecting'`), blocks input, paste, History and
pane switching, stops key repeats, clears the latches and cancels clipboard
reads. A live close with code 1008 ends the session at once and clears the
token, as does a live close when no resume token is known; a 1008 during a
resume attempt stays on the retry path. It retries with 1, 2, 4, 8, then
8-second backoff for two minutes, then every 30 seconds with a hint to check
the Mac, and immediately on a visible `visibilitychange`, `pageshow`
or `online`, one attempt at a time and ignoring events from stale sockets by
identity. Each resume socket has 10 seconds to open before the next backoff.
This limit ends once the keys are exchanged and does not apply to initial
pairing. On wake, a phone that received nothing for 45 seconds reconnects at
once, because the Mac has already dropped that socket. Otherwise it sends
a ping and reconnects if no pong arrives within 3 seconds. The phone stops
trying at the end of the share, computed from `grace` when it arrives, so a drop
or reload never extends it. The user may have extended the share while the phone
slept, so past that time a visible page keeps trying for 15 more seconds before
it gives up. A saved time more than 72 hours ahead is not
trusted; without a valid one the phone tries for 120 seconds from page load. The
Mac enforces its own deadline throughout. The phone checks the local deadline
before sending a resume hello or accepting a delayed reply, even if sleep
suspended timers. At expiry it shows **Session ended** and **Scan a new QR code
on the Mac to reconnect.** and clears the stored values.

While the session is live and the page is visible, the phone holds a screen wake
lock where the browser has one, and releases it 10 minutes after the last touch
or key press. On `resumed` it hides the overlay and keeps the current screen buffer and
canvas. The following full frame
(base 0) replaces the buffer, and only a `panes` change of the active pane
resets it. It keeps `activePane` until `panes` says otherwise and keeps
per-pane zoom. A close with reason "replaced" ends at once with **This page
was replaced by another connection.** and clears the token; a server `end`
also ends at once. Nothing typed while disconnected is queued or replayed.

Each share runs its own `cloudflared` process. `cloudflared tunnel
--no-autoupdate --grace-period 1s --url http://127.0.0.1:<port>` runs with a
throwaway HOME/TMPDIR and `PATH=/usr/bin:/bin`. Its output is parsed only for
the tunnel hostname and for the line that says the tunnel connection registered,
and is never logged. The QR code appears only after the Mac can reach the
hostname. The probe asks the zone's authoritative name servers first: DNS-over-HTTPS
`type=NS` for parent domains only (never for the tunnel host). If those resolvers
cannot be reached, it asks the system resolver for the same parent zone, still
never for the tunnel host. The name servers are remembered until an authoritative
query gets no answer. It then sends a UDP query on port 53 for the A record.
The answer counts only when the AA bit is set, so a network that intercepts port 53
is treated as no answer. An authoritative NXDOMAIN or NODATA waits and asks again,
without querying 1.1.1.1 or dns.google, because those resolvers cache a negative
answer (about 60 seconds for trycloudflare.com, and much longer for an ordinary
zone) and only Cloudflare can make a brand-new quick-tunnel name resolvable.
Once an authoritative server has published the name, the probe stops asking the
name servers and uses DNS-over-HTTPS (`https://1.1.1.1/dns-query` and
`https://dns.google/resolve`). If both of those are unreachable, it connects to
the authoritative addresses instead. It then completes a TLS probe to the IPv4
address with the tunnel hostname as SNI, requesting `/ready`, until a `204`
comes back. The 5-minute QR token and scan deadline start when the QR is shown.
The session stays in `publishingAddress` for up to 30 minutes with the same
process and hostname, because Cloudflare can still take many minutes to publish
a name and a restart gets a new one. The probe polls every 2 seconds for the
first minute, then every 5. The panel says when cloudflared has not registered
its connection, when DNS cannot be reached, or when the address does not answer.
The controller keeps the display awake only while a share is in this
state, because display sleep ends a share that is not approved. A hidden panel returns when
the QR code is ready.

`RemoteNamedTunnelSettings` holds an optional tunnel on the user's own domain:
the host name in preferences, the token in the keychain. The first active share
uses it and any other share uses a quick tunnel. `cloudflared tunnel
--no-autoupdate --grace-period 1s --url http://127.0.0.1:<port> run --token-file`
reads the token from a 0600 file in the throwaway folder, which
AkiTTY deletes once the connection registers. The first tunnel of a launch deletes
token files over 5 minutes old that a crash left. The token is never an argument or
environment variable. `--url` is what lets a tunnel created with `tunnel create`
serve the Mac without a dashboard route. A route that is already in the dashboard
still wins over that flag. A tunnel AkiTTY created therefore uses any free
loopback port, like a quick tunnel. A tunnel whose token was entered by hand
can have a dashboard route, which names a port, so its share listens on the
fixed port 47831 (below macOS's ephemeral range) and fails if another process
holds it. Addresses set up with 3.0.8 also keep the fixed port. The
same `/ready` probe must succeed within 60 seconds. A failure never changes
provider by itself: the panel offers **Use Temporary Address**. A token that
Cloudflare rejects is reported at once from fixed patterns in the output, which
is still never logged or shown.

**Set Up Your Own Address…** runs `cloudflared tunnel login` (the browser sign-in
writes a certificate under a throwaway HOME), `tunnel create`, `route dns`, and
`token`, then saves the host name and token. It never passes `--overwrite-dns`.
After a cancel or timeout, `tunnel delete` waits until the stopped child has exited.
The certificate is deleted when setup succeeds, fails, is cancelled, or the app
quits. The API token that the sign-in created remains in the Cloudflare account
until the user deletes it there. A crash leaves the throwaway directory; the next
setup, and the first tunnel launch, delete stale ones that no live cloudflared
is still using.

A `cloudflared` whose AkiTTY was killed keeps running, so each child's pid and
start time are recorded under `~/Library/Application Support/Akitty/run/cloudflared`.
The first tunnel of a launch stops a recorded process only if it has the same
start time, is still `cloudflared` and has lost its parent. The keychain is
read off the tunnel's queue, so a keychain prompt cannot hold up **Stop**. When a share stops, its loopback server still writes
the queued `end` message and close before it goes away, for at most 2 seconds.

If the tunnel exits after reporting its URL,
the share fails and that phone's panel offers Retry. Remote Control exports
visible screens of shared panes, the selected pane’s last 200 lines of recent text,
shared pane titles and flags, and typed or pasted input: clipboard, older
scrollback, approvals, image transfer and pane resize are unavailable remotely.

Only a click on **Download cloudflared** starts the first download. A share that
finds an older downloaded copy but no current one renews it once without asking;
a failed renewal waits for the user. The installer fetches the pinned 2026.12.2 asset for the app's architecture
(`cloudflared-darwin-arm64.tgz`, 20,120,113 bytes, SHA-256
`9a01239dc2fbdb1af4b7ea7230db612069ae2e6a2ca4466ee70e18b04b7156e3`;
`cloudflared-darwin-amd64.tgz`, 22,082,726 bytes, SHA-256
`f64432dc7b116f78f70853900cc2bb2fd8bc2d9b38acd704b23dcdce2cacfa97`) from
GitHub, cancelling a response whose expected length exceeds 64 MiB. It checks
the exact size and a streamed SHA-256, requires `tar -tzf` to list exactly one
`cloudflared` entry, requires the extracted item to be a regular file with no
symlink, verifies Cloudflare's Developer ID signature (`identifier
"cloudflared"` and team `68WVV388M8` via `SecStaticCodeCheckValidity`), and
atomically replaces
`~/Library/Application Support/Akitty/cloudflared/<version>/cloudflared`
(directories 0700, binary 0755). Temporary files are removed on every path.
Homebrew and `PATH` locations still take precedence; the managed copy is
checked against the same signature requirement before each launch, while
Homebrew and `PATH` binaries are not. `CloudflaredManager.pathsInUse` returns
the set of paths in use (default empty); removal is refused when any path is
inside the managed folder. `RemoteControlSettingsView` and the installer tests
pass that set.

## Native rendering

The rasterizer keeps its bitmap and glyph cache between frames and repaints only the rows the core marked dirty
(plus the old and new cursor rows); a new size, font or scale, any image, or an unknown change repaints everything.
Ordered cell arrays let partial snapshots copy unchanged spans in bulk and let the rasterizer locate dirty rows
with binary searches rather than scanning every retained cell. Metadata-only updates share the retained cell array.
Integer-pixel text scrolls move retained bitmap rows and repaint exposed rows, cursor damage and complex or
decorated text. Coalesced updates relocate their pending dirty rows too. Images, composition, cropped grids
and fractional geometry retain the full repaint path. Metal receives the moved pixel rows as well.
Automatic refreshes of visible unfocused panes coalesce at 30 Hz, retaining one trailing update. Focused panes,
recent local input and grid resizing bypass this pacing; explicit scroll/selection refreshes remain immediate.
Hidden panes coalesce at 4 Hz, except for terminal-only local workspaces
using a direct notification channel. Those panes coalesce continuous
output at 2 Hz when hidden without recent input. A first hint after an
idle interval can run immediately. Revealing the pane polls immediately.
Live local PTY panes are driven primarily by the core notification pipe.
When a wake schedules a trailing refresh, the view pauses its dispatch source until
the next poll. The worker keeps parsing and writes nonblocking hints to the bounded
pipe. A poll drains accumulated hints before requesting the latest model state.
New input and grid changes rearm the source immediately. Closing a paused view
balances its suspension and dispatch closes its duplicate descriptor after cancellation.
Workspace panes use the subscription described above, with a 15-second
backstop or 250 ms polling when no subscriber is active. An ordinary
pane's safety timer is one second. The
display link stays active for animation ticks, and for one second after a
change when the pane has no wake source. Panes that
become hidden, occluded, minimized, or detached stop rasterizing, release window-sized bitmap/texture retention,
and force a full repaint when they become visible again. Focus/visibility changes re-evaluate the pending deadline,
and shutdown invalidates it before closing the session.
When a terminal window is about to close and AppKit reports that it is
fully occluded, the window skips its automatic close animation. This keeps
repeated detachments from tying up animation workers on a locked display.
The decision runs in `windowWillClose` after any close confirmation.
Visible windows keep their usual transitions.
The pane status overlay waits for a nonempty message and a visible
window before installing a glass background. Even an unused glass
view can start a display link during layout. Until then the overlay
displays text on a solid background. The terminal's existing visibility
notifications refresh the status against its original deadline. Covering
a window briefly leaves the current glass in place. Hiding the message
or switching to an opaque background disconnects the glass content
and removes the view. A pane
between windows keeps the status schedule and pauses its timer until it
can show a current message. Agent control stays opaque, with the same
Reclaim button across updates to an active lease. If the button held
keyboard focus when the lease ended, its terminal receives focus again.
The overlay takes its width limit from the pane's allocated frame.
Only its trailing edge is attached horizontally. This keeps a long
message from widening a narrow split as dividers are restored. The
same button can display a shorter title or just the raised hand.
Metal updates a same-sized bitmap texture in place when no GPU frame is pending, including when every pixel row
needs replacement. Software fallback frames are always full. A raster that finishes after the backing scale
changes is discarded and redrawn before publication.
Cells holding one box-drawing, block or braille scalar are drawn by `CellGlyphs` as whole-device-pixel fills inside
the cell box rather than through the font (rows are taller than glyphs, so font strokes leave gaps). Other
non-ASCII text is fitted into its cell: wide glyphs are centred and shrunk to fit, and `GlyphClusters` joins emoji
ZWJ sequences and regional-indicator pairs into one drawn glyph without changing the core's wcwidth column layout.
ASCII keeps the plain CoreText path. Every face carries a CJK-first cascade list (`GlyphFonts`) chosen from the CJK
font preference or the system language.

The Metal text atlas supports ASCII, geometric cell glyphs, fitted monochrome scalars, narrow letters
with a single supported combining accent, and colour glyphs. A wide character uses a centred two-column
box. For emoji split across cells, the software rasterizer and the atlas use the same
`GlyphClusters.joined` walk. The atlas accepts a regional-indicator pair or an eligible emoji ZWJ
sequence when the joined box spans two columns, the text fits in eight Unicode scalars and CoreText
resolves a colour run. A joined tile uses the first cell's position, style and foreground. Only the
glyph pass skips absorbed cells. Background colours and selection still follow the original grid.

Each distinct font glyph is rasterised once by CoreText into one bounded coverage texture and uploaded only when
new, and the GPU composites per-row instance buffers of cell fills, glyph quads, decoration strips and cursor
quads. Box, block and braille scalars reuse the same `CellGlyphs` geometry to make colour-independent coverage
tiles. Colour clusters draw from a second BGRA page of the same bounded side — 16 MiB rather than 4.
The page exists only while a frame reports it may sample it (`TextFrame.usesColourPage`), so an emoji-free
epoch drops it. An idle atlas reset rewrites the current page in place. A reset while a frame is on the GPU
takes a page no frame can still sample, from a pool of at most four retired pages, and allocates a page only
when that pool has none of the needed format. A colour tile is the whole cell box rather than
cropped ink, so its instance maps the tile with no offset arithmetic, and it shares the fitted path's CoreText
placement so it lands exactly where the equivalent mask would. One page suffices because a cluster is a single
CoreText line and cannot be split across the two; the tile key still carries the foreground colour, because a
COLR palette may reference it. Scrolling translates retained rows only for exact device-pixel offsets.
Moved rows still need an upload. Each idle buffer update copies the live instances and clears any tail
from the previous row. While a frame is on the GPU the presenter publishes a complete replacement
buffer from a bounded pool.
The atlas texture is tied to the glyph mask cache: frames drawn by other paths leave it alone, and it is released
only with that cache. Atlas rebuilds are rationed per font/scale/grid/theme epoch, and a frame needing more masks
than an empty atlas holds is refused, so an adversarial colour workload degrades to the software rasterizer
instead of churning masks every frame. After a fixed number of refused frames, a probation rebuild
allows a smaller working set to recover without a resize, font or theme change.

Font mask keys include the raw Unicode scalar values, style, column count and foreground colour.
The colour matters for macOS font smoothing. The exact scalars distinguish canonically equivalent
strings that CoreText can draw differently, such as U+FA10 and U+585A. The separate analysis cache
keeps the shaped line for a style and scalar sequence. Once it fills, further lines are analysed on
demand until the next layout change.

The CPU path still handles incomplete or oversized joins, unsupported combining sequences,
decorated joined spans, wide geometric glyphs, wide glyphs with decorations, complex underline
styles, IME composition, Kitty images and unsupported geometry. The atlas supports integral
device-pixel grids at 1x–3x.
A successful full content scan establishes eligibility. A no-scroll incremental frame rechecks
only its damaged rows, while scrolling, unknown damage,
layout changes, fallback recovery and resource release require a fresh full scan. Snapshot damage is merged before
any host callback can request a redraw, and CPU bitmap completion invalidates atlas reuse before frame observers run,
so reentrant callbacks cannot render new cells with stale damage or eligibility. Frame-start observers run after the
older frame has captured its state and damage, leaving newer snapshot damage intact for the queued redraw. Suspended
atlases validate content before changing layout epochs, so an unsupported frame cannot re-arm their rebuild budget.

## Kitty graphics

Kitty graphics follows the protocol with hard limits. The core strips APC strings from the
byte stream before the VT parser, keeps decoded RGBA images under hard limits
(8 Mi pixels per image, 128 MiB and 256 placements per session) and reports visible
placements in the snapshot, including source rectangles and pixel offsets. Pixels
cross the boundary through `akitty_image_read_v1`, not JSON, so 1080p animation
frames stay clear of the 8 MiB response cap. Raw RGB/RGBA and PNG (`f=100`, normalized
to RGBA8) arrive in-band or through files, temp files and shared memory under Kitty's
rules (`media.rs`): bounded reads, regular files outside /dev, /proc and /sys only, temp
files and shared memory consumed. Unicode placeholders (`placeholder.rs`) decode U+10EEEE
cells per row into image slices of a virtual placement; relative placements resolve
through their parent chain when the snapshot is built; animation frames, composition and
playback live in `graphics.rs`, ticked before each snapshot, with `animating` telling the
app to poll at the display rate. Placements
stay attached to their text: a `tracker` handler sits between the parser and the
terminal, forwards every callback unchanged and mirrors scroll regions, linefeeds,
autowrap, reverse index, insert/delete lines, erase display, resets and resizes into
the placement list, so images keep moving with the content even once scrollback is
full. Swift fetches pixels off the main thread. With Metal, frames without images keep
the single CPU bitmap; frames with images render the text as two transparent layers
(cell fills, then glyphs and cursor) with the same rasterizer code and draw every image
as its own texture in Kitty's three z bands around them, re-uploading a texture only when
its generation changes (an image wider or taller than Metal's 16384-pixel texture side is skipped, not a
renderer failure); an image-only update skips the CPU raster entirely. A display
link polls while `animating` is set. It also polls for one second after a
change when the pane has no notification pipe. A live PTY that already has a
wake source does not fast-poll only because something changed. The software
fallback still composites images in the CPU bitmap.

## Compatibility scope

Shell integration (on by default for bash/zsh since 1.2.0) and the opt-in quick terminal are native features;
they do not automatically update the separate Web package or its host. Ghostty configuration compatibility, third-party plugins and a
public extension ecosystem are outside the current roadmap. Sixel, image clipboard
protocols, and custom shaders remain unsupported. Existing macOS accessible text/selection
APIs and Agent Overview are maintained features. VoiceOver testing and focused
accessibility improvements are P1; user validation is not complete.

The Kitty keyboard protocol is advertised because
`KittyKeyboard.swift` encodes every flag; Option-as-Alt governs whether Option
is a modifier or composes text, and input-method text still composes. CoreText rendering is not a claim of Ghostty's
performance or shaping parity. Full esctest results are not inferred from the
curated conformance suite.

## macOS app surface

Font lookups never start a download: macOS fetches some of its own fonts, such as
STHeiti, when an app creates them by name, so `GlyphFonts.installedFamily` rules that
out. Settings covers appearance (font, a separate CJK font, theme and cursor), named
profiles, sessions (paste and OSC 52 confirmation, shell integration,
zsh command history, shell, starting directory and scrollback), sound (bell and error sounds, both off
by default), keyboard behavior
(quick terminal, Option-as-Alt and program status) and update checks. **Agents**
shows the installed CLIs, configures their integrations, and controls whether
Local Agent Requests starts with the app. Preferences remain in local UserDefaults.
The title bar shares space between width-capped tab controls, a new-tab button,
and a window drag area. Each tab remembers its last focused pane and uses that
pane's title. Swift strips spinner frames at the title edges and coalesces
rapid program updates to two displayed changes per second, keeping the latest
pending title. Close buttons and tab labels are accessible. Each tab is an
enabled `NSControl` that accepts first responder: the window server moves a
window by any title-bar point AppKit does not report as a control, so a plain
view there would drag the window instead of the tab. Tabs fill the row's
height and touch their neighbours, drawing an inset face, so no point of the
strip is left to the window server. Shell exit with a
reported status closes an ordinary pane and any empty tab or window. An
exited workspace stays open until it is ended. Failed startup
remains visible.

The Window menu, palette and tab context menu support one-position moves.
The context menu retains its tab item across chip reuse. The palette only
moves the item selected when it opened. At dispatch the window checks
membership, available space, tracking state, sheets, edits and connection.
To move a selected tab, the window shifts the intervening background items
around it. Removing the selected item would change AppKit's first responder
and end editing in the Find field.

Within the source window, dragging to reorder is confined to the title-bar row.
Dragging beyond the row shows a tear-off preview. Releasing over the desktop
or the source terminal detaches the tab, except that the only tab in a window
stays put when dropped on its own terminal. Dropping anywhere along
another regular window's title bar transfers it, with free space after the
last tab appending the item. The context menu also offers **Move Tab to New
Window**. Transfers retain the split tree, terminal views, session handles,
profiles, and agent control state. The destination rebinds callbacks, restores
divider shares, and focuses the moved tab's remembered pane. An active Find
target in the moved tab takes precedence. The source window restores focus in
the tab it reveals or closes when empty. Escape and app deactivation cancel
the drag. Quick terminals keep vertical slack for reordering and block
transfers. Workspace tabs can move within their own window and stay with
their daemon group. Sheets, modal sessions, and app termination also block transfers.
Custom tabs disable AppKit's native window tab groups.

Sparkle owns signed update verification and installation. A gentle titlebar reminder
keeps scheduled checks out of the user's typing flow. Automatic downloads/installations
are disabled, and live terminal sessions retain their termination confirmation.
AkiTTY has its own R2 bucket and route under the shared download hostname. AX Code
and Desktop informed immutable artifact/readback gates; their implementation and
cross-platform release policy are not imported. See RELEASING.md for publication order.

## AkiTTY Web

`packages/akitty-web` is how AkiTTY supports Windows and Linux. AX Code Desktop embeds this terminal in its web UI.
The installable app stays Apple Silicon and macOS 27.3 or later. Web uses the same
Rust VT engine as native through its owned WASM ABI; the native C ABI and Swift
app are separate. A reauthored DOM/Canvas frontend provides an xterm.js-style API.
It runs in browsers on Windows, Linux and macOS. Version 0.6 changes the old
engine-specific exports; see the package README migration notes.

The native [Remote Control](#remote-control) phone page imports the canvas
renderer from `lib/`. Its separate entry point in `packages/akitty-web/remote/`
belongs to the Mac app bundle. The private package, standalone ES module and
Desktop source export all exclude the phone client. Type checking and Vitest
cover both source directories.

The package does not spawn a PTY. The host starts the shell on that operating system, writes output into the
terminal, and receives keystrokes from the terminal. Browser keyboard events supply Ctrl, Alt, and Meta. Ctrl+C is
the interrupt on every platform, and links open on Ctrl-click or Command-click. A Windows `file://` wasm path is
normalized (`/C:/…` to `C:/…`); browsers load the module with `fetch`. There is no Windows or Linux installer.

- **Platforms:** Windows and Linux support is this browser terminal, including on macOS inside AX Code Desktop. The
  native app has no Windows or Linux build. CI type-checks the package and runs Vitest on macOS. Playwright exercises Chromium, Firefox and WebKit on macOS, with Windows/Linux browser jobs also configured.
- **Scope:** it was migrated from `ax-code-desktop`, which keeps its own copy for now. Neither side syncs automatically.
- **Distribution:** private source package. Consumers compile its TypeScript or
  [build a standalone ES module](../packages/akitty-web/README.md#build-a-standalone-browser-module)
  for a static host. The build preserves the public runtime exports, checks the WASM
  against the recorded SHA-256 and includes notices, provenance and a file manifest.
  Neither path publishes to a registry or connects the preview to a shell.
- **Build:** pinned Rust 1.101.0 compiles the owned WASM; no Zig or upstream terminal checkout.
- **Ownership:** production frontend and engine implementations are AkiTTY-authored.
  `packages/akitty-web/PROVENANCE.md` records historical test provenance and artifact hashes.
  Clipboard, link and mouse behavior still needs host-specific policy qualification.
- **Agent access:** `lib/agent` gives programs bounded, read-only text access (`readScreen`, `readOutput`), plain JSON
  tool definitions and an optional WebMCP adapter. Input and command execution are intentionally not offered: they need
  a host PTY service, authorization and an input-control rule that the browser package cannot enforce. Terminal text
  is untrusted and tool results say so.
- **Verification:** type-check and Vitest run in `scripts/verify.sh`; real-browser canvas pixel, keyboard, resize and disposal tests also run there. These do not qualify physical IME input or every font/platform combination.

## macOS folder opening

Finder's **Open With**, Dock drops, and `open -a Akitty <path>` can open a window
for an existing folder. A file sent by `open -a` opens its containing folder.
An ordinary file or a script without executable permission follows the same
folder path. Each request admits up to eight folders and programs together.
The app reports missing paths, non-file URLs, and items beyond the cap.

### Program confirmation and shell startup

A Unix executable or an executable `.command` or `.tool` file can take the
program path when the open event identifies a live sender with an application
bundle and bundle identifier. The `open` tool and an unavailable sender take
the folder path. On cold launch, the app opens admitted folders and waits
until it is active to present program confirmations. Pending programs share
an eight-program cap across cold-launch deliveries. Repeated programs are
deduplicated by resolved path while pending, being confirmed, or waiting for
their shell.

The prompt offers **Run**, **Open Folder**, and **Cancel**. **Run** opens a
shell in the program's directory and queues a quoted launch line. The shell
stays open after the program exits. The app checks device, inode, size,
modification time, and status-change time after approval and again before
sending the line. A change at either point cancels the launch.

- Integrated bash and zsh wait for a ready prompt for up to 30 seconds. Without
  integration, the launch line is sent after two seconds. An active modal
  dialog or a sheet on the terminal window pauses the wait.
- Typed input, a paste, active IME composition, or an edited integrated prompt
  cancels the pending launch. Focus and key-release reports can arrive while
  waiting. The launch line starts with Ctrl-U to clear the line editor and
  ends with CR to submit it. A shell that exits while waiting is reported.
- sh, bash, zsh, dash, and ksh use POSIX single-quote escaping. Fish also escapes
  backslashes. Quoting operates on Unicode scalars. Unsupported shells and
  paths with hidden control or format characters can still use **Open Folder**.
  Refused paths with hidden characters are omitted from the alert.

See the [shell integration contract](AGENT_WORKFLOWS.md#local-shell-integration)
for prompt hook ordering, including the zsh scheduler fallback.

### Launch Services and Dock commands

**AkiTTY → Make AkiTTY the Default Terminal** configures the Launch Services
handlers for `public.unix-executable` and `com.apple.terminal.shell-script`.
Installing AkiTTY registers it as an alternate handler. The menu changes the
types still handled by another app and stays enabled when a change only partly
succeeds. macOS asks for confirmation. Declining a prompt ends the change.

The Dock menu adds **New Window**, **New Tab**, **New Window with Profile**,
**Toggle Quick Terminal**, and **Agent Overview** above the system window list.
During a phone share it also has **Stop Remote Control**.
The Dock badge reports how many approvals are waiting.
**New Tab** uses the frontmost visible terminal, including a visible Quick
Terminal. If no terminal is visible, it uses the frontmost regular terminal
when available. With no eligible terminal it opens a window. A hidden Quick
Terminal stays hidden.

### Pane targets and starting folders

The first tab of a folder window starts in the opened folder. New splits inherit
their source pane's profile and use the window's opened folder if it still
exists. An ordinary new tab is inserted after the current one. It and a
restarted pane use the target pane's existing reported directory, then its
original starting folder, and finally its profile or Settings default. A tab
opened explicitly with a profile starts in that profile's configured folder.

While the find field holds focus, the pane being searched is the target for
close, restart, and font actions. It also supplies the profile for a new tab
or split and the directory for a new tab. Copy and paste follow the find
field's text editing.

## Named window layouts

**Window → Window Layouts → Save Windows as Layout…** stores every open window,
its tabs and vertical splits, each pane's folder and profile, and the split
proportions. The shell's reported directory is saved while that path still
exists; otherwise the folder the pane started with is kept. Reopening starts
fresh shells. At most 20 named layouts are stored, and the whole store is capped
at 4 MiB.

**Include recent scrollback** is unchecked in the save dialog. The text can contain
sensitive output. Capture reads at most 200 rows and 16 KiB per pane without
consuming snapshot events. A layout's saved text shares a 128 KiB budget. Restore
strips terminal controls and places the plain text in the model before the new PTY
starts, with markers between the saved text and fresh output. Commands are never
replayed. **Remove Stored Scrollback** keeps the saved geometry and folders.

The separate **Reopen Windows and Agent Conversations at Launch** option stores
a bounded layout and reported conversation IDs in local UserDefaults. Each
restored pane opens a fresh shell. The user can ask AkiTTY to type that pane's
resume command at an empty, idle integrated prompt. A matching report from the
agent confirms the resume. [Workspace restore](AGENT_NATIVE.md#reopen-windows-and-resume-agent-conversations)

## zsh command history

The bundled zsh integration stores accepted single-line commands with a timestamp and both the logical and
physical working directory in the existing shared store. Queries scan records newest first and rank this
folder's records (by its logical or physical path) before other folders', each newest first; they filter by a
case-sensitive prefix and deduplicate commands before applying the result limit. Paths containing tab, CR or LF
are stored empty so the command is still kept. Tab offers the five latest distinct matches, while Up/Down can
cycle through up to twenty. Record order resolves equal timestamps without frequency weighting. Legacy storage,
environment variables and preference keys remain compatible; native `.zsh_history` is not imported. Suggestions
only edit the command line. Enter from the suggestion menu keeps a choice for review before a second Enter
executes it. Existing widgets handle keys with no match.

Readers, appends, compaction and Settings' Clear History share a POSIX lock. Files and locks must be private,
owned regular files without links; the directory must be owned and not writable by others. Reads are bounded
to 512 KiB and 3,000 records, and appends compact files exceeding the byte limit. Commands are limited to
1,024 UTF-8 bytes; leading whitespace, multiline input and HISTORY_IGNORE matches are skipped. Builds
without safe nonblocking opens leave native history and keys active without installing folder storage.

Native `zshaddhistory_functions` retains its registered names and order, so `add-zsh-hook` can deduplicate
and remove hooks normally. Status-capturing wrappers let zsh invoke each hook itself; a final writer only
persists lines whose named and array hooks accepted persistence. Autoloaded functions load under their
original names before wrapping. Registration, removal and redefinition are reconciled before each prompt;
wrapper bookkeeping uses private names so dynamically scoped user variables remain visible and writable.
Handled failures inside nested function calls do not become history rejections. Storage errors never change
the native history result. `scripts/test_shell_integration.py` covers these behaviors on isolated interactive PTYs.

## Selection and input state

Selection extraction follows soft wraps, preserves significant spaces and includes overlapping wide glyphs.
The Web adapter resolves opaque retained-row identities once per core revision and clears selections after
their rows are evicted or the terminal is resized. Native resizing relocates both live and saved cursors,
including delayed wrap, and retains the scrolled viewport through height changes and line reflow.

The native view derives the visible UTF-16 selection range from the first and last highlighted cells.
This tracks scrolled rows and includes a wide character even when a drag starts on its second cell.
A plain click hides the selection locally because schema 1 has no deselect request. When the view has
removed marks from its snapshot, it requests a full frame on the next selection. A partial update
could otherwise omit unchanged highlights. Grid and screen changes invalidate pending drag replies
and the text held for Copy.

The native pane menu defers to terminal mouse reporting unless Option is held
at the time of the press. **Copy Siri Phrase** resolves a menu item against the two
fixed read-only phrases from the Shortcuts guide. It copies the phrase directly to
the Mac clipboard without reading terminal output, changing focus, or dispatching an intent.
The separate **Copy Selection** action uses the existing terminal selection.

The shared keyboard encoder handles functional-key repeat/release events, keypad identities, lock modifiers
and alternate keys according to the requested progressive flags. Legacy mouse releases retain modifier bits,
UTF-8 mouse coordinates respect their encoding limit, and horizontal or stationary wheel events do not emit
vertical reports. Regression evidence and protocol references are recorded in [the engine migration audit](archive/ENGINE_MIGRATION.md#selection-resize-and-input-protocol-audit).

The Web input adapter pairs enhanced key releases with presses it actually sent. Clipboard shortcuts and
keys consumed by a host handler do not leak release events to the terminal. Release events retain the
reported key identity even if a layout modifier was released first. AltGraph text and Ctrl+Alt chords remain
terminal input rather than being mistaken for clipboard shortcuts.

A terminal pane claims Command-Z and Shift-Command-Z before the Edit menu, whose
disabled items would swallow them, so programs using the enhanced keyboard
protocol still receive both. Native clipboard shortcuts run before enhanced
keyboard encoding, so Command-V remains a paste even when a foreground TUI asks
for all keys as escape codes. Edit menu Copy/Paste use standard responder-chain
actions; the command palette retains its explicit pane target. Multiline/control
text requires confirmation by default. The warning's Don't ask again checkbox
persists only when Paste is chosen; Settings can re-enable it for open
terminals. Additional pastes wait for the current dialog to finish. Bracketed
paste strips escape characters that could terminate its delimiters. Actual-PTY
regressions check Unicode payloads, both shortcut paths, approval/cancellation
and the disabled-confirmation path.

Double-click selects a word and triple-click selects a line, including wide and combining text.
Program mouse reporting keeps priority; Option selects locally. Alternate-screen wheel input sends
cursor keys only while DEC mode 1007 is enabled.

Web custom wheel handlers may reset or dispose their terminal. The adapter stops the current gesture when the handler replaces or closes the engine, so it cannot access released state or scroll a replacement terminal.

## Known limitations

These are known gaps in shipped behavior that are deliberately left as they are.
Fixed issues and their regressions are recorded in the release notes.

- **A resize to exactly one column permanently narrows a wide glyph.** At 4x4,
  print `A界B`, resize to 1x4 and back: `界` returns one column wide and `B`
  lands in column 3. Round trips through two or three columns restore the pair.
  A two-column cell cannot exist in a one-column row, so reflow clamps it with
  `width.min(cols)`. Recovering the width from the base character would be wrong
  for emoji and ZWJ clusters, whose width comes from cluster analysis. A real
  fix needs per-cell width history, and the only trigger is a one-column terminal.
- **Font installation changes are not part of the glyph layouts.**
  `GlyphFonts.cascadeFont` drops preferred faces that are not installed, but
  neither `GridRasterizer.Layout` nor `TextComposer.Layout` keys on installed
  fonts. Enabling or disabling a font in Font Book, followed by a theme change or
  an image appearing, can refresh one render path's faces and not the other's.
  The effect is cosmetic. The fix is a generation counter bumped on
  `kCTFontManagerRegisteredFontsChangedNotification`, owned by the view and
  passed into both render calls, not state inside the pure `GlyphFonts` helpers.
  Changes to preferred languages are already covered by `GlyphFonts.cascadeKey()`.
- **`TextComposer.compose(deferPublication:)` defaults to `false`.** Production
  always passes `true`; only test helpers use the default. With the default, a
  dropped frame can leave atlas entries whose bytes were never uploaded, which
  draws invisible glyphs. Changing the default affects 47 test call sites, so
  it belongs in a change about that API.
- **Joined emoji retain their original terminal columns.** Both renderers draw
  eligible joins in a two-column box without moving the text that follows.
  A skin-tone modifier can still occupy its own wide cell, so some sequences
  such as `👩🏽‍💻` can draw in two groups. Atlas support leaves the native
  terminal's width rules unchanged.
- **The software rasterizer's conservative scroll rule stays.** Rows containing
  non-ASCII text are repainted instead of reusing the retained bitmap. Removing
  the rule fails pixel equivalence at 2x and 3x, and a narrower variant was not
  adopted because `GridRasterizer` is the pixel-exact reference for the renderer
  tests. Eligible Metal frames do not use this bitmap. They translate atlas rows,
  including fitted CJK, flags, eligible emoji joins, and a narrow letter with one
  supported combining accent.
  See [the rejected Unicode scroll experiment](PERFORMANCE.md#rejected-unicode-scroll-experiment).

## Verification boundaries

`scripts/verify.sh` runs on macOS CI with no ignored test failures and audits
public files for secrets, machine paths, and agent files. A successful gate and
app build do not cover signing, notarization, publication, or independent
artifact verification; those are separate gates in [RELEASING.md](RELEASING.md).
The [external xterm profile](COMPATIBILITY.md#external-terminal-tests) runs
separately and still reports failures. A VoiceOver user session remains
outstanding. Automated accessibility tests do not establish user validation.
