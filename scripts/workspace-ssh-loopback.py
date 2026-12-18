#!/usr/bin/env python3
"""Check real OpenSSH relay reconnects inside the disposable, offline Linux test image."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import hashlib
import importlib.util
import json
from pathlib import Path
import pwd
import re
import shlex
import socket
import struct
import subprocess
import sys
import tempfile
import time
import uuid

spec = importlib.util.spec_from_file_location("soak", Path(__file__).with_name("workspace-soak.py"))
soak = importlib.util.module_from_spec(spec)
spec.loader.exec_module(soak)

CYCLES = 100
HELPER = Path("/usr/local/bin/akitty-workspace")
USER = "akittycheck"


def ssh_command(root):
    return [
        "ssh", "-F", "/dev/null", "-p", "2222", "-i", str(root / "client"),
        "-o", f"UserKnownHostsFile={root / 'known'}", "-o", "IdentitiesOnly=yes",
        "-T", "-e", "none", "-a", "-x", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
        "-o", "ClearAllForwardings=yes", "-o", "PermitLocalCommand=no", "-o", "ControlMaster=no",
        "-o", "ControlPath=none", "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=5",
        "-o", "ServerAliveCountMax=2", "--", USER + "@127.0.0.1", "akitty-workspace relay",
    ]


class Relay:
    """One SSH client per connection, matching the native app's stdio transport."""

    def __init__(self, root):
        command = ssh_command(root)
        self.sock, child = socket.socketpair()
        self.sock.settimeout(25)
        with child:
            self.process = subprocess.Popen(command, stdin=child, stdout=child)

    def close(self, *, abrupt=False):
        if abrupt:
            self.process.kill()
        self.sock.close()
        try:
            self.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait(timeout=5)
            raise

    def rpc(self, op, **fields):
        return soak.rpc(self.sock, op, **fields)

    def permission(self, op, *, refused=False, **fields):
        message = json.dumps({"version": 3, "permission": dict(op=op, **fields)}).encode()
        self.sock.sendall(struct.pack(">I", len(message)) + message)
        size, = struct.unpack(">I", soak.read_bytes(self.sock, 4))
        if not 0 < size <= 32_768:
            raise RuntimeError("Invalid permission reply size")
        response = json.loads(soak.read_bytes(self.sock, size))
        if response.get("version") != 1 or response.get("ok") is not (not refused):
            raise RuntimeError(f"Unexpected result for permission operation {op}")
        return response.get("data")


def send_hook(data, pane, agent, proof, tag):
    home = Path(pwd.getpwnam(USER).pw_dir)
    path = home / f"result-{tag}"
    event = {"hook_event_name": "PermissionRequest", "tool_name": "Bash", "cwd": str(home),
             "tool_input": {"command": f"touch {proof}", "description": tag}}
    command = f"printf '%s' {shlex.quote(json.dumps(event))} | akitty-workspace permission-hook {agent}"
    soak.call(data.sock, pane, "input", text=f"{command} > {path}.tmp && mv {path}.tmp {path}\r")
    return path


def verify_hook(path, expected, proof):
    soak.wait_for(path.exists, timeout=10)
    output = path.read_text()
    decision = json.loads(output)["hookSpecificOutput"]["decision"]["behavior"] if output else None
    if decision != expected or proof.exists():
        raise RuntimeError("Expected only the requested permission response and no execution")
    path.unlink()


def subscribe_permission(root, data, name, pane):
    offer = data.rpc("prepare_permission_review", pane=pane)
    client = Relay(root)
    identity = client.permission("bind", name=name, pane=pane, key=offer["key"])
    if identity != {"instance": offer["instance"], "attachment": offer["attachment"]}:
        raise RuntimeError("The SSH permission channel does not belong to this attachment")
    return client, identity


def next_ticket(channel, tag, agent, proof):
    value = channel.permission("next").get("request")
    if (not value or value["review"]["agent"] != agent or value["review"]["reason"] != tag
            or value["review"]["command"] != f"touch {proof}" or value["review"]["cwd"] != str(proof.parent)
            or not 0 < value["remaining_ms"] <= 45_000):
        raise RuntimeError(f"Unexpected permission request for {tag}")
    return value["ticket"]


