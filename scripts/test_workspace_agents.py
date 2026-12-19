"""Offline checks for the CLI outcome assertions. No client binaries or Docker required."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location("clients", Path(__file__).with_name("qualify-workspace-agents.py"))
clients = importlib.util.module_from_spec(spec)
spec.loader.exec_module(clients)
spec = importlib.util.spec_from_file_location("project", Path(__file__).with_name("qualify-workspace-project.py"))
project = importlib.util.module_from_spec(spec)
spec.loader.exec_module(project)


class ProjectReplies(unittest.TestCase):
    def test_foreground_recipe_shares_the_private_shell_group_and_restores_job_control(self):
        script = Path(__file__).with_name("test-workspace-project.sh").read_text()
        launch = script.split("<<'START'\n", 1)[1].split("\nSTART\n", 1)[0]
        # Claim the private PTY in the new session before starting interactive
        # sh. Keep the parent's controlling terminal and job control untouched.
        runner = """import fcntl, os, sys, termios
fcntl.ioctl(0, termios.TIOCSCTTY, 0)
os.execv("/bin/sh", ["sh", "-i", "-c", *sys.argv[1:]])
"""
        command = """set "$1"
case $- in *m*) current=-m ;; *) current=+m ;; esac
[ "$1" = "$current" ] || exit 41
before=$-
role=2
. ./start
rc=$?
[ "$before" = "$-" ] || exit 42
exit "$rc"
"""
        recipe = """exec "$PYTHON" -IB -c '
