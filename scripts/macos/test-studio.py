"""Offline regression tests for CI selection and artifact import."""

import hashlib
import io
import json
import os
import runpy
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
route = runpy.run_path(str(HERE / "ci-route.py"))
studio = runpy.run_path(str(HERE / "studio-import.py"))
SHA = "a" * 40
DMG = "Aides-1.2.3-arm64-development.dmg"


def archive(*names):
    stream = io.BytesIO()
    with zipfile.ZipFile(stream, "w") as z:
        for name in names:
            z.writestr(name, b"fixture")
    data = stream.getvalue()
    return stream, dict(
        repo=1508563863,
        source=SHA,
        request="42",
        url="https://example.blob.core.windows.net/a?sp=r",
        digest="sha256:" + hashlib.sha256(data).hexdigest(),
        size=len(data),
    )


class Routing(unittest.TestCase):
    def test_only_notes_skip_build(self):
        with patch("subprocess.run") as call:
            diff = call.return_value
            diff.returncode = 0
            diff.stdout = b"M\0distribution/notes.json\0"
            self.assertTrue(route["notes_only"](SHA, "HEAD"))
            self.assertFalse(route["notes_only"]("0" * 40, "HEAD"))
            diff.returncode = 1
            self.assertFalse(route["notes_only"](SHA, "HEAD"))
            diff.returncode = 0
            history = diff.stdout
            preview = b"distribution/upcoming/0.8.1.json\0"
            diff.stdout = history + b"M\0" + preview
            self.assertFalse(route["notes_only"](SHA, "HEAD"))
            diff.stdout = history + b"D\0" + preview
            self.assertTrue(route["notes_only"](SHA, "HEAD"))
            diff.stdout += b"M\0Package.swift\0"
            self.assertFalse(route["notes_only"](SHA, "HEAD"))

    def test_ineligible_runs_always_hosted(self):
        base = dict(
            GITHUB_EVENT_NAME="push",
            GITHUB_REPOSITORY_ID="1467282281",
            GITHUB_ACTOR_ID="136544101",
            GITHUB_RUN_ATTEMPT="1",
            GITHUB_REF="refs/heads/main",
            STUDIO_ENABLED="true",
        )
        for key, value in dict(
            GITHUB_EVENT_NAME="pull_request",
            GITHUB_REPOSITORY_ID="1",
            GITHUB_ACTOR_ID="1",
            GITHUB_RUN_ATTEMPT="2",
            STUDIO_ENABLED="false",
            GITHUB_REF="refs/heads/dev",
        ).items():
            with tempfile.TemporaryDirectory() as tmp:
                out = Path(tmp) / "output"
                env = {**base, key: value, "GITHUB_OUTPUT": str(out), "PATH": os.defpath}
                subprocess.run(["bash", str(HERE / "studio-route.sh")], env=env, check=True, timeout=4)
                self.assertEqual(out.read_text(), "target=hosted\n")

    def test_only_fresh_owner_status_can_approve_or_fail_a_request(self):
        with tempfile.TemporaryDirectory() as tmp:
            cli = Path(tmp) / "gh"
            cli.write_text('#!/bin/bash\nprintf "%s\\n" "$STATUSES"\n')
            cli.chmod(0o700)
            for state in ["failure", "error", "success"]:
                out = Path(tmp) / state
                records = [
                    dict(creator=dict(id=1), context="aides/studio-42", state="success"),
                    dict(creator=dict(id=136544101), context="aides/studio-41", state="failure"),
                    dict(creator=dict(id=136544101), context="aides/studio-42", state=state),
                    dict(creator=dict(id=136544101), context="aides/studio-42", state="pending"),
                ]
                env = dict(
                    GITHUB_EVENT_NAME="push",
                    GITHUB_REPOSITORY_ID="1467282281",
                    GITHUB_ACTOR_ID="136544101",
                    GITHUB_RUN_ATTEMPT="1",
                    GITHUB_REF="refs/heads/main",
                    STUDIO_ENABLED="true",
                    GITHUB_RUN_ID="42",
                    GITHUB_SHA=SHA,
                    GITHUB_REPOSITORY="Aides-Project/aides-app",
                    GITHUB_OUTPUT=str(out),
                    PATH=tmp + os.pathsep + os.defpath,
                    STATUSES=json.dumps(records),
                )
                result = subprocess.run(
                    ["bash", str(HERE / "studio-route.sh")],
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=4,
                )
                if state == "success":
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(out.read_text(), "target=studio\n")
                else:
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("Studio failed", result.stderr)
                    self.assertFalse(out.exists())

    def test_ticket_binding(self):
        _, ticket = archive(DMG)
        studio["validate"](ticket, SHA, "42")
        for key, value in dict(
            request="43",
            source="b" * 40,
            repo=1,
            digest="bad",
            size=0,
            url="https://example.blob.core.windows.net/a?sp=rw",
        ).items():
            with self.assertRaises(ValueError):
                studio["validate"]({**ticket, key: value}, SHA, "42")
        with self.assertRaises(ValueError):
            studio["validate"]({**ticket, "url": "https://example.org/a?sp=r"}, SHA, "42")

    def test_digest_and_archive_structure(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out"
            for names in [(DMG, "extra"), ("../" + DMG,), ("Aides-1.2.3-arm64.dmg",)]:
                with self.assertRaises(ValueError):
                    studio["unpack"](*archive(*names), out)
            stream, ticket = archive(DMG)
            with self.assertRaises(ValueError):
                studio["unpack"](stream, {**ticket, "digest": "sha256:" + "b" * 64}, out)
            studio["unpack"](stream, ticket, out)
            self.assertEqual((out / DMG).read_bytes(), b"fixture")


if __name__ == "__main__":
    unittest.main()
