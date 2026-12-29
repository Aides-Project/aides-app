"""No Swift, model, network or user workspace."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stdout
from hashlib import sha256
from importlib import util
from io import StringIO
import json
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
from unittest import TestCase, main, mock

spec = util.spec_from_file_location("home_research", Path(__file__).with_name("home-research.py"))
relay = util.module_from_spec(spec)
spec.loader.exec_module(relay)


class OfflineHomeResearch(TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(dir=relay.PRIVATE, prefix=relay.PREFIX)
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.body = self.root / "request.json"
        self.body.write_bytes(b'{"fixture":"test"}')
        self.body.chmod(0o600)
        self.output = self.root / "response.txt"

    def test_original_utf8_only_once(self):
        raw = "  甲方案 e\u0301\r\n第二行。🙂\n".encode()
        self.assertEqual(relay.answer(self.root, raw), sha256(raw).hexdigest())
        self.assertEqual(self.output.read_bytes(), raw)
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o600)
        with self.assertRaises(SystemExit):
            relay.answer(self.root, b"second")
        self.output.unlink()
        with self.assertRaises(FileExistsError):
            relay.answer(self.root, b"after consumption")

    def test_racing_writers_cannot_merge_or_overwrite(self):
        def try_write(raw):
            try:
                return relay.answer(self.root, raw)
            except (FileExistsError, SystemExit):
                return None
        choices = [letter * relay.LIMIT for letter in (b"a", b"b")]
        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(try_write, choices))
        self.assertIn(self.output.read_bytes(), choices)
        self.assertEqual(list(filter(None, results)), [sha256(self.output.read_bytes()).hexdigest()])

    def test_not_plain_utf8_or_too_large(self):
        for raw in (b"", b"\xc3", b"only\0prefix", " \u3000 \n".encode(), b"x" * (relay.LIMIT + 1)):
            with self.assertRaises(SystemExit):
                relay.answer(self.root, raw)
        self.assertFalse(self.output.exists())
        self.assertFalse((self.root / "submitting").exists())

    def test_private_nonredirected_session(self):
        self.root.chmod(0o755)
        with self.assertRaises(SystemExit):
            relay.answer(self.root, b"unsafe")
        self.root.chmod(0o700)
        self.body.chmod(0o644)
        with self.assertRaises(SystemExit):
            relay.answer(self.root, b"unsafe")
        self.body.chmod(0o600)
        real = self.root / "original"
        self.body.rename(real)
        self.body.symlink_to(real)
        with self.assertRaises(OSError):
            relay.answer(self.root, b"unsafe")
        self.body.unlink()
        os.link(real, self.body)
        with self.assertRaises(SystemExit):
            relay.answer(self.root, b"unsafe")
        self.assertFalse(self.output.exists())

    def test_closed_or_redirected_response(self):
        self.output.symlink_to(self.body)
        with self.assertRaises(SystemExit):
            relay.answer(self.root, b"redirect")
        self.assertEqual(self.body.read_bytes(), b'{"fixture":"test"}')
        self.output.unlink()
        (self.root / "cancel").touch()
        with self.assertRaises(SystemExit):
            relay.answer(self.root, b"late")
        self.assertFalse(self.output.exists())

    def test_verified_clone_and_fixed_command(self):
        bundle = self.root / "AidesServerTests.xctest"
        binary = bundle / "Contents/MacOS/AidesServerTests"
        binary.parent.mkdir(parents=True)
        binary.write_bytes(b"not a program")
        binary.chmod(0o700)
        expected = sha256(binary.read_bytes()).hexdigest()
        self.assertEqual(relay.verified_binary(bundle, expected), str(binary))
        cmd = relay.command(str(binary))
        self.assertEqual(cmd[:2], ["/Users/yijiang/Desktop/aides/with-aides-lock", "/usr/bin/sandbox-exec"])
        self.assertIn("(deny network*)", cmd[3])
        self.assertIn("HomeResearchReceiverTests/offlineResearchHandoff", cmd)
        with self.assertRaises(SystemExit):
            relay.verified_binary(bundle, "0" * 64)
        real = self.root / "original"
        binary.rename(real)
        binary.symlink_to(real)
        with self.assertRaises(SystemExit):
            relay.verified_binary(bundle, expected)

    def test_timeout_and_verified_result(self):
        child = mock.Mock(returncode=0)
        child.poll.return_value = None
        with mock.patch.object(relay.time, "monotonic", side_effect=[0, 999]), self.assertRaises(SystemExit):
            relay.wait_for_step(child, self.root, 10)
        summary = self.root / "summary.json"
        receipt = {"requestSHA256": sha256(self.body.read_bytes()).hexdigest(), "calls": 1,
                   "status": "completed", "reopenedSameTask": True}
        for calls in (1, 2):
            summary.write_text(json.dumps(dict(receipt, calls=calls)))
            summary.chmod(0o600)
            child.poll.side_effect = [None, 0]
            with redirect_stdout(StringIO()), mock.patch.object(relay.time, "sleep"):
                if calls == 1:
                    self.assertEqual(relay.wait_for_step(child, self.root, 10), receipt)
                else:
                    with self.assertRaises(SystemExit):
                        relay.wait_for_step(child, self.root, 10)

    def test_comparison_child_environment_drops_credentials_and_workspace(self):
        args = SimpleNamespace(bundle=None, sha256="f" * 64, timeout=10, comparison=True)
        with mock.patch.dict(os.environ, {"AIDES_DATA_DIR": "old", "API_KEY": "never inherit"}), \
             mock.patch.object(relay, "verified_binary", return_value="dummy"), \
             mock.patch.object(relay.subprocess, "Popen") as launch, \
             mock.patch.object(relay, "wait_for_step", return_value={"sources": 2}), redirect_stdout(StringIO()):
            launch.return_value.poll.return_value = 0
            relay.run(args)
            env = launch.call_args.kwargs["env"]
        self.assertEqual(env["AIDES_RESEARCH_CASE"], "comparison")
        self.assertEqual(env["AIDES_ENABLE_MLX"], "0")
        self.assertNotIn("AIDES_DATA_DIR", env)
        self.assertNotIn("API_KEY", env)
        self.assertEqual(Path(env["HOME"]).parent, Path(env["TMPDIR"]))
        self.assertFalse(Path(env["TMPDIR"]).exists())


if __name__ == "__main__":
    main()
