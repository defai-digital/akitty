#!/usr/bin/env python3
"""Check real OpenSSH relay reconnects inside the disposable, offline Linux test image."""
import hashlib
import importlib.util
import json
from pathlib import Path
import pwd
import socket
import subprocess
import tempfile
import time
import uuid

spec = importlib.util.spec_from_file_location("soak", Path(__file__).with_name("workspace-soak.py"))
soak = importlib.util.module_from_spec(spec)
spec.loader.exec_module(soak)

CYCLES = 100
HELPER = Path("/usr/local/bin/akitty-workspace")
USER = "akittycheck"


class Relay:
    """One SSH client per connection, matching the native app's stdio transport."""

    def __init__(self, root):
        command = [
            "ssh", "-F", "/dev/null", "-p", "2222", "-i", str(root / "client"),
            "-o", f"UserKnownHostsFile={root / 'known'}", "-o", "IdentitiesOnly=yes",
            "-T", "-e", "none", "-a", "-x", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
            "-o", "ClearAllForwardings=yes", "-o", "PermitLocalCommand=no", "-o", "ControlMaster=no",
            "-o", "ControlPath=none", "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=5",
            "-o", "ServerAliveCountMax=2", "--", USER + "@127.0.0.1", "akitty-workspace relay",
        ]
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
    return {"result": "pass", "ssh_reconnects": CYCLES, "verified_output_samples": samples,
            "tabs": len(layout["tabs"]), "panes": len(panes), "unique_shells": len(set(pids.values())),
            "elapsed_seconds": round(time.monotonic() - started, 3),
            "helper_sha256": hashlib.sha256(HELPER.read_bytes()).hexdigest()}


def main():
    if not Path("/.dockerenv").exists() or {p.name for p in Path("/sys/class/net").iterdir()} != {"lo"}:
        raise SystemExit("Run in the disposable workspace test image with --network none.")
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        for name in ["host", "client"]:
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", root / name], check=True)
        (root / "known").write_text("[127.0.0.1]:2222 " + (root / "host.pub").read_text())
        authorized = Path(pwd.getpwnam(USER).pw_dir) / ".ssh" / "authorized_keys"
        authorized.parent.mkdir(mode=0o755)
        with authorized.open("x") as output:
            output.write((root / "client.pub").read_text())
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
        with subprocess.Popen(["/usr/sbin/sshd", "-D", "-f", config]) as server:
            try:
                soak.wait_for(lambda: (root / "pid").exists() or server.poll() is not None)
                if server.poll() is not None:
                    raise RuntimeError("Cannot start the loopback SSH server")
                print(json.dumps(check(root), indent=2))
            finally:
                server.terminate()
                try:
                    server.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    server.kill()


if __name__ == "__main__":
    main()
