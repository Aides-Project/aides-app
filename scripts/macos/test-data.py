"""Offline framed-protocol checks against a locally built AidesFormatRunner."""
import csv
import io
import json
import xml.etree.ElementTree as xml
import pathlib
import struct
import subprocess
import sys
import unittest

RUNNER = pathlib.Path(sys.argv.pop(1)).resolve()


def call(source=None, name=None, **params):
    files = [] if source is None else [source]
    job = dict(profile="data", action="transform" if name else "inspect",
               hasSource=bool(files), params=params, sizes=list(map(len, files)),
               extensionName=name.split(".")[-1] if name else None)
    request = json.dumps(job).encode()
    reply = subprocess.check_output([RUNNER], input=struct.pack(">I", len(request)) + request + b"".join(files),
                                    timeout=12)
    size = 4 + struct.unpack(">I", reply[:4])[0]
    header = json.loads(reply[4:size])
    assert header.get("size", 0) == len(reply[size:])
    return header.get("result", header), reply[size:]


class Parsers(unittest.TestCase):
    def test_csv(self):
        source = '\ufeffid;name;amount;blank\r\n0001;"刘""同\r\n学";123.00000000000000000000000002;\r\n'.encode()
        result, body = call(source)
        self.assertEqual(body, b"")
        self.assertEqual((result["format"], result["delimiter"], result["encoding"]), ("csv", "semicolon", "UTF-8 BOM"))
        self.assertEqual([r["value"] for r in result["rows"]],
                         ["0001", '刘"同\r\n学', "123.00000000000000000000000002", ""])

    def test_json(self):
        result, _ = call(text='[{"id":90071992547409939999999,"n":null},{"n":false,"id":1.23000e+05}]')
        self.assertEqual([(r["type"], r["value"]) for r in result["rows"]],
                         [("number", "90071992547409939999999"), ("null", "null"), ("number", "1.23000e+05"),
                          ("boolean", "false")])

    def test_yaml(self):
        result, _ = call(text="- a: 00042\n  b: 2026-12-22T05:00:00+11:00\n- a: true # test\n  b: 'a''b'")
        self.assertEqual([r["value"] for r in result["rows"]], ["00042", "2026-12-22T05:00:00+11:00", "true", "a'b"])

    def test_xml(self):
        result, _ = call(text='<?xml version="1.0" encoding="UTF-8"?><rs><r><a>你好 &amp; 1</a></r></rs>')
        self.assertEqual(result["rows"][0]["value"], "你好 & 1")

    def test_unsafe_and_lossy(self):
        for fmt, text, code in [
            ("csv", 'x,x\n1,2', 'duplicate'), ("csv", 'x\n"unterminated', 'quote'),
            ("csv", 'x,y\n1', 'shape'), ("csv", 'a;b,c\n1;2,3', 'delimiter'),
            ("json", '{"id":1,"\\u0069d":2}', 'duplicate'), ("json", '{"id":[1]}', 'nested'),
            ("json", '{"id":01}', 'value'), ("json", '{"a":"ok"}[]', 'trailing'),
            ("yaml", 'x: 1\nx: 2', 'duplicate'), ("yaml", 'x: !!python/object:new', 'unsafeYAML'),
            ("yaml", 'x: &a [*a]', 'unsafeYAML'), ("yaml", 'x: *a', 'unsafeYAML'),
            ("xml", '<!DOCTYPE rs [<!ENTITY x SYSTEM "https://example.invalid">]><rs/>', 'declaration'),
            ("xml", '<rs><r a="v"/></rs>', 'attributes'), ("xml", '<rs><r>m<a>t</a></r></rs>', 'mixed'),
            ("xml", '<rs><r><a><b>1</b></a></r></rs>', 'nested'), ("xml", '<rs><r><a>1</r>', 'xml'),
        ]:
            with self.subTest(text=text):
                result, data = call(text=text, format=fmt)
                self.assertFalse(result["valid"])
                self.assertEqual(result["error"], code)
                self.assertGreater(result["line"], 0)
                self.assertEqual(data, b"")

    def test_limits(self):
        self.assertEqual(call(b'\xff\x00')[0]["error"], "encoding")
        for source in (b"x\n" + b"0\n" * 10001, b"x\n" + b"0" * 65537, b"x" * (4 * 1024 * 1024 + 1)):
            self.assertEqual(call(source)[0], {"error": "limit"})
        self.assertEqual(call(b"a\n1", text="x\n2")[0], {"error": "invalid"})
        self.assertEqual(call(text="x\n2", path="/")[0], {"error": "invalid"})


