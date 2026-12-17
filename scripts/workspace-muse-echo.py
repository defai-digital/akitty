#!/usr/bin/env python3
"""One private Muse Code ACP process for a workspace-soak.py test pane."""

import json
from pathlib import Path
import re
import select
import signal
import subprocess
import sys
import tempfile


def request(process, identifier, method, params, expected=None):
    message = dict(jsonrpc="2.0", id=identifier, method=method, params=params)
    process.stdin.write(json.dumps(message).encode() + b"\n")
    process.stdin.flush()
    chunks = []
    for _ in range(64):
        line = process.stdout.readline(65537)
        if not line.endswith(b"\n") or len(line) > 65536:
            raise RuntimeError("missing or oversized agent reply")
        message = json.loads(line)
        if message.get("jsonrpc") != "2.0":
            raise RuntimeError("invalid ACP envelope")
        if "id" in message:
            if (message["id"] != identifier or "result" not in message
                    or "method" in message or "error" in message):
                raise RuntimeError("unexpected agent response or request")
            if expected is not None and (message["result"].get("stopReason") != "end_turn"
                                         or "".join(chunks) != expected):
                raise RuntimeError("agent response did not match the prompt")
            return message["result"]
        if message.get("method") != "session/update":
            raise RuntimeError("unexpected agent notification")
        notification = message["params"]
        if notification["sessionId"] != params.get("sessionId"):
            raise RuntimeError("agent notification targeted another session")
        update = notification["update"]
        if update["sessionUpdate"] == "agent_message_chunk":
            if update["content"]["type"] != "text":
                raise RuntimeError("expected a text echo")
            chunks.append(update["content"]["text"])
        elif update["sessionUpdate"] not in {"available_commands_update", "usage_update"}:
            raise RuntimeError("unexpected activity during an echo-only turn")
    raise RuntimeError("agent exceeded the notification limit")


def probe(agent, home):
    hello = request(agent, 1, "initialize", {"protocolVersion": 1, "clientCapabilities": {},
                                             "clientInfo": {"name": "AkiTTY", "version": "1"}})
    if hello["protocolVersion"] != 1:
        raise RuntimeError("unsupported ACP version")
    session = request(agent, 2, "session/new", {"cwd": home, "mcpServers": []})["sessionId"]
    if not isinstance(session, str) or not 1 <= len(session) <= 256:
        raise RuntimeError("invalid ACP session identifier")
    print(f"\x1b[2J\x1b[Hready={agent.pid}", flush=True)
    identifier = 3
    while True:
        line = sys.stdin.buffer.readline(129)
        if line == b"end\n":
            return
        if not re.fullmatch(rb"soak-[0-9]+-(?:[0-9]+|None)-[0-9]{6,8}\n", line):
            raise RuntimeError("invalid workspace marker")
        marker = line[:-1].decode("ascii")
        text = f"{marker}-中文"
        request(agent, identifier, "session/prompt", {"sessionId": session,
                "prompt": [{"type": "text", "text": text}]}, expected="echo: " + text)
        print(f"\x1b[2J\x1b[Hpid={agent.pid}\noutput={marker}", flush=True)
        identifier += 1


def main():
    # No user's profile, credentials, tool servers or persistent agent history.
    with tempfile.TemporaryDirectory(dir=Path.home(), prefix="acp-") as home:
        env = {"HOME": home, "TMPDIR": home, "PATH": "/usr/bin:/bin", "NO_COLOR": "1",
               "LANG": "en_US.UTF-8" if sys.platform == "darwin" else "C.UTF-8"}
        command = [sys.argv[1], "acp", "--provider", "echo", "--no-session-log",
                   "--contributor-mode", "off", "--disable-shell", "--disable-write",
                   "--disable-request-user-input"]
        agent = subprocess.Popen(command, cwd=home, env=env, stdin=subprocess.PIPE,
                                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        try:
            probe(agent, home)
            if agent.poll() is not None:
                raise RuntimeError("agent exited before the end of the test")
            agent.stdin.close()
            if agent.wait(timeout=120) != 0:
                raise RuntimeError("agent did not exit normally")
        finally:
            if agent.poll() is None:
                agent.terminate()
                try:
                    agent.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    agent.kill()
                    agent.wait()
            agent.stdout.close()
        print(f"\x1b[2J\x1b[Hstopped={agent.pid}", flush=True)
        # Let the host observe orderly shutdown before it ends the pane.
        select.select([sys.stdin.buffer], [], [], 155)


def interrupted(signum, _frame):
    # Run the child cleanup in main even when the daemon closes this PTY.
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    signal.signal(signal.SIGHUP, interrupted)
    signal.signal(signal.SIGTERM, interrupted)
    try:
        main()
    except Exception:
        print("\x1b[2J\x1b[Hagent-failed", flush=True)
        raise
