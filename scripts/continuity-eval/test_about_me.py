"""File boundary tests for the offline synthetic evaluator. No model or corpus."""
import importlib.util
import os
from pathlib import Path
import stat
import sys
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("about_me", Path(__file__).with_name("about-me.py"))
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)


class PrivateAnswerTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.source = self.root / "synthetic"
        self.source.write_bytes(b"fixture")
        self.dest = self.root / "new"

    def test_exclusive_even_with_permissive_umask(self):
        old = os.umask(0)
        try:
            probe.write_private(self.source, self.dest)
        finally:
            os.umask(old)
        self.assertEqual(stat.S_IMODE(self.dest.stat().st_mode), 0o600)
        with self.assertRaises(FileExistsError):
            probe.write_private(self.source, self.dest)
        link = self.root / "link"
        link.symlink_to(self.root / "missing")
        with self.assertRaises(OSError):
            probe.write_private(self.source, link)
        self.assertFalse((self.root / "missing").exists())

    def test_explicit_opt_in_and_separate_files(self):
        for enabled in (False, True):
            receipt = self.root / str(enabled)
            args = ["about-me.py", "--cases", str(self.source), "--out", str(receipt)]
            for flag in ("--repo", "--lock", "--mlx-dir", "--mlx-metal"):
                args.extend([flag, str(self.root)])
            if enabled:
                args.extend(["--finals", str(self.dest)])

            def run(_, repo, work, name, src, options):
                self.assertIn("let export = " + str(enabled).lower(), src)
                (work / "receipts.jsonl").write_bytes(b"counts")
                if enabled:
                    (work / "finals.jsonl").write_bytes(b"synthetic")

            old = os.umask(0o077)
            try:
                with patch.object(sys, "argv", args), patch.object(probe, "run_probe", run), \
                     patch.object(probe, "isolated_repo", return_value=(self.root, None)), \
                     patch.object(probe, "mlx_options", return_value={}):
                    probe.main()
            finally:
                os.umask(old)
            self.assertEqual(receipt.read_bytes(), b"counts")
            self.assertEqual(self.dest.exists(), enabled)
            if enabled:
                self.assertEqual(self.dest.read_bytes(), b"synthetic")
                self.assertEqual(stat.S_IMODE(self.dest.stat().st_mode), 0o600)


if __name__ == "__main__":
    unittest.main()
