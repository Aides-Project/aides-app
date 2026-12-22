"""Run with python3 test-docx.py /path/to/AidesOffice. Synthetic fixtures only."""
import hashlib
import io
import json
from pathlib import Path
import struct
import subprocess
import sys
import unittest
import xml.etree.ElementTree as ET
import zipfile

binary = Path(sys.argv.pop(1)).resolve(strict=True)
w = "{http://schemas.openxmlformats.org/wordprocessingml/2006/main}"
r = "{http://schemas.openxmlformats.org/officeDocument/2006/relationships}"
rel = "{http://schemas.openxmlformats.org/package/2006/relationships}"
ct = "{http://schemas.openxmlformats.org/package/2006/content-types}"


def invoke(params, source=None, images=(), action="transform", reject=False):
    files = ([] if source is None else [source]) + list(images)
    header = json.dumps(dict(profile="docx", action=action, hasSource=source is not None,
                             params=params, sizes=list(map(len, files)))).encode()
    raw = subprocess.check_output([binary], input=struct.pack(">I", len(header)) + header + b"".join(files),
                                  env={"DOTNET_EnableDiagnostics": "0"}, timeout=15, cwd="/")
    length, = struct.unpack(">I", raw[:4])
    meta = json.loads(raw[4:4+length])
    data = raw[4+length:]
    if reject:
        assert meta.get("error") in ("denied", "invalid", "limit") and not data, meta
        return
    assert len(data) == meta.get("size") and bool(data) == (action == "transform"), meta
    return meta["result"], data


def parts(data):
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        assert archive.testzip() is None
        return {name: archive.read(name) for name in archive.namelist()}


def archive(contents):
    output = io.BytesIO()
    with zipfile.ZipFile(output, "w", zipfile.ZIP_DEFLATED) as doc:
        for name, data in contents.items():
            doc.writestr(name, data)
    return output.getvalue()


class DocumentTests(unittest.TestCase):
    def test_recompressed_archive(self):
        _, data = invoke({"text": "Recompressed"})
        contents = parts(data)
        contents["word/document.xml"] += b" " * 4096
        result, _ = invoke({}, archive(contents), action="inspect")
        self.assertEqual(result, {"text": "Recompressed"})
        contents["word/document.xml"] += b" " * (2 << 20)
        invoke({}, archive(contents), action="inspect", reject=True)


if __name__ == "__main__":
    unittest.main()
