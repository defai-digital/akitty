# Akitty ABI and schema 1

The public header is `include/akitty.h`. Swift's mirrored header is checked byte
for byte during verification. `akitty_abi_version()` must equal 1 before any call.
No Rust layout, engine type or pointer to a session crosses this boundary.

## Program status addition (added in 1.3.0)

Full and partial snapshots add `program_status`:

```json
{"source":"osc7501","untrusted":true,"records":[{"id":"build/test","state":"blocked","app":"builder","title":null,"msg":"Review result","kind":"permission","progress":50}]}
```

This independent report collection does not replace `chrome`, alter `control`,
populate command history, approve an operation or verify a result. Optional record
fields are nullable; `app` includes current ancestor inheritance. Records are ordered
least recently updated first and capped at 256. Consumers must tolerate new fields.

The stream filter implements [OSC 7501 revision 0.4](https://www.superlogical.com/rex/docs/build/program-status),
including BEL/ST termination, chunking/cancellation, capability queries, key/value
syntax, hierarchical ids and subtree clearing. Reports replace whole records.
Unknown keys are ignored, malformed pairs skipped, repeated keys take their last
valid value; invalid state/id or invalid free text cannot change existing records.
Limits are checked before committing: whole sequence 4096 bytes, key 16 bytes,
id 128 bytes / 8 segments of at most 32 bytes, app 32 bytes, message 2048 decoded
bytes / 2732 encoded, title 192 decoded / 256 encoded. Base64 must decode as
control-free UTF-8. `progress` is an integer percentage, distinct from OSC 771's
0..1 fraction. The protocol's unknown-key behavior does not relax ABI request
`deny_unknown_fields` validation.

`working`, `blocked` and `idle` records clear at the next OSC 133 A prompt or PTY
child exit; `done` and `error` survive. RIS clears every record, DECSTR and alternate
screen switches preserve them. There is no heartbeat or TTL. Capability replies
advertise the five implemented states and three blocked kinds. When program chrome
is disabled, incoming reports are consumed without updates or capability replies.
Neither reports nor replies contain host authorization. The [native request-only
IPC and event export](AGENT_NATIVE.md) are separate host contracts, not ABI operations.

`akitty_request_v1(data,len)` borrows up to 1 MiB of UTF-8 JSON for the call. The
caller must provide a valid readable slice. The result is an owned buffer of up
to 8 MiB. Pass that exact pointer and length to `akitty_buffer_free_v1` once; never
free it with another allocator, change its length, use it after freeing, or free
it twice. Null output indicates failure to produce a response.

Every response is `{ "version": 1, "ok": true, "data": ... }` or
`{ "version": 1, "ok": false, "error": "..." }`. A binary cell snapshot is the
exception: the JSON envelope is followed by a NUL and the cell block described
with compact cells below. An oversized snapshot returns
an error, never truncated terminal data. Inputs reject unknown fields. `op`
selects the request. Session operations use the nonreused integer `id` returned by `create`.

| Operation | Additional fields | Behavior |
| --- | --- | --- |
| version | none | Version/platform information |
| command_palette | query | Rank native command descriptors without a session; see below |
| throughput | mode | `standard` or `ultra`, for every session in this process, including those already running. Standard is the initial mode. In Ultra, at most two running sessions with saturated output normally read their PTYs at a time (three while the CPU is contended) and the others wait their turn, for up to 50 ms. Output already read is always applied before a session waits. Workspace daemons are separate processes and always use Standard |
| create | cols, rows; optional shell, cwd, headless, scrollback, shell_integration_dir, folder_history | Create session; absolute shell path; default login shell |
| close | id | Stop/reap the child; idempotent |
| snapshot | id; optional since, compact, allow_shift, cells, links_delta | Current snapshot, changed=false, or a partial snapshot (below). `cells` is `"binary"` only together with `compact: true` |
| notify_fd | id | `{fd}` for the read end of the session's notification pipe. The core owns the descriptor and closes it with the session; the host duplicates it before close. Headless sessions return `headless session has no notification pipe`. Workspace connections reject this operation |
| input | id, text; optional paste | UTF-8 input with optional bracketed-paste protection |
| input_bytes | id, bytes | Raw byte input for terminal protocols, bounded to 64 KiB + delimiters |
| resize | id, cols, rows | Resize kernel PTY and terminal state in worker order |
| scroll | id, lines | Bounded scrollback movement |
| select | id, and either start_row, start_col, end_row, end_col, or clear | Visible cell coordinates; return selected text. `clear: true` on its own drops the selection and returns empty text. A host that hides a selection sends it: while the core retains one, each snapshot of scrolling output resolves its anchors in scrollback and reads every visible row again |
| find | id; text, or clear; optional direction | Literal search. `latest` (default) lands on the rightmost hit of the bottom-most matching line; `next` and `previous` move and wrap. `clear` drops the highlight. Query is 1–256 bytes, case sensitive, and does not cross a row |
| find_matches | id, text; optional limit, before_row_id, before_generation, max_lines | Read-only list of literal hits on the active screen (main or alternate, including that screen's scrollback), newest line first and rightmost on a line. `limit` is 1–32 (default 32). `max_lines` is 1–512 (default 256) so one call cannot scan the whole scrollback. `before_row_id` and `before_generation` together name the row already scanned; omit both to start at the bottom. Each hit has `line`, `col`, `end_col`, `row_id`, `generation` and a snippet of at most 160 characters. `capped` is true when another hit was seen and not returned. `next_row_id` and `next_generation` name the last row scanned, or both are null when the slice reached the top or saw a hit it did not return. `lost` is true when that cursor row is gone. Does not change the viewport, find mark or revision |
| find_reveal | id, text, row_id, generation, col, end_col | Highlights that listed hit and scrolls it into view when that row still has the same generation and span. A row that has left scrollback, been reset, or no longer contains the span returns `expired: true` and does not move the viewport or replace the find mark |
| feed | id, text | Parser input for headless sessions only |
| cell_size | id, width, height | Cell size in pixels (1–256 by 1–512), used for graphics placement and size reports |
| chrome | id; optional clear, status, mark, progress, sprite | Replace the session chrome document. Applies even when program chrome is off |
| program_chrome | id, enabled | When false, `OSC 771` no longer changes the document |
| theme | id; optional foreground, background, cursor (0xRRGGBB), ansi (up to 16 colours) | Host colour theme, the baseline OSC 104/110–112 reset to; omitted colours use the built-in defaults, and an empty request restores them. Program OSC 4/10/11/12 overrides still apply over it. Blank cells on the theme background are omitted from snapshots, so the host clears its frame to that background |

<a id="command-palette"></a>

`command_palette` returns `{ "version": 1, "commands": [...] }` with `id`,
`title`, `shortcut`, and `keywords` for each descriptor. `query` is at most 512
UTF-8 bytes; ranking uses its first 128 Unicode scalar values after replacing
control/line-separator characters with spaces, trimming, NFKC normalization, and
lowercasing. Contiguous matches outrank sparse ordered-character matches.
Sparse matches stay within one title, command ID, or keyword field unless every
whitespace-separated query term has a contiguous match. Earlier contiguous
matches and fewer skips in sparse matches rank higher. The searchable text
includes the title, command ID, and keywords. Equal scores retain declaration
order. An empty query returns the complete catalog. The host
must validate the closed command IDs before dispatching an action.
The catalog includes `move-tab-left` and `move-tab-right` with empty default
shortcuts. The host checks which moves are available for the selected tab.

Dimensions are 2–512 columns and 1–256 rows, with at most 32,768 visible cells.
The registry holds at most 64 sessions. Scrollback defaults to 5,000 lines and
accepts up to 20,000 per session, subject to the 64 MiB history limit.
Input and reply queues are bounded.
When a program leaves more than 64 KiB of terminal replies (DSR, DA, ...) unread,
the core drops further replies and reports the overflow in the snapshot `error`.
The session stays up.
A cell keeps at most 16 combining marks; later ones are dropped. A forwarded OSC body
longer than 128 KiB is cancelled (the parser sees CAN) and its tail is discarded up to
the terminator. A snapshot that would exceed the 8 MiB response limit is an error and
does not consume its pending bell, clipboard requests or animation transitions; the
next successful snapshot carries them, and the next poll after a failure is a full one.
Snapshots include authoritative Rust cell coordinates, colors, flags, cursor,
mode state, visible text, title, clipboard requests and lifecycle/error status.
Swift converts cells to UTF-16 offsets only for macOS text/accessibility APIs.

Full and partial snapshots include the Boolean `backarrow_key` for DEC private
mode 67. Older helpers omit it. Treat an absent value as false. The host
uses it only for legacy Backspace. The default is DEL (127), set mode
selects BS (8), and Control reverses that choice. Kitty key reports retain
the Backspace identity 127.

**Kitty keyboard protocol.** The core answers the protocol's flag stack (`CSI > u`
push, `CSI < u` pop, `CSI = u` set, `CSI ? u` query), separately for the main and
alternate screens, and reports the active flags as the snapshot integer `kitty_flags`
(1 disambiguate, 2 event types, 4 alternate keys, 8 all keys as escape codes,
16 associated text). The Swift app encodes keys from those flags; with 0 the
legacy encoding is unchanged byte for byte. The flags are as fresh as the last
snapshot, so a key typed within one poll interval of a flag change may use the old mode.

**Kitty graphics.** The core answers a subset of the Kitty graphics protocol sent
as APC strings: queries (`a=q`), direct (`t=d`) raw RGB/RGBA (`f=24|32`) and PNG
(`f=100`) transmission with optional zlib (`o=z`) and `m=` chunking, image numbers
(`I=`; `i=` and `I=` are mutually exclusive, replies echo `i=...,I=...`), placement
(`a=T|p`) with source rectangles (`x`,`y`,`w`,`h` in image pixels, offsets `X`,`Y`
inside the first cell, spans derived from the source aspect ratio unless both `c`
and `r` are given) and deletion (`a=d`). PNG is checked against the pixel limit
from its header before any frame is allocated, normalized to RGBA8 from every
colour type and bit depth, and APNG yields only the default image; direct `o=z` PNG
inflates with the `S=` limit when given (else 32 MiB) and queries decode the
header only: a compressed query inflates just its first 64 KiB, so it answers from
the header without checking the rest of the stream (an `S=` of at most 64 KiB is
still checked exactly). Unfinished chunked transfers in all sessions share a
192 MiB budget of their own, separate from the image budget, so holding one never
evicts an image; a chunk past it answers `ENOSPC`. After a chunked transfer fails
(`ENOSPC`, or more than 48 MiB of base64), the rest of its continuation chunks are
dropped without a reply up to and including its last (`m=0`) chunk; a command with
any other key starts a new transfer. Files (`t=f`), temp files (`t=t`) and shared memory (`t=s`) follow
Kitty's rules: the payload is the base64 path or object name, `O=`/`S=` select the
byte window, reads are bounded by what the format needs, temp files must sit in a
temp directory with `tty-graphics-protocol` in their name and are deleted after
the read, shared memory is unlinked, and `t=f` reads only regular files outside
/dev, /proc and /sys (checked on the opened descriptor) and never deletes them.
Every media failure answers `EBADF:failed to read image data`. Queries through
any medium read their (tiny) probe data, so clients can pick a transfer mode.
`U=1` stores a virtual placement that is never drawn itself: cells holding
U+10EEEE with the image id in the foreground colour (24-bit or 256-colour), the
placement id in the underline colour and row/column/high-id diacritics show the
matching slice of the image, fitted into the placement's `c`x`r` cells; missing
diacritics continue the left neighbour's run. `P=`,`Q=` with `H=`,`V=` place an
image relative to another placement on the same screen (`ENOPARENT`, `ECYCLE`, `ETOODEEP` beyond 8
links); children move with their parent and are deleted with it. Animation
follows Kitty: `a=f` composes a frame (base frame `c=`, edit frame `r=`, offset
`x=`,`y=`, background `Y=`, `X=1` overwrite, gap `z=`, 40 ms default, negative
gapless), `a=a` sets `s=` state (1 stop, 2 loading, 3 run), `c=` current frame,
`r=`+`z=` a frame's gap and `v=` loops (1 infinite), `a=c` copies a rectangle
between frames, and `d=f`/`d=F` delete a frame (`d=F` on a still image deletes
it). At most 512 frames per image count against the session pixel budget; the
image's pixels are always the frame on display, and each new displayed frame is
a new generation. Retransmitting an existing id
first deletes all of its placements; images sent with neither `i=` nor `I=` are
freed as soon as their last placement goes away. When a new image would exceed
the limits the core first evicts images without placements (oldest first), then
those whose placements are all in scrollback, before failing with `ENOSPC`;
placement overflow evicts scrollback placements first. Images are at most 8 Mi
pixels, one session holds at most 128 MiB of pixels and 256 placements, all sessions together at most 512 MiB of pixels (a transmission that would pass it, after evicting this session's evictable images, fails with `ENOSPC`), and zlib
output is capped at the declared size and a hard 128 MiB ceiling. Deletes implement every `d=` mode
(a/A visible-only, i/I and n/N by id or number with optional `p=`, c/C at the
cursor, p/P and q/Q at 1-based x=,y= coordinates (q adds z=), x/X by column,
y/Y by row, z/Z by z-index, r/R by id range, f/F animation frames), affect only the
current screen, cancel a pending chunked upload, and free unreferenced image
data when uppercase (lowercase still frees idless images); unknown modes reply
EINVAL. The snapshot lists visible placements in `images` (`id`, `gen`
generation, pixel `w`/`h`, viewport `row`/`col`, `cols`/`rows` in cells, `z`,
and the additive schema-1 fields `sx`,`sy`,`sw`,`sh` for the source rectangle in
image pixels, `ox`,`oy` for the device-pixel offset inside the first cell, and
`dw`,`dh` for the destination size in device pixels when it is not the cell
rectangle, as for Unicode-placeholder slices; the top-level `animating` flag is
true while a placed animation is playing);
unknown keys are ignored. Pixels do not travel in JSON: `akitty_image_read_v1(session,
image, out, capacity)` copies `w*h*4` RGBA bytes and returns the count, or 0 on
any error. Placements follow the text: scrolling (including scroll regions, RI,
IL/DL and a full scrollback buffer), ED, and reset move or delete them with the
content on the current screen. Alternate-screen images are removed when that
screen is left. Primary device attributes (`CSI c`) answer `CSI ? 62 ; 22 c` (VT220
with ANSI colour), which clients such as `kitten icat` use to end their graphics
probe. `CSI 16 t` (cell size in pixels) is answered from the cell size
the host reports via `cell_size`, and the kernel window size reports pixel
dimensions derived from it; `cell_size` also pushes a PTY resize so the ioctl
updates without a grid change. Before a host reports cell metrics, `CSI 14 t`
(window pixels) and `CSI 16 t` use 8×16 pixels per cell. `CSI 14 t` reports the
full dimensions even when they exceed 16-bit values; the kernel ioctl remains
clamped to its 16-bit fields.

Each snapshot allows up to 4096 resolved Unicode placeholder fragments. A screen
that exceeds this bound returns an error rather than omitting visible images;
unresolved placeholders do not count toward the limit. Successful `cell_size`
changes invalidate the snapshot revision so cached placeholder geometry refreshes.

**Program chrome.** A session holds one chrome document: a one-line status, a mark, a progress value, and an optional sprite. Two entries share one validator. A program sends `OSC 771` as `ESC ] 771 ; <json> BEL` or `ESC ] 771 ; <json> ST` (`ESC \`). The JSON is the document itself (no `op` or `id`). A host sends the same fields to `akitty_request_v1` as `{ "op": "chrome", "id", ... }`. `OSC 771` is removed from the byte stream before the terminal parser, including when it is rejected or its body exceeds 64 KiB, so it never appears as grid text. That cap applies only to `OSC 771`. Every other OSC sequence, including title `OSC 0` and `OSC 2` and a clipboard `OSC 52` whose base64 is larger than 64 KiB, passes through unchanged up to a 128 KiB body. The shell title stays the window title and the tab label; chrome text does not replace it. A title that is empty after control characters are removed (`ESC ] 2 ; BEL`, as a program clearing its title on exit sends) restores the default `Akitty`, as the title reset `CSI 23 t` does, so a tab is never blank. There is no video decoder and no plugin or script runtime.

Each accepted update replaces the whole document. Omitted fields clear the previous ones. `"clear": true` removes the document and skips the other checks. An empty update is an error and does not replace anything. A rejected update, from either entry, leaves the previous document in place. `OSC 771` that fails validation is consumed and reported only by leaving the document unchanged. The ABI returns `{ "ok": false, "error" }`.

`status` is `{ "text", "tone", "expires"? }`. `tone` is `info`, `warn`, or `error`. Control characters are removed from `text` and the result is capped at 128 characters. `expires` is a Unix time in milliseconds. When `expires` is already past at snapshot time, the status and the progress value are not current; the mark and the sprite stay until a later replace or clear. `mark` is `idle`, `busy`, `error`, or a frame index `0` through `3`. `progress` is a finite number from 0 through 1, or the string `"indeterminate"`.

`sprite` is `{ "w", "h", "frames" }` with `frames` holding standard Base64 of raw RGBA8 with straight (not premultiplied) alpha, one entry per frame. The image is 1 through 32 pixels on each edge and contains 1 through 4 frames, each exactly `w * h * 4` bytes. A path, file, URL, URI, or shared-memory source is rejected, as is any `source` other than `rgba` or `inline`. Unknown fields are rejected. Sprite pixels travel inline in the snapshot; `akitty_image_read_v1` is only for Kitty graphics placements.

The snapshot includes `chrome` only while something is still current: `status` (`text`, `tone`), `mark`, `progress`, and `sprite` (`w`, `h`, `frames`). A partial snapshot carries the same object, so merging it keeps or drops chrome with the core rather than with the previous frame. While status or progress is current, the macOS pane shows that text and progress in place of the column count. While progress or the `busy` mark is current, the program's tab shows the sprite's shown frame (or a dot without a sprite) next to its title in a 14-point square, so a 28-pixel sprite maps one-to-one on a 2x display; whole-number enlargements stay unsmoothed and other scales are smoothed, in every tab, not only the selected one. When that work ends while the tab is not selected in the key window, the tab keeps a finished dot until it is shown. A bell (`BEL`) that rings while the tab is not selected in the key window marks the tab with a bell glyph, which outranks the sprite, and prefixes the tab label and the window title with `🔔 ` until the tab is shown, as Ghostty's bell title does. The app plays a bell sound at most once a second when **Settings → Sound → Play a sound when a program rings the bell** is on. It is off by default. Status alone is not work. Nothing is drawn in the window title bar. Reduce motion shows sprite frame 0. Otherwise a frame-index mark shows that frame when it exists, and a named mark shows frame 0.

`{ "op": "program_chrome", "id", "enabled" }` is the host switch, also exposed as the setting "Allow programs to set the status bar". It defaults to on. When it is off, `OSC 771` is still consumed but does not change the document, and `chrome` from `akitty_request_v1` still does.

For programs running inside the terminal, the [TypeScript SDK](../packages/akitty-sdk/README.md)
encodes OSC 771, merges field updates into full documents and manages sprite ticks.
Native hosts keep using the C ABI; the SDK does not create or attach to sessions.

**Delta snapshots.** Blank cells on the default background are not listed in `cells`;
`lines` holds every column, and a missing cell is one space. When `since` equals the
revision of the last snapshot the core sent for that session and the grid size is
unchanged, the core may reply with `"partial": true` and `"dirty": [rows]`. Then
`cells` holds only the dirty rows' cells and `lines` only their text, in `dirty`
order; the client replaces those rows in the snapshot it holds and keeps the rest.
Each dirty row appears once. The native client requests a full snapshot if a row
repeats or a cell belongs to a row outside the update.
Rows are compared by a 64-bit content hash (characters, colours, attributes,
selection, links), so a hash collision at worst delays one row's repaint.

Full and partial snapshots include `wrapped` when non-empty: the strictly increasing
visible row positions (0 through `rows - 1`) whose row soft-wraps into the row after
it. In a partial snapshot it still describes the whole visible screen, not only the
dirty rows, and is unaffected by `shift`. The optional `wrap_padding` array lists
the subset of those rows whose final column holds padding left by a wide glyph
wrapping to the next row. An empty or missing array means no known padding.
Readers preserve all other spaces when joining rows. Older cores omit both fields.

Streaming output scrolls the screen, and that changes every row's hash. A client
may request `"allow_shift": true` on each snapshot call to opt into shifted row updates.
Omitting it or setting it to false preserves schema-1 row replacement semantics,
even with `compact: true`; a response never contains `shift` without this opt-in.
The native Mac app opts in. An opted-in partial snapshot may carry
`"shift": k`, an integer with `1 <= k < rows` that
is present only when it applies. The client then moves the rows it holds up by `k`
first: held row `r+k` becomes row `r`, the first `k` held rows are discarded, and the
last `k` rows start blank (`cols` spaces). Only after that shift does it replace the
`dirty` rows. `dirty` lists the rows that still differ after the shift, and every row
with no source row (the last `k` rows, always) is listed there. The core sends `shift`
only when it detects a scroll that reuses at least half the rows; otherwise it falls
back to row diffs or a full snapshot. A client must reject a partial whose `k` is
outside `1..<rows`, or whose `dirty` omits any of the last `k` rows, and must not
apply the remaining rows first: it asks again without `since` for a full snapshot
instead. A client that cannot apply `shift` at all must do the same.

Without a scroll, `shift` is absent rather than null, so a partial that is not a
scroll is byte-identical to a schema-1 partial from before the field existed. Any
other `since`, a resize, or a snapshot where every row changed (short of one that
scrolled) gets a full snapshot, so a client that lost state can always recover by
asking again without `since`. The `links` table is complete in every snapshot and
keeps its indices across partial ones, including shifted ones: a row that moved up
keeps the `link` indices it already resolved.

A client may request `"links_delta": true` on a snapshot call to stop receiving
the targets it already holds. Omitting it or setting it to false keeps `links`
complete in every snapshot. With the flag, a partial snapshot carries
`"links_base": n` and `links` holds only the targets that follow the first `n`:
the client's table becomes the first `n` targets it holds followed by `links`,
and every `link` index, old or new, addresses that table. `n` is the size of the
table in the snapshot the partial extends, so `links` is empty when no dirty row
introduced a target. A client that holds fewer than `n` targets must not apply
the partial and asks again without `since`. A full snapshot never carries
`links_base` and its `links` is complete. The native Mac app opts in for
sessions of the linked core, not for workspace helpers, which may predate the
field and reject it.

By default, every cell is a keyed object with `row`, `col`, `text`, `fg`, `bg`,
`bold`, `italic`, `underline`, `selected`, and `wide`. Colours are three-byte RGB
arrays. This remains the schema-1 format used by existing clients. Optional fields
are `ustyle` (1 single, 2 double, 3 curly, 4 dotted, 5 dashed), `ucolor` (RGB),
`strike`, `link`, `search`, and `active_search`. The last two mark visible literal
find hits and the active hit; absent boolean fields mean false.

A client may explicitly request `"compact": true` to receive positional cells:
`[row, col, text, fg, bg, attrs]`. The native app uses this faster format. Here `fg`
and `bg` are packed `0xRRGGBB` integers; `attrs` bits are 1 bold, 2 italic,
4 underline, 8 selected, 16 wide, 32 strikethrough, 64 search, and 128 active search.
Bits 8–10 hold the underline style (0 none, otherwise the values above). The
underline bit stays set for any style. Two optional elements follow only when set:
`ucolor`, the packed underline colour (`null` when only a link is present), then
`link`. Omitting `compact` or setting it to false always selects keyed cells,
including in partial snapshots.

With `compact: true` and `cells: "binary"`, `akitty_request_v1` appends a NUL
and a version-1 cell block after the JSON. In that JSON, `cells` is empty and
`cells_binary` is `{ "version": 1, "count", "bytes" }`. The block is
little-endian and follows the compact fields: row as i32, column as u16,
foreground and background as three bytes each, attributes as u16, a presence
byte, an optional underline colour and link, then a one-byte text length and
UTF-8 text. If any cell text is longer than 255 bytes, or a column or link
index does not fit, the core keeps JSON cells for the whole snapshot and
sends no block. The in-process `request()` helper cannot carry the block and
returns `binary cells require the C ABI response path`. The workspace
transport accepts this negotiation in the nested snapshot request of
`call` and `pane_call`. Its four-byte big-endian frame length counts the
entire payload, including the separator and cell block when present.
Check for the separator on each reply. A later snapshot on the same
connection can use JSON cells or report no changes.

`link` indexes the complete `links` table (after a `links_delta` partial is merged), which is present even when empty.
It holds at most 256 unique OSC 8 targets of at most 2,048 bytes with no control
characters; others are dropped. The core does not judge schemes: Swift opens only
http, https and mailto targets, and only on Command-click.

Calls may move between threads. The registry lock only looks up/creates/removes
handles; session state is separately protected. Closing removes future lookup
access while existing calls retain ownership until completion. Panics do not
unwind into C; a poisoned session reports an error and can still be closed and
recreated without disabling other sessions.

Schema 1 is Akitty's contract, independent of the pinned terminal dependency.
Removing or changing a documented field/semantic requires a new ABI/schema major.
Additive response fields must be tolerated; unknown operations must fail.

`create` accepts optional `scrollback` in the range 0..20000 lines (default 5000).
It also accepts optional `restored_text` (at most 200 lines and 16 KiB UTF-8).
The core removes control characters except newlines and inserts this plain text,
with previous-session and fresh-session markers, before starting the new PTY.
It never writes saved text to the shell. `recent_text` takes only `id` and returns
`{text, untrusted:true}`: the latest 200 logical screen/history lines, at most 16 KiB,
without scrolling the viewport or consuming snapshot events. A row whose `wrapped`
flag is true joins the next row with no newline between them; such a row keeps its
trailing spaces except a single blank padding column left by a wide glyph. Other rows
trim trailing spaces, blank rows at the bottom are skipped, and the newest text is kept
without splitting a UTF-8 character.
Snapshots add `alternate_scroll`, the current DEC mode 1007 flag. Native scrolling
in the alternate screen emits cursor keys only while this flag is enabled; mouse
reporting retains priority and Option bypasses program input.

For non-headless `create`, the core reserves child cleanup, wake pipes and
both PTY threads before it starts the shell. Failing any of these steps
returns an error without a session ID. A failed handoff after spawning
the child warns that shell startup files may have run. Do not retry
automatically.

Normal PTY termination reports the child exit code. The native UI closes an
ordinary pane on any reported exit code and leaves engine or PTY failures
visible for restart. A persistent pane stays open after its shell exits so
the retained output can be reviewed until the pane or workspace is ended.

## Shell observations and host command control (added in 1.1.0)

These are additive schema-1 operations; no C symbols or existing fields change.

| Operation | Fields after id | Result / behavior |
| --- | --- | --- |
| command_history | after? (default 0) | commands with id > after, oldest_id, last_id, untrusted |
| shell_state | none | `{shell, control, title, exited, program_status, tty_device}`: the first five are the same fields a snapshot carries, read without consuming the snapshot's pending bell, clipboard or animation state. `tty_device`, which only `shell_state` reports, is the PTY terminal's device number (`st_rdev`), or null for a headless session; a process whose controlling terminal has this number was started in the pane |
| command_output | command_id | command_id, output_base64, truncated, complete, untrusted; unknown/evicted id fails |
| control_acquire | actor | exclusive lease; actor 1–64 UTF-8 bytes without controls |
| control_release | lease | return control; stale lease fails |
| control_reclaim | none | human takeover revokes lease and authorization, without interrupting process |
| command_authorize | lease, command, expected_cwd? | authorization, expires_in_ms=30000; trusted host approval entry |
| command_deny | lease | revoke pending authorization and record denial |
| command_execute | lease, authorization, command | accepted, after_command_id, completion_untrusted=true |
| control_audit | after? (default 0) | events after sequence, oldest_seq, last_seq |

`create.shell_integration_dir` opts into the bundled local bash/zsh integration.
It is a trusted absolute resource directory of at most 4096 bytes; other shells
or missing resources fail visibly. Omitting it preserves ordinary login startup.
The macOS app passes it by default only when the launched shell is bash or zsh.
See [startup and host contracts](AGENT_WORKFLOWS.md) for the bash login distinction.
`create.folder_history` (default true) set to false starts that integration with
`AKITTY_FOLDER_HISTORY=0`, turning off the zsh command-history menu; it has no other effect.

Full and partial snapshots add `shell` (cwd, ready, last_command_id, rejected,
untrusted=true) and `control` (owner, agent, audit_seq, prompt_edited: true once the current prompt
line was typed into or a command was sent, until the shell draws its next prompt). OSC 7 file URIs are decoded
into absolute paths (max 4096 URI bytes including the scheme and hostname, no
control characters), for display only;
the authority is not used to access a remote filesystem. OSC 133 A/B/C/D and OSC
772 base64 command text are consumed by the bounded stream filter. Metadata bodies
over 8192 bytes or malformed messages are rejected. OSC 772 decodes at most 4096
UTF-8 bytes without controls. Other OSC sequences retain existing behavior.

History holds 64 records: id, command, cwd, started_ms, ended_ms, exit_code (0–255
or null), interrupted and truncated. Per-command output retains the first 16384
raw bytes, base64 encoded at read time. No stdout/stderr separation is claimed.
Unknown completion, replayed prompt and premature restart do not invent a success.
All shell observations and output are untrusted and forgeable by PTY programs.

Authorization requires an integrated, unedited prompt and exact expected_cwd
(including null for unknown). It binds the exact command (1–4096 UTF-8 bytes,
one line, no controls), lease and directory. It expires on a monotonic 30-second
deadline and is consumed once, including on mismatch/readiness/queue failure.
A terminal-emitted completion cannot grant another authorization or release the
lease. Existing input/input_bytes operations represent human input and reject
while agent-controlled. Reclaim permits human input but does not stop the process.

Only the trusted host invokes authorization/control operations after authenticating
and approving the caller. The ABI does not implement network authentication or
ax-trust service connectivity. Audit is a 64-entry session-local ring, not a durable
security ledger; sequence cursors reveal eviction. See the host contract for
retention, sensitive-command handling and uncertain dispatch outcomes.

## Workspace layouts

This optional extension to the private workspace transport leaves the
native C ABI unchanged. The protocol 1 `hello` reply advertises
`workspace_layouts: true`. Clients without this capability use `create`,
`attach`, `call` and `image` for one pane. A legacy attach fails if the
group has multiple panes. A layout attachment must use pane-specific
operations even while only one pane exists. A request's nested core `id`
does not select a workspace pane.

With `workspace_ids: true`, `hello` also reports `pane_limit` (1–8 per
workspace) and `pty_limit` (1–32 per account). Use the smaller of the
two for a single workspace. Both are ceilings for the running daemon.
The daemon checks availability again when reserving a slot, including
pending launches and retained panes. Each list entry and layout
opening includes a public `workspace_id` of 64 lowercase hexadecimal digits.
It survives closing the first pane and changes on recreation, even under
the same name. An ID confers no control or approval rights. Use
`attach_listed` on the terminal channel and compare the returned ID with
the selected entry. Never fall back to a name-only attach after a mismatch
or a change of capabilities. Older clients can still use the original
operations.

| Operation | Request fields | Result |
| --- | --- | --- |
| `list` | None | Entries include `pane_count` and `exited`, true only when all shells in the group have exited. Current helpers also report `unavailable` for failed status reads and `idle_seconds` since the most recent pane creation or PTY output, measured on the host's monotonic clock. |
| `create_layout` | `name`, optional `shell`, `cwd`, `scrollback` | Reserve a name and one PTY, then return `layout`. |
| `create_starter` | `name`, `starter` of `three` or `five`, optional `shell`, `cwd`, `scrollback` | Reserve all slots and create the complete group, returning `layout` and `workspace_id`. |
| `attach_layout` | `name` | Reserve the group's sole writer and return `layout`. |
| `attach_listed` | `name`, `workspace_id`, optional `supports_stacks` | Check identity and layout support under the registry lock before reserving the writer, then return `layout` and `workspace_id`. |
| `save_layout` | `layout` | Replace validated geometry and focus, returning an empty object. No PTYs change. |
| `add_pane` | `relative_to` pane number, `placement` of `tab`, `split` or `below` | Insert the next tab, append a column on the right, or insert a row immediately below the source. Return the new `pane` and `layout`. |
| `pane_call` | `pane`, `request` | The same bounded terminal operations as `call` on the chosen pane. |
| `pane_image` | `pane`, `image`, `bytes` | The selected pane's image, using the same raw reply as `image`. |
| `prepare_pane_updates` | `pane` | A single-use update offer for that pane. |
| `end_panes` | `panes` | End a nonempty, distinct, proper subset of the group's panes and return the remaining `layout` and any `cleanup_warning`. |
| `end` | None | End the entire attached workspace and return an empty object or `cleanup_warning`. Extra targeting fields are rejected. |

`create_starter` requires `workspace_starters: true`, `workspace_layouts: true`
and stable workspace IDs. The same operation on the local version 2
channel takes the required shell settings of `create_layout` plus `starter`
and returns independent controls for each pane. The two layouts use
ordered pane IDs from 1, equal weights of 1, and tabs of two panes with
one pane in the final tab. Each tab focuses its first pane and the first
tab opens selected. The app offers this choice on this Mac only.

Clients must send a single operation and check the complete response.
Starting groups occupy capacity but appear in `list` only when all PTYs
have been created. On connection loss, check again before attempting
another create. A complete group may already exist. Older helpers cannot
interpret this operation as a one-pane creation.

A layout opening can also report `supports_window_size: true` for that
writer. Only a local Mac connection with a workspace ID and this flag
may include `"window_size":{"width":768,"height":542}` in `layout`.
These are integer content dimensions in points. Width must be 400–16,384
and height 250–16,384. Invalid saves leave the prior layout intact.
The initial layout omits the pair. Adding or removing panes preserves
it, and saving a layout without it clears it. Both ordinary and reviewed
openings use the same rules. Never send or apply dimensions over SSH.
Linux helpers reject the field on save. Older helpers omit the flag.

An example layout with two tabs and three panes follows.

```json
{"selected":2,"tabs":[{"panes":[1,2],"focused":2,"weights":[2,5]},{"panes":[3],"focused":3,"weights":[1]}]}
```

When `hello` reports `workspace_stacks: true` together with layouts and
stable IDs, a client that understands both split axes sends
`supports_stacks: true` on `attach_listed` or on the local version 2
`attach_layout` with its review instance. A stacked layout rejects a
client without this flag before acquiring the writer. The version 1
name-only `attach_layout` operation still accepts only flat layouts.
Omit the flag, `below` and `row_weights` with older helpers.

This example places pane 3 below pane 1 and pane 2 on the right.

```json
{"selected":3,"tabs":[{"panes":[1,3,2],"focused":3,"weights":[2,5],"row_weights":[[3,7],[1]]}]}
```

Pane order runs top to bottom in each column, from left to right.
`weights` holds one relative width per column. Include `row_weights`
only if at least one column has multiple rows. Its lists give the
relative heights in each column, with `[1]` for a single pane. Their
lengths must sum to the pane count. A new column or row gets the
rounded mean weight of its siblings, with ties rounded up. When the
last stacked pair is reduced to a single pane, the tab again uses the
original flat encoding. All weights are integers from 1 to 1,000,000.

The daemon assigns positive, nonreused 32-bit pane numbers within a named
workspace's lifetime. A tab includes each of its panes once, one focused pane
from that tab and the applicable split weights. The
selected pane must be its tab's focus. A saved layout must include exactly
the current set of panes. There are at most eight panes per workspace and
32 per account. The app bounds listing and layout replies to 32 KiB. On
an ambiguous structural change, reattach and read the layout before taking
another action. Never replay the change automatically.

## Workspace output notifications

Protocol 1 helpers advertise `output_updates: true` in `hello` when
these optional operations are available. Each reply uses the existing
schema-1 JSON envelope.

| Operation | Connection | Result |
| --- | --- | --- |
| `prepare_updates` or `prepare_pane_updates` | Attached data connection | `{"key":"..."}` with a fresh one-use 64-character hexadecimal key. Each pane can have one outstanding offer or subscriber. |
| `subscribe_updates` | First request on a new connection | Empty object after matching `name` and `key` to the current attachment. |
| `wait_update` | Subscribed connection | `{"changed":true}` when the PTY has signalled a change. Returns `{"changed":false}` after about 10 seconds without a change. |

A subscribed connection accepts only `wait_update`. The client sends one
request at a time and fetches a fresh snapshot after subscribing. A change
reply is a hint to fetch the latest snapshot using the existing revision
rules. Hints can cover multiple changes and are capped at 120 per second
per subscriber. They carry no terminal data, lease,
or approval authority. Detaching or ending the data attachment closes its
subscriber and revokes any outstanding offer. The app can keep the data
connection open and use periodic snapshots if a helper refuses the offer
or the subscriber disconnects. After a bound subscriber closes, the data
attachment can issue a new offer. The bundled helper can relay these frames
over SSH without a protocol-major change.

For a terminal-only local workspace the app can use the private socket
for its subscriber when the same-user daemon matches the bundled helper
build. This channel is limited to `subscribe_updates` and `wait_update`
under version 1. It cannot open sibling connections or handle version 2
requests. A different build keeps the relay. The data connection and
the review-capable workspace connection rules are unchanged.

## Local workspace control protocol

This is a private macOS app-to-daemon socket protocol. The C ABI, schema 1,
Web transport and agent IPC protocol do not change versions. The version 1
workspace `hello` reply may advertise `local_approval`. In `list`, a non-null
`approval_instance` identifies an eligible workspace. It is public to the
account and confers no authority. Version 1 cannot attach to that instance.
Its `call` allowlist continues to exclude host control operations.

The first frame on each direct socket has a four-byte big-endian length
and a UTF-8 JSON object of the form `{"version":2,"local":{"op":"…"}}`.
Requests are at most 32 KiB. Unknown fields, operations and versions are
rejected. Replies use the existing version 1 response envelope. A review
that lacks an idle foreground shell and clean prompt returns
`error_code: "shell_not_ready"` like an ordinary pane. The app
limits control replies to 1 MiB and each exchange to three seconds. Idle
connections time out after 60 seconds. An attached control client sends a
check every 15 seconds.

| Operation | Fields | Effect |
| --- | --- | --- |
| `create` | `name`, `shell`, optional `cwd`, `scrollback`, `folder_history` | Start an integrated bash or zsh shell using the helper's resources. Return `instance`, `attachment` and `secret`, each a random 256-bit value encoded as hex. |
| `attach` | `name`, `instance` | Reserve the sole writer and return a fresh attachment and secret. After either open operation this socket accepts version 1 terminal frames only. |
| `bind` | `name`, `instance`, `attachment`, `secret` | Consume the secret once on a separate socket from the same authenticated process. Return the shell's `tty_device` and current `audit_seq`. |
| `review` | `request_id`, `pid`, `command`, `deadline_ns` | Hold one pending command and lease. Return request ID, a fresh random 256-bit `ticket`, reported `cwd` and kernel `directory`. The absolute Darwin monotonic deadline is at most 120 seconds away. |
| `decide` | `request_id`, `ticket`, `decision` | Consume the matching pending review once. Only `allow` can authorize and queue its original command. `deny` and `cancel` release the lease. |
| `reclaim` | None | Cancel the pending review and release input without sending a signal to the shell. |
| `check` | None | Confirm the live binding and return `exited`. |
| `receipt` | `request_id` | Look up the last 64 outcomes without dispatching. An absent entry returns `unknown`. |
| `audit` | `after` | Read the session's bounded control audit from a sequence cursor. |

For layout-capable local approvals, use `create_layout` or `attach_layout`
and include the listed `workspace_id` on attach when supported. This is an
additional match alongside the original required `instance`. Both are checked
in the version 2 handshake with the corresponding fields above. The
`approval_instance` in the listing is the instance of the lowest-numbered
surviving pane. List again after ending that pane. The response contains
`layout` and a `controls` array with a separate `pane`, `instance`, `attachment`
and `secret` for each shell. A subsequent `add_pane` returns a control record
only for the newly added pane. Use a separate `bind` socket per reviewed
pane, or leave every control unbound on a terminal-only reattachment.
Control records are never returned to a protocol 1 relay.

Only a bound socket accepts the last six operations. Request IDs use 1–64
ASCII letters, digits or `._:-`. The daemon reserves up to 4,096 reviewed
IDs per instance, including across detaches. A duplicate never opens a new
review. The supplied PID labels the local requester and grants no authority.
The daemon keeps core lease and grant IDs private. A successful dispatch leaves the input
lease in force until reclaim or disconnect. Shell output and command
completion remain untrusted. [Architecture](ARCHITECTURE.md#local-workspace-approvals)

## SSH workspace permission protocol

`akitty-workspace --capabilities` prints one JSON object. Its `scope` is
`installed_helper`, `os` and `arch` describe the build target, and
`ssh_permission_review` is `preview` on Linux and `unavailable` on macOS.
`capabilities` contains the protocol 1 features and build maxima of 8 and
32. Only a live `hello` reports the daemon's effective pane limits. This
offline diagnostic cannot establish daemon compatibility or grant approval.

The Linux helper advertises `ssh_permission_protocol: 3` in its version 1
`hello` reply. This optional channel carries one-time decisions for remote
Bash permission hooks. Terminal operations stay on version 1. The native C
ABI, local version 2 controls and local agent IPC stay unchanged.

On a layout attachment the data writer sends `prepare_permission_review`
with a `pane` ID. Its response contains `instance`, `attachment` and `key`,
each 32 random bytes encoded as 64 lowercase hexadecimal characters.
The instance identifies the original pane for its lifetime. Each new
offer replaces the previous review channel and expires after 20 seconds.

The app opens a second OpenSSH relay to the same destination. The first
frame is a four-byte big-endian length followed by UTF-8 JSON of the form
`{"version":3,"permission":{"op":"bind","name":"build","pane":1,"key":"…"}}`.
A local hook on the Linux host instead starts a one-request connection
directly to that account's daemon. Requests and control responses are
bounded to 32 KiB. Replies use the existing version 1 response envelope.

The daemon derives the route from the Linux socket peer. A hook can
belong to the pane's shell session or to a child session whose leader
has a live, same-account parent in that shell session. The second case
requires readable Linux procfs status records for both processes. The
daemon reads at most 4 KiB per record per check and holds two descriptors
per pending child session. Reparenting or losing the launcher withdraws
the pending request. Neither path accepts a caller-supplied process ID.

| Operation | Fields | Result |
| --- | --- | --- |
| `bind` | `name`, `pane`, `key` | Consume the key once. The app compares both returned identifiers with the original offer. |
| `request` | `review` | Linux hook socket only. Wait for one `decision` of `allow` or `deny`. No pane selector or request ID is accepted. |
| `next` | None | Return `request` once with `ticket`, `pid`, `review` and `remaining_ms`. Return null after five seconds of silence. |
| `check` | `ticket` | Return `current` while the presented request, caller and attachment remain live. |
| `decide` | `ticket`, `allow` (boolean) | Consume the current request and return a receipt for the write to the original waiting hook. |
| `cancel` | `ticket` | Withdraw a matching presented request without answering. A stale cancellation does nothing. |
| `receipt` | `ticket` | Read one of the last 64 outcomes of this pane across attachments. Never repeat a decision. |

Only the bound control socket accepts the last five operations. The app
checks a pending request once a second. A control socket with no request
for 15 seconds expires. Each pane has room for one pending review for at
most 45 seconds. The daemon creates a fresh 256-bit ticket for each review.

A review contains an `agent` of `claude-code` or `codex`, a nonempty
`command` of at most 4,096 UTF-8 bytes, and optional `cwd` (absolute,
512 bytes) and `reason` (1,024 bytes). The app validates the command again
before showing it. A receipt of `allow_sent` or `deny_sent` means the
helper wrote a complete framed answer. `cancelled` indicates withdrawal.
An absent, evicted or indeterminate receipt is `unknown`. No receipt
establishes agent execution or success.
