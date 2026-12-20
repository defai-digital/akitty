#!/usr/bin/env python3
"""Exercise real interactive programs across detached, resized workspace layouts."""

import argparse
from contextlib import ExitStack
import hashlib
import importlib.util
import json
from pathlib import Path
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time

spec = importlib.util.spec_from_file_location("soak", Path(__file__).with_name("workspace-soak.py"))
soak = importlib.util.module_from_spec(spec)
spec.loader.exec_module(soak)
NAME = "interactive"


def send(data, pane, text):
    soak.call(data, pane, "input", text=text + "\r")


def expect(data, pane, watcher, pattern, *, grid=None):
    """Require an update as well as the new visible text, even after reattachment."""
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        if not soak.rpc(watcher, "wait_update")["changed"]:
            continue
        screen = soak.call(data, pane, "snapshot", compact=True)
        for line in screen["lines"]:
            if match := re.fullmatch(pattern, line.strip()):
                if grid is not None and ((screen["cols"], screen["rows"]) != grid or len(screen["lines"]) != grid[1]):
                    raise RuntimeError(f"pane {pane} showed a marker on the wrong snapshot grid")
                return match
    raise TimeoutError(f"pane {pane} did not display {pattern!r} after a notification")


def detach(stack, path):
    stack.close()
    with soak.connect(path) as listing:
        soak.wait_for(lambda: any(item["name"] == NAME and not item["attached"]
                                  for item in soak.rpc(listing, "list")))


def expect_marker(data, pane, watcher, tool, index, pid, cols, rows, baseline=None):
    pattern = rf"{tool}-{index}-中文-(\d+)-{rows}x{cols}"
    if baseline is not None:
        pattern += r"-(\d+)"
    result = expect(data, pane, watcher, pattern, grid=(cols, rows))
    if result[1] != pid:
        raise RuntimeError(f"{tool} changed PID on round {index}")
    if baseline is not None and int(result[2]) <= baseline:
        raise RuntimeError(f"{tool} lacked a fresh resize signal on round {index}")
    return result[0]


def measured_pause(seconds):
    start = time.monotonic_ns()
    time.sleep(seconds)
    elapsed = time.monotonic_ns() - start
    if elapsed < round(seconds * 1_000_000_000):
        raise RuntimeError("short detached wait")
    return elapsed


