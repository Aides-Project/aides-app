"""Offline framed-protocol checks against a locally built AidesFormatRunner."""
import json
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


if __name__ == "__main__":
    unittest.main()
