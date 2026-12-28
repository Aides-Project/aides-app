"""CPU-only driver checks. No real Swift or MLX process."""
import os
from pathlib import Path
import runpy
import sys
import tempfile
import unittest
from unittest.mock import patch

import compiled_probe
import run


class SplitProbeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        self.repo = root / "package"
        self.tests = self.repo / "Tests/AidesServerTests"
        self.binary = self.repo / ".build/debug/AidesServerTests.xctest/Contents/MacOS/AidesServerTests"
        for directory in (self.tests, self.repo / "Sources/AidesServer", self.repo / "Vendor", self.binary.parent):
            directory.mkdir(parents=True)
        for name in ("Package.swift", "Package.resolved"):
            (self.repo / name).write_text("placeholder")
        self.receipt = root / "test.receipt"
        self.lock = root / "lock"
        self.lock.touch()
        self.out = root / "result"
        self.argv = ["run.py", "export", "--repo", str(self.repo), "--archive-revision", "1" * 40,
                     "--lock", str(self.lock), "--cases", str(root / "cases"), "--out", str(self.out)]
        run.save(root / "cases", [dict(id="demo", turns=[], ask="synthetic-only")])
        self.commands = []
        self.nonces = set()
        self.replace = False

    def command(self, argv, *, cwd, check, env):
        self.assertTrue(check)
        self.assertEqual(cwd, self.repo)
        with self.assertRaises(SystemExit), compiled_probe.exclusive(self.tests):
            self.fail("Concurrent probe admitted")
        body = (self.tests / "OfflineContinuityExport.swift").read_text()
        self.assertNotIn("synthetic-only", body)
        if argv[1:3] == ["swift", "build"]:
            self.assertNotIn("AIDES_PROBE_INPUT", env)
            self.binary.write_bytes(b"test")
            self.commands.append("build")
            return
        if argv[1] == "example":
            self.commands.append("exclusive")
            argv = argv[2:]
        self.assertEqual(argv[0], self.lock)
        directory = Path(env["AIDES_PROBE_INPUT"])
        nonce = env["AIDES_PROBE_NONCE"]
        self.assertNotIn(nonce, self.nonces)
        self.nonces.add(nonce)
        self.assertNotIn(str(directory), body)
        self.assertIn("struct " + argv[4], body)
        self.assertEqual((directory / ".probe-ticket").read_text(), argv[4] + ":" + nonce)
        if self.replace:
            self.binary.write_bytes(b"changed while waiting")
        with patch.object(sys, "argv", argv[3:]), patch.object(Path, "cwd", return_value=cwd), \
                patch.object(os, "execvp") as launch:
            runpy.run_path(str(argv[3]), run_name="__main__")
            launch.assert_called_once_with("swift", ["swift", "test", "--skip-build", "--disable-automatic-resolution",
                                                      "--no-parallel", "--filter", argv[4]])
        self.commands.append("run")
        run.save(directory / "samples.json", [{}, {}])

    def invoke(self, *options):
        with patch.object(sys, "argv", self.argv + list(map(str, options))), patch("subprocess.run", self.command):
            run.main()

    def test_prepare_reuse_and_split(self):
        self.invoke("--prepare-probe", self.receipt)
        self.assertFalse(self.out.exists())
        self.invoke("--use-probe", self.receipt)
        self.out.unlink()
        self.invoke("--compiled-probe", "--probe-executor", self.lock, "--probe-label", "example")
        self.assertEqual(self.commands, ["build", "run", "build", "exclusive", "run"])
        self.assertFalse(list(self.tests.iterdir()))

    def test_regular_trace_is_separate_and_jobs_are_explicit(self):
        def probe(args, repo, directory, name, src, mlx):
            self.assertIn("private struct TurnTrace:", src)
            self.assertNotIn("__TURN_TRACE__", src)
            self.assertNotIn("__COMPARE_REFIT__", src)
            self.assertIn("#if " + str(args.compare_refit).lower() + "\n        refit = try Self.compare", src)
            with patch("subprocess.run") as launch:
                run._run_probe(args, repo, directory, name, src, mlx)
            argv = launch.call_args.args[0]
            self.assertEqual(argv[argv.index("-j") + 1], "2")
            run.save(directory / "samples.json", [{"turns": [], "trims": []}])

        options = ["--turn-trace", "--capture-input", "--jobs", "2"]
        with patch.object(sys, "argv", self.argv + options), patch.object(run, "run_probe", probe):
            run.main()
        self.assertEqual(run.load(self.out), {"fittedHistory": False, "turnTrace": [{"turns": [], "trims": []}]})
        self.out.unlink()
        options[0] = "--compare-refit"
        with patch.object(sys, "argv", self.argv + options), patch.object(run, "run_probe", probe):
            run.main()
        self.assertFalse(list(self.tests.iterdir()))

    def test_stale_source_selector_and_binary(self):
        self.invoke("--prepare-probe", self.receipt)
        with self.assertRaises(SystemExit):
            self.invoke("--use-probe", self.receipt, "--initial-window", "4096")
        other = self.repo / "Sources/AidesServer/changed.swift"
        other.touch()
        with self.assertRaises(SystemExit):
            self.invoke("--use-probe", self.receipt)
        other.unlink()
        self.replace = True
        with self.assertRaises(SystemExit):
            self.invoke("--use-probe", self.receipt)
        self.assertEqual(self.commands, ["build"])
        self.assertFalse(list(self.tests.iterdir()))


if __name__ == "__main__":
    unittest.main()
