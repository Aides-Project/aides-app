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
from openpyxl.styles import Font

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
    # Default openpyxl font emits sz after name, which fails SDK 3.5.1 validation.
    wb._fonts[0] = Font(name="Calibri")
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


def write(address, value, kind="number", sheet="Work"):
    return dict(op="set", sheet=sheet, address=address, type=kind, value=value)


def typed(value, kind="text"):
    return dict(type=kind, value=value)


class WriteTests(unittest.TestCase):
    def test_blank(self):
        _, data = invoke(edits=[])
        self.assertEqual(load_workbook(BytesIO(data)).sheetnames, ["Sheet1"])

    def test_creation(self):
        _, data = invoke(edits=[dict(op="addSheet", sheet="Work"),
                                dict(op="append", sheet="Work", rows=[[typed(2, "number")], [typed(3, "number")]]),
                                write("A3", "=SUM(A1:A2)", "formula"), write("B1", "=2+3", "text"),
                                write("C1", "2025-04-30", "date"), write("D1", 7.25, "money")])
        tab = load_workbook(BytesIO(data)).active
        self.assertEqual(tab["B1"].data_type, "s")
        self.assertEqual(tab["B1"].value, "=2+3")
        self.assertEqual(tab["A3"].value, "=SUM(A1:A2)")
        self.assertEqual(tab["C1"].value, datetime(2025, 4, 30))
        self.assertEqual(tab["D1"].value, 7.25)
        self.assertEqual(load_workbook(BytesIO(data), data_only=True).active["A3"].value, 5)

    def test_template(self):
        raw = workbook()
        _, data = invoke(raw, edits=[write("A2", 7)])
        self.assertEqual(load_workbook(BytesIO(data)).active["C1"].value, "=AVERAGE(A1:A2)")
        wb = load_workbook(BytesIO(data), data_only=True)
        self.assertEqual(wb.active["A3"].value, 9)
        self.assertEqual(wb.active["B1"].value, 10)
        self.assertIsNone(wb.active["C1"].value)
        self.assertIsNone(wb.active["D1"].value)
        self.assertEqual(wb["日期"]["B1"].value, "00027")
        self.assertEqual(wb["日期"]["A1"].value, datetime(2025, 4, 30))
        copy = parts(data)
        self.assertEqual([name for name, part in parts(raw).items() if part != copy[name]], [first])
        self.assertEqual(invoke(data, range="A3")[0]["cells"][0]["value"], "9")

    def test_bad_writes(self):
        for formula in ["A3", "B1", "SQL.REQUEST(1)", "FOO(5)", "A1/0", "2;3", "1&1", "SUM(A1:A1048576)"]:
            invoke(workbook(), edits=[write("A3", formula, "formula")], reject="invalid")
        invoke(workbook(protect=True), edits=[write("A2", 7)], reject="denied")
        invoke(workbook(), edits=[write("A2", "7")], reject="invalid")
        invoke(workbook(), edits=[write("Z99", "string", "bogus")], reject="invalid")
        invoke(workbook(), edits=[dict(op="addSheet", sheet="work")], reject="invalid")
        invoke(workbook(), edits=[dict(op="addSheet", sheet="bad/sheet")], reject="invalid")
        invoke(workbook(), edits=[dict(op="run", sheet="Work")], reject="invalid")
        invoke(workbook(), edits=[write("A1", 1)] * 129, reject="limit")


