"""Interrupt the offline SSH test pipes and release work only after observed detach."""
import contextlib
import os
from pathlib import Path
import re
import select
import signal
import subprocess
import sys
import time


def proxy(root, container):
    # Only this runner's system ssh uses this ProxyCommand. Close its input to
    # the disposable sshd without asking the app or the daemon to detach.
    epoch = (root / "epoch").read_bytes()
    child = subprocess.Popen(["docker", "exec", "-i", container, "/usr/sbin/sshd", "-i",
                              "-f", "/run/akitty-sshd.conf"], stdin=subprocess.PIPE)
    try:
        while child.poll() is None:
            readable, _, _ = select.select([0], [], [], 0.2)
            current = (root / "epoch").read_bytes()
            if current != epoch:
                (root / f"cut-{int(current)}").touch()
                break
            if readable:
                block = os.read(0, 16384)
                if not block:
                    break
                child.stdin.write(block)
                child.stdin.flush()
    except BrokenPipeError:
        pass
    finally:
        with contextlib.suppress(BrokenPipeError):
            child.stdin.close()
        try:
            child.wait(timeout=3)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()


def release(container, number):
    # Only the four test shells can write these acknowledgments. The host
    # waits for them before it permits the next explicit attach.
    subprocess.run(["docker", "exec", "-u", "akittycheck", container, "timeout", "10", "sh", "-ec", """
        test ! -e "/tmp/go-$1"
        : > "/tmp/go-$1"
        for i in 1 2 3 4; do
            until test -f "/tmp/written-$1-$i"; do sleep 0.05; done
        done
    """, "check", str(number)], check=True, timeout=15)


def run(root, container, rounds, hold, swift_args):
    if not (1 <= rounds <= 250 and 6 <= hold <= 600):
        raise ValueError("Unexpected reconnect count or hold")
    stopped = False

    def stop(_signal, _frame):
        # The terminal and the supervising shell may both signal us.
        # Never let a second signal interrupt cleanup of the Swift process.
        nonlocal stopped
        stopped = True

    for name in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(name, stop)
    deadline = time.monotonic() + 300 + rounds * (hold + 90)
    (root / "epoch").write_text("0")
    with (root / "result").open("xb") as log:
        test = subprocess.Popen(["swift", "test", *swift_args], stdout=log, stderr=subprocess.STDOUT,
                                start_new_session=True)
        try:
            number = 1
            while test.poll() is None:
                if stopped:
                    raise InterruptedError("Stopped SSH fixture")
                if time.monotonic() > deadline:
                    raise RuntimeError("The offline SSH test exceeded its time limit")
                if number <= rounds and (root / f"detached-{number}").exists():
                    if (root / "epoch").read_text() != str(number) or not (root / f"cut-{number}").is_file():
                        raise RuntimeError("Missing or unexpected SSH pipe interruption")
                    release(container, number)
                    (root / f"written-{number}").touch(exist_ok=False)
                    print(f"Four shells wrote while detached, round {number}/{rounds}", file=sys.stderr, flush=True)
                    number += 1
                time.sleep(0.2)
            if stopped or test.returncode or number != rounds + 1:
                raise RuntimeError("Incomplete offline SSH test")
        finally:
            if test.poll() is None:
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(test.pid, signal.SIGTERM)
                try:
                    test.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    with contextlib.suppress(ProcessLookupError):
                        os.killpg(test.pid, signal.SIGKILL)
                    test.wait()


if __name__ == "__main__":
    directory = Path(__file__).parent
    if (len(sys.argv) < 3 or not re.fullmatch(r"/private/tmp/ak-ssh\.[A-Za-z0-9]{8}", str(directory))
            or not re.fullmatch(r"[a-f0-9]{64}", sys.argv[2])):
        raise SystemExit("Run scripts/test-workspace-ssh-mac.sh --reconnects COUNT HOLD_SECONDS")
    try:
        if sys.argv[1] == "--proxy" and len(sys.argv) == 3:
            proxy(directory, sys.argv[2])
        elif sys.argv[1] == "--drive" and len(sys.argv) > 5:
            run(directory, sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), sys.argv[5:])
        else:
            raise ValueError("Unexpected offline mode")
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        raise SystemExit(str(error))