def exercise(args, work, path, shell, tools, env):
    original = {}
    running = {}
    expected = {}
    tmux_server = None
    waits = []
    grids = files = signals = 0
    with ExitStack() as stack:
        data = stack.enter_context(soak.connect(path))
        panes, layout = soak.open_workspace(data, NAME, shell, len(tools) + 1)
        programs = dict(zip(panes, [*tools, "shell"]))

        def subscribe():
            return {pane: soak.watch(path, data, NAME, pane, stack) for pane in panes}

        watchers = subscribe()
        for pane in panes:
            send(data, pane, r"""stty -echo; printf '\nouter-%s\n' "$$" """)
            original[pane] = expect(data, pane, watchers[pane], r"outer-(\d+)")[1]
        if len(set(original.values())) != len(panes):
            raise RuntimeError("workspace shells shared a PID")
        for pane, tool in programs.items():
            if tool == "shell":
                running[pane] = original[pane]
                continue
            if tool == "tmux":
                inner = r"""stty -echo; printf '\ninner-%s\n' "$$"; exec /bin/sh -i"""
                command = [tools[tool], "-S", str(work / "tmux.sock"), "-f", "/dev/null",
                           "new-session", "-s", "fixture", inner, ";", "set-option", "status", "off"]
                prompt = r"inner-(\d+)"
            else:
                prompt = f"seed-{tool}-中文"
                expected[pane] = (prompt + "\n").encode()
                file = work / f"{tool}.txt"
                file.write_bytes(expected[pane])
                command = [tools[tool], "-u", "NONE", "-i", "NONE", "-n", "--noplugin"]
                if tool == "vim":
                    command.extend(["-N", "-X"])
                command.extend(["-c", "set nobackup nowritebackup noautoindent ttimeoutlen=20",
                                "-c", "set laststatus=2 statusline=grid-%{&lines}x%{&columns}", str(file)])
            send(data, pane, shlex.join(command) + r"""; printf '\nreturned-%s-%s\n' "$$" "$?" """)
            matched = expect(data, pane, watchers[pane], prompt)
            if tool == "tmux":
                running[pane] = matched[1]
                tmux_server = int(subprocess.check_output(
                    [tools[tool], "-S", work / "tmux.sock", "display-message", "-p", "#{pid}"],
                    env=env, cwd=work, timeout=5, text=True))
            else:
                send(data, pane, ":echo 'editor-' . getpid()")
                running[pane] = expect(data, pane, watchers[pane], r"editor-(\d+)")[1]
        if len(set(running.values()) | set(original.values())) != 2 * len(panes) - 1:
            raise RuntimeError("expected a different process for each program")
        for pane, tool in programs.items():
            if tool in ("shell", "tmux"):
                # Keep the shell in the foreground group while stty runs so
                # a delayed tmux resize also reaches the shell's trap.
                send(data, pane, r"""set +m; winch=0; trap 'winch=$((winch + 1))' WINCH && printf '\nwatching-%s\n' "$$" """)
                expect(data, pane, watchers[pane], f"watching-{running[pane]}")

        for index in range(1, args.rounds + 1):
            detach(stack, path)
            waits.append(measured_pause(args.detached_seconds))
            data = stack.enter_context(soak.connect(path))
            if soak.rpc(data, "attach_layout", name=NAME)["layout"] != layout:
                raise RuntimeError("layout changed during reattachment")
            watchers = subscribe()
            cols, rows = (86, 24) if index % 2 else (112, 36)
            baseline = {}
            for pane, tool in programs.items():
                if tool in ("shell", "tmux"):
                    # A delayed signal from a previous round can arrive while detached.
                    # Read the counter in the original shell just before its resize.
                    send(data, pane, fr"""before=$winch; printf '\narmed-{index}-%s-%s\n' "$$" "$before" """)
                    armed = expect(data, pane, watchers[pane], rf"armed-{index}-{running[pane]}-(\d+)")
                    baseline[pane] = int(armed[1])
                soak.call(data, pane, "resize", cols=cols, rows=rows)
            for pane, tool in programs.items():
                marker = f"{tool}-{index}-中文"
                if tool in ("vim", "nvim"):
                    # Wait for the editor's own resize event before modifying the file.
                    expect(data, pane, watchers[pane], f"grid-{rows}x{cols}", grid=(cols, rows))
                    # Enter insert mode through normal keystrokes. Let the editor
                    # report its own PID and grid, then check the actual file too.
                    send(data, pane, f"Go{marker}-\x12=getpid().'-'.&lines.'x'.&columns\r\x1b:w")
                else:
                    # tmux propagates SIGWINCH to its own PTY asynchronously.
                    send(data, pane, """n=0; while [ "$n" -lt 40 ]; do set -- $(stty size); """
                         f"""[ "$winch" -gt "$before" ] && [ "$1 $2" = "{rows} {cols}" ] && break; """
                         """n=$((n + 1)); sleep 0.05; done; """
                         fr"""printf '\n{marker}-%s-%sx%s-%s\n' "$$" "$1" "$2" "$winch" """)
            for pane, tool in programs.items():
                marker = expect_marker(data, pane, watchers[pane], tool, index, running[pane],
                                       cols, rows, baseline.get(pane))
                grids += 1
                if pane in baseline:
                    signals += 1
                else:
                    expected[pane] += (marker + "\n").encode()
                    file = work / f"{tool}.txt"
                    soak.wait_for(lambda: file.read_bytes() == expected[pane])
                    files += 1
            if index == 1 or index % 100 == 0:
                print(f"Verified round {index}/{args.rounds}", file=sys.stderr, flush=True)
        for pane, tool in programs.items():
            if tool == "shell":
                continue
            send(data, pane, "exit" if tool == "tmux" else ":q")
            expect(data, pane, watchers[pane], f"returned-{original[pane]}-0")
        # The tmux server is reparented outside the daemon's direct children.
        exited = set(running.values()) - set(original.values())
        if tmux_server is not None:
            exited.add(str(tmux_server))
        soak.wait_for(lambda: exited.isdisjoint(subprocess.check_output(
            ["ps", "-ax", "-o", "pid="], env=env, timeout=5, text=True).split()))
        soak.rpc(data, "end")
    return {"panes": len(panes), "tabs": len(layout["tabs"]), "reattachments": len(waits),
            "detached_waits_ns": waits, "verified_files_after_writes": files,
            "verified_program_grids": grids, "verified_shell_resize_signals": signals}


