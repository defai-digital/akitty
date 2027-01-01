# Siri and Shortcuts on macOS 27.3

The native Apple Silicon app requires macOS 27.3 or later. Siri integration is
built and tested with stable Xcode 27.3 and macOS 27.3. Spoken Siri
qualification is a separate device check described below.

AkiTTY 3.1.0 raised the minimum from macOS 27.2. AkiTTY 3.0.10 is the last
version for macOS 27.2. AkiTTY gives Siri the fixed English phrases below.
It does not support [requests in your own words](#siri-tools-and-app-skills).

AkiTTY 3.1.0 includes 16 actions for Shortcuts, including two
[automation actions](#wait-for-a-terminal-and-reclaim-input) and four
[workspace actions](#use-an-attached-workspace-in-shortcuts). The ten
default App Shortcuts ship with English trigger phrases. System language,
region, device support and Siri settings affect discovery and speech recognition.

Press **⌘,** and select **Siri** in Settings, or choose **Help → Set Up Siri…**.
The page walks you through a read-only test and links to Shortcuts and macOS Siri settings.

Right-click an ordinary terminal pane and choose **Copy Siri Phrase** to copy
**List terminals in AkiTTY** or **Get terminal status in AkiTTY**.
Hold **Option** as you right-click when a terminal program handles mouse events.
For attached workspaces, use **List AkiTTY Workspace Panes** in Shortcuts instead.
The clipboard receives only the English phrase. The click leaves your selection
intact. If Siri asks which pane to inspect, choose it when prompted.

Choose **Help → Siri and Shortcuts Guide…** to see all 16 actions. The
**Terminals** tab pairs the ten action names with example phrases and
explains the two automation actions. The
**Workspaces** tab shows how to create a shortcut for switching panes.
Choose **Open Shortcuts** to launch the Mac app, then create a shortcut
and search for **AkiTTY**. Opening the guide or the Shortcuts app leaves
terminals and approval settings unchanged.

## Get started on macOS 27.3

1. Install AkiTTY and open **Akitty.app** once.
   When building from source, use `bash scripts/build-app.sh debug` and open
   `build/Akitty.app`. The packaging script includes the required metadata;
   launching a standalone executable from `swift build` is not the setup path.
2. In **Settings → Siri**, choose **Open Shortcuts**. Create a shortcut named
   **Desk Check**. Add **List AkiTTY Terminals** and click **Run**. Look for one
   result per terminal pane, including splits. Attached workspaces use a separate action.
3. Return to **Settings → Siri**, choose **Open Siri in System Settings…**,
   and turn on Siri. Search for **Siri** in the System Settings sidebar if needed.
   In AkiTTY’s Siri settings, choose **Reset Count** if the count is nonzero.
   Say or type “List terminals in AkiTTY” in English. Check the count again.
   If it stays at zero, try “List AkiTTY terminals” in a fresh request.
   AkiTTY supplies the pane count and up to three names when the action runs.
4. Try “Request a command in AkiTTY,” choose a current terminal, and enter `pwd`.
   Review the target and exact command in AkiTTY's approval sheet. Deny first,
   then make a new request and explicitly approve it to check dispatch.

Siri and Shortcuts requests do not require **Enable Local Agent Requests**.
That setting controls the local socket interface used by clients such as
`akitty-agent`. Command approval still applies to every Siri or Shortcuts request.

### Check whether the action ran

**Settings → Siri** counts runs of **List AkiTTY Terminals** in this copy
since launch or the last reset. Run **Desk Check** once in Shortcuts.
The count should increase by one, even with no ordinary panes. Reset it
before each Siri test and avoid running other shortcuts during the test.
Siri, Shortcuts and automations all use the same action. The counter
cannot identify the caller or tell whether Siri displayed the result.
It keeps no pane names or history and clears when AkiTTY quits.

A screen description, search result or keyboard advice can sound plausible
even when the count stays at zero. In that case this copy did not complete
the list action. For **Show agents in AkiTTY** or **Open a new terminal in
AkiTTY**, check for the overview or a new window directly. Those actions
leave the list count unchanged.

### If Siri doesn't respond

1. Leave one ordinary terminal open. Run **Desk Check** in Shortcuts. If it
   returns one pane, start a fresh Siri request and say just **Desk Check**.
   [Siri can run a saved shortcut by name](https://support.apple.com/guide/shortcuts-mac/run-shortcuts-with-siri-apd07c25bb38/mac).
   Compare the result with the one you got by clicking **Run**.
2. If Shortcuts returns an empty list, check **Settings → Siri** for other
   copies of AkiTTY. Use **Show in Finder** to locate the other copies.
   For an attached workspace, try **List AkiTTY Workspace Panes**.
3. Check that Siri is on and its language is English. Try typing the phrase
   in a new request. If that works, choose a shortcut name that's easy to say.
4. If **SystemIntents** reports a permission error opening **“(null)”**, open
   AkiTTY from Applications. Run **New AkiTTY Terminal** on its own in Shortcuts.
   If a window opens, try “Open a new terminal in AkiTTY” separately in Siri.
   If Shortcuts shows the same alert, record which action failed and the macOS
   version. On a managed Mac, ask the administrator about app launch restrictions.
5. To start a CLI, use “Request a command in AkiTTY” separately. Select an idle
   integrated pane, enter the command and review it in AkiTTY before approving.

## Default App Shortcuts

| Default shortcut | Action in the Shortcuts editor | Example Siri phrase | Behavior |
| --- | --- | --- | --- |
| New Terminal | New AkiTTY Terminal | “Open a new terminal in AkiTTY” | Opens a window with the configured shell and directory and returns its pane. |
| Open Folder | Open Folder in AkiTTY | “Open a folder in AkiTTY” | Asks for an existing folder, opens a window there and returns its pane. Never runs a command. |
| New Tab | New AkiTTY Terminal Tab | “New tab in AkiTTY” | Adds a tab to the chosen or current ordinary window. It inherits the focused pane's directory. With no window, opens one. |
| Split Pane | Split AkiTTY Terminal Pane | “Split the terminal in AkiTTY” | Adds a pane to the chosen tab and returns the new pane. Each tab holds up to eight. |
| Show Quick Terminal | Show AkiTTY Quick Terminal | “Show the quick terminal in AkiTTY” | Shows the quick terminal. Repeating the request keeps it visible. |
| Agent Overview | Show AkiTTY Agent Overview | “Show agents in AkiTTY” | Shows reported activity and input ownership across windows and panes. |
| List Terminals | List AkiTTY Terminals | “List terminals in AkiTTY” or “List AkiTTY terminals” | Returns ordinary panes and speaks the count and up to three names in the background. |
| Terminal Status | Get AkiTTY Terminal Status | “Get terminal status in AkiTTY” | Reads current reported activity, input ownership and shell readiness in the background. |
| Focus Terminal | Focus AkiTTY Terminal | “Focus a terminal in AkiTTY” | Brings the selected pane's window and tab forward. |
| Request Command | Request AkiTTY Command | “Request a command in AkiTTY” | Asks for a pane and exact command, then opens AkiTTY's approval sheet. |

For actions with required parameters, Siri or Shortcuts asks for the missing
values. Complex shell quoting and punctuation are best entered in Shortcuts
or reviewed carefully in the approval sheet. The App Shortcuts phrases include
the app name. A terminal reference is valid only while that pane remains open
in the same app instance; saved shortcuts must query or select current panes.

## Wait for a terminal and reclaim input

These two actions are in the Shortcuts editor from AkiTTY 3.1.0. They have no
fixed Siri phrase because an app can declare only ten App Shortcuts. Both run
without bringing AkiTTY forward and return the same pane with fresh status.

| Action in the Shortcuts editor | What it does |
| --- | --- |
| **Wait for AkiTTY Terminal** | Waits 1 to 25 seconds (20 by default) for the integrated shell to report an idle prompt or exit. |
| **Reclaim AkiTTY Terminal Control** | Returns the pane's input to you and revokes an agent's input lease. It does not stop a running process. |

A wait that reaches its timeout is not an error. Check the returned
**Readiness** in an **If** action: **Idle Prompt**, **Busy**, **Input Entered**,
**Shell Exited** or **Unknown**. Use **Repeat** for a longer wait. Text you
type at the prompt keeps the pane at **Input Entered**, and a shell without
integration stays **Unknown**, so both run to the timeout. An idle prompt does
not show whether the last command succeeded. Closing the pane ends the wait
with an error.

**Input Owner** is **Human**, **Agent** or **Unknown**. Prefer these two
properties to matching the **Shell Readiness** and **Input Ownership**
sentences, which remain for existing shortcuts.

## Siri tools and app skills

Released versions of AkiTTY support only the fixed phrases. Siri tools, which
let Siri choose an action from a request in your own words, are an Apple
developer preview. Apple offers the preview only in apps
[signed with a development profile or sent to internal TestFlight testers](https://developer.apple.com/documentation/appintents/siri-ai-developer-preview).
AkiTTY is distributed with a Developer ID, which Apple's list does not include.

Apple also says that
[adding any tool makes an app's App Shortcuts unavailable to Siri](https://developer.apple.com/documentation/appintents/bringing-custom-actions-and-content-to-siri).
AkiTTY 3.1.0 shipped with tools. Apple describes them as ignored in App Store
builds but does not say what happens in a Developer ID app, so 3.1.0 may not
answer the phrases. Later versions leave the tools out. Packaging and the
finished bundle check fail if an app contains a tool or an app skill.

### Build the developer preview

`AKITTY_SIRI_PREVIEW=1 bash scripts/build-app.sh debug` adds the tools and app
skills. The script signs the app for local use only. Sign it with your own
development profile before testing it with Siri AI. In this build the ten
phrases are unavailable to Siri. Release builds refuse the setting.

The preview marks the ten default actions and **Wait for
AkiTTY Terminal** as tools. Workspace actions are not tools. Neither is **Reclaim AkiTTY
Terminal Control**, because it runs without a confirmation and a wrong choice
would revoke an agent's input lease.

Two app skills in `macos/Siri/Skills.skillsbundle` tell Siri how to choose a
pane, read its status and request an exact command. They are guidance, not a
security boundary. Every tool requires local device authentication, and
**Request Command** always waits for your decision in AkiTTY's approval sheet.

Packaging confirms the tool registrations and compiled skills. Whether Siri
selects a tool for a particular request is a separate
[device check](#check-the-installed-app) and has not been qualified.

## Use an attached workspace in Shortcuts

These actions are available in AkiTTY 2.8.0 or later. Create a workspace
in AkiTTY first. You can attach through Shortcuts even when the window is
closed. Older single-pane helpers also work.

| Action in the Shortcuts editor | What it does |
| --- | --- |
| **Attach AkiTTY Workspace** | Opens AkiTTY's host and workspace dialogs. After you confirm both, returns the panes of that one workspace. |
| **List AkiTTY Workspace Panes** | Returns up to 256 currently attached panes on this Mac and over SSH, without activating a window. |
| **Get AkiTTY Workspace Pane Status** | Looks up a current reference and returns the last state observed in the app. It leaves keyboard focus alone. |
| **Focus AkiTTY Workspace Pane** | Brings the chosen window and tab forward and focuses the selected pane. |

For a shortcut that shows a running build, add **List AkiTTY Workspace Panes**
and pass its result to **Choose from List**. Pass the chosen item directly to
**Focus AkiTTY Workspace Pane**. To inspect the state first, insert **Get
AkiTTY Workspace Pane Status** before the focus action. Its result is also
a workspace pane. Keep the item as a pane reference until the last step.
Converting it to text exports a summary and loses the reference.

Each `WorkspacePaneEntity` shows the workspace name and pane number, the
connection kind (**This Mac** or **SSH**) and its last observed state
(**Waiting for screen**, **Attached**, **Agent controls input**, **Stale
screen**, **Terminal error** or **Shell exited**). A failed refresh hides
the old input owner until the next successful screen check.
The entity omits the SSH destination, terminal title, output, directory
and command. If SSH workspaces share a name, a window number distinguishes
them in the picker. That label may change when a window closes. An attached
pane can show an exited shell's retained screen.
The state does not verify job completion or remote connectivity.

Search by part of a workspace name or by a complete label such as
**Pane 1** or **build · Pane 1**. A numbered search excludes **Pane 10**.
If two SSH windows match, include the last label, for example
**build · Pane 1 · Window 2**.

To recover after a disconnect, start with **Attach AkiTTY Workspace** and
pass its result to **Choose from List**. Leave the host blank for this Mac
or enter an SSH alias. **List Workspaces** contacts that machine to fetch
the list. Only **Attach** connects to the selected workspace. Cancelling
either dialog leaves all workspaces as they were. A shortcut cannot supply
a host, a workspace name or approval settings. A new attachment starts with
reviews off. Showing an already attached window preserves its current setting.
SSH review requires a separate choice in AkiTTY. A shortcut cannot answer
a permission prompt or retrieve its command, reason or receipt.
Cancelling a shortcut during a lookup or attachment interrupts the pending
connection. Existing windows and running shells stay open.

The list, status and focus actions only use existing windows. None of the
four actions creates a shell, sends input or approves a request. **Request
Command** accepts only ordinary terminals. Detaching, ending a pane or
restarting AkiTTY expires the reference. Use the new references after
reattaching, even if the same shell is alive.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| AkiTTY actions are missing | Confirm the installed app contains this integration, open the app bundle, then reopen Shortcuts. For source builds, use the packaging script above. |
| Shortcuts works but a spoken phrase does not | Check that Siri is enabled and that its language matches the bundled English phrases. Spoken recognition remains a separate device check. |
| A saved terminal is no longer available | Run List Terminals or choose a current pane again. Pane references expire when a pane closes or the app restarts. |
| A workspace is missing from the list | Check that its window is attached and connected. Use List AkiTTY Workspace Panes. List Terminals only shows ordinary panes. |
| A command request is rejected | The chosen pane needs an idle integrated shell and must remain open. Finish or cancel any other pending request, then review a new request in AkiTTY. |
| A command was dispatched but the outcome is unclear | Inspect the terminal before issuing another command. Dispatch does not prove successful completion; avoid automatic retries. |

If discovery still fails, include the AkiTTY build, macOS version, Siri language,
and whether the actions appear in Shortcuts when reporting the issue. Terminal
output and command history are not needed for a discovery report.

## Command requests

Request Command always requires approval of the exact command and target in
AkiTTY. The command is one line of at most 4,096 UTF-8 bytes, without line
breaks or invisible control characters. AkiTTY rejects malformed commands
before selecting a different tab or revealing a hidden quick terminal.
Deny is the default. The action uses the same command validation, integrated
shell readiness check, input lease, one-shot authorization, bounded approval
lifetime, and event recording as local agent requests. Requests share the
[per-pane approval queue](AGENT_NATIVE.md#several-agents-at-once) and expire
120 seconds after enqueueing. Cancellation before approval, a closed target,
or a stopped request service prevents approval. Commands run with the shell's
existing OS permissions.

Siri and Shortcuts requests do not enable the local request socket. The
**Enable Local Agent Requests** setting continues to apply to socket clients.
The event timeline identifies a system-intent request as `siri_shortcuts`,
without claiming that the caller was necessarily spoken Siri rather than a
Shortcuts automation. Events contain command hashes and lengths, not command
text or terminal output.

After approval, the response reports dispatch, not successful completion.
Review the terminal and use **Reclaim Terminal Control** to return input to
yourself. Reclaim does not stop a running process. Never retry automatically
when a dispatch outcome is uncertain. Ordinary coding-agent operations remain
governed by that agent's permissions; this integration does not intercept them.

## Terminal references and runtime behavior

AkiTTY models ordinary panes as enumerable, searchable `TerminalEntity` values.
New Terminal, Open Folder, New Tab, and Split Pane return entities. Focus
Terminal, Terminal Status, Request Command, New Tab, and Split Pane accept an
entity, allowing Shortcuts workflows to pass exact pane references between
actions. Each pane's AppKit view carries its entity identifier. A transferable
text representation contains its location, name, reported status, host input
ownership and shell-reported readiness.

**Pane Location** helps distinguish terminals
with the same title. For example, two panes named `zsh` can appear in
**Window 1, Tab 1, Pane 2** and **Window 1, Tab 2, Pane 1**. List Terminals
includes the location when speaking a repeated name. Search by part of a
title or the complete location, ignoring capitalization. A complete position
matches only the current layout, even if a program sets its title to that
position. Check the results before selecting a pane. The quick terminal has
its own label. Ordinary windows are numbered in creation order among those
still open. Tabs and splits follow the current layout. After moving a tab,
use Terminal Status to refresh its position. Pass the pane reference to
later actions. A position may change or be reused when you close a pane.

Terminal Status reads current core state without consuming terminal events.
Entering text after a prompt changes **Shell
Readiness** to **Input entered since the last prompt**. AkiTTY rejects
new command requests until the shell reports a fresh prompt, even if you
erase the line. A retained pane with an exited shell reports **Shell exited**.
An idle prompt alone grants no permission.

Full terminal output, drafts, environment variables, command history and
working-directory fields are not exported or persistently indexed by this
integration. Program reports remain unverified.

Both pane queries accept at most 256 references per request. They preserve
selection order and omit expired references or identifiers over 128 UTF-8
bytes. A search over 512 UTF-8 bytes returns no matches. A cancelled
query stops without selecting a pane.

Both entity types use [Core Transferable](https://developer.apple.com/documentation/coretransferable/transferable)
for text export. Tests export a live result as UTF-8 plain text and import
it as a string, entirely in memory. The string contains the displayed
summary without a pane identifier. Neither entity accepts a text import.

All 16 actions require local device authentication. Both list actions, both
status actions and both automation actions declare `supportedModes = .background`.
The list, status and wait actions read only bounded metadata. Reclaiming only
returns input to the person. None of the six brings AkiTTY forward.
The other ten actions use
`.foreground(.immediate)`, bringing AkiTTY forward before they run. A cold
launch for a background request does not activate the app when no window
exists; a default launch, a folder opened before launch, or a foreground action
still does. The native package, Rust build, app plist, installer, and
metadata extractor all target macOS 27.3.
No terminal-specific system schema models these operations, so AkiTTY uses
custom entities and actions.

AkiTTY does not include an agent that can independently complete an open-ended
request such as "fix this project." Request Command submits an exact shell
command for approval. Conversational tool selection and multi-action
orchestration by Siri are outside the qualified scope.

## Build and verification

App packaging uses stable Xcode 27.3 with the Swift build engine, which produces
the compiler's `.swiftconstvalues` files. `build-siri-metadata.py` invokes Apple's
metadata extractor for the library and app and the phrase training processor.
The provider lives in the executable target because merging static library
action metadata does not preserve that library's default App Shortcuts.
Packaging checks the action list, local authentication, typed inputs and
outputs, entity properties and queries, execution modes and default shortcuts.
It requires a text command for Request Command and a folder-only picker for
Open Folder. It verifies that the stripped executable still contains the
Swift types and protocol conformances for the actions, both entity types,
their string and enumeration queries and the default shortcuts provider.
For each definition, the check compares its identifier and module with
the Swift type decoded from the linked executable. Swapping two action
bindings fails even when both implementations are present.
Xcode merges the statically linked library's metadata once through the
static metadata file list.
Both packaging and the finished bundle check require `toolsVersion` in
`version.json` to match the `xcode-tools` generator in `extract.actionsdata`.
Xcode 27.3 records `platformFamily` as `macOS`. Only the two-field
Xcode 27.2 header with version `3.0` and tools build `27B52` may omit
that field. For both versions, `xcrun vtool -show-build` must also report
a single macOS target for the executable. An explicit platform other
than macOS always fails.

It requires the cases of both typed properties and the wait limits, and rejects
any `ToolIntent` registration, linked `ToolIntent` conformance or
`Skills.skillsc`. Only a debug build with `AKITTY_SIRI_PREVIEW=1` requires the
exact set of tools instead. `appintentsskillsprocessor` then compiles the two
app skills, and packaging compares their text with the sources in this checkout.

`Contents/Resources/Metadata.appintents` is created before code signing.
The bundle declares English as its development language. The packaging check
also verifies the training bundle identifier, vocabulary, English title and
complete set of phrases for each default action. The expected phrases live
in `DEFAULT_PHRASES` in the packaging script so that dropping a phrase from
both compiler outputs fails verification. Without a development language,
Apple's processor can succeed with empty training data.

Automated checks:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
# Confirm this is the stable Xcode 27.3 installation.
xcodebuild -version
bash scripts/verify.sh
bash scripts/build-app.sh debug
```

The full gate covers native intent behavior, real PTY dispatch, installer OS
boundaries, release metadata, and the Web/Rust suites. It also builds the
private host and its Xcode UI test runner without launching either. This
catches missing Swift symbols, broken project settings and metadata extraction
failures without requiring UI Automation privileges. Packaging checks all 16
actions, ten default shortcuts, the background allowlist and nonempty
phrase training. Debug and optimized Swift builds must produce equivalent
intent metadata.

### Verify an app bundle without launching it

On a Mac with Xcode, use the checkout that produced the app. Run these
checks on the built app or on a copy extracted from its ZIP.

```sh
codesign --verify --deep --strict build/Akitty.app
python3 scripts/build-siri-metadata.py --check-bundle build/Akitty.app
```

The second command reads the packaged plist, action definitions, English
training file and Swift type and conformance symbols. It does not start
the app or change the Shortcuts library. The current source expects 16
actions, two entity queries, ten defaults and thirteen English phrases.
An older release such as 2.7.3 has ten actions and will fail this source
comparison even when its own shortcuts work. Use the device checks below
to verify system discovery and spoken recognition.

If your Xcode includes `sirimetadataanalyzer`, you can also run
`xcrun sirimetadataanalyzer build/Akitty.app --format json`. Compare
`summary.actionCount` and `summary.entityCount` with 16 and 2, and
`metadataDigest` with the SHA-256 of `extract.actionsdata`.
The analyzer can exit successfully even when it reports findings.

### Compare the v2.7.3 actions with a source build

On 17 December 2026 UTC, we compared the [official v2.7.3 archive](https://github.com/defai-digital/akitty/releases/tag/v2.7.3)
at `62e5da1` with a local optimized build at `21649ef` on macOS 27.2.1
using Xcode 27.3. Both app signatures verified locally. The ten existing
actions, their default shortcuts and the terminal query matched as JSON.
The four existing terminal properties were unchanged. The source build
added **Pane Location**, four workspace actions and a second entity and query.

| Bundle | Actions | Entities | Default shortcuts | English phrases | SHA-256 of `extract.actionsdata` |
| --- | ---: | ---: | ---: | ---: | --- |
| v2.7.3 | 10 | 1 | 10 | 12 | `93240e57c4d3908aa201321fc9b7f1c700b48a32edd9ee5eddfbfc913ab6785e` |
| `21649ef` | 14 | 2 | 10 | 12 | `931a143ac483492c332d27f5ffc69ac66a279c1f294af42116da9a7ba02557f0` |

Both the debug and optimized test hosts ran all 14 actions at `21649ef`.
The optimized host also reattached a shell started by the v2.7.3 helper.
We verified the app signature and all linked action types again after ZIP
extraction. This build was signed locally for testing.

The training files (`root.ssu.yaml`) were byte-identical. Xcode's
`sirimetadataanalyzer` returned the corresponding digest and zero
findings for each bundle. The comparison checks the packaged definitions.
It cannot confirm how a user's saved workflow or spoken phrase resolves
on a particular Mac.

### Test App Intents in a private app

The [Xcode UI test](../macos/Tests/AppIntentsSystem/IntentTests.swift)
uses [Apple's App Intents Testing framework](https://developer.apple.com/documentation/appintentstesting/testing-your-app-intents-code).
It targets a temporary bundle that links AkittyKit, with a
separate bundle identifier, one headless terminal and a private workspace
running `/bin/sh`. It leaves installed copies of AkiTTY alone.

| Command | What it checks |
| --- | --- |
| `scripts/test-app-intents.sh --build-only` | Builds the test host and the Xcode UI runner without launching either. |
| `scripts/test-app-intents.sh --check-host` | Calls all 16 actions, checks saved summaries and fresh approval across launches, then recovers three live shells after an abrupt exit. |
| `scripts/test-app-intents.sh --check-release` | Runs the same checks with optimized Swift code and the helper and shell integration from the local release build. |
| `scripts/test-app-intents.sh --check-interruptions 3 2` | Interrupts a disposable host three times and checks all eight shells across two workspaces. See the [recovery checks](../CONTRIBUTING.md#workspace-interruptions) for limits and the release variant. |
| `scripts/test-app-intents.sh --check-upgrade /path/to/Akitty.app` | Checks a single shell with the [v2.7.3 helper](https://github.com/defai-digital/akitty/releases/tag/v2.7.3) and the current client. |
| `scripts/test-app-intents.sh --check-archive-upgrade` | Builds the earlier multi-pane development host, then upgrades the host and relay while the same daemon keeps running. |
| `scripts/test-app-intents.sh --soak-muse 60 "$(command -v muse)"` | Reads both lists and checks four workspace references and their live CLI output for one minute. |
| `scripts/test-app-intents.sh --run` | Uses the system to run both list actions, query both entity types and pass the returned references to both status actions, the wait and the reclaim. |

The [macOS CI job](../.github/workflows/verify.yml) runs `--check-host`
after the normal gate and `--check-release` after packaging. The
[in-process checks](../macos/Tests/AppIntentsSystem/IntentHostChecks.swift)
compare the guide's action titles and example phrases with the extracted
metadata. They briefly show test windows, exercise the two attach dialogs, verify
that old pane references expire, switch tabs, split a selected pane, open a
temporary folder, reuse the quick terminal and show Agent Overview. The
fixture also detaches the workspace again, selects it through Overview's
local picker and checks the shell PID, fresh pane reference and disabled
review. This is a separate user action outside Shortcuts. The test
denies a command and cancels a second request during review in a private zsh
PTY. Both must leave input with the human and the output file absent. The
test approves a fresh request, verifies one write and reclaims input.

The private host also asks the workspace client to create a reviewed
shell and a five-pane workspace. Both attempts must fail. With
`--check-host`, the development helper rejects the ad hoc host.
With `--check-release`, run immediately after `scripts/build-app.sh release`,
the optimized client rejects the ad hoc helper before requesting a
workspace. Each check compares window and pane identities, verifies
the original shell PID and rules out a silent terminal-only fallback.
Neither host has the signing identity required for a successful local
workspace review. Verify that path separately with a signed build.

The first process enables **Save Summaries** in its own temporary event
directory. The second opens the same directory, checks the three saved
outcomes and approves one write to a separate file. It requests the same
write in another window and exits with the sheet open, without reclaiming
input or stopping the service. The driver places an incomplete replacement
beside the intact summary file to simulate an interrupted save.

The third process must discard that partial file and recover exactly four
read-only summaries. No pending request, lease or old terminal reference
can carry over. On a fresh shell it requests the first command and denies
it at a new approval sheet. Clearing saved summaries leaves only that
latest denial in memory. The driver checks each output file for exactly
one write after the corresponding approval and after every subsequent
exit. All test processes use in-memory terminal preferences and leave
the agent listener off. The third process also starts a draft in the real shell, checks
that both list and status actions report the edit, verifies that a new
command request is refused, then completes the original draft and checks
its exact output.

The fourth process creates a split and a second tab in a local workspace.
Each of its three shells reports its PID and waits for a signal. The host
exits without running window cleanup. The driver signals the shells only
after that process is gone. The fifth process checks the files the
shells wrote before it calls **Attach AkiTTY Workspace**. It verifies the
two tabs, split, selected pane, detached output and fresh references.
The test sends a new command to each shell and checks that the original
PIDs arrive without a second key or a manual refresh. The four workspace
actions never send the test input.

To check an optimized build locally, run `scripts/build-app.sh release` on
a clean commit, then run `scripts/test-app-intents.sh --check-release`
in that same checkout. It verifies the signature, source stamp, identity,
Swift conformances, action definitions and English phrases of
`build/Akitty.app`. The private test app links a copy of the release Rust
library with a separately compiled, optimized AkittyKit that allows test
access. The library must have the SHA-256 digest recorded in the app's
build stamp. The shell integration files must match their sources.
The test uses copies of the packaged workspace helper and zsh integration.
It never launches the production app or registers its voice phrases.

The test compares the separately extracted action definitions before using
the packaged file in the fixture. The installed copy must match the package
byte for byte before and after the test. The original extraction must also
remain unchanged. Xcode 27.2 build `27B52` produced all six orders of the
three `resolvableInputTypes` for the `command` parameter of
`RequestCommandIntent` across 40 archived builds. Only this order may
differ between two independent extractions from that tool. The check
requires the observed compact UTF-8 encoding and the same parameter
position. Each input type must occur exactly once. Every other byte
must match. Other Xcode builds require identical extractions.

For the optional upgrade check, pass the extracted, unmodified official
v2.7.3 bundle. The script copies only `Contents/MacOS/akitty-workspace`
and checks the signature and [pinned digest](COMPATIBILITY.md#checking-local-workspace-approvals-across-an-app-update)
before starting a private daemon. Both processes use the current Swift
actions. The first uses the v2.7.3 relay to create one shell. The second
uses the new relay to recover that shell and checks the older polling
path. The test leaves the source bundle and the installed app untouched.
To repeat this two-process recovery check with the optimized client, use
`scripts/test-app-intents.sh --check-release --check-upgrade /path/to/Akitty.app`.
The path names the old bundle. The current build comes from `build/Akitty.app`.

For the separate multi-pane test, use a checkout containing development
commit `03f810e323a3782589b2b14f588954930b6e1705`. The
[upgrade driver](../scripts/qualify-workspace-upgrade.sh) verifies the
tree, extracts the source under the fixture's private root and builds a
debug host and relay. Fetching the pinned build dependencies may require
network access. Use `scripts/test-app-intents.sh --check-release --check-archive-upgrade`
to test an optimized current host against the same earlier debug build.

The earlier host leaves four summaries and an unanswered review. It
also opens three shells in two tabs, then exits without detaching.
The driver checks which host and relay run at each step. It checks the
daemon PID, start time and socket throughout. The current host reads the
four summaries without restoring authority. It denies a fresh request
for the same command, checks the appended denial on disk and clears
the summaries. The current relay then recovers the original shells and
their detached output. The host adds a fourth pane, detaches and verifies
the same four shell PIDs and both splits after another attachment.
These checks do not install an update or exercise system Siri.

For a longer test on this Mac, use [four local Muse Code processes](../CONTRIBUTING.md#optional-qualification-runs)
with the echo provider. A hidden window holds two tabs with two panes each.
The test harness sends a different marker to each pane at startup and every
ten seconds. It checks the live output, the two list actions, workspace
references in reverse order and **Get AkiTTY Workspace Pane Status**.
The test requires all four event sources to remain connected, focus to stay
put and the agent listener to stay off. It calls Swift directly.
The report includes process samples and requires all four CLI processes to
exit normally. Use `--run` separately to test delivery through macOS.
The [15-hour run](WORKSPACE_QUALIFICATION.md#swift-app-intents-over-15-hours)
checked 5,401 rounds of list and status calls. It also exposed memory
growth on the workspace notification connection, which led to a fix
in `7194aee`. A [one-hour repeat](qualification/app-intents-muse-1h.json)
on that revision verified all 361 rounds and 1,444 pane outputs.
The [21-hour repeat](WORKSPACE_QUALIFICATION.md#swift-app-intents-over-21-hours)
at `13d6a30` checked 30,244 pane outputs. Host RSS finished below its
starting value. The four CLI processes grew in aggregate over the run.

With Docker available, [test the four workspace actions over SSH](../CONTRIBUTING.md#optional-qualification-runs)
using `scripts/test-workspace-ssh-mac.sh`. The test lists two Linux panes,
reads status without changing tabs, focuses a pane, detaches and uses
**Attach AkiTTY Workspace** to restore the same shell with a new reference.
It checks that reattaching leaves SSH review off.

To use real CLI requests in that test, run
`scripts/test-workspace-ssh-mac.sh --agents`. While an AppKit approval
sheet is open, the status action reads the selected and background panes.
The test requires both references and the original pending request to
survive with focus unchanged. Test code chooses the sheet responses
separately. Linux checks the effects of the decisions made on the Mac.
The CLI clients use a fixed offline model response. See the
[seven verified CLI turns](WORKSPACE_QUALIFICATION.md#ssh-permission-review-and-app-intents)
for the client versions and observed results.

Run `scripts/test-app-intents.sh --run` on an unlocked test Mac. Xcode may ask you to
authorize UI Automation locally. A setup timeout or a successful build
alone does not verify cross-process invocation. The normal verification
gate builds the runner and fixture without requesting that permission.

### Check the installed app

Device qualification still needs the following checks on the installed macOS
27.3 bundle; calling `perform()` in a unit test does not establish spoken Siri
recognition or system discovery:

- Confirm all ten defaults in Shortcuts and Spotlight. Check all 16 actions
  in the Shortcuts editor and verify that the six background actions answer
  without activating AkiTTY.
- Use the notarized app that people download, and remove other copies of
  AkiTTY first. macOS can register each copy it finds, including builds in this checkout.
  Type each phrase to Siri before speaking it. If only typing works, Siri is
  not recognizing the name.
- Run the workspace workflow with local and SSH panes. Cancel at each dialog.
  Detach and use Attach AkiTTY Workspace, confirm the old reference fails
  and choose the new one. Verify that local agent requests remain off for
  a new attachment.
- Quit AkiTTY uncleanly (Force Quit, or turn off "Close windows when quitting an app"
  in Desktop & Dock), then ask List Terminals with AkiTTY closed. It must still
  answer without opening a window; a normal launch afterwards must open one.
- Invoke each listed phrase with Siri, with the app both closed and running.
  New Terminal must create one window, Open Folder must open the chosen folder,
  New Tab must add a tab, Split Pane must add a pane, and Show Quick Terminal
  must keep the existing quick terminal visible on repeated requests.
- Select among similarly named panes, focus a background tab and hidden quick
  terminal, close a selected pane, and restart AkiTTY with an old pane reference.
- Split a tab until it holds eight panes and confirm a ninth reports the limit
  instead of failing silently.
- Invoke Terminal Status after a program report or input-ownership change.
  Verify its spoken response distinguishes unverified reports from host control,
  and that List Terminals remains brief when many panes are open.
- Request a harmless command such as `pwd`; deny it, cancel it, then explicitly
  approve it. Verify the target, lease, and event timeline. Check locked-device
  authentication and timeout behavior.

## Apple references reviewed before implementation

- [App Shortcuts](https://developer.apple.com/documentation/appintents/app-shortcuts)
- [Testing your App Intents code](https://developer.apple.com/documentation/appintentstesting/testing-your-app-intents-code)
- [supportedModes](https://developer.apple.com/documentation/appintents/appintent/supportedmodes)
- [Configuring intent runtime behavior](https://developer.apple.com/documentation/appintents/configuring-the-runtime-behavior-of-your-app-intents)
- [AppIntentsPackage](https://developer.apple.com/documentation/appintents/appintentspackage)
- [App schema domains](https://developer.apple.com/documentation/appintents/app-schema-domains)
- [Providing contextual cues](https://developer.apple.com/documentation/appintents/providing-contextual-cues-to-apple-intelligence-and-siri)
- [Xcode SDK and system requirements](https://developer.apple.com/xcode/system-requirements)
