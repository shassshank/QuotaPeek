"""End-to-end tests for the statusline hooks: run the real scripts against a
temporary support dir with a bound socket and a snapshot file.

Run: python3 -m unittest discover -s Tests/hooks
"""
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "Scripts")


def run_hook(name, payload, support_dir):
    env = dict(os.environ, QUOTAPEEK_SUPPORT_DIR=support_dir)
    started = time.monotonic()
    out = subprocess.run([sys.executable, os.path.join(SCRIPTS, name)], input=json.dumps(payload),
                         capture_output=True, text=True, env=env, timeout=10)
    return out, time.monotonic() - started


class HookTests(unittest.TestCase):
    def setUp(self):
        # Short path: sun_path is limited to 104 bytes.
        self.dir = tempfile.mkdtemp(prefix="qp", dir="/tmp")
        self.sock_path = os.path.join(self.dir, "qp.sock")

    def tearDown(self):
        for name in os.listdir(self.dir):
            os.remove(os.path.join(self.dir, name))
        os.rmdir(self.dir)

    def bind(self):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        sock.bind(self.sock_path)
        sock.settimeout(2)
        self.addCleanup(sock.close)
        return sock

    def write_snapshot(self, pid):
        snapshot = {"v": 1, "pid": pid, "statusline_show_other_agents": True, "accounts": [
            {"provider": "claude", "label": "P", "state": "fresh", "data": {"used_percent_5h": 99}},
            {"provider": "codex", "label": "P", "state": "fresh",
             "data": {"used_percent_5h": 12, "resets_at_5h": time.time() + 3 * 3600 + 120}},
            {"provider": "antigravity", "label": "P", "state": "error", "data": {"used_percent_5h": 50}},
        ]}
        with open(os.path.join(self.dir, "snapshot.json"), "w") as f:
            json.dump(snapshot, f)

    def test_claude_hook_sends_reading_and_shows_other_agents(self):
        sock = self.bind()
        self.write_snapshot(os.getpid())
        payload = {"model": {"display_name": "Opus"},
                   "rate_limits": {"five_hour": {"used_percentage": 30, "resets_at": 1}}}
        out, _ = run_hook("claude-statusline-hook.py", payload, self.dir)
        self.assertEqual(out.returncode, 0, out.stderr)
        line = out.stdout.strip()
        self.assertTrue(line.startswith("Opus | 30% "), line)
        self.assertRegex(line, r"\| Codex 12% ▓░{9} 3h[12]m$")
        self.assertNotIn("Claude 99%", line)        # own provider excluded
        self.assertNotIn("Antigravity", line)       # error state skipped

        msg = json.loads(sock.recv(65536))
        self.assertEqual(msg["v"], 1)
        self.assertEqual(msg["provider"], "claude")
        self.assertEqual(msg["rate_limits"], payload["rate_limits"])
        self.assertIn("config_dir", msg)
        self.assertAlmostEqual(msg["observed_at_ms"] / 1000, time.time(), delta=10)

    def test_antigravity_hook_sends_quota(self):
        sock = self.bind()
        payload = {"model": "Gemini", "quota": {"Gemini 5h": {"remaining_fraction": 0.5, "reset_in_seconds": 60}}}
        out, _ = run_hook("antigravity-statusline-hook.py", payload, self.dir)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertTrue(out.stdout.startswith("Gemini | 50% "), out.stdout)
        msg = json.loads(sock.recv(65536))
        self.assertEqual((msg["provider"], msg["quota"]), ("antigravity", payload["quota"]))

    def test_app_not_running_is_silent_and_fast(self):
        payload = {"model": {"display_name": "Opus"},
                   "rate_limits": {"five_hour": {"used_percentage": 30, "resets_at": 1}}}
        out, elapsed = run_hook("claude-statusline-hook.py", payload, self.dir)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertEqual(out.stderr, "")
        self.assertTrue(out.stdout.startswith("Opus | 30%"))
        self.assertFalse(os.path.exists(os.path.join(self.dir, "hook-errors.log")))
        self.assertLess(elapsed, 1.0)

    def test_snapshot_from_dead_app_is_ignored(self):
        dead = subprocess.Popen(["/usr/bin/true"])
        dead.wait()
        self.write_snapshot(dead.pid)
        out, _ = run_hook("claude-statusline-hook.py", {"model": {"display_name": "Opus"}}, self.dir)
        self.assertEqual(out.stdout.strip(), "Opus")

    def test_garbage_stdin_still_prints_a_statusline(self):
        env = dict(os.environ, QUOTAPEEK_SUPPORT_DIR=self.dir)
        for name, fallback in (("claude-statusline-hook.py", "Claude Code"), ("antigravity-statusline-hook.py", "Antigravity")):
            out = subprocess.run([sys.executable, os.path.join(SCRIPTS, name)], input="not json",
                                 capture_output=True, text=True, env=env, timeout=10)
            self.assertEqual((out.returncode, out.stdout.strip()), (0, fallback))

    def test_antigravity_stop_hook_pings_the_app(self):
        sock = self.bind()
        stop_input = {"hookEventName": "Stop", "terminationReason": "NO_TOOL_CALL", "conversationId": "c"}
        env = dict(os.environ, QUOTAPEEK_SUPPORT_DIR=self.dir)
        env.pop("QUOTAPEEK_AGY_PROBE", None)
        out = subprocess.run([sys.executable, os.path.join(SCRIPTS, "antigravity-stop-hook.py")],
                             input=json.dumps(stop_input), capture_output=True, text=True, env=env, timeout=10)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertEqual(json.loads(out.stdout), {})  # agy lets the turn end
        msg = json.loads(sock.recv(65536))
        self.assertEqual((msg["v"], msg["provider"], msg["event"]), (1, "antigravity", "turn_end"))

    def test_antigravity_stop_hook_is_quiet_during_quotapeeks_own_probe(self):
        sock = self.bind()
        sock.settimeout(0.3)
        env = dict(os.environ, QUOTAPEEK_SUPPORT_DIR=self.dir, QUOTAPEEK_AGY_PROBE="1")
        out = subprocess.run([sys.executable, os.path.join(SCRIPTS, "antigravity-stop-hook.py")],
                             input="{}", capture_output=True, text=True, env=env, timeout=10)
        self.assertEqual((out.returncode, out.stdout.strip()), (0, "{}"))
        with self.assertRaises(socket.timeout):
            sock.recv(65536)


