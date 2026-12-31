"""Offline helper protocol fixtures. The host tests separately verify the process sandbox."""
import io
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
import zipfile

binary = Path(sys.argv[1]).resolve(strict=True)


def call(params, source=None, profile="docx"):
    header = json.dumps(dict(profile=profile, action="transform" if source is None else "inspect",
                             hasSource=source is not None, params=params,
                             sizes=[] if source is None else [len(source)])).encode()
    # No SDK, installed runtime or writable bundle extraction directory.
    with tempfile.TemporaryDirectory() as tmp:
        blocked = Path(tmp) / "no-extraction"
        blocked.touch()
        raw = subprocess.check_output([binary], input=struct.pack(">I", len(header)) + header + (source or b""),
                                      env={"DOTNET_EnableDiagnostics": "0",
                                           "DOTNET_BUNDLE_EXTRACT_BASE_DIR": str(blocked)}, timeout=10, cwd="/")
        assert blocked.is_file() and blocked.stat().st_size == 0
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

# Exercise all structured reply shapes in the signed helper on the mounted image.
outline = call({"structure": True}, docx)[0]["result"]
assert set(outline) == {"version", "paragraphs", "tables", "images", "sections", "warnings"}
assert outline["paragraphs"][0]["text"] == content["text"]

edit = dict(op="set", sheet="Sheet1", address="A1", type="text", value=content["text"])
created, book = call({"edits": [edit]}, profile="xlsx")
sheet = call({"range": "A1:A1"}, book, profile="xlsx")[0]["result"]
assert sheet["cells"] == created["result"]["cells"]
assert sheet["cells"][0]["value"] == content["text"] and sheet["protected"] is False

slide = dict(op="add", title=content["text"], body="Résumé", notes="讲义")
created, deck = call({"edits": [slide], "includeNotes": True}, profile="pptx")
page = created["result"]["slides"][0]
assert page["title"] == content["text"] and page["notes"] == "讲义"
page = call({}, deck, profile="pptx")[0]["result"]["slides"][0]
assert page["hasNotes"] is True and page["notes"] == ""
print("Passed structured DOCX, XLSX and PPTX round trips, including private slide notes.")
