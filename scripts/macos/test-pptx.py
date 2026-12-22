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


def transform(edits, source=deck, notes=False, images=(), error=None):
    return run(source, {"edits": edits, "includeNotes": notes}, images, error, "transform")


order = dict(op="order", slides=[258, 256, 257])
image = dict(op="image", slide=257, shape=3, attachment=0)
projection, saved = transform([order, image], images=[red])
assert run(saved)[0] == projection
p = Presentation(io.BytesIO(saved))
assert [s.slide_id for s in p.slides] == order["slides"]
assert [s.shapes[1].image.blob for s in p.slides] == [blue, blue, red]
assert [s.notes_slide.notes_text_frame.text for s in p.slides] == ["Speaker 3", "Speaker 1", "Speaker 2"]
assert p.slides[0].shapes.title.click_action.target_slide == p.slides[1]
with zipfile.ZipFile(io.BytesIO(deck)) as before, zipfile.ZipFile(io.BytesIO(saved)) as after:
    allowed = {"[Content_Types].xml", "ppt/presentation.xml", "ppt/slides/slide2.xml",
               "ppt/slides/_rels/slide2.xml.rels"}
    assert all(before.read(path) == after.read(path) for path in set(before.namelist()) - allowed)
    sx = etree.fromstring(before.read("ppt/slides/slide2.xml"))
    sy = etree.fromstring(after.read("ppt/slides/slide2.xml"))
    for node in [sx, sy]:
        node.xpath("//*[local-name()='blip']")[0].attrib.clear()
    assert etree.tostring(sx, method="c14n") == etree.tostring(sy, method="c14n")
text = dict(op="text", slide=257, shape=2, text="超长标题" * 250)
note = dict(op="notes", slide=257, text="Correct page\n第二页")
projection, changed = transform([text, note], saved, notes=True)
assert "text-overflow:257:2" in projection["warnings"]
slide = Presentation(io.BytesIO(changed)).slides[2]
assert slide.shapes.title.text == text["text"] and slide.notes_slide.notes_text_frame.text == note["text"]
remove = dict(op="remove", slide=257)
result, fewer = transform([remove], changed, notes=True)
assert [s.slide_id for s in Presentation(io.BytesIO(fewer)).slides] == [258, 256]
with zipfile.ZipFile(io.BytesIO(fewer)) as z:
    assert "ppt/slides/slide2.xml" not in z.namelist() and "ppt/notesSlides/notesSlide2.xml" not in z.namelist()
    assert not any(n.startswith("ppt/media/aides") for n in z.namelist())
transform([note], error="denied")
transform([remove], error="denied")
transform([dict(op="remove", slide=256)], notes=True, error="denied")
transform([dict(order, slides=[257, 257, 258])], error="invalid")
transform([dict(text, slide=999)], error="invalid")
transform([dict(text, shape=3)], error="invalid")
transform([image], images=[red[:-1]], error="invalid")
transform([image], images=[b"not PNG"], error="invalid")
transform([text], images=[red], error="invalid")
transform([dict(image, path="unsafe")], images=[red], error="invalid")
animated = patch(deck, lambda p, b: b.replace(b"</p:sld>", b"<p:timing/></p:sld>")
                 if p == "ppt/slides/slide2.xml" else b)
transform([text], animated, error="denied")
assert not run(animated)[0]["slides"][1]["shapes"][0]["editable"]
print("PPTX reorder, image isolation, notes, jump, overflow, removal and eleven refusals passed")

result, fresh = transform([dict(op="add", title="", body=""), dict(op="add", title="你好", notes="讲义", attachment=0)],
                          source=None, notes=True, images=[red])
assert result == run(fresh, {"includeNotes": True})[0]
p = Presentation(io.BytesIO(fresh))
assert len(p.slides) == 2 and p.slides[1].shapes.title.text == "你好"
assert p.slides[1].shapes[1].image.blob == red and p.slides[1].notes_slide.notes_text_frame.text == "讲义"
print("New PPTX, blank and picture with notes passed")
with_notes, created = transform([dict(note, slide=256), dict(note, text=""), dict(text, slide=256, text="")],
                                source=fresh, notes=True)
assert [s["notes"] for s in with_notes["slides"]] == [note["text"], ""]
p = Presentation(io.BytesIO(created))
assert p.slides[0].notes_slide.notes_text_frame.text == note["text"]
assert p.slides[1].notes_slide.notes_text_frame.text == ""
layout = run(deck)[0]["layouts"][6]["id"]
projection, extended = transform([dict(op="add", title="From master", layout=layout, body="Hello\nWorld")])
p = Presentation(io.BytesIO(extended))
assert p.slides[3].slide_layout == p.slide_layouts[6] and p.slides[3].shapes[1].text == "Hello\nWorld"
assert projection["slides"][3]["layout"] == layout
transform([dict(op="add", title="Private", notes="Notes")], source=None, error="denied")
transform([dict(op="add", title="Invalid layout", layout=42)], error="invalid")
transform([dict(op="add", title="Ambiguous", attachment=0, body="two")], images=[red], error="invalid")
print("Template layout, notes creation and clearing, and three refusals passed")
from openpyxl import load_workbook

