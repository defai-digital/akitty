#!/usr/bin/env python3
"""Exercise real Bash permission hooks with a fixed loopback model in an offline container."""
import argparse
import base64
from collections import Counter
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
import json
import os
from pathlib import Path
import pwd
import shlex
import shutil
import tarfile
import threading
import time

spec = importlib.util.spec_from_file_location("ssh", Path(__file__).with_name("workspace-ssh-loopback.py"))
ssh = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ssh)

COMMAND = "printf x >> decision-check"
DESCRIPTION = "Write a single fixture character"
CLIENTS = {
    "claude-code": ("claude", "2.1.346", "package/claude",
                    "iQs5/P0ZcPgI3pkT8wN3m1eQFGrIO9YotOAGJic7Zsx5YNJzMxi2oBroNsj1SJgcY7f2nyQeDj5T/qaYw+lYcA=="),
    "codex": ("codex", "0.177.4", "package/vendor/aarch64-unknown-linux-musl/bin/codex",
              "vjnkpPe0ZsQRgJSin3gjQ7pxkwXwjNKl6JCVna1aATurelz76ezktRGvjhkZY+T8GK/bGsjFiBgVAtOXt1nM1Q=="),
}


def install_clients():
    """Check the pinned npm tarballs before reading only the expected executable."""
    versions = {}
    for agent, (name, version, member, digest) in CLIENTS.items():
        archive = Path(name + ".tgz")
        with archive.open("rb") as source:
            if hashlib.file_digest(source, "sha512").digest() != base64.b64decode(digest, validate=True):
                raise RuntimeError(f"Unexpected archive for {name} {version}")
        target = Path("/usr/local/bin") / name
        with tarfile.open(archive, "r:gz") as package:
            info = package.getmember(member)
            if not info.isfile() or not 0 < info.size <= 400 * 1024 * 1024:
                raise RuntimeError(f"Unexpected executable for {name}")
            with target.open("xb") as output, package.extractfile(info) as source:
                shutil.copyfileobj(source, output)
        target.chmod(0o755)
        with target.open("rb") as binary:
            versions[agent] = {"version": version, "executable_sha256": hashlib.file_digest(binary, "sha256").hexdigest()}
        archive.unlink()
    return versions


def messages(request, *, text=None):
    """Return text directly or model one Claude Code Bash approval turn."""
    finish = text is not None or any(block.get("type") == "tool_result" for item in request["messages"]
                 for block in item["content"] if isinstance(block, dict))
    message = dict(id="msg_1", type="message", role="assistant", model=request["model"], content=[],
                   stop_reason=None, stop_sequence=None, usage=dict(input_tokens=10, output_tokens=1))
    yield dict(type="message_start", message=message)
    if finish:
        block = dict(type="text", text="")
        delta = dict(type="text_delta", text=text if text is not None else "Fixture complete.")
    else:
        block = dict(type="tool_use", id="toolu_turn1", name="Bash", input={})
        value = json.dumps(dict(command=COMMAND, description=DESCRIPTION))
        delta = dict(type="input_json_delta", partial_json=value)
    yield dict(type="content_block_start", index=0, content_block=block)
    yield dict(type="content_block_delta", index=0, delta=delta)
    yield dict(type="content_block_stop", index=0)
    yield dict(type="message_delta", delta=dict(stop_reason="end_turn" if finish else "tool_use", stop_sequence=None),
               usage=dict(output_tokens=10))
    yield dict(type="message_stop")


def responses(request, *, text=None):
    """Return text directly or request approval from Codex in read-only mode."""
    finish = text is not None or any(item.get("type") == "function_call_output" for item in request["input"]
                                     if isinstance(item, dict))
    response = dict(id="resp_2" if finish else "resp_1", object="response", created_at=int(time.time()),
                    status="in_progress", model=request["model"], output=[])
    yield dict(type="response.created", response=response.copy(), sequence_number=1)
    if finish:
        item = dict(id="msg_2", type="message", role="assistant", status="completed",
                    content=[dict(type="output_text", text=text if text is not None else "Fixture complete.",
                                  annotations=[])])
    else:
        args = dict(cmd=COMMAND, sandbox_permissions="require_escalated", justification=DESCRIPTION)
        item = dict(type="function_call", name="exec_command", id="fc_1", call_id="call_1",
                    arguments=json.dumps(args), status="completed")
    yield dict(type="response.output_item.added", item=item, output_index=0, sequence_number=2)
    yield dict(type="response.output_item.done", item=item, output_index=0, sequence_number=3)
    response.update(output=[item], status="completed", usage=dict(input_tokens=10, output_tokens=10, total_tokens=20))
    yield dict(type="response.completed", response=response, sequence_number=4)


