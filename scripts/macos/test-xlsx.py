"""Offline XLSX interoperability. Run with openpyxl 3.1.5 and /path/to/AidesOffice."""
from datetime import datetime
from io import BytesIO
import json
from pathlib import Path
import struct
import subprocess
import sys
import unittest
from zipfile import ZipFile, ZIP_DEFLATED

from openpyxl import Workbook, load_workbook

binary = Path(sys.argv.pop(1)).resolve(strict=True)
first = "xl/worksheets/sheet1.xml"


def invoke(source=None, reject=None, **params):
    transform = "edits" in params
    header = json.dumps(dict(profile="xlsx", action="transform" if transform else "inspect",
                             hasSource=source is not None, params=params,
                             sizes=[] if source is None else [len(source)])).encode()
    raw = subprocess.check_output([binary], input=struct.pack(">I", len(header)) + header + (source or b""),
                                  env={"DOTNET_EnableDiagnostics": "0"}, timeout=15, cwd="/")
    size, = struct.unpack(">I", raw[:4])
    response = json.loads(raw[4:4+size])
    data = raw[4+size:]
    if reject:
        assert response == {"error": reject} and not data, response
        return
    assert response.get("size") == len(data) and bool(data) == transform, response
    return response["result"], data


def workbook(formula="=SUM(A1:A2)", protect=False):
    wb = Workbook()
    tab = wb.active
    tab.title = "Work"
    tab["A1"], tab["A2"], tab["A3"] = 2, 3, formula
    tab["B1"] = "=(A3*2+4)/2-1"
    tab["C1"] = "=AVERAGE(A1:A2)"
    tab["D1"] = "=C1+1"
    tab.protection.sheet = protect
    other = wb.create_sheet("日期")
    other.append([datetime(2025, 4, 30), "00027", 3.5])
    other["C1"].number_format = '"$"#,##0.00'
    data = BytesIO()
    wb.save(data)
    empty = next(v for v in (b"<v />", b"<v></v>", b"<v/>") if v in parts(data.getvalue())[first])
    return patch(data.getvalue(), first, empty, b"<v>777</v>")


def parts(source):
    with ZipFile(BytesIO(source)) as archive:
        assert archive.testzip() is None
        return {k: archive.read(k) for k in archive.namelist()}


def patch(source, path, before, after):
    files = parts(source)
    assert before in files[path]
    files[path] = files[path].replace(before, after)
    data = BytesIO()
    with ZipFile(data, "w", ZIP_DEFLATED) as archive:
        for k, v in files.items():
            archive.writestr(k, v)
    return data.getvalue()


class ReadTests(unittest.TestCase):
    def test_typed(self):
        view, _ = invoke(workbook(), sheet="日期", range="A1:C1", filter=dict(column="B", equals="00027"))
        self.assertEqual(view["sheets"], ["Work", "日期"])
        self.assertEqual([(c["type"], c["value"]) for c in view["cells"]],
                         [("date", "2025-04-30"), ("text", "00027"), ("money", "3.5")])
        view, _ = invoke(workbook(), range="B1:D1", filter=dict(column="C", equals="777"))
        self.assertFalse(view["cells"])

    def test_recompute(self):
        view, _ = invoke(workbook())
        self.assertEqual(view["pending"], 2)
        cells = {c["address"]: c for c in view["cells"]}
        self.assertEqual(cells["A3"]["value"], "5")
        self.assertEqual(cells["B1"]["value"], "6")
        for name in ("C1", "D1"):
            self.assertEqual(cells[name]["status"], "pending")
            self.assertEqual(cells[name]["value"], "")

    def test_reject(self):
        data = workbook()
        invoke(workbook("=B1"), reject="invalid")
        invoke(data, path="/not/a/file", reject="invalid")
        invoke(data, range="A1:A2049", reject="limit")
        invoke(data, range="A0", reject="invalid")
        invoke(data, range="XFE1", reject="invalid")
        invoke(data, range="A1", filter=dict(column="B", equals="x"), reject="invalid")
        invoke(data, sheet="Absent", reject="invalid")
        invoke(workbook('=WEBSERVICE("https://invalid.example")'), reject="denied")
        invoke(patch(data, "[Content_Types].xml", b"spreadsheetml.sheet.main", b"ms-excel.sheet.macroEnabled.main"),
               reject="denied")
        invoke(patch(data, "xl/_rels/workbook.xml.rels", b"sheet1.xml", b"sheet9.xml"), reject="invalid")
        invoke(b"\xd0\xcf\x11\xe0", reject="invalid")


if __name__ == "__main__":
    unittest.main()