class AgyHooksConfigTests(unittest.TestCase):
    """antigravity-hooks.py: adds/removes only QuotaPeek's entry in hooks.json."""

    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="qpcfg")
        self.path = os.path.join(self.dir, "config", "hooks.json")
        self.addCleanup(shutil.rmtree, self.dir, True)

    def run_tool(self, *args):
        env = dict(os.environ, QUOTAPEEK_AGY_HOOKS_PATH=self.path)
        out = subprocess.run([sys.executable, os.path.join(SCRIPTS, "antigravity-hooks.py"), *args],
                             capture_output=True, text=True, env=env, timeout=10)
        self.assertEqual(out.returncode, 0, out.stderr)
        return out

    def read(self):
        with open(self.path) as f:
            return json.load(f)

    def test_install_creates_file_and_remove_deletes_it(self):
        self.run_tool("install", "python3 stop.py")
        self.assertEqual(self.read(), {"quotapeek": {"Stop": [
            {"type": "command", "command": "python3 stop.py", "timeout": 5}]}})
        self.run_tool("install", "python3 stop.py")  # idempotent
        self.run_tool("remove")
        self.assertFalse(os.path.exists(self.path))

    def test_other_hooks_are_kept(self):
        os.makedirs(os.path.dirname(self.path))
        mine = {"lint": {"PostToolUse": [{"matcher": "*", "hooks": [{"command": "lint.sh"}]}]}}
        with open(self.path, "w") as f:
            json.dump(mine, f)
        self.run_tool("install", "python3 stop.py")
        self.assertEqual(set(self.read()), {"lint", "quotapeek"})
        self.run_tool("remove")
        self.assertEqual(self.read(), mine)

    def test_invalid_json_is_never_rewritten(self):
        os.makedirs(os.path.dirname(self.path))
        with open(self.path, "w") as f:
            f.write("{broken")
        out = self.run_tool("install", "python3 stop.py")
        self.assertIn("not valid JSON", out.stdout)
        with open(self.path) as f:
            self.assertEqual(f.read(), "{broken")


if __name__ == "__main__":
    unittest.main()
