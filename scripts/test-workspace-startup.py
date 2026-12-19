"""Run in the offline Linux workspace fixture with --init --pids-limit 8."""
from collections import Counter
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile


HELPER = Path("/usr/local/bin/akitty-workspace")


def resources(pid):
    # No process slots for ps. A thread can disappear between the two reads.
    proc = Path(f"/proc/{pid}")
    tasks = list((proc / "task").iterdir())
    try:
        children = sum(len((t / "children").read_text().split()) for t in tasks)
    except FileNotFoundError:
        return None
    return children, len(list((proc / "fd").iterdir())), len(tasks)


def check(root, daemon, sock):
    soak = runpy.run_path("/fixture/workspace-soak.py")
    connect, wait, rpc, call = (soak[key] for key in ("connect", "wait_for", "rpc", "call"))
    fixture = root / "shell"
    marker = root / "started"
    fixture.write_text("""#!/bin/sh
echo "$$" > started
echo "READY=$$"
IFS= read -r reply
echo "LAST=$$-$reply"
exit 7
""")
    fixture.chmod(0o700)
    wait(lambda: sock.exists() or daemon.poll() is not None)
    assert daemon.poll() is None
    counts = Counter()
    with connect(sock) as data:
        assert rpc(data, "list") == []
        children, files, threads = resources(daemon.pid)
        assert (children, threads) == (0, 2)
        # init, Python, daemon and writer occupy four of eight slots. Each idle
        # peer takes another. The reaper lives on after its first successful start.
        failures = {4: "terminal child reaper", 3: "PTY worker", 2: "PTY reader", 1: "shell"}
        for cycle in range(10):
            for peers in range(4 if cycle == 0 else 3, -1, -1):
                marker.unlink(missing_ok=True)
                with ExitStack() as stack:
                    for _ in range(peers):
                        assert rpc(stack.enter_context(connect(sock)), "list") == []
                    try:
                        opened = rpc(data, "create_layout", name="job", shell=str(fixture), cwd=str(root))
                    except RuntimeError as error:
                        assert peers and str(error).startswith(
                            f"create_layout failed: cannot start {failures[peers]}:"
                        ), error
                        counts[failures[peers]] += 1
                    else:
                        assert not peers, f"launch unexpectedly succeeded with {peers} idle peers"
                        pane = opened["layout"]["selected"]
                        wait(lambda: marker.exists() and marker.stat().st_size)
                        pid = int(marker.read_text())

                        def snapshot():
                            frame = call(data, pane, "snapshot", compact=True)
                            return [line.rstrip() for line in frame["lines"]], frame.get("exit_code")

                        wait(lambda: f"READY={pid}" in snapshot()[0])
                        call(data, pane, "input", text=f"reply-{cycle}\r")
                        wait(lambda: snapshot()[1] == 7)
                        assert f"LAST={pid}-reply-{cycle}" in snapshot()[0]
                        assert rpc(data, "end") == {}
                        counts["completed"] += 1
                    assert rpc(data, "list") == []
                wait(lambda: resources(daemon.pid) == (0, files, threads + int(peers < 4)))
                assert marker.exists() == (peers == 0), "shell ran during a refused launch"
    print(json.dumps({"helper_sha256": hashlib.sha256(HELPER.read_bytes()).hexdigest(),
                      "completed": counts.pop("completed"), "refusals": counts}))


if __name__ == "__main__":
    if not __debug__ or sys.platform != "linux" or os.geteuid() == 0:
        sys.exit("Use the unprivileged Linux fixture with assertions enabled.")
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        directory = root / "daemon"
        env = dict(HOME=tmp, PATH="/usr/bin:/bin", AKITTY_WORKSPACE_DIR=str(directory))
        with subprocess.Popen([HELPER, "serve"], env=env, cwd=root, stdin=subprocess.DEVNULL) as daemon:
            try:
                check(root, daemon, directory / "session.sock")
            finally:
                daemon.terminate()
                try:
                    daemon.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    daemon.kill()
                    raise
