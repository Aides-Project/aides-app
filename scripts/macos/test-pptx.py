"""Offline AidesOffice PPTX tests with independent python-pptx 1.0.2 and Pillow."""
import io
import json
import struct
import subprocess
import sys
import zipfile

from lxml import etree
from PIL import Image
from pptx import Presentation
from pptx.util import Inches


def png(color):
    f = io.BytesIO()
    Image.new("RGB", (120, 80), color).save(f, "PNG")
    return f.getvalue()


def patch(data, change):
    f = io.BytesIO()
    with zipfile.ZipFile(io.BytesIO(data)) as src, zipfile.ZipFile(f, "w", zipfile.ZIP_DEFLATED) as dst:
        for path in src.namelist():
            part = change(path, src.read(path))
            if part is not None:
                dst.writestr(path, part)
    return f.getvalue()


def template():
    p = Presentation()
    for i in range(3):
        s = p.slides.add_slide(p.slide_layouts[5])
        s.shapes.title.text = f"Page {i+1}"
        s.shapes.add_picture(io.BytesIO(blue), Inches(1), Inches(2))
        s.notes_slide.notes_text_frame.text = f"Speaker {i+1}"
    p.slides[2].shapes.title.click_action.target_slide = p.slides[0]
    buf = io.BytesIO()
    p.save(buf)
    return buf.getvalue()


def without_printer(path, data):
    # The stock python-pptx template contains a forbidden binary printer profile.
    if path.endswith(".bin"):
        return None
    if path in ("ppt/_rels/presentation.xml.rels", "[Content_Types].xml"):
        xml = etree.fromstring(data)
        for item in list(xml):
            if item.get("Target", "").endswith(".bin") or item.get("Extension") == "bin":
                xml.remove(item)
        return etree.tostring(xml)
    return data


def run(source=None, params=None, images=(), error=None, action="inspect"):
    files = ([] if source is None else [source]) + list(images)
    header = json.dumps(dict(profile="pptx", action=action, params=params or {},
                             hasSource=source is not None, sizes=list(map(len, files)))).encode()
    out = subprocess.check_output([sys.argv[1]], input=struct.pack(">I", len(header)) + header + b"".join(files),
                                  timeout=15)
    start = 4 + struct.unpack(">I", out[:4])[0]
    reply, payload = json.loads(out[4:start]), out[start:]
    if error:
        assert reply == {"error": error} and payload == b"", reply
        return
    assert reply["size"] == len(payload) and (len(payload) > 0) == (action == "transform"), reply
    return reply["result"], payload


blue, red = png("blue"), png("red")
raw = template()
run(raw, error="denied")
deck = patch(raw, without_printer)
result, _ = run(deck)
assert [s["id"] for s in result["slides"]] == [256, 257, 258]
assert all(s["hasNotes"] and not s["notes"] for s in result["slides"])
assert "Speaker" not in json.dumps(result)
result, _ = run(deck, {"includeNotes": True})
assert [s["notes"] for s in result["slides"]] == ["Speaker 1", "Speaker 2", "Speaker 3"]
for i, slide in enumerate(result["slides"]):
    assert slide["title"] == f"Page {i+1}" and slide["layout"] == result["layouts"][5]["id"]
    assert [(s["kind"], s["id"], s["editable"]) for s in slide["shapes"]] == [
        ("text", 2, True), ("image", 3, True)]
run(deck, {"path": "unavailable"}, error="invalid")
run(deck, {"includeNotes": 1}, error="invalid")
run(deck, images=[red], error="invalid")
run(error="invalid")
run(patch(deck, lambda p, b: b.replace(b"slide1.xml", b"absent.xml")
          if p == "ppt/_rels/presentation.xml.rels" else b), error="invalid")
print("PPTX inspection passed, including notes opt-in and six refusals")