class TableTests(unittest.TestCase):
    @staticmethod
    def expenses():
        def row(day, label, amount):
            return [typed(day, "date"), typed(label), typed(amount, "money")]
        return [dict(op="addSheet", sheet="East"),
                dict(op="append", sheet="East", rows=[row("2025-04-30", " Tea ", 1.25),
                                                        row("2025-05-01", "Tea", 2),
                                                        row("2025-04-11", "Rice", 1.5)]),
                dict(op="trim", sheet="East", range="B1:B3"),
                dict(op="sort", sheet="East", range="A1:C3", column="C", descending=True),
                dict(op="addSheet", sheet="West"),
                dict(op="append", sheet="West", rows=[row("2025-04-15", "Tea", 0.75)])]

    def test_clean_sort(self):
        view, data = invoke(edits=self.expenses(), range="A1:C3", filter=dict(column="B", equals="Tea"))
        self.assertEqual([cell["address"] for cell in view["cells"]], ["A1", "B1", "C1", "A3", "B3", "C3"])
        self.assertEqual(list(load_workbook(BytesIO(data)).active.values),
                         [(datetime(2025, 5, 1), "Tea", 2), (datetime(2025, 4, 11), "Rice", 1.5),
                          (datetime(2025, 4, 30), "Tea", 1.25)])

    def test_chart(self):
        _, source = invoke(edits=self.expenses())
        summary = dict(op="summary", sheet="Q2's", date="A", category="B", amount="C",
                       sources=[dict(sheet="East", range="A1:C3"), dict(sheet="West", range="A1:C1")])
        chart = dict(op="chart", sheet="Q2's", range="A2:B4", title="Spend & 支出")
        view, data = invoke(source, sheet="Q2's", edits=[summary, chart])
        self.assertEqual(view["sheets"], ["East", "West", "Q2's"])
        tab = load_workbook(BytesIO(data))["Q2's"]
        self.assertEqual(list(tab.values), [("Month / category", "Total"), ("2025-04 / Rice", 1.5),
                                            ("2025-04 / Tea", 2), ("2025-05 / Tea", 2)])
        plot, = tab._charts
        self.assertEqual(plot.title.tx.rich.p[0].r[0].t, "Spend & 支出")
        self.assertEqual(plot.series[0].cat.strRef.f, "'Q2''s'!$A$2:$A$4")
        self.assertEqual(plot.series[0].val.numRef.f, "'Q2''s'!$B$2:$B$4")
        self.assertEqual(invoke(data, sheet="Q2's", range="B3")[0]["cells"][0]["value"], "2")
        before, after = parts(source), parts(data)
        self.assertEqual(sorted(k for k in before if before[k] != after[k]),
                         ["[Content_Types].xml", "xl/_rels/workbook.xml.rels", "xl/workbook.xml"])
        invoke(data, edits=[chart], reject="invalid")
        invoke(source, edits=[summary, dict(chart, range="A1:B4")], reject="invalid")
        invoke(source, edits=[dict(summary, sources=summary["sources"] * 2)], reject="invalid")

    def test_sort_guards(self):
        invoke(edits=self.expenses()[:2] + [dict(op="sort", sheet="East", column="A", range="A1:B3")],
               reject="invalid")
        invoke(workbook(), edits=[dict(op="sort", sheet="Work", column="A", range="A1:D3")], reject="denied")


class IntegrityTests(unittest.TestCase):
    def test_extension_on_edited_sheet(self):
        extension = (b'<extLst><ext uri="{B120DE71-682B-4014-990F-9604A4CEE474}">'
                     b'<sample xmlns="urn:fixture" mark="same">untouched</sample></ext></extLst>')
        source = patch(workbook(), first, b"</worksheet>", extension + b"</worksheet>")
        _, copy = invoke(source, edits=[write("A2", 7)])
        self.assertIn(extension, parts(copy)[first])

    def test_dates_and_currency_neutral_amount(self):
        edits = [write("A1", "1900-02-28", "date", "Sheet1"),
                 write("A2", "1900-03-01", "date", "Sheet1"),
                 write("B1", -1.23, "money", "Sheet1")]
        _, data = invoke(edits=edits)
        cells = invoke(data)[0]["cells"]
        self.assertEqual([(c["type"], c["value"]) for c in cells],
                         [("date", "1900-02-28"), ("money", "-1.23"), ("date", "1900-03-01")])
        self.assertNotIn("$", cells[1]["format"])
        self.assertEqual(load_workbook(BytesIO(data)).active["A2"].value, datetime(1900, 3, 1))
        _, data = invoke(data, edits=[write("A1", "=A2", "formula", "Sheet1")])
        self.assertEqual(invoke(data, range="A1")[0]["cells"][0]["value"], "1900-03-01")

    def test_formula_and_workbook_guards(self):
        for formula in ["=cmd|'demo'!A1", "=HYPERLINK(A1)", "=RTD(1)", "=[1]Sheet!A1", "=_xlfn.IMAGE(A2)"]:
            invoke(workbook(formula), reject="denied")
        invoke(workbook(), edits=[write("A1", "1+" + "(" * 98 + "1" + ")" * 98, "formula")], reject="limit")
        invoke(workbook(), edits=[write("A1", "x" * 32768, "text")], reject="limit")
        locked = patch(workbook(), "xl/workbook.xml", b"<workbookProtection", b'<workbookProtection lockStructure="1"')
        invoke(locked, edits=[write("A1", 8)], reject="denied")
        invoke(workbook(), edits=[dict(write("A2", 4), path="/unapproved")], reject="invalid")


if __name__ == "__main__":
    unittest.main()