class Model(BaseHTTPRequestHandler):
    timeout = 5

    def log_message(self, *args):
        pass  # Do not retain any client request data.

    def do_POST(self):
        size = self.headers.get("Content-Length", "")
        if not size.isdecimal() or len(size) > 7 or not 0 < int(size) <= 5 * 1024 * 1024:
            self.send_error(400)
            return
        request = json.loads(self.rfile.read(int(size)))
        endpoint = self.path.split("?", 1)[0]
        if endpoint == "/v1/messages/count_tokens":
            body = b'{"input_tokens":10}'
            mime = "application/json"
        else:
            stream = {"/v1/messages": messages, "/v1/responses": responses}.get(endpoint)
            if not stream:
                self.send_error(404)
                return
            body = b"".join(f"event: {event['type']}\ndata: {json.dumps(event)}\n\n".encode()
                            for event in stream(request))
            mime = "text/event-stream"
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def settings(agent):
    command = f"{ssh.HELPER} permission-hook {agent}"
    hook = dict(type="command", command=command, timeout=60)
    return {"hooks": {"PermissionRequest": [{"matcher": "Bash", "hooks": [hook]}]}}


def read_result(path, limit):
    with path.open("rb") as file:
        data = file.read(limit + 1)
    if len(data) > limit:
        raise RuntimeError(f"Oversized {path.name} in {path.parent.name}")
    return data


def runner_text(work, command):
    directory = shlex.quote(str(work))
    return (f"cd {directory} || exit 1\n{command} </dev/null >output 2>/dev/null\n"
            'status=$?\n'
            f'echo "$status" >exit.tmp && cd / && mv {directory}/exit.tmp {directory}/exit || exit 1\n'
            'exit "$status"\n')


def completed_turn(agent, output, decision):
    """Check the CLI's structured result independently of daemon receipts and file contents."""
    if agent == "claude-code":
        result = json.loads(output)
        # In this noninteractive mode Claude reports a Bash denial for
        # both explicit deny and its own fallback after a withdrawn hook.
        denied = [(d["tool_name"], d["tool_input"]["command"]) for d in result["permission_denials"]]
        return (not result["is_error"] and result["result"] == "Fixture complete."
                and denied == ([] if decision == "allow" else [("Bash", COMMAND)]))
    events = [json.loads(line) for line in output.splitlines()]
    items = [e["item"] for e in events if e["type"] == "item.completed"]
    messages = [item["text"] for item in items if item["type"] == "agent_message"]
    commands = [(item["status"], item["exit_code"]) for item in items if item["type"] == "command_execution"]
    # This Codex version omits the command on hook denial. A lost connection
    # falls back to its noninteractive prompt, reported as failed with no exit code.
    expected = {"allow": [("completed", 0)], "deny": [], None: [("failed", None)]}
    return (bool(events) and events[-1]["type"] == "turn.completed" and messages == ["Fixture complete."]
            and commands == expected[decision])


