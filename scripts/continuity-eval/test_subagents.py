"""Offline relay tests. No Swift, model, component mirror or live host."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stdout
from hashlib import sha256
from io import StringIO
import json
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
from unittest import TestCase, main, mock
from uuid import uuid4

import subagents as relay


def write(path, data):
    path.write_bytes(data)
    path.chmod(0o600)


class SubagentRelay(TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=relay.home.PRIVATE, prefix=relay.PREFIX)
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.steps = [self.step(n) for n in (1, 2)]

    def step(self, n):
        path = self.root / f"step-{n}-{str(uuid4()).upper()}"
        path.mkdir(mode=0o700)
        write(path / "progress.json", b'{"events":[]}')
        write(path / "request.json", json.dumps(dict(input=[n])).encode())
        return path

    def test_reverse_order_exact_utf8_and_fail(self):
        first, second = self.steps
        raw = "  乙 e\u0301\r\n🙂\n".encode()
        self.assertEqual(relay.submit(second, raw), sha256(raw).hexdigest())
        self.assertEqual((second / "response.txt").read_bytes(), raw)
        self.assertEqual((second / "response.txt").stat().st_mode & 0o777, 0o600)
        self.assertFalse((first / "response.txt").exists())
        relay.submit(first)
        self.assertEqual((first / "failure.txt").read_bytes(), b"fail")
        with self.assertRaises(SystemExit):
            relay.submit(second)
        with self.assertRaises(SystemExit):
            relay.submit(first, raw)

    def test_racing_failure_and_answer_elect_one_writer(self):
        step = self.steps[0]
        def attempt(data):
            try:
                relay.submit(step, data)
                return True
            except (FileExistsError, SystemExit):
                return False
        with ThreadPoolExecutor(max_workers=3) as pool:
            winners = list(pool.map(attempt, (None, b"x" * relay.LIMIT, b"other")))
        self.assertEqual(sum(winners), 1)
        path = step / ("failure.txt" if winners[0] else "response.txt")
        self.assertEqual(path.read_bytes(), (b"fail", b"x" * relay.LIMIT, b"other")[winners.index(True)])
        path.unlink()
        with self.assertRaises(FileExistsError):
            relay.submit(step, b"replacement")

    def test_invalid_text_and_late_answers(self):
        first, second = self.steps
        for bad in (b"", b"\xc3", b"a\0b", b"x" * (relay.LIMIT + 1), " \u3000\n".encode()):
            with self.assertRaises(SystemExit):
                relay.submit(first, bad)
        write(first / "finished.txt", b"cancelled")
        with self.assertRaises(SystemExit):
            relay.submit(first)
        write(self.root / "cancel", b"")
        with self.assertRaises(SystemExit):
            relay.submit(second, b"late")
        self.assertTrue(all(not (path / "submitting").exists() for path in self.steps))

    def test_nonprivate_or_redirected_paths(self):
        step, other = self.steps
        for path in (self.root, step, step / "request.json"):
            old = path.stat().st_mode & 0o777
            path.chmod(old | 0o044)
            with self.assertRaises(SystemExit):
                relay.submit(step)
            path.chmod(old)
        request = step / "request.json"
        request.unlink()
        request.symlink_to(other / "request.json")
        with self.assertRaises(OSError):
            relay.submit(step)
        request.unlink()
        os.link(other / "request.json", request)
        with self.assertRaises(SystemExit):
            relay.submit(step)
        moved = self.root / "original"
        step.rename(moved)
        step.symlink_to(other)
        with self.assertRaises(OSError):
            relay.submit(step)
        self.assertFalse((other / "failure.txt").exists())

    def report(self):
        frames = []
        for index, step in enumerate(self.steps):
            raw = (step / "request.json").read_bytes()
            frame = dict(name=step.name, requestSHA256=sha256(raw).hexdigest(), status="ok" if index else "cancelled")
            if index:
                frame["responseSHA256"] = relay.submit(step, b"two")
            write(step / "finished.txt", b"ok" if index else b"cancelled")
            frames.append(frame)
        summary = dict(status="failed", frames=frames[::-1])
        write(self.root / "summary.json", json.dumps(summary).encode())
        return summary

    def test_announces_both_before_exit_and_verifies_out_of_order(self):
        child = mock.Mock(returncode=0)
        child.poll.side_effect = [None, None, 0]
        output = StringIO()
        expected = []
        def on_poll(_):
            if not expected:
                self.assertEqual(output.getvalue().count("STEP "), 2)
                self.assertEqual(output.getvalue().count("BODY "), 2)
                expected.append(self.report())
        with redirect_stdout(output), mock.patch.object(relay.time, "sleep", side_effect=on_poll):
            result = relay.monitor(child, self.root, 10, True)
        self.assertEqual(result, expected[0])
        for step in self.steps:
            self.assertEqual(output.getvalue().count("STEP " + str(step)), 1)
            self.assertIn("BODY " + (step / "request.json").read_text(), output.getvalue())

    def test_reject_changed_digests_or_duplicate_frame(self):
        report = self.report()
        child = mock.Mock(returncode=0)
        child.poll.return_value = 0
        first, second = report["frames"]
        for frames in ([first], [first, first], [dict(first, requestSHA256="bad"), second],
                       [dict(first, responseSHA256="bad"), second], [dict(first, responseSHA256=None), second],
                       [dict(first, status="cancelled"), second]):
            write(self.root / "summary.json", json.dumps(dict(report, frames=frames)).encode())
            output = StringIO()
            with redirect_stdout(output), self.assertRaises(SystemExit):
                relay.monitor(child, self.root, 1, False)
            self.assertNotIn("BODY ", output.getvalue())

    def test_timeout_before_first_request(self):
        child = mock.Mock()
        child.poll.return_value = None
        for step in self.steps:
            (step / "request.json").unlink()
        with mock.patch.object(relay.time, "monotonic", side_effect=[0, 100]), self.assertRaises(SystemExit):
            relay.monitor(child, self.root, 10, False)

    def test_runner_isolated_offline_and_stalled_session_cancelled(self):
        args = SimpleNamespace(bundle=None, sha256="f" * 64, timeout=10, question="Check both.", solo=True,
                               grants="notes", repos=self.root, show_bodies=False)
        def stalled(child, root, timeout, show):
            self.assertEqual((root / "question.txt").read_bytes(), b"Check both.")
            child.wait.side_effect = lambda timeout: self.assertTrue((root / "cancel").exists())
            raise SystemExit("timeout")
        with mock.patch.dict(os.environ, {"AIDES_DATA_DIR": "old", "API_KEY": "never inherit"}), \
             mock.patch.object(relay.home, "verified_binary", return_value="dummy"), \
             mock.patch.object(relay.shutil, "which", return_value="/fixture/node"), \
             mock.patch.object(relay.subprocess, "run") as mirror, \
             mock.patch.object(relay.subprocess, "Popen") as launch, \
             mock.patch.object(relay, "monitor", side_effect=stalled), self.assertRaises(SystemExit):
            launch.return_value.poll.return_value = None
            relay.run(args)
        launch.return_value.wait.assert_called_once()
        self.assertEqual(mirror.call_args.args[0][:3], relay.SANDBOX)
        cmd = launch.call_args.args[0]
        self.assertEqual(cmd[:4], ["/Users/yijiang/Desktop/aides/with-aides-lock", *relay.SANDBOX])
        self.assertIn("(deny network*)", cmd[3])
        self.assertIn("SubagentExchange/handoff", cmd)
        env = launch.call_args.kwargs["env"]
        self.assertEqual(env["AIDES_SUBAGENT_SOLO"], "1")
        self.assertEqual(env["AIDES_SUBAGENT_GRANTS"], "notes")
        self.assertEqual(env["AIDES_ENABLE_MLX"], "0")
        self.assertNotIn("AIDES_DATA_DIR", env)
        self.assertNotIn("API_KEY", env)
        self.assertEqual(env["TMPDIR"], env["AIDES_SUBAGENT_ROOT"] + "/")
        self.assertEqual(env["AIDES_REAL_COMPONENTS"], env["TMPDIR"] + "mirror")
        self.assertEqual(Path(env["HOME"]).parent, Path(env["TMPDIR"]))
        self.assertFalse(Path(env["TMPDIR"]).exists())


if __name__ == "__main__":
    main()
