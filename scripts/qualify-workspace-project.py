#!/usr/bin/env python3
"""Text-only clients and a three-party barrier for test-workspace-project.sh."""
import argparse
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import time

agents = runpy.run_path(str(Path(__file__).with_name("qualify-workspace-agents.py")))
AX_SHA256 = "17d1f46196e54457197ce3d61e15a291e29a02a9aeee4c94f2bf9219c0419dce"
CLIENTS = {"ax-code": "/v1/chat/completions", "claude": "/v1/messages", "codex": "/v1/responses"}
ROOT = Path.home() / "trial"
ROUNDS = range(1, 4)
INTERVAL = 0
VERSIONS = Path("/fixture/versions.json")


def parse_cycles(values):
    """Validate optional --cycles COUNT INTERVAL values."""
    if values is None:
        return 1, 0
    count, seconds = values
    for value in (count, seconds):
        if len(value) > 5 or not value.isascii() or not value.isdecimal() or value.startswith("0"):
            raise ValueError("Expected two canonical positive decimal integers")
    cycles, interval = int(count), int(seconds)
    if not 1 <= cycles <= 100:
        raise ValueError("Cycles must be between 1 and 100")
    if not 1 <= interval <= 14400:
        raise ValueError("Interval must be between 1 and 14400")
    if cycles * interval > 172800:
        raise ValueError("Cycles times interval must not exceed 172800")
    return cycles, interval


def install():
    if not Path("/.dockerenv").is_file() or Path.cwd() != Path("/fixture"):
        raise RuntimeError("Install clients only in the disposable test image")
    with Path("ax.tgz").open("rb") as archive:
        if hashlib.file_digest(archive, "sha256").hexdigest() != AX_SHA256:
            raise RuntimeError("Unexpected AX Code archive")
    versions = agents["install_clients"]()
    destination = Path("/opt/ax")
    destination.mkdir()
    subprocess.run(["tar", "-C", destination, "--no-same-owner", "-xzf", "ax.tgz"], check=True)
    Path("/usr/local/bin/ax-code").symlink_to(destination / "bin/ax-code")
    versions["ax-code"] = {"version": "7.31.10", "archive_sha256": AX_SHA256}
    VERSIONS.write_text(json.dumps(versions))


def wait(path, delay=0, timeout=45):
    deadline = time.monotonic() + delay + timeout
    while not path.exists():
        remaining = deadline - time.monotonic()
        if remaining <= 0 or (ROOT / "failed").exists():
            raise RuntimeError(f"Did not reach {path.name}")
        time.sleep(min(5, max(0.05, remaining - timeout)))


def chat(text, model):
    """Emit an OpenAI-compatible streaming completion in two pieces."""
    split = (len(text) + 1) // 2
    data = b""
    for last, delta in enumerate((dict(role="assistant", content=text[:split]), dict(content=text[split:]))):
        choice = dict(index=0, delta=delta, finish_reason="stop" if last else None)
        chunk = dict(id="chatcmpl-1", object="chat.completion.chunk", created=0, model=model, choices=[choice])
        if last:
            chunk["usage"] = dict(prompt_tokens=10, completion_tokens=10, total_tokens=20)
        data += f"data: {json.dumps(chunk)}\n\n".encode()
    return data + b"data: [DONE]\n\n"


def record(name):
    with (ROOT / name).open("x") as marker:
        marker.write(str(time.monotonic_ns()))