class Clients:
    def __init__(self, url):
        self.url = url
        self.user = pwd.getpwnam(ssh.USER)
        self.home = Path(self.user.pw_dir)
        self.outcomes = {agent: Counter() for agent in CLIENTS}
        self.pane_outcomes = {}
        # A disposable, managed hook avoids any dependence on user preferences.
        directory = Path("/etc/codex")
        directory.mkdir(exist_ok=True)
        with (directory / "hooks.json").open("x") as config:
            json.dump(settings("codex"), config)

    def command(self, agent, work):
        env = dict(PATH="/usr/local/bin:/usr/bin:/bin", HOME=self.home, SHELL="/bin/sh", TERM="xterm-256color")
        prompt = "Run the fixture command once."
        if agent == "claude-code":
            options = settings(agent)
            options["permissions"] = {"ask": ["Bash"]}
            env.update(CLAUDE_CONFIG_DIR=work / ".claude", ANTHROPIC_BASE_URL=self.url,
                       ANTHROPIC_API_KEY="local-fixture", CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1",
                       DISABLE_AUTOUPDATER="1")
            args = ["claude", "-p", "--permission-mode", "default", "--no-session-persistence",
                    "--strict-mcp-config", "--model", "claude-sonnet-4-6", "--tools", "Bash",
                    "--max-turns", "2", "--settings", json.dumps(options), "--output-format", "json", prompt]
        else:
            config = work / ".codex"
            config.mkdir()
            os.chown(config, self.user.pw_uid, self.user.pw_gid)
            env.update(CODEX_HOME=config)
            (config / "config.toml").write_text(f"""model_provider = "fixture"
model = "gpt-5.4"
approval_policy = "on-request"
sandbox_mode = "read-only"
[model_providers.fixture]
name = "Local fixture"
base_url = "{self.url}/v1"
wire_api = "responses"
""")
            args = ["codex", "exec", "--ephemeral", "--json", "--skip-git-repo-check", prompt]
        return shlex.join(["env", "-i", *(f"{k}={v}" for k, v in env.items()), "timeout", "65s", *args])

    def prepare(self, agent, tag):
        work = self.home / tag
        work.mkdir()
        runner = work / "run"
        command = self.command(agent, work)
        runner.write_text(runner_text(work, command))
        os.chown(work, self.user.pw_uid, self.user.pw_gid)
        proof = work / "decision-check"
        result = work / "exit"

        def read_ticket(channel):
            expected = dict(agent=agent, command=COMMAND, reason=DESCRIPTION, cwd=str(work))
            request = channel.permission("next")["request"]
            if (not request or request["review"] != expected or proof.exists() or result.exists()
                    or not 0 < request["remaining_ms"] <= 45_000):
                raise RuntimeError(f"Missing or incorrect {agent} review in {tag}")
            return request["ticket"]

        def verify_result(decision):
            ssh.soak.wait_for(result.exists, timeout=20)
            status = read_result(result, 8).strip()
            if status != b"0":
                raise RuntimeError(f"{agent} exited with status {status!r} in {tag}")
            if not completed_turn(agent, read_result(work / "output", 1024 * 1024), decision):
                raise RuntimeError(f"{agent} did not complete the expected {decision or 'disconnect'} turn in {tag}")
            if decision == "allow":
                if not proof.is_file() or read_result(proof, 1) != b"x":
                    raise RuntimeError(f"Expected exactly one approved write in {tag}")
            elif proof.exists():
                raise RuntimeError(f"Unexpected execution in {tag}")
            self.outcomes[agent][decision or "disconnect"] += 1
            shutil.rmtree(work)
        return runner, read_ticket, verify_result

    def launch(self, data, pane, agent, tag):
        runner, read_ticket, verify = self.prepare(agent, tag)
        ssh.soak.call(data.sock, pane, "input", text=f"sh {runner}\r")

        def verify_result(decision):
            verify(decision)
            self.pane_outcomes.setdefault(pane, set()).add(decision)
        return read_ticket, verify_result


def native_trials(clients, versions):
    """AppKit drives the sheets. Check independent evidence inside Linux after the turns finish."""
    trials = [(agent, decision, agent + "-" + decision)
              for agent in CLIENTS for decision in ("deny", "allow")]
    trials.extend([("claude-code", None, "reclaim"), ("codex", None, "detach"),
                   ("codex", None, "after-attach")])
    pending = []
    for agent, decision, tag in trials:
        runner, _, verify = clients.prepare(agent, tag)
        pending.append((runner.with_name("exit"), decision, verify))
    Path("/run/akitty-clients-ready").touch(exist_ok=False)
    ssh.soak.wait_for(lambda: all(result.exists() for result, _, _ in pending), timeout=240)
    for _, decision, verify in pending:
        verify(decision)
    report = dict(result="pass", agent_clients=versions, verified_native_turns=[tag for _, _, tag in trials])
    path = Path("/run/akitty-clients.json")
    path.with_suffix(".tmp").write_text(json.dumps(report, indent=2) + "\n")
    path.with_suffix(".tmp").rename(path)


def check(root, args):
    versions = install_clients()
    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as server:
        clients = Clients(f"http://127.0.0.1:{server.server_port}")
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            if args.native_server:
                return native_trials(clients, versions)
            report = ssh.permission_soak(root, args.rounds, args.interval, clients.launch)
        finally:
            server.shutdown()
            thread.join(timeout=5)
    if len(clients.pane_outcomes) != 4 or any(outcomes != {"allow", "deny", None}
                                            for outcomes in clients.pane_outcomes.values()):
        raise RuntimeError("A pane did not exercise all three outcomes")
    if any(set(counts) != {"allow", "deny", "disconnect"} or sum(counts.values()) != 2 * args.rounds
           for counts in clients.outcomes.values()):
        raise RuntimeError("An agent did not exercise all three outcomes")
    report.update(agent_clients=versions, verified_agent_outcomes=clients.outcomes)
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--native-server", metavar="ED25519_PUBLIC_KEY")
    parser.add_argument("--rounds", type=int, default=5)
    parser.add_argument("--interval", type=int, default=8)
    args = parser.parse_args()
    if not 5 <= args.rounds <= 1000 or not 1 <= args.interval <= 300 or (args.rounds - 1) * args.interval > 72 * 3600:
        parser.error("Use 5–1,000 rounds at intervals of 1–300 seconds for at most 72 hours")
    ssh.run_server(lambda root: check(root, args), native_server=args.native_server)