edits = [dict(op="add", title="Quarterly review", body="Overview\nProgress", notes="Welcome"),
         dict(op="add", title="Outcomes", table=[["Region", "Count"], ["West", "12"]]),
         dict(op="add", title="Trends", chart=dict(title="Visitors", labels=["Jan", "Feb"], values=[12, 34])),
         order, dict(op="text", slide=256, shape=2, text="Review"), dict(op="notes", slide=256, text="Opening remarks")]
out, report = transform(edits, source=None, notes=True)
assert out == run(report, {"includeNotes": True})[0]
assert out["slides"][0]["shapes"][1]["text"] == "Visitors\nJan\t12\nFeb\t34"
p = Presentation(io.BytesIO(report))
assert p.slides[2].shapes[1].table.cell(1, 0).text == "West"
assert p.slides[1].shapes.title.text == "Review"
assert p.slides[1].notes_slide.notes_text_frame.text == "Opening remarks"
chart = p.slides[0].shapes[1].chart
assert chart.chart_title.text_frame.text == "Visitors" and chart.series[0].values == (12, 34)
assert [c.label for c in chart.plots[0].categories] == ["Jan", "Feb"]
wb = load_workbook(io.BytesIO(chart.part.chart_workbook.xlsx_part.blob))
assert list(wb["Data"].values) == [("Jan", 12), ("Feb", 34)]
def stale(path, part):
    if path.startswith("ppt/charts/chart") and path.endswith(".xml"):
        assert b"Data!$B$1:$B$2" in part
        return part.replace(b"Data!$B$1:$B$2", b"Data!$B$1:$B$3")
    return part
run(patch(report, stale), error="invalid")
large = dict(edits[1], table=[["X" * 1100, "2"]])
projected, _ = transform([large], source=None)
assert "table-overflow:256:3" in projected["warnings"]
transform([dict(large, table=[["x"], ["y", "z"]])], error="invalid")
transform([dict(large, table=[["x"]] * 25)], error="limit")
transform([dict(edits[2], chart=dict(title="bad", labels=["Jan"], values=[]))], error="invalid")
transform([dict(edits[2], chart=dict(title="bad", labels=["Jan"], values=["=1"]))], error="invalid")
print("Table, overflow, editable column chart, workbook values and five refusals passed")

def replace_part(path, old, new):
    def edit(name, data):
        if name != path:
            return data
        assert old in data
        return data.replace(old, new)
    return patch(deck, edit)


run(replace_part("ppt/slides/slide3.xml", b"ppaction://hlinksldjump", b"ppaction://program"), error="denied")
run(replace_part("ppt/_rels/presentation.xml.rels", b"slides/slide1.xml", b"notesSlides/notesSlide1.xml"), error="invalid")
run(replace_part("[Content_Types].xml", b"presentationml.presentation.main+xml",
                 b"ms-powerpoint.presentation.macroEnabled.main+xml"), error="denied")
run(replace_part("ppt/_rels/presentation.xml.rels", b'Target="slides/slide1.xml"',
                 b'TargetMode="External" Target="https://example.invalid/slides/slide1.xml"'), error="denied")
run(replace_part("ppt/notesSlides/_rels/notesSlide2.xml.rels", b"slide2.xml", b"slide1.xml"), error="invalid")
run(b"\xd0\xcf\x11\xe0" + b"\0" * 16, error="invalid")
transform([dict(text, text="a" * 32769)], error="limit")
transform([text] * 129, error="limit")
transform([dict(text, text="unsafe\x00")], error="invalid")
transform([dict(op="add", title="", attachment=0)], source=None, images=[png("yellow"), red], error="invalid")
print("Role isolation, action and package safety and limits passed, ten refusals")

# Preserve namespace extensions outside the exact edited shape even in the same part.
extended = replace_part("ppt/slides/slide2.xml", b"</p:sld>",
                        b'<p:extLst><p:ext uri="urn:fixture"><x:keep xmlns:x="urn:demo">unchanged</x:keep>'
                        b'</p:ext></p:extLst></p:sld>')
_, retained = transform([text], extended)
with zipfile.ZipFile(io.BytesIO(retained)) as z:
    assert etree.fromstring(z.read("ppt/slides/slide2.xml")).find(".//{urn:demo}keep").text == "unchanged"
shifted = replace_part("ppt/slides/slide2.xml", b'x="914400"', b'x="-914400"')
assert "out-of-bounds:257:3" in run(shifted)[0]["warnings"]
same = Presentation(io.BytesIO(deck))
same.slides[1].shapes.add_picture(io.BytesIO(blue), Inches(3), Inches(2))
same_file = io.BytesIO()
same.save(same_file)
_, revised = transform([image], same_file.getvalue(), images=[red])
assert [shape.image.blob for shape in list(Presentation(io.BytesIO(revised)).slides[1].shapes)[1:]] == [red, blue]
group = Presentation(io.BytesIO(deck))
group.slides[1].shapes.add_group_shape([group.slides[1].shapes[1]])
group_file = io.BytesIO()
group.save(group_file)
assert not run(group_file.getvalue())[0]["slides"][1]["shapes"][1]["editable"]
transform([image], group_file.getvalue(), images=[red], error="invalid")
print("Shared media on one slide, boundaries, non-target extensions and group refusal passed")
