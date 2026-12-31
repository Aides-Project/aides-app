using System.Globalization;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Xml.Linq;

internal sealed partial class Xlsx : IDisposable
{
    private static readonly XNamespace S = "http://schemas.openxmlformats.org/spreadsheetml/2006/main";
    private static readonly XNamespace R = "http://schemas.openxmlformats.org/officeDocument/2006/relationships";
    private const string Main = "xl/workbook.xml";
    private const string Links = "xl/_rels/workbook.xml.rels";
    private const string Content = "[Content_Types].xml";
    private readonly Dictionary<string, Sheet> sheets = new();
    private readonly Dictionary<int, string> formats = new()
    {
        [0] = "General", [1] = "0", [2] = "0.00", [3] = "#,##0", [4] = "#,##0.00",
        [9] = "0%", [10] = "0.00%", [14] = "mm-dd-yy", [22] = "m/d/yy h:mm", [49] = "@"
    };
    private readonly List<int> styles = [];
    private readonly List<string> strings = [];
    private readonly List<Change> changes = [];
    private readonly bool date1904;
    private readonly bool locked;
    private string? stylePath;
    private int budget = 500_000;
    private int pending;
    private int cellCount;

    internal sealed record Change(string sheet, string range, string op);
    internal sealed record Display(string address, string type, string value, string format,
                                  string formula = "", string status = "literal");

    private sealed class Sheet(string name, string path, XElement root)
    {
        internal readonly string Name = name;
        internal readonly string Path = path;
        internal readonly XElement Root = root;
        internal readonly XElement Data = root.Element(S + "sheetData") ?? throw new InvalidDataException();
        internal readonly Dictionary<int, XElement> Rows = new();
        internal readonly Dictionary<Point, XElement> Cells = new();
        internal readonly Dictionary<Point, decimal?> Values = new();
        internal bool Protected => Root.Element(S + "sheetProtection") != null;
    }

    private readonly record struct Point(int Row, int Col)
    {
        public override string ToString() => Letters(Col) + Row;
        internal static Point Parse(string value)
        {
            int split = 0;
            while (split < value.Length && char.IsAsciiLetterUpper(value[split])) split++;
            if (value.Length is < 2 or > 10 || split == value.Length || value[split] == '0' ||
                !int.TryParse(value.AsSpan(split), NumberStyles.None, null, out int row) || row is < 1 or > 1048576)
                throw new InvalidDataException();
            return new Point(row, Column(value[..split]));
        }
    }

    private static int Column(string name)
    {
        if (name.Length is < 1 or > 3 || !name.All(char.IsAsciiLetterUpper)) throw new InvalidDataException();
        int col = name.Aggregate(0, (n, c) => n * 26 + c - 'A' + 1);
        return col <= 16384 ? col : throw new InvalidDataException();
    }

    private static string Letters(int n) => n == 0 ? "" : Letters((n - 1) / 26) + (char)('A' + (n - 1) % 26);

    private readonly record struct Area(Point Start, Point End)
    {
        internal static Area Parse(string text, int limit = 50000)
        {
            string[] parts = text.Split(':');
            Point first = Point.Parse(parts[0]), last = Point.Parse(parts[^1]);
            if (parts.Length > 2 || first.Row > last.Row || first.Col > last.Col) throw new InvalidDataException();
            if ((long)(last.Row - first.Row + 1) * (last.Col - first.Col + 1) > limit) throw new FormatLimitException();
            return new Area(first, last);
        }

        internal bool Contains(Point p) => p.Row >= Start.Row && p.Row <= End.Row && Includes(p.Col);
        internal bool Includes(int col) => col >= Start.Col && col <= End.Col;
        internal IEnumerable<Point> Points()
        {
            for (int row = Start.Row; row <= End.Row; row++)
                for (int col = Start.Col; col <= End.Col; col++)
                    yield return new Point(row, col);
        }
    }

    private static void Fields(JsonElement obj, params string[] allowed)
    {
        var fields = new HashSet<string>(allowed);
        foreach (var property in obj.EnumerateObject())
            if (!fields.Remove(property.Name)) throw new InvalidDataException();
    }