def check_permissions(root):
    """Run the actual hook in remote PTYs, using synthetic PermissionRequest events."""
    home = Path(pwd.getpwnam(USER).pw_dir)
    name = "review-" + uuid.uuid4().hex[:12]
    data = Relay(root)
    if data.rpc("hello").get("ssh_permission_protocol") != 3:
        raise RuntimeError("Linux helper has no permission hook protocol")
    panes, layout = soak.open_workspace(data.sock, name, Path("/bin/sh"), 2)
    proof = home / f"{name}-not-executed"

    def request(pane, agent, tag):
        return send_hook(data, pane, agent, proof, tag)

    def verify(path, expected):
        verify_hook(path, expected, proof)

    def subscribe():
        return subscribe_permission(root, data, name, panes[0])

    def current(tag, agent):
        path = request(panes[0], agent, tag)
        return path, next_ticket(channel, tag, agent, proof)

    verify(request(panes[0], "codex", "off"), None)
    channel, original = subscribe()
    verify(request(panes[1], "codex", "sibling"), None)
    for agent, allow in [("claude-code", False), ("codex", True)]:
        output, ticket = current(agent, agent)
        if not channel.permission("check", ticket=ticket)["current"]:
            raise RuntimeError("Permission expired while being displayed")
        receipt = channel.permission("decide", ticket=ticket, allow=allow)["receipt"]
        decision = "allow" if allow else "deny"
        if receipt != decision + "_sent":
            raise RuntimeError("Missing permission receipt")
        verify(output, decision)
        channel.permission("decide", ticket=ticket, allow=allow, refused=True)

    output, cancelled = current("disconnect", "claude-code")
    data.close(abrupt=True)
    verify(output, None)
    channel.close()
    data = Relay(root)
    soak.wait_for(lambda: not data.rpc("list")[0]["attached"])
    if data.rpc("attach_layout", name=name)["layout"] != layout:
        raise RuntimeError("Permission cancellation changed the layout")
    verify(request(panes[0], "codex", "reattached"), None)
    channel, restored = subscribe()
    if restored["instance"] != original["instance"] or restored["attachment"] == original["attachment"]:
        raise RuntimeError("Reattachment must keep the shell and replace its authorization")
    if (channel.permission("receipt", ticket=cancelled)["receipt"] != "cancelled"
            or channel.permission("receipt", ticket=ticket)["receipt"] != "allow_sent"):
        raise RuntimeError("Missing original pane receipts after reattachment")
    channel.permission("decide", ticket=cancelled, allow=True, refused=True)
    output, expired = current("expire", "codex")
    start = time.monotonic()
    while channel.permission("check", ticket=expired)["current"]:
        if time.monotonic() - start > 49:
            raise RuntimeError("The unanswered permission did not expire")
        time.sleep(1)
    if time.monotonic() - start < 42:
        raise RuntimeError("The unanswered permission ended unexpectedly early")
    verify(output, None)
    channel.permission("decide", ticket=expired, allow=True, refused=True)
    if channel.permission("receipt", ticket=expired)["receipt"] != "cancelled":
        raise RuntimeError("Expired permission was not cancelled")
    output, _ = current("stop", "codex")
    channel.close(abrupt=True)
    verify(output, None)
    data.rpc("end")
    data.close()
    return {"hook_fixtures": ["claude-code", "codex"], "decisions": ["deny", "allow"],
            "cancelled_by": ["writer_disconnect", "control_disconnect", "deadline"], "reattach_receipts": 2}


def observe(data, pane, marker, pids):
    def received():
        screen = soak.call(data.sock, pane, "snapshot", compact=True)
        lines = [line.strip() for line in screen["lines"]]
        result = next((line[len(marker):] for line in lines if line.startswith(marker)), None)
        if not result or not result.isdigit():
            return False
        if pids.setdefault(pane, int(result)) != int(result):
            raise RuntimeError("A shell changed across an SSH reconnect")
        return True
    soak.wait_for(received, timeout=5)


