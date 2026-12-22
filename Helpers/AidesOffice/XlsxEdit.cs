using System.Globalization;
using System.Text.Json;
using System.Xml.Linq;

internal sealed partial class Xlsx
{
    private readonly Dictionary<(int, string), int> derivedStyles = [];

    private int Format(int original, string type)
    {
        if (derivedStyles.TryGetValue((original, type), out var existing)) return existing;
        if (stylePath == null)
        {
            stylePath = "xl/styles.xml";
            CreatePart(stylePath, DefaultStyles(), "spreadsheetml.styles+xml");
            Link(Links, "styles", "styles.xml");
            styles.Add(0);
        }
        var root = Edit(stylePath);
        var list = root.Element(S + "cellXfs") ?? throw new InvalidDataException();
        int id = 0;
        if (type is "date" or "money")
        {
            string code = type == "date" ? "yyyy-mm-dd" : AmountFormat;
            id = formats.FirstOrDefault(kv => kv.Value == code).Key;
            if (id == 0)
            {
                var custom = root.Element(S + "numFmts");
                if (custom == null) root.AddFirst(custom = new XElement(S + "numFmts"));
                id = 164;
                while (formats.ContainsKey(id) || styles.Contains(id)) id++;
                formats.Add(id, code);
                custom.Add(new XElement(S + "numFmt", new XAttribute("numFmtId", id), new XAttribute("formatCode", code)));
                custom.SetAttributeValue("count", custom.Elements(S + "numFmt").Count());
            }
        }
        var xf = new XElement(list.Elements(S + "xf").ElementAt(original));
        xf.SetAttributeValue("numFmtId", id);
        xf.SetAttributeValue("applyNumberFormat", 1);
        list.Add(xf);
        styles.Add(id);
        list.SetAttributeValue("count", styles.Count);
        return derivedStyles[(original, type)] = styles.Count - 1;
    }

    private Sheet Writable(string name)
    {
        var sheet = sheets[name];
        if (sheet.Protected || sheet.Root.Elements().Any(e => e.Name.LocalName is
            "mergeCells" or "tableParts" or "protectedRanges" or "dataValidations" or "scenarios"))
            throw new UnauthorizedAccessException();
        dirty.Add(sheet.Path);
        return sheet;
    }

    private XElement Cell(Sheet sheet, Point p)
    {
        Spend();
        if (p.Row > 1048576 || p.Col > 16384) throw new FormatLimitException();
        if (sheet.Cells.TryGetValue(p, out var cell))
        {
            if (cell.Element(S + "f")?.HasAttributes == true ||
                cell.Attribute("cm") != null || cell.Attribute("vm") != null ||
                cell.Elements().Any(x => x.Name.LocalName is not ("v" or "is" or "f")))
                throw new UnauthorizedAccessException();
            return cell;
        }
        if (++cellCount > 50000) throw new FormatLimitException();
        if (!sheet.Rows.TryGetValue(p.Row, out var row))
        {
            row = new XElement(S + "row", new XAttribute("r", p.Row));
            if (sheet.Data.LastNode is XElement last && last.Name == S + "row" && (int)last.Attribute("r")! < p.Row)
                sheet.Data.Add(row);
            else if (sheet.Data.Elements(S + "row").FirstOrDefault(r => (int)r.Attribute("r")! > p.Row) is { } nextRow)
                nextRow.AddBeforeSelf(row);
            else sheet.Data.Add(row);
            sheet.Rows.Add(p.Row, row);
        }
        row.Attribute("spans")?.Remove();
        cell = new XElement(S + "c", new XAttribute("r", p.ToString()));
        if (row.LastNode is XElement tail && tail.Name == S + "c" && Point.Parse(Attr(tail, "r")).Col < p.Col)
            row.Add(cell);
        else if (row.Elements().FirstOrDefault(e => e.Name != S + "c" || Point.Parse(Attr(e, "r")).Col > p.Col) is { } next)
            next.AddBeforeSelf(cell);
        else row.Add(cell);
        sheet.Cells.Add(p, cell);
        return cell;
    }

    private static void Inline(XElement cell, string text)
    {
        if (text.Length > 32767) throw new FormatLimitException();
        cell.SetAttributeValue("t", "inlineStr");
        cell.Add(new XElement(S + "is", new XElement(S + "t",
            new XAttribute(XNamespace.Xml + "space", "preserve"), text)));
    }