    private static string Text(JsonElement obj, string key, string? fallback = null) =>
        obj.TryGetProperty(key, out var field) ? field.GetString() ?? throw new InvalidDataException()
                                              : fallback ?? throw new InvalidDataException();

    private static string Attr(XElement element, XName key) =>
        (string?)element.Attribute(key) is { Length: > 0 } value ? value : throw new InvalidDataException();

    private void Spend(int count = 1)
    {
        if ((budget -= count) < 0) throw new FormatLimitException();
    }

    private Xlsx(byte[] source)
    {
        Load(source);
        var book = Part(Main);
        if (book.Name != S + "workbook") throw new InvalidDataException();
        date1904 = (bool?)book.Element(S + "workbookPr")?.Attribute("date1904") == true;
        locked = book.Element(S + "workbookProtection")?.HasAttributes == true;
        stylePath = Optional("styles");
        if (stylePath != null)
        {
            var style = Part(stylePath);
            foreach (var format in style.Element(S + "numFmts")?.Elements(S + "numFmt") ?? [])
            {
                string code = Attr(format, "formatCode");
                if (code.Length > 1024) throw new FormatLimitException();
                formats[int.Parse(Attr(format, "numFmtId"))] = code;
            }
            foreach (var xf in style.Element(S + "cellXfs")?.Elements(S + "xf") ?? [])
                styles.Add((int?)xf.Attribute("numFmtId") ?? 0);
        }
        if (Optional("sharedStrings") is { } shared)
            strings.AddRange(Part(shared).Elements(S + "si").Select(RichText));

        var paths = new HashSet<string>();
        foreach (var tab in book.Element(S + "sheets")!.Elements(S + "sheet"))
        {
            string name = Attr(tab, "name"), path = Reference(Attr(tab, R + "id"), "worksheet");
            if (name.Length > 31 || sheets.Count >= 64) throw new FormatLimitException();
            if (!paths.Add(path) || sheets.Keys.Contains(name, StringComparer.OrdinalIgnoreCase))
                throw new InvalidDataException();
            var sheet = new Sheet(name, path, Part(path));
            sheets.Add(name, sheet);
            int previous = 0;
            foreach (var row in sheet.Data.Elements(S + "row"))
            {
                int number = int.Parse(Attr(row, "r"));
                if (number <= previous || number > 1048576) throw new InvalidDataException();
                previous = number;
                sheet.Rows.Add(number, row);
                int last = 0;
                foreach (var cell in row.Elements(S + "c"))
                {
                    if (++cellCount > 50000) throw new FormatLimitException();
                    var point = Point.Parse(Attr(cell, "r"));
                    if (point.Row != number || point.Col <= last) throw new InvalidDataException();
                    last = point.Col;
                    sheet.Cells.Add(point, cell);
                }
            }
        }
    }

    private static string RichText(XElement item) =>
        string.Concat(item.Elements().Select(e => e.Name == S + "t" ? e.Value :
            e.Name == S + "r" ? e.Element(S + "t")?.Value : null));

    private static string Numeric(decimal value) => value.ToString("0.############################");
    private static decimal Number(string value) => decimal.Parse(value, NumberStyles.Float, CultureInfo.InvariantCulture);

    // Give unlabelled amounts a distinct two-decimal format, without asserting a currency.
    private const string AmountFormat = "#,##0.00;[Red](#,##0.00);0.00";

    private (string type, string format) Style(XElement cell)
    {
        int index = (int?)cell.Attribute("s") ?? 0;
        int id = index == 0 && styles.Count == 0 ? 0 : styles[index];
        string format = formats.GetValueOrDefault(id, "builtin:" + id);
        if (id is >= 14 and <= 22 or >= 27 and <= 36 or >= 45 and <= 47 or >= 50 and <= 58 ||
            (id >= 164 && Regex.IsMatch(format, "(?i)(yy|dd|mm[/.-]|[/.-]mm)"))) return ("date", format);
        if (format == AmountFormat || id is >= 5 and <= 8 or >= 42 and <= 44 || format.IndexOfAny(['$', '€', '¥', '£', '￥']) >= 0)
            return ("money", format);
        return ("number", format);
    }

