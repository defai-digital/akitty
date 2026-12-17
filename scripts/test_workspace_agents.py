"""Offline checks for the CLI outcome assertions. No client binaries or Docker required."""
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location("clients", Path(__file__).with_name("qualify-workspace-agents.py"))
clients = importlib.util.module_from_spec(spec)
spec.loader.exec_module(clients)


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
