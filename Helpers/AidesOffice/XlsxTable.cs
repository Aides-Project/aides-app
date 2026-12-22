using System.Globalization;
using System.Text.Json;
using System.Xml.Linq;

internal sealed partial class Xlsx
{
    private void Trim(Sheet sheet, Area area)
    {
        var changed = new List<Point>();
        foreach (var p in area.Points())
        {
            Spend();
            if (!sheet.Cells.TryGetValue(p, out var cell)) continue;
            if ((string?)cell.Attribute("t") is not ("inlineStr" or "s")) continue;
            var text = Read(sheet, p).value;
            Spend(text.Length);
            if (text.Trim() == text) continue;
            var item = cell.Element(S + "is") ??
                Part(Optional("sharedStrings")!).Elements(S + "si").ElementAt(int.Parse(cell.Element(S + "v")!.Value));
            if (item.Elements().Any(e => e.Name != S + "t")) throw new UnauthorizedAccessException();
            Cell(sheet, p).RemoveNodes();
            Inline(cell, text.Trim());
            changed.Add(p);
        }
        if (changed.Count > 0) changes.Add(new(sheet.Name, Bounds(changed), "trim"));
    }

    private void Sort(Sheet sheet, Area area, int column, bool descending)
    {
        if (!area.Includes(column)) throw new InvalidDataException();
        // Moving just part of a logical row corrupts records. Also decline to move
        // anchor-dependent content such as formulas, comments, drawings or filters.
        if (sheet.Root.Elements().Any(e => e.Name.LocalName is not ("dimension" or "sheetPr" or "sheetViews"
            or "sheetFormatPr" or "cols" or "sheetData" or "pageMargins" or "pageSetup" or "printOptions")) ||
            sheet.Cells.Values.Any(c => c.Element(S + "f") != null))
            throw new UnauthorizedAccessException();
        Spend(sheet.Cells.Count);
        if (sheet.Cells.Keys.Any(p => p.Row >= area.Start.Row && p.Row <= area.End.Row && !area.Includes(p.Col)))
            throw new InvalidDataException();
        var rows = new List<(XElement row, decimal number, string text)>();
        string? kind = null;
        for (int n = area.Start.Row; n <= area.End.Row; n++)
        {
            var row = sheet.Rows[n];
            if (row.Elements().Any(e => e.Name != S + "c") || (bool?)row.Attribute("hidden") == true)
                throw new UnauthorizedAccessException();
            var key = Read(sheet, new(n, column));
            Spend(key.value.Length + 1);
            string type = key.type == "money" ? "number" : key.type;
            kind ??= type;
            if (type != kind || type is not ("date" or "number" or "text")) throw new InvalidDataException();
            rows.Add((row, type == "number" ? Number(key.value) : 0, key.value));
        }
        var sorted = (kind == "number"
            ? descending ? rows.OrderByDescending(r => r.number) : rows.OrderBy(r => r.number)
            : descending ? rows.OrderByDescending(r => r.text, StringComparer.Ordinal)
                         : rows.OrderBy(r => r.text, StringComparer.Ordinal)).ToArray();
        if (rows.SequenceEqual(sorted)) return;

        foreach (var item in rows)
            foreach (var c in item.row.Elements(S + "c")) sheet.Cells.Remove(Point.Parse(Attr(c, "r")));
        for (int i = 0; i < sorted.Length; i++)
        {
            var row = new XElement(sorted[i].row);
            int index = i + area.Start.Row;
            row.SetAttributeValue("r", index);
            sheet.Rows[index].ReplaceWith(row);
            sheet.Rows[index] = row;
            foreach (var c in row.Elements(S + "c"))
            {
                var point = new Point(index, Point.Parse(Attr(c, "r")).Col);
                c.SetAttributeValue("r", point.ToString());
                sheet.Cells.Add(point, c);
            }
        }
        changes.Add(new(sheet.Name, $"{area.Start}:{area.End}", "sort"));
    }

    private void Summary(string name, JsonElement edit)
    {
        int date = Column(Text(edit, "date")), category = Column(Text(edit, "category")),
            amount = Column(Text(edit, "amount"));
        if (date == category || date == amount || category == amount) throw new InvalidDataException();
        Calculate();
        var totals = new SortedDictionary<string, decimal>(StringComparer.Ordinal);
        var seen = new HashSet<(Sheet, int)>();
        string? moneyFormat = null;
        foreach (var source in edit.GetProperty("sources").EnumerateArray())
        {
            Fields(source, "sheet", "range");
            var sheet = sheets[Text(source, "sheet")];
            var area = Area.Parse(Text(source, "range"));
            if (!area.Includes(date) || !area.Includes(category) || !area.Includes(amount))
                throw new InvalidDataException();
            for (int row = area.Start.Row; row <= area.End.Row; row++)
            {
                if (!seen.Add((sheet, row))) throw new InvalidDataException();
                var day = Read(sheet, new(row, date));
                var label = Read(sheet, new(row, category));
                var cost = Read(sheet, new(row, amount));
                if (day.type != "date" || day.value.Length < 10 ||
                    !DateOnly.TryParseExact(day.value[..10], "yyyy-MM-dd", CultureInfo.InvariantCulture,
                        DateTimeStyles.None, out _) ||
                    label.type != "text" || string.IsNullOrWhiteSpace(label.value) ||
                    cost.type is not ("money" or "number") || cost.status == "pending") throw new InvalidDataException();
                // Do not silently combine visibly different currencies.
                if (cost.type == "money")
                {
                    moneyFormat ??= cost.format;
                    if (moneyFormat != cost.format) throw new InvalidDataException();
                }
                Spend(label.value.Length + 1);
                string key = day.value[..7] + " / " + label.value;
                totals[key] = totals.GetValueOrDefault(key) + Number(cost.value);
            }
        }
        if (totals.Count is 0 or > 4096) throw new InvalidDataException();
        var target = AddSheet(name);
        Inline(Cell(target, new(1, 1)), "Month / category");
        Inline(Cell(target, new(1, 2)), "Total");
        int last = 1;
        foreach (var (key, sum) in totals)
        {
            Inline(Cell(target, new(++last, 1)), key);
            Cell(target, new(last, 2)).Add(new XElement(S + "v", Numeric(sum)));
        }
        changes.Add(new(name, $"A1:B{last}", "summary"));
    }
}