def wait_between_turns(data, name, channels, deadline):
    """Keep the data writer and every idle review channel active without sending input."""
    polls = 0
    if deadline - time.monotonic() > 5:
        with ThreadPoolExecutor(max_workers=len(channels)) as pool:
            while deadline - time.monotonic() > 5:
                # Each relay has one caller. The four five-second long polls
                # overlap, just as they do in separate attached pane views.
                pending = [pool.submit(channel.permission, "next") for channel in channels.values()]
                entries = data.rpc("list")
                if not any(e["name"] == name and e["attached"] and e["pane_count"] == len(channels)
                           for e in entries):
                    raise RuntimeError("A workspace disappeared between agent turns")
                for job in pending:
                    if job.result(timeout=15) != {"request": None}:
                        raise RuntimeError("Unexpected permission request between agent turns")
                    polls += 1
    time.sleep(max(0, deadline - time.monotonic()))
    return polls


def permission_soak(root, rounds, interval, launch=None):
    """Keep four real hooks pending together before responding in reverse order."""
    home = Path(pwd.getpwnam(USER).pw_dir)
    name = "hooks-" + uuid.uuid4().hex[:12]
    proof = home / f"{name}-not-executed"
    data = Relay(root)
    panes, layout = soak.open_workspace(data.sock, name, Path("/bin/sh"), 4)
    pids, identities, channels = {}, {}, {}
    counts = Counter()

    def synthetic(data, pane, agent, tag):
        path = send_hook(data, pane, agent, proof, tag)
        return (lambda channel: next_ticket(channel, tag, agent, proof),
                lambda decision: verify_hook(path, decision, proof))

    start_request = launch or synthetic

    def subscribe_all():
        for pane in panes:
            channels[pane], identity = subscribe_permission(root, data, name, pane)
            previous = identities.get(pane)
            if previous and (previous["instance"] != identity["instance"]
                             or previous["attachment"] == identity["attachment"]):
                raise RuntimeError("Reattachment changed the pane or retained the old attachment")
            identities[pane] = identity

    def verify_shells(sequence):
        for pane in panes:
            marker = f"round={sequence}-{pane}-pid="
            soak.call(data.sock, pane, "input", text=f"printf '\\n{marker}%d\\n' \"$$\"\r")
            observe(data, pane, marker, pids)
        if len(set(pids.values())) != len(panes):
            raise RuntimeError("Expected a different process in every pane")

    subscribe_all()
    verify_shells(0)
    daemon = int(subprocess.check_output(["ps", "-o", "ppid=", "-p", str(pids[panes[0]])]))
    before = soak.resources(daemon)
    peak = before.copy()
    samples = []
    reconnects = 0
    started = time.monotonic()
    starts = []
    empty_polls = 0
    for sequence in range(1, rounds + 1):
        starts.append(time.monotonic() - started)
        requests, tickets, expected = {}, {}, {}
        for index, pane in enumerate(panes):
            agent = ("claude-code", "codex")[(index + sequence) % 2]
            tag = f"round-{sequence}-{pane}"
            requests[pane] = start_request(data, pane, agent, tag)
            expected[pane] = "allow" if (sequence // 2 + index) % 2 else "deny"
        for pane, (read_ticket, _) in requests.items():
            tickets[pane] = read_ticket(channels[pane])
        if len(set(tickets.values())) != len(panes):
            raise RuntimeError("Two concurrent hooks have the same ticket")
        if not all(channels[p].permission("check", ticket=tickets[p])["current"] for p in panes):
            raise RuntimeError("A concurrent review ended before the decision")
        if sequence % 50 == 2:
            # Lose the writer while all requests are pending. New subscriptions
            # must retrieve cancellation receipts for the original tickets.
            data.close(abrupt=True)
            for channel in channels.values():
                channel.close()
            data = Relay(root)
            soak.wait_for(lambda: not data.rpc("list")[0]["attached"], timeout=10)
            if data.rpc("attach_layout", name=name)["layout"] != layout:
                raise RuntimeError("Layout changed on permission reconnect")
            subscribe_all()
            reconnects += 1
            expected = dict.fromkeys(panes, None)
        else:
            for pane in reversed(panes):
                response = channels[pane].permission("decide", ticket=tickets[pane], allow=expected[pane] == "allow")
                if response["receipt"] != expected[pane] + "_sent":
                    raise RuntimeError("Unexpected receipt on permission decision")
        for pane in panes:
            _, verify_result = requests[pane]
            verify_result(expected[pane])
            receipt = channels[pane].permission("receipt", ticket=tickets[pane])["receipt"]
            if receipt != (expected[pane] + "_sent" if expected[pane] else "cancelled"):
                raise RuntimeError("A permission result did not match its pane's receipt")
            counts[receipt] += 1
        verify_shells(sequence)
        latest = soak.resources(daemon)
        peak = {field: max(value, peak[field]) for field, value in latest.items()}
        if latest["descriptors"] > before["descriptors"] or latest["threads"] > before["threads"] + 1:
            def settled():
                nonlocal latest
                latest = soak.resources(daemon)
                return latest["descriptors"] <= before["descriptors"] and latest["threads"] <= before["threads"] + 1
            soak.wait_for(settled)
        if sequence == 1 or sequence % (10 if interval > 10 else 100) == 0 or sequence == rounds:
            samples.append({"round": sequence, "seconds": round(time.monotonic() - started, 2), **latest})
            print(f"Verified round {sequence}/{rounds}, {reconnects} reconnects", file=sys.stderr, flush=True)
        if sequence < rounds:
            empty_polls += wait_between_turns(data, name, channels, started + sequence * interval)
    for channel in channels.values():
        channel.close()
    data.rpc("end")
    if data.rpc("list"):
        raise RuntimeError("A workspace remained after ending the permission soak")
    data.close()
    soak.wait_for(lambda: soak.daemon_children(daemon) == 0)
    gaps = [b - a for a, b in zip(starts, starts[1:])]
    return {"result": "pass", "rounds": rounds, "interval_seconds": interval, "tabs": len(layout["tabs"]),
            "observed_start_intervals_seconds": {"min": round(min(gaps), 3),
                                                 "mean": round(sum(gaps) / len(gaps), 3),
                                                 "max": round(max(gaps), 3)},
            "concurrent_hooks": len(panes), "hook_fixtures": ["claude-code", "codex"],
            "verified_idle_polls": empty_polls,
            "ssh_reconnects": reconnects, "verified_receipts": counts, "unique_shells": len(set(pids.values())),
            "elapsed_seconds": round(time.monotonic() - started, 3),
            "resources": {"attached": before, "peak_samples": peak, "last_attached": latest,
                          "ended": soak.resources(daemon), "samples": samples},
            "helper_sha256": hashlib.sha256(HELPER.read_bytes()).hexdigest()}


def check(root):
    name = "qa-" + uuid.uuid4().hex[:12]
    started = time.monotonic()
    data = Relay(root)
    hello = data.rpc("hello")
    if (not hello["workspace_layouts"] or not hello["output_updates"]
            or hello["local_approval"] or data.rpc("list")):
        raise RuntimeError("Expected a fresh Linux workspace helper with layouts and notifications")
    panes, layout = soak.open_workspace(data.sock, name, Path("/bin/sh"), 4)
    if len(layout["tabs"]) != 2:
        raise RuntimeError("Expected two tabs")
    pids = {}
    samples = 0
    for cycle in range(CYCLES + 1):
        if cycle:
            data = Relay(root)
            soak.wait_for(lambda: data.rpc("list")[0]["attached"] is False, timeout=10)
            if data.rpc("attach_layout", name=name)["layout"] != layout:
                raise RuntimeError("Lost tab, focus or split geometry across SSH reconnect")
        # Rotate the watched pane, but verify fresh output in all four shells.
        pane = panes[cycle % len(panes)]
        offer = data.rpc("prepare_pane_updates", pane=pane)
        watcher = Relay(root)
        watcher.rpc("subscribe_updates", name=name, key=offer["key"])
        for number in panes:
            text = "printf '\\nseq=%d-%d-pid=%%d\\n' \"$$\"\r" % (cycle, number)
            soak.call(data.sock, number, "input", text=text)
        if not watcher.rpc("wait_update")["changed"]:
            raise RuntimeError("No SSH output notification")
        for number in panes:
            observe(data, number, f"seq={cycle}-{number}-pid=", pids)
            samples += 1
        if len(set(pids.values())) != len(panes):
            raise RuntimeError("Two panes reported the same shell")
        watcher.close(abrupt=cycle < CYCLES)
        if cycle < CYCLES:
            data.close(abrupt=True)
    data.rpc("end")
    if data.rpc("list"):
        raise RuntimeError("Workspace remained after ending")
    data.close()
    permissions = check_permissions(root)
    return {"result": "pass", "ssh_reconnects": CYCLES, "verified_output_samples": samples,
            "remote_permissions": permissions,
            "tabs": len(layout["tabs"]), "panes": len(panes), "unique_shells": len(set(pids.values())),
            "elapsed_seconds": round(time.monotonic() - started, 3),
            "helper_sha256": hashlib.sha256(HELPER.read_bytes()).hexdigest()}


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--native-server", metavar="ED25519_PUBLIC_KEY")
    parser.add_argument("--native-lifetime", type=int, metavar="SECONDS")
    modes.add_argument("--permission-soak", nargs=2, type=int, metavar=("ROUNDS", "INTERVAL_SECONDS"))
    args = parser.parse_args()
    if args.native_lifetime is not None and (args.native_server is None or not 900 <= args.native_lifetime <= 73 * 3600):
        parser.error("--native-lifetime requires --native-server and a duration of 900 seconds to 73 hours")
    if args.permission_soak:
        rounds, interval = args.permission_soak
        if not 3 <= rounds <= 30_000 or not 1 <= interval <= 10 or (rounds - 1) * interval > 72 * 3600:
            parser.error("Use 3–30000 rounds at 1–10 second intervals for at most 72 hours")
        run_server(lambda root: permission_soak(root, *args.permission_soak))
    elif args.native_server is not None:
        run_server(None, native_server=args.native_server, native_lifetime=args.native_lifetime or 900)
    else:
        run_server(check)


def run_server(checker, native_server=None, native_lifetime=900):
    if native_server is not None and not re.fullmatch(r"[A-Za-z0-9+/]{68}", native_server):
        raise SystemExit("Expected the base64 field of a disposable Ed25519 public key")
    if not Path("/.dockerenv").exists() or {p.name for p in Path("/sys/class/net").iterdir()} != {"lo"}:
        raise SystemExit("Run in the disposable workspace test image with --network none.")
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        for name in (["host"] if native_server else ["host", "client"]):
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", root / name], check=True)
        (root / "known").write_text("[127.0.0.1]:2222 " + (root / "host.pub").read_text())
        authorized = Path(pwd.getpwnam(USER).pw_dir) / ".ssh" / "authorized_keys"
        authorized.parent.mkdir(mode=0o755)
        with authorized.open("x") as output:
            output.write("ssh-ed25519 " + native_server + "\n" if native_server else (root / "client.pub").read_text())
        config = root / "sshd.conf"
        config.write_text(f"""Port 2222
ListenAddress 127.0.0.1
HostKey {root}/host
AllowUsers {USER}
UsePAM no
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
DisableForwarding yes
PermitTTY no
PidFile {root}/pid
""")
        if native_server:
            # The Mac runs one sshd in inetd mode per connection through
            # Docker stdio. No listener or port mapping is needed.
            subprocess.run(["/usr/sbin/sshd", "-t", "-f", config], check=True)
            Path("/run/akitty-sshd.conf").symlink_to(config)
            Path("/run/akitty-known").symlink_to(root / "known")
            if checker is not None:
                checker(root)
            time.sleep(native_lifetime)  # Upper bound for an interrupted test runner.
            return
        with subprocess.Popen(["/usr/sbin/sshd", "-D", "-f", config]) as server:
            try:
                soak.wait_for(lambda: (root / "pid").exists() or server.poll() is not None)
                if server.poll() is not None:
                    raise RuntimeError("Cannot start the loopback SSH server")
                report = checker(root)
                print(json.dumps(report, indent=2))
            finally:
                server.terminate()
                try:
                    server.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    server.kill()


if __name__ == "__main__":
    main()
