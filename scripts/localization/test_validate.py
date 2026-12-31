"""Run with python3 -I scripts/localization/test_validate.py from the package root."""
import contextlib
import copy
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.dont_write_bytecode = True
import validate as catalog


class CatalogTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.ref = {
            "name": "English",
            "messages": {
                "one": "Add",
                "two": "Add",
                "item": "From [[1]] to [[2]]",
                "pair": {"one": "[[[2]]] [[1]] note", "other": "[[[2]]] [[1]] notes"},
            },
            "errors": {"Missing [[1]].": "Missing [[1]]."},
        }
        self.en = self.root / "Language.en.json"
        self.locale = self.root / "Language.pt-BR.json"
        self.en.write_text(json.dumps(self.ref))

    def test_partial_and_complete_locales(self):
        local = copy.deepcopy(self.ref)
        local["name"] = "Português do Brasil"
        local["messages"]["one"] = "Adicionar"
        local["messages"]["two"] = "Acrescentar"
        local["messages"]["item"] = "[[2]] de [[1]]"
        self.locale.write_text(json.dumps(local))
        self.assertEqual(catalog.validate(self.root, True), self.ref)
        del local["messages"]["item"]
        self.locale.write_text(json.dumps(local))
        self.assertEqual(catalog.validate(self.root), self.ref)
        with self.assertRaisesRegex(ValueError, "missing"):
            catalog.validate(self.root, True)

    def test_plural_template_not_limited_to_installed_languages(self):
        for tag, expected in [("pl", {"one", "few", "many", "other"}), ("ko", {"other"})]:
            raw = io.StringIO()
            with contextlib.redirect_stdout(raw):
                catalog.template(self.ref, tag, "Test")
            candidate = json.loads(raw.getvalue())
            self.assertEqual(set(candidate["messages"]["pair"]), expected)
            self.assertEqual(candidate["errors"], self.ref["errors"])
            (self.root / f"Language.{tag}.json").write_text(raw.getvalue())
            catalog.validate(self.root, True)
        self.assertEqual(json.loads(self.en.read_text()), self.ref)

    def test_tags_and_file_origin(self):
        for tag in ["system", "zh_tw", "EN-us", "und", "../fr", "pt--BR"]:
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                catalog.tags([tag])
        self.locale.symlink_to(self.en)
        with self.assertRaisesRegex(ValueError, "regular"):
            catalog.validate(self.root)
        self.locale.unlink()
        (self.root / "nested").mkdir()
        (self.root / "nested" / self.locale.name).write_text(self.en.read_text())
        with self.assertRaisesRegex(ValueError, "top-level"):
            catalog.validate(self.root)

    def test_name_and_duplicate_keys(self):
        for name in ["", "  ", " Test", "Bad\tName", "X\u202e.txt", "X\nY"]:
            with self.subTest(name=name), self.assertRaises(ValueError):
                catalog.language_name(name, "test")
        for raw in ['{"same":0,"same":1}', '{"é":1,"e\u0301":2}', '{"t":{"a":1,"a":2}}']:
            self.locale.write_text(raw)
            with self.subTest(raw=raw), self.assertRaisesRegex(ValueError, "duplicate"):
                catalog.read(self.locale)

    def test_english_error_patterns(self):
        for pattern in ["[[2]] [[1]]", "Bad [[1]] [[1]]", "[[3]]"]:
            self.en.write_text(json.dumps(dict(self.ref, errors={pattern: pattern})))
            with self.subTest(pattern=pattern), self.assertRaises(ValueError):
                catalog.validate(self.root)

    def test_error_domain_and_key_changes(self):
        for domain, key, value in [
            ("errors", "Missing [[1]].", "Missing."),
            ("errors", "one", "New"),
            ("messages", "missing", "Unrecognized"),
            ("messages", "item", "[[1]] [[1]] [[2]]"),
            ("messages", "pair", "[[1]] [[2]]"),
            ("messages", "pair", {"other": "[[1]] [[2]]", "few": "[[1]]"}),
        ]:
            local = copy.deepcopy(self.ref)
            local[domain][key] = value
            self.locale.write_text(json.dumps(local))
            with self.subTest(key=key), self.assertRaises(ValueError):
                catalog.validate(self.root)

    def test_invalid_values(self):
        for value in ["  ", "[[0]]", "[[01]]", "[[2]]", "[[1]", "bad]]", "x\u0001",
                      {}, {"one": "[[1]]"}, {"other": "No number"},
                      {"other": "[[1]]", "extra": "[[1]]"}, ["bad"], None]:
            with self.subTest(value=value), self.assertRaises(ValueError):
                catalog.shape(value, "test", "messages")

    def test_swift_source(self):
        # Non-ASCII bytes before the call exercise the parser's UTF-8 ranges.
        source = self.root / "Fixture.swift"
        source.write_text(r'''// 简体中文 ccText("ignored", "ignored")
let a = L10n.text(#"From \#(first("quoted")) to \#(last)"#, id: "item")
let b = L10n.plural("pair", count: n, values: [label])
let c = L10n.text("""
    Add
    """, id: "two")
let d = L10n.lookup(variable)
let e = L10n.plural("pair", count: n)
let f = L10n.text("From [[1]] to [[2]]", id: "item")
let g = ccText("Legacy", "旧")
let h = L10n.text("No such message")
let i = L10n.text("Wrong text", id: "one")
''')
        calls = list(catalog.scan(self.root))
        self.assertEqual(len(calls), 9)
        self.assertEqual(calls[0]["args"][0]["key"], "From [[1]] to [[2]]")
        self.assertEqual(calls[0]["args"][0]["values"], ['first("quoted")', "last"])
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            catalog.coverage(self.ref, calls[:4], True)
        self.assertEqual(json.loads(output.getvalue().splitlines()[-1])["kind"], "dynamic")
        for call in calls[4:]:
            with self.subTest(line=call["line"]), self.assertRaises(ValueError):
                catalog.coverage(self.ref, [call], False)
        source.write_text('let x = L10n.text("Missing end"')
        with self.assertRaises(subprocess.CalledProcessError):
            list(catalog.scan(self.root))


if __name__ == "__main__":
    unittest.main()