def detached_gaps(client, cycles, seconds):
    """The container monotonic clock is shared by the clients and offline server."""
    gaps = []
    for turn in range(2, 2 * cycles + 1, 2):
        receipt = int((ROOT / f"receipt-{client}-{turn}").read_text())
        following = int((ROOT / f"request-{client}-{turn + 1}").read_text())
        if following - receipt < seconds * 1_000_000_000:
            raise RuntimeError(f"Short {client} pause after turn {turn}")
        gaps.append((following - receipt) // 1_000_000)
    return gaps


def answer(endpoint, request):
    if endpoint == "/v1/chat/completions" and request["model"] == "title":
        return chat("Project", "title")  # AX Code also generates a session title.
    history = request.get("messages", request.get("input"))
    user = next(item for item in reversed(history) if item.get("role") == "user")
    prompts = json.dumps(user["content"])
    [(client, turn)] = [(c, i) for c, route in CLIENTS.items() for i in ROUNDS
                        if endpoint == route and f"Return plain text for project-{c}-{i}." in prompts]
    # A repeated main turn would otherwise look just like a successful retry.
    record(f"request-{client}-{turn}")
    wait(ROOT / f"release-{turn}")
    text = f"OK-{client}-{turn}"
    if client == "ax-code":
        return chat(text, "text")
    events = agents["messages" if client == "claude" else "responses"](request, text=text)
    return b"".join(f"event: {event['type']}\ndata: {json.dumps(event)}\n\n".encode() for event in events)


class Model(BaseHTTPRequestHandler):
    timeout = 5

    def log_message(self, *args):
        pass

    def send_error(self, *args, **kwargs):
        (ROOT / "failed").touch()
        super().send_error(*args, **kwargs)

    def do_POST(self):
        try:
            size = self.headers.get("Content-Length", "")
            if len(size) > 7 or not size.isdecimal() or not 0 < int(size) <= 5 * 1024 * 1024:
                raise ValueError("Invalid request size")
            request = json.loads(self.rfile.read(int(size)))
            endpoint = self.path.split("?", 1)[0]
            count = endpoint == "/v1/messages/count_tokens"
            body = b'{"input_tokens":10}' if count else answer(endpoint, request)
            self.send_response(200)
            self.send_header("Content-Type", "application/json" if count else "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        except Exception as error:
            self.send_error(400, type(error).__name__)


def command(client, home, url):
    env = dict(PATH="/usr/local/bin:/usr/bin:/bin", HOME=home, SHELL="/bin/sh", TERM="dumb", NO_COLOR="1")
    if client == "ax-code":
        config = home / ".config/ax-code/ax-code.json"
        config.parent.mkdir(parents=True)
        models = {name: dict(name=name, tool_call=False, reasoning=False, limit=dict(context=128000, output=16384))
                  for name in ("text", "title")}
        fixture = dict(name="Fixture", npm="@ai-sdk/openai-compatible", models=models,
                       options=dict(baseURL=url + "/v1", apiKey="fixture"))
        config.write_text(json.dumps(dict(provider=dict(fixture=fixture), model="fixture/text",
                                          small_model="fixture/title")))
        for flag in ("AUTOUPDATE", "EXTERNAL_SKILLS", "AUTO_INDEX", "DEFAULT_PLUGINS", "MODELS_FETCH",
                     "LSP_DOWNLOAD", "CLAUDE_CODE"):
            env["AX_CODE_DISABLE_" + flag] = "1"
        args = ["ax-code", "run", "--sandbox", "read-only", "--model", "fixture/text", "--prompt"]
    elif client == "claude":
        env.update(ANTHROPIC_BASE_URL=url, ANTHROPIC_API_KEY="fixture",
                   CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1", DISABLE_AUTOUPDATER="1")
        args = ["claude", "-p", "--no-session-persistence", "--strict-mcp-config", "--model", "claude-sonnet-4-6",
                "--tools", "", "--max-turns", "1", "--output-format", "text"]
    else:
        env["CODEX_HOME"] = home
        (home / "config.toml").write_text(f"""model_provider = "fixture"
model = "gpt-5.4"
approval_policy = "on-request"
sandbox_mode = "read-only"
[model_providers.fixture]
name = "Local fixture"
base_url = "{url}/v1"
wire_api = "responses"
""")
        args = ["codex", "exec", "--ephemeral", "--skip-git-repo-check"]
    return env, args


def invoke(args, env, label):
    with tempfile.TemporaryFile() as stdout:
        result = subprocess.run(args, stdin=subprocess.DEVNULL, stdout=stdout, stderr=subprocess.DEVNULL,
                                cwd=ROOT / "project", env=env, timeout=65)
        if result.returncode != 0:
            raise RuntimeError(f"{label} failed (exit {result.returncode})")
        stdout.seek(0)
        output = stdout.read(257)
    if len(output) > 256:
        raise RuntimeError(f"{label} exceeded the output limit")
    return output.strip()


def run(client):
    home = ROOT / client
    home.mkdir()
    env, args = command(client, home, (ROOT / "url").read_text())
    versions = json.loads(VERSIONS.read_bytes())
    version = versions["claude-code" if client == "claude" else client]["version"]
    expected = {"ax-code": version, "claude": f"{version} (Claude Code)", "codex": f"codex-cli {version}"}
    if invoke([client, "--version"], env, f"{client} version") != expected[client].encode():
        raise RuntimeError(f"Unexpected {client} version")
    for turn in ROUNDS:
        prompt = f"Return plain text for project-{client}-{turn}."
        output = invoke([*args, prompt], env, f"{client} round {turn}")
        if output != f"OK-{client}-{turn}".encode():
            raise RuntimeError(f"Unexpected {client} response in round {turn}")
        print(output.decode(), flush=True)
        record(f"receipt-{client}-{turn}")
        if INTERVAL and turn % 2 == 0:
            wait(ROOT / f"resume-{turn}", delay=INTERVAL, timeout=90)


def gate(action, turn):
    paused = INTERVAL and turn % 2 == 0
    if action == "resume":
        if not paused or not (ROOT / f"paused-{turn}").exists():
            raise RuntimeError("Expected a completed detached turn")
        (ROOT / f"resume-{turn}").touch(exist_ok=False)
        return
    for client in CLIENTS:
        wait(ROOT / f"request-{client}-{turn}")
    if action == "release":
        (ROOT / f"release-{turn}").touch(exist_ok=False)
        if paused:
            for client in CLIENTS:
                # A slower peer has up to 65 seconds to finish its invocation.
                wait(ROOT / f"receipt-{client}-{turn}", timeout=75)
            (ROOT / f"paused-{turn}").touch(exist_ok=False)


def main():
    global ROUNDS, INTERVAL
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cycles", nargs=2, metavar=("COUNT", "INTERVAL"))
    actions = ("wait", "release", "resume")
    parser.add_argument("action", choices=["install", "serve", "report", *CLIENTS, *actions])
    parser.add_argument("turn", nargs="?", type=int)
    args = parser.parse_args()
    try:
        cycles, interval = parse_cycles(args.cycles)
    except ValueError as error:
        parser.error(str(error))
    ROUNDS = range(1, 2 * cycles + 2)
    INTERVAL = interval
    if args.turn is not None and args.turn not in ROUNDS:
        parser.error("Invalid round")
    if (args.turn is not None) != (args.action in actions):
        parser.error("Specify a round for wait, release or resume only")
    if args.action == "install":
        install()
        return
    if os.getuid() == 0:
        raise RuntimeError("Use the unprivileged fixture account")
    if args.action == "serve":
        ROOT.mkdir()
        (ROOT / "project").mkdir()
        with ThreadingHTTPServer(("127.0.0.1", 0), Model) as server:
            (ROOT / "url").write_text(f"http://127.0.0.1:{server.server_port}")
            server.serve_forever()
    elif args.action in CLIENTS:
        run(args.action)
    elif args.action in actions:
        gate(args.action, args.turn)
    else:
        for turn in ROUNDS:
            wait(ROOT / f"release-{turn}")
            if INTERVAL and turn % 2 == 0:
                wait(ROOT / f"paused-{turn}")
                wait(ROOT / f"resume-{turn}")
            for client in CLIENTS:
                wait(ROOT / f"request-{client}-{turn}")
                wait(ROOT / f"receipt-{client}-{turn}")
        if (ROOT / "failed").exists():
            raise RuntimeError("Unexpected client interaction")
        report = dict(versions=json.loads(VERSIONS.read_bytes()),
                      rounds=len(ROUNDS), receipts=len(CLIENTS) * len(ROUNDS))
        if args.cycles is not None:
            report.update(cycles=cycles, interval_seconds=interval)
            report["client_pauses_ms"] = {client: detached_gaps(client, cycles, interval) for client in CLIENTS}
        print(json.dumps(report, sort_keys=True))


if __name__ == "__main__":
    main()