    private DateTime Epoch => date1904 ? new DateTime(1904, 1, 1) : new DateTime(1899, 12, 30);

    private Display NumericDisplay(string address, string type, decimal n, string format)
    {
        if (type != "date") return new(address, type, Numeric(n), format);
        // Excel's fictional leap day has no Gregorian equivalent.
        if (!date1904 && n is >= 60 and < 61) return new(address, "other", Numeric(n), format);
        var date = Epoch.AddDays((double)(!date1904 && n < 60 ? n + 1 : n));
        return new(address, type, date.ToString(n % 1 == 0 ? "yyyy-MM-dd" : "yyyy-MM-ddTHH:mm:ss"), format);
    }

    private Display Read(Sheet sheet, Point p)
    {
        string address = p.ToString();
        if (!sheet.Cells.TryGetValue(p, out var cell)) return new(address, "blank", "", "General");
        var (type, format) = Style(cell);
        if (cell.Element(S + "f") is { } f)
        {
            var answer = sheet.Values[p];
            if (!answer.HasValue) return new(address, type, "", format, f.Value, "pending");
            return NumericDisplay(address, type, answer.Value, format) with { formula = f.Value, status = "calculated" };
        }
        string? value = cell.Element(S + "v")?.Value;
        switch ((string?)cell.Attribute("t"))
        {
            case "inlineStr": return new(address, "text", RichText(cell.Element(S + "is")!), format);
            case "s": return new(address, "text", strings[int.Parse(value!)], format);
            case "str": return new(address, "text", value ?? "", format);
            case "b": return new(address, "boolean", System.Xml.XmlConvert.ToBoolean(value!) ? "TRUE" : "FALSE", format);
            case "d": return new(address, "date", value ?? throw new InvalidDataException(), format);
            case "e": return new(address, "error", value ?? throw new InvalidDataException(), format);
            case null or "n":
                if (string.IsNullOrEmpty(value)) return new(address, "blank", "", format);
                return NumericDisplay(address, type, Number(value), format);
            default: throw new InvalidDataException();
        }
    }

    internal sealed record SheetView(IEnumerable<string> sheets, string sheet, string range, List<Display> cells,
                                     bool @protected, int pending, List<Change> changes) : OfficeView;

    private SheetView Project(JsonElement parameters)
    {
        var sheet = sheets[Text(parameters, "sheet", sheets.Keys.First())];
        string range = Text(parameters, "range", "A1:H20");
        var area = Area.Parse(range, 2048);
        int column = 0;
        string? equals = null;
        if (parameters.TryGetProperty("filter", out var filter))
        {
            Fields(filter, "column", "equals");
            column = Column(Text(filter, "column"));
            if (!area.Includes(column)) throw new InvalidDataException();
            equals = Text(filter, "equals");
        }
        var cells = new List<Display>();
        int skip = 0;
        foreach (var p in area.Points())
        {
            if (column != 0 && p.Col == area.Start.Col && Read(sheet, new(p.Row, column)).value != equals) skip = p.Row;
            if (p.Row == skip || !sheet.Cells.ContainsKey(p)) continue;
            var cell = Read(sheet, p);
            Spend(cell.value.Length + cell.format.Length + cell.formula.Length + 1);
            cells.Add(cell);
        }
        return new SheetView(sheets.Keys, sheet.Name, range, cells, locked || sheet.Protected, pending, changes);
    }

    internal static OfficeResult Run(string action, JsonElement parameters, byte[][] files)
    {
        if (files.Length != (OfficeJob.HasSource ? 1 : 0)) throw new InvalidDataException();
        if (action == "transform")
        {
            Fields(parameters, "sheet", "range", "filter", "edits");
            using var copy = new Xlsx(OfficeJob.HasSource ? files[0] : Empty());
            copy.Apply(parameters);
            return new OfficeResult(copy.Project(parameters), copy.Save());
        }
        if (action != "inspect") throw new NotSupportedException();
        Fields(parameters, "sheet", "range", "filter");
        if (files.Length != 1 || !OfficeJob.HasSource) throw new InvalidDataException();
        using var book = new Xlsx(files[0]);
        book.Calculate();
        return new OfficeResult(book.Project(parameters));
    }
}