def run(args, work, tools):
    directory = work / "runtime"
    path = directory / "session.sock"
    env = {"HOME": str(work), "PATH": "/usr/bin:/bin", "AKITTY_WORKSPACE_DIR": str(directory),
           "SHELL": "/bin/sh", "LANG": "en_US.UTF-8" if platform.system() == "Darwin" else "C.UTF-8"}
    versions = {}
    for tool, executable in tools.items():
        flag = "-V" if tool == "tmux" else "--version"
        output = subprocess.check_output([executable, flag], env=env, cwd=work, timeout=5, text=True)
        versions[tool] = output.splitlines()[0][:150]
    shell = work / "shell"
    shell.write_text("#!/bin/sh\nexec /bin/sh -i\n")
    shell.chmod(0o700)
    with (work / "daemon.log").open("w+") as log:
        daemon = subprocess.Popen([args.helper, "serve"], cwd=work, env=env, stdin=subprocess.DEVNULL,
                                  stdout=log, stderr=log)
        try:
            soak.wait_for(lambda: path.exists() or daemon.poll() is not None)
            if daemon.poll() is not None:
                raise RuntimeError("workspace daemon exited during startup")
            baseline = soak.resources(daemon.pid)
            result = exercise(args, work, path, shell, tools, env)
            result.update(versions=versions, daemon_before=baseline,
                          daemon_after=soak.settled_resources(daemon, path, baseline))
            return result
        finally:
            try:
                if "tmux" in tools and (work / "tmux.sock").is_socket():
                    subprocess.run([tools["tmux"], "-S", work / "tmux.sock", "kill-server"], env=env,
                                   stderr=subprocess.DEVNULL, timeout=5, check=False)
            finally:
                daemon.terminate()
                try:
                    daemon.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    daemon.kill()
                    daemon.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helper", type=Path, default=Path("target/release/akitty-workspace"))
    parser.add_argument("--tools", nargs="+", choices=["vim", "nvim", "tmux"], default=["vim"])
    parser.add_argument("--rounds", type=int, default=5)
    parser.add_argument("--detached-seconds", type=float, default=1)
    args = parser.parse_args()
    if (len(args.tools) != len(set(args.tools)) or not 1 <= args.rounds <= 1000
            or not 0 <= args.detached_seconds <= 240):
        parser.error("request each tool once, 1–1000 rounds and 0–240 detached seconds")
    args.helper = args.helper.resolve(strict=True)
    tools = {}
    for tool in args.tools:
        executable = shutil.which(tool)
        if not executable:
            parser.error(f"{tool} must be installed for this test")
        tools[tool] = str(Path(executable).absolute())
    binary = hashlib.sha256(args.helper.read_bytes()).hexdigest()
    started = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="ak-tools-", dir="/tmp") as work:
        result = run(args, Path(work).resolve(), tools)
    result.update(schema=2, input_mode="scripted_pty", helper_sha256=binary, platform=platform.system(),
                  os_release=platform.release(), architecture=platform.machine(),
                  detached_seconds_per_round=args.detached_seconds,
                  elapsed_seconds=round(time.monotonic() - started, 3), result="pass")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