import os, sys
print("GROUP", sys.argv[1], os.getpgrp(), os.tcgetpgrp(0))
sys.exit(int(os.environ["RECIPE_STATUS"]))
' "$1"
"""
        for enabled in (False, True):
            for code in (0, 23):
                with self.subTest(enabled=enabled, code=code), tempfile.TemporaryDirectory() as folder:
                    root = Path(folder)
                    (root / "run-role").write_text(recipe)
                    (root / "start").write_text(launch + "\n")
                    env = dict(HOME=folder, PATH="/bin:/usr/bin", PYTHON=sys.executable, RECIPE_STATUS=str(code))
                    master, slave = os.openpty()
                    try:
                        result = subprocess.run(
                            [sys.executable, "-IB", "-c", runner, command, "sh", "-m" if enabled else "+m"],
                            env=env, cwd=root, stdin=slave, start_new_session=True,
                            capture_output=True, text=True, timeout=10)
                    finally:
                        os.close(slave)
                        os.close(master)
                    self.assertEqual(result.returncode, code, result.stderr)
                    self.assertIn(result.stderr.strip(), ("", "exit"))
                    lines = result.stdout.split()
                    self.assertRegex(lines[0], r"^BEGIN-2-[1-9]\d*$")
                    pid = lines[0].split("-")[-1]
                    self.assertEqual(lines[1:], ["GROUP", "2", pid, pid] + ([] if code else [f"END-2-{pid}"]))
                    self.assertEqual((root / "done-2").exists(), not code)
                    for marker in ("failed", "failed-2"):
                        self.assertEqual((root / marker).exists(), bool(code))

    def test_detached_cycles_are_bounded_before_build_or_container_start(self):
        self.assertEqual(project.parse_cycles(None), (1, 0))
        self.assertEqual(project.parse_cycles(["100", "1"]), (100, 1))
        self.assertEqual(project.parse_cycles(["12", "14400"]), (12, 14400))
        script = Path(__file__).with_name("test-workspace-project.sh")
        for pair in (["0", "1"], ["1", "0"], ["01", "2"], ["١", "4"], ["100", "1729"],
                     ["-1", "1"], ["101", "1"], ["1", "14401"], ["1", "1" * 100]):
            with self.subTest(pair=pair):
                with self.assertRaises(ValueError):
                    project.parse_cycles(pair)
                result = subprocess.run(["bash", script, "--interrupt", "--cycles", *pair], capture_output=True, timeout=5)
                self.assertEqual(result.returncode, 2)
                self.assertIn(b"Usage:", result.stderr)

    def test_long_pauses_only_follow_completed_detached_replies(self):
        with tempfile.TemporaryDirectory() as root, patch.object(project, "ROOT", Path(root)):
            versions = Path(root) / "versions"
            versions.write_text('{"codex":{"version":"expected"}}')
            (Path(root) / "url").write_text("http://127.0.0.1")
            turns = range(1, 8)
            responses = [b"codex-cli expected", *(f"OK-codex-{i}".encode() for i in turns)]
            pauses = []

            def pause(path, delay, timeout):
                self.assertGreater(timeout, 75)
                pauses.append((path.name, delay, len(list(Path(root).glob("receipt-*")))))

            with patch.object(project, "VERSIONS", versions), patch.object(project, "ROUNDS", turns), \
                    patch.object(project, "INTERVAL", 90), patch.object(project, "wait", side_effect=pause), \
                    patch.object(project, "invoke", side_effect=responses) as run, patch("builtins.print"):
                project.run("codex")
                self.assertEqual(run.call_count, 8)
                self.assertEqual(pauses, [(f"resume-{n}", 90, n) for n in (2, 4, 6)])
            self.assertEqual(len(list(Path(root).glob("receipt-*"))), 7)

    def test_gate_requires_every_receipt_before_a_single_resume(self):
        with tempfile.TemporaryDirectory() as root, patch.object(project, "ROOT", Path(root)), \
                patch.object(project, "INTERVAL", 90):
            with self.assertRaisesRegex(RuntimeError, "completed detached turn"):
                project.gate("resume", 2)
            markers = []

            def arrive(path, timeout=45):
                self.assertFalse((Path(root) / "paused-2").exists())
                markers.append(path.name)
                if path.name.startswith("receipt-"):
                    self.assertGreater(timeout, 65)
                    self.assertTrue((Path(root) / "release-2").exists())

            with patch.object(project, "wait", side_effect=arrive):
                project.gate("release", 2)
            self.assertEqual(markers, [f"{kind}-{client}-2" for kind in ("request", "receipt") for client in project.CLIENTS])
            project.gate("resume", 2)
            with self.assertRaises(FileExistsError):
                project.gate("resume", 2)
            with self.assertRaisesRegex(RuntimeError, "completed detached turn"):
                project.gate("resume", 3)

    def test_each_client_pause_is_measured_from_the_receipt_to_the_next_request(self):
        with tempfile.TemporaryDirectory() as root, patch.object(project, "ROOT", Path(root)):
            with patch.object(project.time, "monotonic_ns", side_effect=[1, 2_001_234_001, 3_000_000_001, 5_000_000_000]):
                for turn in (2, 4):
                    project.record(f"receipt-claude-{turn}")
                    project.record(f"request-claude-{turn + 1}")
            self.assertEqual(project.detached_gaps("claude", 1, 2), [2001])
            with self.assertRaisesRegex(RuntimeError, "Short claude pause after turn 4"):
                project.detached_gaps("claude", 2, 2)
            with self.assertRaises(FileNotFoundError):
                project.detached_gaps("codex", 1, 2)

    def test_title_and_main_turns_are_separate_and_main_replies_require_their_own_gate(self):
        with tempfile.TemporaryDirectory() as root, patch.object(project, "ROOT", Path(root)):
            endpoint = project.CLIENTS["ax-code"]
            prompt = {"role": "user", "content": "Return plain text for project-ax-code-2."}
            request = dict(model="title", messages=[prompt])
            self.assertNotIn(b"OK-", project.answer(endpoint, request))
            self.assertEqual(list(Path(root).iterdir()), [])
            request.update(model="text")

            def barrier(path):
                self.assertEqual(path, Path(root) / "release-2")
                self.assertTrue((Path(root) / "request-ax-code-2").is_file())
            with patch.object(project, "wait", side_effect=barrier) as wait:
                body = project.answer(endpoint, request)
                wait.assert_called_once()
                with self.assertRaises(FileExistsError):
                    project.answer(endpoint, request)
            frames = [json.loads(row[6:]) for row in body.splitlines() if row.startswith(b"data: {")]
            self.assertEqual("".join(f["choices"][0]["delta"]["content"] for f in frames), "OK-ax-code-2")
            self.assertTrue(body.endswith(b"data: [DONE]\n\n"))
            with self.assertRaises(ValueError):
                project.answer(project.CLIENTS["claude"], request)

    def test_project_clients_receive_text_even_on_the_first_turn(self):
        for client in ("claude", "codex"):
            with self.subTest(client=client), tempfile.TemporaryDirectory() as root, patch.object(project, "ROOT", Path(root)):
                (Path(root) / "release-1").touch()
                prompt = {"role": "user", "content": [{"text": f"Return plain text for project-{client}-1."}]}
                key = "input" if client == "codex" else "messages"
                data = project.answer(project.CLIENTS[client], {"model": "fixture", key: [prompt]})
                self.assertIn(f"OK-{client}-1".encode(), data)
                for unexpected in (b"function_call", b"tool_use", clients.COMMAND.encode()):
                    self.assertNotIn(unexpected, data)

    def test_client_failure_or_wrong_version_cannot_count_as_a_turn(self):
        with tempfile.TemporaryDirectory() as root, patch.object(project, "ROOT", Path(root)):
            versions = Path(root) / "versions"
            versions.write_text('{"codex":{"version":"expected"}}')
            (Path(root) / "url").write_text("http://127.0.0.1")
            with patch.object(project, "VERSIONS", versions), patch.object(project, "invoke", return_value=b"old") as run:
                with self.assertRaisesRegex(RuntimeError, "version"):
                    project.run("codex")
                run.assert_called_once()
            self.assertFalse(list(Path(root).glob("receipt-*")))
            (Path(root) / "project").mkdir()
            with self.assertRaisesRegex(RuntimeError, "exit 23"):
                project.invoke(["/bin/sh", "-c", r"printf '\377'; exit 23"], {}, "client")


class AgentTurns(unittest.TestCase):
    def test_idle_turns_wait_without_sending_input_or_answering_an_unexpected_request(self):
        data = Mock()
        data.rpc.return_value = [{"name": "fixture", "attached": True, "pane_count": 4}]
        channels = {i: Mock() for i in range(4)}
        for channel in channels.values():
            channel.permission.return_value = {"request": None}
        with patch.object(clients.ssh, "time") as clock:
            clock.monotonic.side_effect = [0, 0, 5, 5]
            self.assertEqual(clients.ssh.wait_between_turns(data, "fixture", channels, 8), 4)
            clock.sleep.assert_called_once_with(3)
        data.rpc.assert_called_once_with("list")
        for channel in channels.values():
            channel.permission.assert_called_once_with("next")
        channels[1].permission.return_value = {"request": {"unexpected": True}}
        with patch.object(clients.ssh, "time") as clock:
            clock.monotonic.return_value = 0
            with self.assertRaisesRegex(RuntimeError, "Unexpected permission request"):
                clients.ssh.wait_between_turns(data, "fixture", channels, 8)
        for channel in channels.values():
            self.assertEqual([call.args for call in channel.permission.call_args_list], [("next",), ("next",)])

    def test_a_failed_cli_records_its_exit_without_printing_the_mac_success_marker(self):
        with tempfile.TemporaryDirectory(prefix="agent fixture ") as directory:
            work = Path(directory)
            (work / "run").write_text(clients.runner_text(work, "sh -c 'exit 2'"))
            result = subprocess.run(["sh", "-c", "sh run && printf done"], cwd=work, capture_output=True)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(result.stdout, b"")
            self.assertEqual((work / "exit").read_bytes(), b"2\n")

    def test_claude_requires_a_complete_turn_and_an_exact_denial(self):
        def turn(command=None, error=False):
            denied = [] if command is None else [{"tool_name": "Bash", "tool_input": {"command": command}}]
            return json.dumps({"result": "Fixture complete.", "is_error": error, "permission_denials": denied})
        check = clients.completed_turn
        self.assertTrue(check("claude-code", turn(), "allow"))
        self.assertFalse(check("claude-code", turn(error=True), "allow"))
        for decision in ["deny", None]:
            self.assertTrue(check("claude-code", turn(clients.COMMAND), decision))
            self.assertFalse(check("claude-code", turn("other"), decision))
            self.assertFalse(check("claude-code", turn(), decision))

    def test_codex_distinguishes_denial_from_noninteractive_fallback(self):
        def turn(*executions, complete=True):
            items = [dict(type="command_execution", status=s, exit_code=c) for s, c in executions]
            items.append(dict(type="agent_message", text="Fixture complete."))
            events = [dict(type="item.completed", item=item) for item in items]
            if complete:
                events.append(dict(type="turn.completed"))
            return b"\n".join(json.dumps(e).encode() for e in events)
        success = ("completed", 0)
        samples = {"allow": turn(success), "deny": turn(), None: turn(("failed", None))}
        for decision, output in samples.items():
            for choice in samples:
                self.assertEqual(clients.completed_turn("codex", output, choice), choice == decision)
            self.assertFalse(clients.completed_turn("codex", turn(success, success), decision))
            self.assertFalse(clients.completed_turn("codex", turn(success, complete=False), decision))


if __name__ == "__main__":
    unittest.main()
