"""Offline data-only relay checks."""
import json
import os
from pathlib import Path
import tempfile
import unittest

from flagship_single import load_one, present


class OneTestCase(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir="/private/tmp", prefix="aides-flagship-test-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.file = self.root / "case.json"
        self.case = {"id": "control", "question": "只列前两条。", "skill": "none", "tables": []}

    def write(self, **options):
        self.file.write_text(json.dumps({**self.case, **options}), encoding="utf-8")
        self.file.chmod(0o600)
        return load_one(self.root, self.file.name)

    def test_explicit_choices(self):
        for name in ("tasks", "notes", "none"):
            for tables in ([], ["tasks"], ["notes"], ["tasks", "notes"]):
                result = self.write(skill=name, tables=tables)
                self.assertEqual(result, {**self.case, "skill": name, "tables": tables})

    def test_bad_scope_or_hidden_controls(self):
        for fields in ({"skill": "auto"}, {"tables": ["notes", "notes"]}, {"tables": ["other"]},
                       {"tables": "notes"}, {"path": "target"}, {"proposals": []},
                       {"id": " "}, {"question": " "}, {"question": "文" * 683}, {"question": "\0"},
                       {"skill": None}, {"approve": True}, {"role": "system"}, {"script": ""}):
            with self.assertRaises(SystemExit):
                self.write(**fields)

    def test_single_file_no_duplicate_keys(self):
        self.write()
        for raw in (b'[]', b'{"tables":[],"tables":["notes"],"skill":"none","question":"a","id":"b"}',
                    b'\x80', b'{' + b' ' * 17000):
            self.file.write_bytes(raw)
            with self.assertRaises(SystemExit):
                load_one(self.root, self.file.name)

    def test_only_one_typed_follow_up(self):
        for mode in ("steer", "queue"):
            update = {"mode": mode, "text": "改为只看第一条。"}
            self.assertEqual(self.write(correction=update)["correction"], update)
        for value in ([], None, [update], {"mode": "steer"}, dict(update, mode="retry"),
                      dict(update, text=" "), dict(update, text="a"*1025), dict(update, auto=True)):
            with self.assertRaises(SystemExit):
                self.write(correction=value)

    def test_no_redirects(self):
        self.write()
        self.file.chmod(0o644)
        with self.assertRaises(SystemExit):
            load_one(self.root, "case.json")
        self.file.chmod(0o600)
        for bad in ["../case.json", "/private/tmp/a.json", "a/a.json"]:
            with self.assertRaises(SystemExit):
                load_one(self.root, bad)
        (self.root / "link.json").symlink_to(self.file)
        with self.assertRaises(SystemExit):
            load_one(self.root, "link.json")
        os.link(self.file, self.root / "copy.json")
        with self.assertRaises(SystemExit):
            load_one(self.root, self.file.name)

    def test_no_assumed_target_or_grading(self):
        report = {"package": "tasks", "question": "old", "result": {
            "steps": [{"guidance": True, "guides": ["notes"]}],
            "wrongPageMarker": False, "pairedMarkers": {}, "otherTableMarker": True}}
        result = present(report, self.case)
        self.assertEqual(result["result"], {"steps": [{"guides": ["notes"]}], "pairedMarkers": {}})
        self.assertNotIn("question", result)
        self.assertNotIn("package", result)


if __name__ == "__main__":
    unittest.main()
