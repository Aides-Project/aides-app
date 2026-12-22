using DocumentFormat.OpenXml.Packaging;
using DocumentFormat.OpenXml;
using System.Globalization;
using System.Text.Json;
using System.Xml.Linq;
using S = DocumentFormat.OpenXml.Spreadsheet;

internal sealed partial class Pptx
{
    private XElement Frame(string label, XNamespace format, XElement payload) =>
        new(P + "graphicFrame", Props("GraphicFrame", 3, label),
            Transform(P, width * .05, height * .24, width * .90, height * .68),
            new XElement(A + "graphic", new XElement(A + "graphicData",
                new XAttribute("uri", format.NamespaceName), payload)));

    private XElement Table(JsonElement data)
    {
        if (data.GetArrayLength() is < 1 or > 24 || data[0].GetArrayLength() is < 1 or > 10)
            throw new FormatLimitException();
        int columns = data[0].GetArrayLength();
        int cellWidth = (int)(width * .90 * Unit / columns);
        int cellHeight = (int)(height * .68 * Unit / data.GetArrayLength());
        var table = new XElement(A + "tbl", new XElement(A + "tblPr", new XAttribute("firstRow", 1)),
            new XElement(A + "tblGrid", Enumerable.Range(0, columns).Select(_ =>
                new XElement(A + "gridCol", new XAttribute("w", cellWidth)))));
        int i = 0;
        foreach (var row in data.EnumerateArray())
        {
            if (row.GetArrayLength() != columns) throw new InvalidDataException();
            string color = i == 0 ? "D2E3F8" : i % 2 == 0 ? "EEF4FA" : "FFFFFF";
            var line = new XElement(A + "tr", new XAttribute("h", cellHeight));
            foreach (var field in row.EnumerateArray())
            {
                var body = Body(A, Value(field), 16);
                foreach (var style in body.Descendants(A + "rPr"))
                    style.Add(new XAttribute("b", i == 0 ? 1 : 0), new XElement(A + "solidFill",
                        new XElement(A + "srgbClr", new XAttribute("val", "162538"))));
                line.Add(new XElement(A + "tc", body, new XElement(A + "tcPr",
                    new XElement(A + "solidFill", new XElement(A + "srgbClr", new XAttribute("val", color))))));
            }
            table.Add(line);
            i++;
        }
        return Frame("Table", "http://schemas.openxmlformats.org/drawingml/2006/table", table);
    }

    private static byte[] Workbook(string[] labels, string[] numbers)
    {
        using var buffer = new MemoryStream();
        using (var book = SpreadsheetDocument.Create(buffer, SpreadsheetDocumentType.Workbook))
        {
            var root = book.AddWorkbookPart();
            var sheet = root.AddNewPart<WorksheetPart>();
            var data = new S.SheetData();
            sheet.Worksheet = new S.Worksheet(data);
            root.Workbook = new S.Workbook(new S.Sheets(new S.Sheet
                { Name = "Data", SheetId = 1, Id = root.GetIdOfPart(sheet) }));
            for (int i = 0; i < labels.Length; i++)
            {
                var category = new S.Cell(new S.InlineString(new S.Text(labels[i])
                    { Space = SpaceProcessingModeValues.Preserve }))
                    { CellReference = $"A{i+1}", DataType = S.CellValues.InlineString };
                var number = new S.Cell(new S.CellValue(numbers[i]))
                    { CellReference = $"B{i+1}", DataType = S.CellValues.Number };
                data.AppendChild(new S.Row(category, number) { RowIndex = (uint)i + 1 });
            }
        }
        var output = buffer.ToArray();
        OfficeSafety.Check("xlsx", output, validate: true);
        return output;
    }

    private static string Formula(string column, int count) => $"Data!${column}$1:${column}${count}";