class Queries(unittest.TestCase):
    def test_precision(self):
        result, _ = call(text="x\n99999999999999999999999999.01\n-99999999999999999999999999.03\n0.000000000000000000000456\n1e-25")
        field = result["fields"][0]
        self.assertEqual(field["sum"], "-0.0199999999999999999995439")
        self.assertEqual(field["min"], "-99999999999999999999999999.03")
        self.assertEqual(field["max"], "99999999999999999999999999.01")
        self.assertEqual(field["distinct"], 4)

    def test_sort_filter_and_project(self):
        result, output = call(text="id,x,y\n1,13,a\n2,012,b\n3,12.0,c\n4,10,d",
                              name="a.json", filterField="x", filterValue="10.5", filterOp="gt",
                              compare="numeric", sortField="x", direction="asc",
                              renameFrom="x", renameTo="price", columns="price,id")
        self.assertEqual(json.loads(output), [{"price": "012", "id": "2"}, {"price": "12.0", "id": "3"},
                                              {"price": "13", "id": "1"}])
        self.assertEqual(result["fields"][0]["sum"], "37")
        self.assertEqual(result["warning"], "csvText,emptyString,filtered,omittedColumns")
        self.assertEqual((result["sourceCount"], result["count"]), (4, 3))

    def test_reject_unsafe_actions(self):
        for params in [dict(renameFrom="x", renameTo="y"), dict(columns="z"), dict(columns="x,x"),
                       dict(sortField="y", compare="numeric"), dict(filterField="y", filterOp="exec"),
                       dict(filterField="x", filterValue="missing")]:
            with self.subTest(params=params):
                self.assertEqual(call(text='x,y\n1,s', name="a.csv", **params), ({"error": "invalid"}, b""))

    def test_four_outputs(self):
        source = '\ufeffid,name,amount,blank\r\n0001,"刘""同\r\n学",123.00000000000000000000000002,\r\n'.encode()
        record = {"id": "0001", "name": '刘"同\r\n学', "amount": "123.00000000000000000000000002", "blank": ""}
        for ext in ("json", "xml", "yaml", "yml", "csv"):
            with self.subTest(ext=ext):
                result, data = call(source, name="a." + ext)
                self.assertTrue(result.get("valid"), result)
                read, _ = call(data)
                self.assertEqual([r["value"] for r in read["rows"]], list(record.values()))
                if ext == "json":
                    self.assertEqual(json.loads(data), [record])
                if ext == "xml":
                    self.assertEqual({c.get("name"): c.text or "" for c in xml.fromstring(data)[0]}, record)
                if ext == "csv":
                    self.assertEqual(list(csv.DictReader(io.StringIO(data.decode(), newline=""))), [record])

    def test_types_and_unicode(self):
        text = '{"n":1.23450000000000000002,"e":1e+1000,"b":false,"id":"00","other":null,"<>":"=1&2"}'
        for ext in ("json", "xml", "yaml"):
            with self.subTest(ext=ext):
                result, data = call(text=text, name="a." + ext)
                self.assertTrue(result.get("valid"), result)
                read, _ = call(data)
                self.assertEqual(read["rows"], call(text=text)[0]["rows"])
        self.assertEqual(call(text=text, name="a.csv"), ({"error": "invalid"}, b""))

    def test_no_unreadable_copy(self):
        # A JSON escape can decode to NUL even though the original bytes are valid.
        text = json.dumps({"a": "before" + chr(0) + "after"})
        for ext in ("csv", "xml"):
            self.assertEqual(call(text=text, name="out." + ext), ({"error": "invalid"}, b""))
        result, data = call(text=text, name="out.json")
        self.assertEqual(result["valid"], True)
        self.assertEqual(json.loads(data), [json.loads(text)])
        self.assertEqual(call(("a: 1" + chr(0x2028) * 60000).encode(), format="yaml")[0], {"error": "limit"})

    def test_formula_protection(self):
        values = {"=cmd": "=1+1", "b": "  -4", "c": "\t@a", "d": "＠1", "e": "+20", "f": "\ufeff=1"}
        result, data = call(text=json.dumps(values), name="a.csv")
        self.assertIn("apostrophePrefix", result["warning"])
        header, row = list(csv.reader(io.StringIO(data.decode())))
        self.assertEqual(header[0], "'=cmd")
        self.assertEqual(row, ["'" + x for x in values.values()])

    def test_preview_limits(self):
        result, _ = call(text="x\n" + "a" * 3000 + "\n0" * 150)
        self.assertEqual(result["count"], 151)
        self.assertEqual(len(result["rows"]), 100)
        self.assertIn("previewTruncated", result["warning"])
        self.assertLess(len(result["rows"][0]["value"]), 600)


if __name__ == "__main__":
    unittest.main()
