"""Offline helper protocol fixtures. The host tests separately verify the process sandbox."""
import io
import json
from pathlib import Path
import struct
import subprocess
import sys
import xml.etree.ElementTree as ET
import zipfile

binary = Path(sys.argv[1]).resolve(strict=True)


def call(params, source=None, profile="docx"):
    header = json.dumps(dict(profile=profile, action="transform" if source is None else "inspect",
                             hasSource=source is not None, params=params,
                             sizes=[] if source is None else [len(source)])).encode()
    raw = subprocess.check_output([binary], input=struct.pack(">I", len(header)) + header + (source or b""),
                                  env={"DOTNET_EnableDiagnostics": "0"}, timeout=10, cwd="/")
    length, = struct.unpack(">I", raw[:4])
    meta = json.loads(raw[4:4+length])
    data = raw[4+length:]
    assert len(data) == meta.get("size", 0)
    return meta, data


content = {"text": "Report / 报告"}
metadata, docx = call(content)
assert metadata["result"] == content
assert call({}, docx) == ({"result": content, "size": 0}, b"")
with zipfile.ZipFile(io.BytesIO(docx)) as archive:
    assert archive.testzip() is None
    parts = {name: archive.read(name) for name in archive.namelist()}
assert "".join(ET.fromstring(parts["word/document.xml"]).itertext()) == content["text"]


def mutated(part, value):
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w", zipfile.ZIP_DEFLATED) as out:
        for name, payload in {**parts, part: value}.items():
            out.writestr(name, payload)
    return data.getvalue()


for source in (
    b"invalid", b"\xd0\xcf\x11\xe0", docx[:20],
    mutated("word/vbaProject.bin", b"x"),
    mutated("../out.xml", b"<x/>"),
    mutated("word/document.xml", b'<!DOCTYPE x [<!ENTITY z SYSTEM "https://example.invalid">]><x>&z;</x>'),
    mutated("_rels/.rels", parts["_rels/.rels"].replace(b"Target=", b'TargetMode="External" Target=')),
    mutated("word/document.xml", b"<x>" * 140 + b"</x>" * 140),
    mutated("word/document.xml", b"x" * (2 << 20)),
):
    result, data = call({}, source)
    assert result.get("error") in ("denied", "invalid", "limit") and not data
assert "error" in call({}, docx, profile="xlsx")[0]
assert "error" in call({"text": "x", "path": "/tmp/ignored"})[0]
print("Passed DOCX create, inspect, independent XML read and 11 rejection cases.")