    private XElement Chart(string owner, JsonElement input)
    {
        Fields(input, "title", "labels", "values");
        static string Label(JsonElement value)
        {
            string s = Value(value);
            if (string.IsNullOrWhiteSpace(s) || s.Length > 256 || s.Contains('\n')) throw new InvalidDataException();
            return s;
        }
        string title = Label(input.GetProperty("title"));
        var categories = input.GetProperty("labels");
        var series = input.GetProperty("values");
        if (categories.GetArrayLength() is < 1 or > 64) throw new FormatLimitException();
        if (series.GetArrayLength() != categories.GetArrayLength()) throw new InvalidDataException();
        string[] labels = categories.EnumerateArray().Select(Label).ToArray();
        string[] numbers = series.EnumerateArray().Select(v =>
            v.GetDecimal().ToString(CultureInfo.InvariantCulture)).ToArray();

        string chart = Allocate("ppt/charts/chart", ".xml", Office + "drawingml.chart+xml");
        string book = Allocate("ppt/embeddings/data", ".xlsx", Office + "spreadsheetml.sheet");
        added.Add(book, Workbook(labels, numbers));
        static XElement Val(string key, object value) => new(C + key, new XAttribute("val", value));
        static XElement Axis(string tag, int id, int other, string side) => new(C + tag, Val("axId", id),
            new XElement(C + "scaling", Val("orientation", "minMax")), Val("delete", 0),
            Val("axPos", side), Val("tickLblPos", "nextTo"), Val("crossAx", other), Val("crosses", "autoZero"));
        static XElement Data(string type, string column, string[] values) => new(C + (type + "Ref"),
            new XElement(C + "f", Formula(column, values.Length)),
            new XElement(C + (type + "Cache"), Val("ptCount", values.Length),
                values.Select((v, i) => new XElement(C + "pt", new XAttribute("idx", i), new XElement(C + "v", v)))));
        var heading = new XElement(C + "title", new XElement(C + "tx", new XElement(C + "rich",
            new XElement(A + "bodyPr"), new XElement(A + "lstStyle"),
            new XElement(A + "p", new XElement(A + "r", new XElement(A + "t", title))))));
        var bars = new XElement(C + "barChart", Val("barDir", "col"), Val("grouping", "clustered"),
            new XElement(C + "ser", Val("idx", 0), Val("order", 0),
                new XElement(C + "cat", Data("str", "A", labels)), new XElement(C + "val", Data("num", "B", numbers))),
            Val("axId", 1), Val("axId", 2));
        var plot = new XElement(C + "plotArea", bars, Axis("catAx", 1, 2, "b"), Axis("valAx", 2, 1, "l"));
        Create(chart, new XElement(C + "chartSpace", Ns("c", C), Ns("a", A), Ns("r", R),
            new XElement(C + "chart", heading, plot),
            new XElement(C + "externalData", new XAttribute(R + "id", Connect(chart, "package", book)),
                Val("autoUpdate", 0))));
        return Frame("Column chart", C, new XElement(C + "chart", Ns("c", C),
            new XAttribute(R + "id", Connect(owner, "chart", chart))));
    }

    // Verify our one-series chart profile after reopening. Never follow an
    // external source or advertise unverifiable cached values as current.
    private string? ReadSeries(string path, XElement chart)
    {
        if (chart.Element(C + "externalData") is not { } external) return null;
        string workbook = Target(path, external, "package");
        if (!workbook.StartsWith("ppt/embeddings/data", StringComparison.Ordinal) ||
            !workbook.EndsWith(".xlsx", StringComparison.Ordinal)) return null;
        if ((string?)external.Element(C + "autoUpdate")?.Attribute("val") != "0") throw new InvalidDataException();
        using var file = source.GetEntry(workbook)!.Open();
        using var buffer = new MemoryStream();
        file.CopyTo(buffer);
        buffer.Position = 0;
        using var book = SpreadsheetDocument.Open(buffer, true, new OpenSettings { AutoSave = false });
        var root = book.WorkbookPart!;
        var sheet = root.Workbook!.Descendants<S.Sheet>().Single();
        if (sheet.Name?.Value != "Data") throw new InvalidDataException();
        var data = ((WorksheetPart)root.GetPartById(sheet.Id!)).Worksheet!.Descendants<S.Row>().ToArray();
        if (data.Length is < 1 or > 64) throw new FormatLimitException();
        string[] Values(string type, string column)
        {
            var reference = chart.Descendants(C + (type + "Ref")).Single();
            if (reference.Element(C + "f")?.Value != Formula(column, data.Length)) throw new InvalidDataException();
            var cache = reference.Element(C + (type + "Cache"))!;
            if ((int?)cache.Element(C + "ptCount")?.Attribute("val") != data.Length) throw new InvalidDataException();
            return cache.Elements(C + "pt").Select((point, i) => (int?)point.Attribute("idx") == i
                ? point.Element(C + "v")!.Value : throw new InvalidDataException()).ToArray();
        }
        string[] labels = Values("str", "A"), numbers = Values("num", "B");
        if (labels.Length != data.Length || numbers.Length != data.Length) throw new InvalidDataException();
        for (int i = 0; i < data.Length; i++)
        {
            var cells = data[i].Elements<S.Cell>().ToArray();
            if (cells.Length != 2 || cells.Any(c => c.CellFormula != null) ||
                cells[0].CellReference?.Value != $"A{i+1}" || cells[1].CellReference?.Value != $"B{i+1}" ||
                cells[0].InlineString?.InnerText != labels[i] || cells[1].CellValue?.Text != numbers[i])
                throw new InvalidDataException();
        }
        return string.Join("\n", labels.Zip(numbers, (a,b) => a + "\t" + b));
    }
}
