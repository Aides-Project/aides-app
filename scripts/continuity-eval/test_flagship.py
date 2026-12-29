"""No Swift, account, model or workspace access."""
from io import BytesIO
from pathlib import Path
from types import SimpleNamespace
from unittest import TestCase, main, mock
import os
import tempfile
import uuid

import flagship


class PrivateExchange(TestCase):
    def setUp(self):
        session = tempfile.TemporaryDirectory(dir="/private/tmp", prefix="aides-flagship-session-")
        self.addCleanup(session.cleanup)
        self.step = Path(session.name) / ("step-1-lookup-" + str(uuid.uuid4()).upper())
        self.step.mkdir(mode=0o700)
        self.request = self.step / "request.json"
        self.request.write_bytes(b"{}")
        self.request.chmod(0o600)

    def send(self, data):
        with mock.patch("sys.stdin", SimpleNamespace(buffer=BytesIO(data))):
            flagship.answer(self.step)

    def test_exact_bytes_and_single_writer(self):
        raw = ' { "requests": [{"op":"read_operation", "handle":"case-Sensitive","input":{}}]} \n'.encode()
        self.send(raw)
        with self.assertRaises(FileExistsError):
            self.send(b"second")
        reply = self.step / "response.txt"
        self.assertEqual(reply.read_bytes(), raw)
        self.assertEqual(reply.stat().st_mode & 0o777, 0o600)

    def test_invalid_transport(self):
        for data in [b"", b"\xff", b" \t\n", b"x" * 16385]:
            with self.assertRaises(SystemExit):
                self.send(data)
        self.assertFalse((self.step / "response.txt").exists())

    def test_private_files_and_directory(self):
        self.request.chmod(0o644)
        with self.assertRaises(SystemExit):
            self.send(b"first")
        self.request.chmod(0o600)
        self.step.chmod(0o755)
        with self.assertRaises(SystemExit):
            self.send(b"second")

    def test_redirected_input(self):
        other = self.step / "other"
        self.request.rename(other)
        self.request.symlink_to(other)
        with self.assertRaises(SystemExit):
            self.send(b"first")
        self.request.unlink()
        os.link(other, self.request)
        with self.assertRaises(SystemExit):
            self.send(b"second")

    def test_stale_step_has_no_recovery(self):
        self.request.unlink()
        self.step.rmdir()
        with self.assertRaises(FileNotFoundError):
            self.send(b"first")
        self.assertFalse(self.step.exists())


if __name__ == "__main__":
    main()
