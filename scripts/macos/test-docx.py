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
import zlib

binary = Path(sys.argv.pop(1)).resolve(strict=True)
w = "{http://schemas.openxmlformats.org/wordprocessingml/2006/main}"
r = "{http://schemas.openxmlformats.org/officeDocument/2006/relationships}"
rel = "{http://schemas.openxmlformats.org/package/2006/relationships}"
ct = "{http://schemas.openxmlformats.org/package/2006/content-types}"
ET.register_namespace("w", w[1:-1])
ET.register_namespace("r", r[1:-1])
ET.register_namespace("", rel[1:-1])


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


def inspect(source):
    result, _ = invoke({"structure": True}, source, action="inspect")
    assert result["version"] == hashlib.sha256(source).hexdigest()
    return result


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


def apple_read(data):
    raw = subprocess.check_output(["/usr/bin/textutil", "-convert", "txt", "-stdin", "-stdout"],
                                  input=data, timeout=10)
    return raw.decode().strip()


def png(width=1, height=1, filter_byte=0):
    def chunk(tag, data):
        return struct.pack(">I", len(data))+tag+data+struct.pack(">I", zlib.crc32(tag+data))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)) +
            chunk(b"IDAT", zlib.compress(bytes([filter_byte, 0, 0, 255]))) + chunk(b"IEND", b""))