    private void Set(Sheet sheet, Point p, JsonElement edit)
    {
        var cell = Cell(sheet, p);
        string type = Text(edit, "type");
        var value = edit.GetProperty("value");
        var current = Style(cell).type;
        if ((type is "date" or "money" or "number") && type != current)
            cell.SetAttributeValue("s", Format((int?)cell.Attribute("s") ?? 0, type));
        cell.RemoveNodes();
        cell.Attribute("t")?.Remove();
        written.Remove(cell);
        switch (type)
        {
            case "text":
                Inline(cell, Text(edit, "value"));
                break;
            case "formula":
                string formula = Text(edit, "value");
                if (formula.StartsWith('=')) formula = formula[1..];
                if (formula.Length is < 1 or > 512) throw new InvalidDataException();
                cell.Add(new XElement(S + "f", formula));
                written.Add(cell);
                break;
            case "date":
                var date = DateTime.ParseExact(Text(edit, "value"), "yyyy-MM-dd", CultureInfo.InvariantCulture);
                if (date.Year < 1900 || date < Epoch) throw new InvalidDataException();
                var serial = (date - Epoch).Days;
                if (!date1904 && serial < 61) serial--;
                cell.Add(new XElement(S + "v", serial));
                break;
            case "number":
            case "money":
                cell.Add(new XElement(S + "v", Numeric(value.GetDecimal())));
                break;
            default: throw new InvalidDataException();
        }
    }

    private void Append(Sheet sheet, JsonElement rows)
    {
        int row = sheet.Cells.Keys.Select(p => p.Row).DefaultIfEmpty().Max();
        int start = row + 1, width = 0;
        foreach (var values in rows.EnumerateArray())
        {
            int col = 0;
            row++;
            foreach (var edit in values.EnumerateArray())
            {
                Fields(edit, "type", "value");
                Set(sheet, new(row, ++col), edit);
            }
            if (col == 0) throw new InvalidDataException();
            width = Math.Max(width, col);
        }
        if (width == 0) throw new InvalidDataException();
        changes.Add(new(sheet.Name, $"A{start}:{Letters(width)}{row}", "append"));
    }

    private void Apply(JsonElement parameters)
    {
        var edits = parameters.TryGetProperty("edits", out var array) ? array.EnumerateArray().ToList() : [];
        if (edits.Count > 128) throw new FormatLimitException();
        // This engine cannot update dependent chart/pivot caches or shared formula
        // ranges. Never return a workbook that presents their old values as current.
        if (locked || Optional("calcChain") != null || hasDependentCaches ||
            sheets.Values.Any(s => s.Cells.Values.Any(c => c.Element(S + "f")?.HasAttributes == true)))
            throw new UnauthorizedAccessException();
        if (sheets.Count == 0 && (edits.Count == 0 || Text(edits[0], "op") != "addSheet")) AddSheet("Sheet1");
        foreach (var edit in edits)
        {
            string op = Text(edit, "op"), name = Text(edit, "sheet");
            switch (op)
            {
                case "addSheet":
                    Fields(edit, "op", "sheet");
                    AddSheet(name);
                    break;
                case "set":
                    Fields(edit, "op", "sheet", "address", "type", "value");
                    var p = Point.Parse(Text(edit, "address"));
                    Set(Writable(name), p, edit);
                    changes.Add(new(name, p.ToString(), op));
                    break;
                case "append":
                    Fields(edit, "op", "sheet", "rows");
                    Append(Writable(name), edit.GetProperty("rows"));
                    break;
                case "trim":
                    Fields(edit, "op", "sheet", "range");
                    Trim(Writable(name), Area.Parse(Text(edit, "range")));
                    break;
                case "sort":
                    Fields(edit, "op", "sheet", "range", "column", "descending");
                    Sort(Writable(name), Area.Parse(Text(edit, "range")), Column(Text(edit, "column")),
                        edit.TryGetProperty("descending", out var desc) && desc.GetBoolean());
                    break;
                case "summary":
                    Fields(edit, "op", "sheet", "sources", "date", "category", "amount");
                    Summary(name, edit);
                    break;
                case "chart":
                    Fields(edit, "op", "sheet", "range", "title");
                    Chart(Writable(name), Area.Parse(Text(edit, "range")), Text(edit, "title"));
                    break;
                default: throw new InvalidDataException();
            }
        }
        Calculate();
        UpdateCaches();
    }
}
