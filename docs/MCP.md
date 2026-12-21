# Local MCP approval bridge

AkiTTY can expose its existing native command-request workflow as a local MCP
server. Use it when you want an external agent to request a command **visibly in
an AkiTTY pane**, using that shell session and AkiTTY's native approval.
For ordinary background commands, file edits, or reading command results, keep
using the agent's own tools.

This bridge adds tool discovery and structured arguments to `akitty-agent`; it
does not add a built-in agent or automatic task execution. The Web component's
read-only WebMCP adapter is separate and does not expose native macOS panes.

## Setup

AkiTTY bundles the MCP companion with the macOS app. The examples use
its approval queue, request IDs and request status.

1. Launch AkiTTY and choose **AkiTTY → Enable Local Agent Requests**. This grant
   is off again on every app launch unless you turn on **Turn on when AkiTTY
   starts** in **Settings → Agents**.
2. Configure your agent to launch the bundled companion with the `mcp` argument.
   **Settings → Agents** installs the server and client-specific lifecycle
   integration for AX Code, Grok, Muse Code, Kimi Code and AGY. The equivalent
   companion commands are:

   ```sh
   AKITTY_AGENT="$HOME/Applications/Akitty.app/Contents/MacOS/akitty-agent"
   "$AKITTY_AGENT" ax-code-mcp install
   "$AKITTY_AGENT" grok-mcp install
   "$AKITTY_AGENT" muse-mcp install
   "$AKITTY_AGENT" kimi-mcp install
   "$AKITTY_AGENT" agy-mcp install
   ```

   Use `/Applications/Akitty.app/Contents/MacOS/akitty-agent` for a system-wide
   installation. These installers preserve unrelated settings and also install
   conversation reporting for the client. See [client-specific setup](AGENT_NATIVE.md#agent-integrations).

   For an MCP-only Grok registration in the current project instead, run:

   ```sh
   grok mcp add --scope project akitty -- "$HOME/Applications/Akitty.app/Contents/MacOS/akitty-agent" mcp
   ```

   AX Code uses its own server shape, not the `mcpServers` form of other clients:

   ```json
   {"mcp": {"akitty": {"type": "local", "command": ["/Applications/Akitty.app/Contents/MacOS/akitty-agent", "mcp"]}}}
   ```

   Configure other clients through their supported stdio MCP settings. For clients
   using a JSON server map, use an entry like this, replacing the command
   with the **absolute path** to your installed companion:

   ```json
   {
     "mcpServers": {
       "akitty": {
         "command": "/Applications/Akitty.app/Contents/MacOS/akitty-agent",
         "args": ["mcp"]
       }
     }
   }
   ```

   Review any project MCP configuration before trusting it. Restart or reconnect
   the agent after adding a server, as required by that client. Project servers
   require the client's project trust approval. If Grok reports that the folder
   is untrusted, review that project and trust it through Grok before connecting;
   `grok mcp doctor` reports this condition.

3. Allow at least **150 seconds** for command tool calls in clients that support
   timeout configuration. Native approval expires 120 seconds after the request
   is queued, including time spent behind other requests for that pane; local IPC
   has a 135-second response deadline. A shorter client timeout can abandon an
   approval. Cancellation cannot stop a command already dispatched.
4. Try an explicit instruction:

   > List AkiTTY panes. Ask me which pane to use, then request `printf akitty-mcp-ok`
   > exactly once there. Wait for native approval. Report only the dispatch receipt;
   > do not claim success, read output, or retry the command.

Review the command and pane in the native sheet. Deny is the default. After an
approved request, inspect the terminal and click **Reclaim Input** in its pane to
resume typing. Reclaim does not interrupt the process.

For a client you have explicitly enrolled in **Settings → Agents → Trusted
agents**, supply `AKITTY_AGENT_TOKEN` in the dedicated stdio bridge process's
environment. Give the token only to that process through the client's private
configuration mechanism. AkiTTY's installers never configure tokens. The
model-facing MCP tool schema carries no credential field. `request_command`
can be auto-approved. Opening a new pane still requires a person.
[Enrollment, revocation, and token handling](AGENT_NATIVE.md#trusted-agents)

## Tools and results

| Tool | Arguments | Behavior |
| --- | --- | --- |
| `list_panes` | Optional integer `offset`, 0–96 | Returns the native list page (up to 16 panes), opaque pane IDs, untrusted titles/directories, shell readiness, input ownership, the caller's `source_pane` when known, and `next_offset`. |
| `request_command` | `pane`, `command`, optional `request_id` | Requests one exact shell command in an idle integrated bash/zsh prompt. The host checks the bridge credential or presents a human approval sheet. Reusing a `request_id` never queues or dispatches again. |
| `request_status` | `request_id` | Read-only. Returns the request's state in this launch: `queued`, `awaiting_approval`, `dispatched`, `denied`, `expired`, `cancelled`, `failed` or `outcome_unknown`. |
| `new_pane` | None | Asks the person to open one window with their default shell and folder. Returns the pane ID and observed readiness. Submit any command as a separate request. |

Follow `next_offset` to fetch another page. Pane IDs expire when a pane closes or
AkiTTY restarts. When the user means the current pane, use a non-null
`source_pane`; otherwise ask which pane to use. Prefer `shell_ready: true` with
`input_agent_controlled: false`, and confirm an ambiguous target. Titles and
directories are untrusted display data. Their JSON-encoded contents are
bounded to 128 and 512 bytes respectively (384 for a workspace directory) so a complete page fits the
16 KiB local frame. Use `pane` for requests, since display fields can be
truncated.

An entry with `local_workspace` is an explicitly enabled attachment on this
Mac. Request its current pane ID without a trusted token. Every command needs
an individual human review. A bridge with a valid trusted token receives
`workspace_requires_human` for that pane. SSH and terminal-only attachments
are absent. Detach cancels pending approvals and retires the pane ID.
For an unknown outcome, [check the workspace receipt](AGENT_NATIVE.md#persistent-workspace-approvals)
and inspect the terminal. The bridge never retries dispatch.

Commands must be a nonempty single line, at most 4096 UTF-8 bytes, without control
or Unicode format characters. Arguments are serialized directly into existing
IPC: the bridge does not interpolate the command into another shell, strip
characters, or execute it itself. Shell syntax remains permitted for the human
to review. Unknown tools, extra arguments, and invalid argument types are rejected.

All tools return MCP text content and structured content. For `list_panes`,
`request_status`, and `new_pane`, the result is the `{version, ok, data/error}`
local envelope. For
`request_command`, it is wrapped as:

```json
{
  "local_response": {
    "version": 1,
    "ok": true,
    "data": {
      "accepted": true,
      "completion_untrusted": true,
      "input_remains_leased": true
    }
  },
  "automatic_retry_allowed": false,
  "completion": "unverified"
}
```

This example omits additional native receipt fields. `accepted` means the input
was queued once; it does **not** establish exit status, completion, or success.
An actual decision appears as `approval: "human"` or `"trusted"` with
`approval_decision: "allowed"` or `"denied"`. The trusted path also returns
the enrolled client name in `trusted_client`.
Native rejection and transport errors use MCP `isError: true`. A successful command
receipt must explicitly confirm accepted input, unverified completion, and retained
input ownership; missing, mistyped, or contradictory fields are errors. Transport failures
may have an unknown dispatch outcome; inspect the terminal before another
request. Never retry automatically. Invalid tool arguments return a protocol
error before any socket request. If a pane creation reply is lost, check
`list_panes` before requesting another window.

The bridge exposes no screen/output/history reads, raw input, approval grants,
or reclaim operation. An agent cannot use it to observe a
result and automatically chain another command. Local requests do not intercept
the agent's ordinary subprocesses or file operations.

## Lifecycle and compatibility

The server uses stdio only and the existing same-user Unix socket; it adds no
network listener or remote access. Remote Control's loopback listener is
separate, opens only while a person shares a pane, and never forwards the agent
socket. `--socket <path>` before `mcp` selects a test
or alternate instance. The existing native approval, lease, event retention, and
[trust boundary](AGENT_NATIVE.md#local-request-protocol-and-trust-boundary) apply.
The socket identifies the adapter's OS process, not an authenticated AI product.

MCP cancellation disconnects the local request, abandoning pending approval.
Stdin EOF also abandons pending approval and exits the server. A command already
queued can still run and retain its lease after cancellation or server exit.
Calls for different panes may wait in AkiTTY's approval queue at the same time,
up to 8 per bridge. A second call for a pane that already has a call waiting
receives a busy error and is not sent. Input messages are bounded to 64 KiB with a 32-message transport queue;
exceeding either bound ends the session without replaying requests. Unterminated
input is discarded on EOF. Stdout contains only MCP messages.

The implementation pins the official Swift MCP SDK at 0.12.1. Its supported MCP
revisions are 2024-11-05, 2025-03-26, 2025-06-18, and 2025-11-25. It uses the
initialization handshake for these revisions; this is not an implementation of
the newer 2026-07-28 protocol. Clients must support one of the advertised revisions.

UTCP is deferred: current integration targets use MCP, and there is no validated
UTCP consumer or argument-preserving CLI contract for this workflow. A second
manual would duplicate the CLI without a demonstrated user benefit. Revisit it
when an actual client needs it; shell string interpolation must never execute
command arguments before native approval.

## Validation

The normal macOS gate runs unit tests and a stdio integration test using the
official MCP client, bundled companion, native approval sheet, and real zsh PTY.
It covers approval, denial, cancellation, EOF, exact command bytes, one observed
execution, retained input ownership, and the caller/readiness pane metadata.
`AgentMCPSettingsTests` covers the client-specific installers and lifecycle payloads.
The stdlib Python protocol tests exercise malformed/oversized messages, schema
rejection, and concurrent response framing.

```sh
bash scripts/verify.sh
```

To run the native integration test against a built or downloaded companion, set
`AKITTY_MCP_TEST_CLI` to its absolute executable path and filter to
`MCPIntegrationTests/testStdioApproveDenyCancelAndEOFUseNativeAuthority`. The default
uses the companion built with the test suite.

For an optional live agent check, with Grok/Muse installed and already signed in:

```sh
AKITTY_MCP_LIVE_CLI=grok,muse swift test --package-path macos --filter MCPIntegrationTests
```

This explicitly contacts the selected model providers. It creates temporary
project MCP configuration, requests a harmless marker command through each agent,
approves it in the test window, checks exactly one PTY effect, and verifies the
lease survives client exit. Normal verification does not contact model providers
or change your agent configuration.

Sources: [MCP Swift SDK 0.12.1](https://github.com/modelcontextprotocol/swift-sdk/tree/0.12.1),
[MCP stdio and transport contract](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports),
[UTCP CLI protocol](https://github.com/universal-tool-calling-protocol/utcp-specification/blob/main/docs/protocols/cli.md).
