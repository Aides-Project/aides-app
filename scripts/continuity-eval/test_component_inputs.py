import json
import os
from pathlib import Path
import tempfile
import unittest

from component_inputs import MAX_BYTES, load_cases


class TestSyntheticCases(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name).resolve()
        self.folder = self.repo / "Tests" / "synthetic"
        self.folder.mkdir(parents=True)
        self.row = dict(id="x1", question="  在这两个清单里查一下 Kite。\n", skill="tasks")
        self.step = dict(table="tasks", input=dict(limit=2, offset=0, filter={"title": "Kite"}))

    def read(self, obj, cpu=False):
        (self.folder / "case.json").write_text(json.dumps(obj))
        return load_cases(self.folder, "case.json", self.repo, cpu)

    def test_text_and_choice(self):
        self.assertEqual(self.read(self.row), [self.row])
        cpu = dict(self.row, proposals=[self.step], correction="Only the note.", missing="tasks")
        self.assertEqual(self.read([cpu], True), [cpu])
        self.assertEqual(self.read(dict(self.row, skill=None))[0]["skill"], None)
        with self.assertRaises(ValueError):
            self.read(cpu)

    def test_connector_selection_and_one_column(self):
        for tables in ([], ["notes"], ["tasks", "notes"]):
            row = dict(self.row, tables=tables)
            self.assertEqual(self.read(row), [row])
            trial = dict(row, proposals=[dict(self.step, column="priority")])
            self.assertEqual(self.read(trial, True), [trial])
        for tables in ("tasks", None, [None], ["tasks", "tasks"], ["calendar"], [[]]):
            with self.assertRaises(ValueError):
                self.read(dict(self.row, tables=tables))
        for column in (None, "", "*", "id", "source", "version", ["title", "body"], {"name": "body"}):
            trial = dict(self.row, proposals=[dict(self.step, column=column)])
            with self.assertRaises(ValueError):
                self.read(trial, True)

    def test_data_only(self):
        for args in ({"code": "return"}, {"skill": ["tasks", "noteguide"]}, {"missing": "files"},
                     {"id": "../file"}, {"question": " "}, {"correctionAt": "receipt"},
                     {"question": "a" * 2049}, {"endpoint": "https://example.invalid"}):
            with self.assertRaises(ValueError):
                self.read(dict(self.row, **args))
        for bad in (dict(op="read_operation"), dict(handle="abc"), dict(filter={"file": "a"}),
                    dict(where=[dict(field="id", op="run", value="x")]), dict(limit=True),
                    dict(limit=501), dict(offset=-1), dict(sort="script"), dict(ids=[{}])):
            with self.assertRaises(ValueError):
                self.read(dict(self.row, proposals=[dict(self.step, input=bad)]), True)
        for bad in (dict(self.step, table="calendar"), dict(self.step, script="run")):
            with self.assertRaises(ValueError):
                self.read(dict(self.row, proposals=[bad]), True)

    def test_limits(self):
        item = dict(self.row, proposals=[])
        for bad in ([], [item, item], [dict(item, id=str(i)) for i in range(17)],
                    dict(item, proposals=[self.step] * 7)):
            with self.assertRaises(ValueError):
                self.read(bad, True)
        with self.assertRaises(ValueError):
            self.read([self.row])

    def test_no_includes_or_redirects(self):
        leaf = self.folder / "case.json"
        for invalid in ('{"id":"a","id":"b","question":"hello"}', ' ' * (MAX_BYTES + 1)):
            leaf.write_text(invalid)
            with self.assertRaises(ValueError):
                load_cases(self.folder, leaf.name, self.repo, False)
        leaf.write_text(json.dumps(self.row))
        (self.folder / "link.json").symlink_to(leaf)
        os.link(leaf, self.folder / "alias.json")
        for name in ("../case.json", "link.json", "alias.json", str(leaf)):
            with self.assertRaises((OSError, ValueError)):
                load_cases(self.folder, name, self.repo, False)


if __name__ == "__main__":
    unittest.main()