class DocumentTests(unittest.TestCase):
    def test_recompressed_archive(self):
        _, data = invoke({"text": "Recompressed"})
        contents = parts(data)
        contents["word/document.xml"] += b" " * 4096
        result, _ = invoke({}, archive(contents), action="inspect")
        self.assertEqual(result, {"text": "Recompressed"})
        contents["word/document.xml"] += b" " * (2 << 20)
        invoke({}, archive(contents), action="inspect", reject=True)

    def test_minimal(self):
        line = "Quarterly 报告"
        _, data = invoke({"text": line})
        self.assertEqual(apple_read(data), line)
        snapshot = inspect(data)
        self.assertEqual(snapshot["paragraphs"], [
            dict(anchor="p0", text=line, style="Normal", level=0, blocked=False, section=0)])
        self.assertEqual(snapshot["sections"][0]["headerScope"], [])
        invoke({"structure": True, "url": "x"}, data, action="inspect", reject=True)
        contents = parts(data)
        correct = b"wordprocessingml.document.main+xml"
        self.assertIn(correct, contents["[Content_Types].xml"])
        wrong = dict(contents)
        wrong["[Content_Types].xml"] = contents["[Content_Types].xml"].replace(correct, b"wordprocessingml.main+xml")
        invoke({"structure": True}, archive(wrong), action="inspect", reject=True)
        contents["_rels/.rels"] = contents["_rels/.rels"].replace(b"word/document.xml", b"word/no.xml")
        invoke({"structure": True}, archive(contents), action="inspect", reject=True)

    def test_outline(self):
        _, data = invoke({"text": "a"})
        contents = parts(data)
        contents["word/document.xml"] = f'''
        <w:document xmlns:w="{w[1:-1]}"><w:body>
          <w:p><w:pPr><w:pStyle w:val="Heading2"/></w:pPr><w:r><w:t>Report</w:t></w:r></w:p>
          <w:p><w:pPr><w:pStyle w:val="Part"/><w:outlineLvl w:val="1"/></w:pPr></w:p>
          <w:p><w:r><w:fldChar w:fldCharType="begin"/></w:r></w:p>
          <w:p><w:r><w:t>Field</w:t></w:r></w:p>
          <w:p><w:r><w:fldChar w:fldCharType="end"/></w:r></w:p>
          <w:p><w:ins w:id="1" w:author="fixture"><w:r><w:t>Revision</w:t></w:r></w:ins></w:p>
        </w:body></w:document>'''.encode()
        view = inspect(archive(contents))
        self.assertEqual(view["paragraphs"][0]["level"], 2)
        self.assertEqual([p["blocked"] for p in view["paragraphs"]], [False, False, True, True, True, True])
        self.assertCountEqual(view["warnings"], ["headingGap", "mixedStyles", "readOnlyParagraphs"])
        for anchor, find in [("p3", "Field"), ("p5", "Revision")]:
            edit = dict(type="replace", anchor=anchor, find=find, text="x")
            invoke(dict(version=view["version"], edits=[edit]), archive(contents), reject=True)

    def test_draft(self):
        view, blank = invoke({"blocks": []})
        self.assertEqual(inspect(blank)["paragraphs"][0]["text"], "")
        blocks = [dict(type="paragraph", text="Report", style="Title"),
                  dict(type="paragraph", text="Agenda", style="Heading1"),
                  dict(type="paragraph", text="When: {{date}}"),
                  dict(type="list", items=["Alpha", "Beta"]),
                  dict(type="table", rows=[["编号", "Name"], ["01", "A"]])]
        view, data = invoke(dict(blocks=blocks))
        self.assertEqual(view, inspect(data))
        self.assertIn("Agenda", apple_read(data))
        self.assertEqual(view["paragraphs"][1]["level"], 1)
        self.assertEqual(view["tables"], [dict(rows=blocks[-1]["rows"])])
        edits = [dict(type="replace", anchor="p2", find="{{date}}", text="2026-09-30"),
                 dict(type="insert", anchor="p2", blocks=blocks[3:])]
        updated, copy = invoke(dict(version=view["version"], edits=edits), data)
        self.assertEqual(updated, inspect(copy))
        self.assertEqual(updated["paragraphs"][2]["text"], "When: 2026-09-30")
        self.assertEqual(updated["paragraphs"][3]["text"], "Alpha")
        self.assertEqual(len(updated["tables"]), 2)
        self.assertIn("{{date}}", apple_read(data))
        invoke(dict(version=view["version"], edits=edits), copy, reject=True)
        invoke(dict(version=view["version"], edits=[edits[0], edits[0]]), data, reject=True)
        invoke(dict(version=view["version"], edits=[dict(edits[0], anchor="p99")]), data, reject=True)
        invoke(dict(version=view["version"], edits=[dict(edits[0], find="{")]), data, reject=True)
        invoke(dict(blocks=[dict(type="table", rows=[["A"], ["B", "C"]])]), reject=True)
        invoke(dict(blocks=[dict(type="paragraph", style="Unknown", text="A")]), reject=True)

    def test_inherited_header(self):
        _, data = invoke({"text": "Report"})
        contents = parts(data)
        document = ET.fromstring(contents["word/document.xml"])
        body = document.find(w+"body")
        properties = ET.Element(w+"pPr")
        boundary = ET.SubElement(properties, w+"sectPr")
        body[0].insert(0, properties)
        links = ET.Element(rel+"Relationships")
        types = ET.fromstring(contents["[Content_Types].xml"])
        for name, tag in [("header", "hdr"), ("footer", "ftr")]:
            ET.SubElement(boundary, w+name+"Reference", {w+"type": "default", r+"id": name})
            ET.SubElement(links, rel+"Relationship", Id=name, Type=r[1:-1]+"/"+name, Target=name+".xml")
            path = "word/"+name+".xml"
            ET.SubElement(types, ct+"Override", PartName="/"+path,
                          ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml."+name+"+xml")
            story = ET.Element(w+tag)
            ET.SubElement(ET.SubElement(ET.SubElement(story, w+"p"), w+"r"), w+"t").text = "A"
            contents[path] = ET.tostring(story)
        ET.register_namespace("", ct[1:-1])
        contents["[Content_Types].xml"] = ET.tostring(types)
        ET.register_namespace("", rel[1:-1])
        contents["word/_rels/document.xml.rels"] = ET.tostring(links)
        contents["word/document.xml"] = ET.tostring(document)
        data = archive(contents)
        view = inspect(data)
        self.assertEqual(view["sections"][1]["headerScope"], [0, 1])
        edits = [dict(type=name, section=1, scope=[0, 1], find="A", text="B") for name in ["header", "footer"]]
        invoke(dict(version=view["version"], edits=[dict(edits[0], scope=[1])]), data, reject=True)
        updated, copy = invoke(dict(version=view["version"], edits=edits), data)
        self.assertEqual(updated, inspect(copy))
        self.assertEqual(updated["sections"][0]["header"], "B")
        self.assertEqual(updated["sections"][1]["footer"], "B")
        self.assertEqual(parts(copy)["word/document.xml"], contents["word/document.xml"])

    def test_untouched_style_and_extension(self):
        block = dict(type="paragraph", text="Original", style="Heading1")
        _, data = invoke(dict(blocks=[block]))
        contents = parts(data)
        contents["word/styles.xml"] += b"  "
        original = contents["word/document.xml"].replace(
            b"<w:document ", b'<w:document xmlns:custom="urn:synthetic" '
            b'xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006" mc:Ignorable="custom" ')
        contents["word/document.xml"] = original.replace(b"<w:p>", b'<w:p custom:tag="unchanged">')
        data = archive(contents)
        edit = dict(type="insert", anchor="p0", blocks=[dict(block, text="Added")])
        _, copy = invoke(dict(version=inspect(data)["version"], edits=[edit]), data)
        reopened = parts(copy)
        self.assertEqual(reopened["word/styles.xml"], contents["word/styles.xml"])
        self.assertIn(b'custom:tag="unchanged"', reopened["word/document.xml"])
        self.assertIn("Added", apple_read(copy))

    def test_attachment_guards(self):
        image = dict(type="image", attachment=0, description="Blue square")
        view, data = invoke(dict(blocks=[image]), images=[png()])
        self.assertEqual(view, inspect(data))
        self.assertEqual(view["images"][0]["description"], "Blue square")
        invoke(dict(blocks=[image]), reject=True)
        invoke(dict(blocks=[image, image]), images=[png()], reject=True)
        invoke(dict(blocks=[]), images=[png()], reject=True)
        _, source = invoke({"text": "Line"})
        insert = dict(type="insert", anchor="p0", blocks=[image])
        command = dict(version=inspect(source)["version"], edits=[insert])
        view, data = invoke(command, source, [png()])
        self.assertEqual(view, inspect(data))
        self.assertEqual(len(view["images"]), 1)
        for bad in [b"not PNG", png()[:-1], png()+b"trailing", png(8192, 8192),
                    png(2, 2), png(filter_byte=5), png()[:-5]+b"X"+png()[-4:]]:
            invoke(command, source, [bad], reject=True)

    def test_template_fidelity(self):
        title = dict(type="paragraph", text="Sprint", style="Heading1")
        line = dict(type="list", items=["Due: 2026-08-15."])
        image = dict(type="image", attachment=0, description="Blue square")
        _, data = invoke(dict(blocks=[title, line, image, title, line]), images=[png()])
        contents = parts(data)
        document = ET.fromstring(contents["word/document.xml"])
        body = document.find(w+"body")
        second = body[4]
        second.find(w+"r/"+w+"t").text = "Due: 2026-"
        bold = ET.SubElement(second, w+"r")
        ET.SubElement(ET.SubElement(bold, w+"rPr"), w+"b")
        ET.SubElement(bold, w+"t").text = "08-15."
        ET.SubElement(ET.SubElement(body[0], w+"r"), w+"footnoteReference", {w+"id": "1"})
        links = ET.fromstring(contents["word/_rels/document.xml.rels"])
        types = ET.fromstring(contents["[Content_Types].xml"])
        ET.SubElement(body[-1], w+"headerReference", {w+"type": "default", r+"id": "header"})
        for name, tag in [("header", "hdr"), ("footnotes", "footnotes")]:
            ET.SubElement(links, rel+"Relationship", Id=name, Type=r[1:-1]+"/"+name, Target=name+".xml")
            path = "word/"+name+".xml"
            ET.SubElement(types, ct+"Override", PartName="/"+path,
                          ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml."+name+"+xml")
            root = ET.Element(w+tag)
            story = ET.SubElement(root, w+"footnote", {w+"id": "1"}) if name == "footnotes" else root
            ET.SubElement(ET.SubElement(ET.SubElement(story, w+"p"), w+"r"), w+"t").text = "Notes"
            contents[path] = ET.tostring(root)
        ET.register_namespace("", ct[1:-1])
        contents["[Content_Types].xml"] = ET.tostring(types)
        ET.register_namespace("", rel[1:-1])
        contents["word/_rels/document.xml.rels"] = ET.tostring(links)
        contents["word/document.xml"] = ET.tostring(document)
        original = archive(contents)
        view = inspect(original)
        edit = dict(type="replace", anchor="p4", find="2026-08-15", text="2027-09-16")
        result, saved = invoke(dict(version=view["version"], edits=[edit]), original)
        self.assertEqual(result, inspect(saved))
        self.assertEqual(result["paragraphs"][1]["text"], "Due: 2026-08-15.")
        self.assertEqual(result["paragraphs"][4]["text"], "Due: 2027-09-16.")
        self.assertEqual(result["sections"][0]["header"], "Notes")
        self.assertEqual(result["images"], view["images"])
        reopened = parts(saved)
        updated = ET.fromstring(reopened.pop("word/document.xml"))
        contents.pop("word/document.xml")
        self.assertEqual(reopened, contents)
        second.find(w+"r/"+w+"t").text = "Due: 2027-"
        bold.find(w+"t").text = "09-16."
        self.assertEqual(ET.tostring(updated), ET.tostring(document))
        self.assertIn("2027-09-16", apple_read(saved))
        self.assertNotIn("2027-09-16", apple_read(original))
        try:
            from docx import Document
        except ImportError:
            return
        reader = Document(io.BytesIO(saved))
        self.assertEqual(reader.paragraphs[4].text, "Due: 2027-09-16.")
        self.assertTrue(reader.paragraphs[4].runs[1].bold)
        self.assertEqual(len(reader.inline_shapes), 1)
        self.assertEqual(reader.sections[0].header.paragraphs[0].text, "Notes")


if __name__ == "__main__":
    unittest.main()
