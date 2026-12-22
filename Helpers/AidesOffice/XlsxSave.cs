using DocumentFormat.OpenXml.Packaging;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Xml.Linq;

internal sealed partial class Xlsx
{
    private readonly HashSet<string> dirty = [];
    private static byte[] Empty()
    {
        using var buffer = new MemoryStream();
        using (var document = SpreadsheetDocument.Create(buffer, DocumentFormat.OpenXml.SpreadsheetDocumentType.Workbook))
        {
            var book = document.AddWorkbookPart();
            book.Workbook = new DocumentFormat.OpenXml.Spreadsheet.Workbook(
                new DocumentFormat.OpenXml.Spreadsheet.Sheets());
            // Start with standard styles so new cells and subsequently added number
            // formats share a stable zero index in every independent reader.
            var style = book.AddNewPart<WorkbookStylesPart>();
            using var stream = style.GetStream(FileMode.Create);
            DefaultStyles().Save(stream);
        }
        return buffer.ToArray();
    }

    private static XElement DefaultStyles() => XElement.Parse("""
        <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts>
          <fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>
          <borders count="1"><border/></borders>
          <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
          <cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs>
          <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
        </styleSheet>
        """);

    private XElement Edit(string path)
    {
        dirty.Add(path);
        return Part(path);
    }

    private bool Exists(string path) => loaded.ContainsKey(path) || archive!.GetEntry(path) != null;

    private void CreatePart(string path, XElement root, string? type = null)
    {
        if (Exists(path)) throw new InvalidDataException();
        loaded.Add(path, new XDocument(root));
        dirty.Add(path);
        if (type != null)
            Edit(Content).Add(new XElement(Types + "Override", new XAttribute("PartName", "/" + path),
                new XAttribute("ContentType", "application/vnd.openxmlformats-officedocument." + type)));
    }

    private string Link(string links, string type, string target)
    {
        if (!Exists(links)) CreatePart(links, new XElement(Rel + "Relationships"));
        var root = Edit(links);
        int id = 1;
        var ids = root.Elements().Select(e => Attr(e, "Id")).ToHashSet();
        while (ids.Contains("rId" + id)) id++;
        root.Add(new XElement(Rel + "Relationship", new XAttribute("Id", "rId" + id),
            new XAttribute("Type", R.NamespaceName + "/" + type), new XAttribute("Target", target)));
        return "rId" + id;
    }

    private Sheet AddSheet(string name)
    {
        if (name.Length is 0 or > 31 || name.Trim() != name || name.Any(char.IsControl) ||
            name.StartsWith('\'') || name.EndsWith('\'') || name.IndexOfAny(['\\', '/', '?', '*', '[', ']', ':']) >= 0 ||
            sheets.Keys.Contains(name, StringComparer.OrdinalIgnoreCase)) throw new InvalidDataException();
        if (sheets.Count >= 64) throw new FormatLimitException();
        int number = 1;
        while (Exists($"xl/worksheets/sheet{number}.xml")) number++;
        string path = $"xl/worksheets/sheet{number}.xml";
        var root = new XElement(S + "worksheet", new XElement(S + "sheetData"));
        CreatePart(path, root, "spreadsheetml.worksheet+xml");
        var id = Link(Links, "worksheet", path[3..]);
        var tabs = Edit(Main).Element(S + "sheets")!;
        int next = checked(tabs.Elements(S + "sheet").Select(e => (int)e.Attribute("sheetId")!).DefaultIfEmpty().Max() + 1);
        tabs.Add(new XElement(S + "sheet", new XAttribute("name", name), new XAttribute("sheetId", next),
            new XAttribute(R + "id", id)));
        var sheet = new Sheet(name, path, root);
        sheets.Add(name, sheet);
        changes.Add(new(name, "", "addSheet"));
        return sheet;
    }

    private void UpdateCaches()
    {
        foreach (var sheet in sheets.Values)
        {
            var refreshed = new List<Point>();
            foreach (var (point, value) in sheet.Values)
            {
                var cell = sheet.Cells[point];
                var cache = cell.Element(S + "v");
                string? number = value.HasValue ? Numeric(value.Value) : null;
                if (cache?.Value == number && (string?)cell.Attribute("t") is null or "n") continue;
                if (sheet.Protected) throw new UnauthorizedAccessException();
                Edit(sheet.Path);
                cache?.Remove();
                cell.Attribute("t")?.Remove();
                if (number != null) cell.Element(S + "f")!.AddAfterSelf(new XElement(S + "v", number));
                refreshed.Add(point);
            }
            if (refreshed.Count > 0) changes.Add(new(sheet.Name, Bounds(refreshed), "recalculate"));
            if (dirty.Contains(sheet.Path) && sheet.Root.Element(S + "dimension") is { } dim && sheet.Cells.Count != 0)
            {
                var old = Area.Parse(Attr(dim, "ref"), int.MaxValue);
                dim.SetAttributeValue("ref", Bounds(sheet.Cells.Keys.Append(old.Start).Append(old.End)));
            }
        }
    }

    private static string Bounds(IEnumerable<Point> points)
    {
        var low = new Point(points.Min(p => p.Row), points.Min(p => p.Col));
        var high = new Point(points.Max(p => p.Row), points.Max(p => p.Col));
        return low == high ? low.ToString() : $"{low}:{high}";
    }

    private byte[] Save()
    {
        var hashes = new Dictionary<string, byte[]>();
        using var stream = new MemoryStream();
        using (var output = new ZipArchive(stream, ZipArchiveMode.Create, true))
        {
            foreach (var entry in archive!.Entries.Where(e => !dirty.Contains(e.FullName)))
            {
                using var input = entry.Open();
                using var dest = output.CreateEntry(entry.FullName).Open();
                input.CopyTo(dest);
                using var original = entry.Open();
                hashes.Add(entry.FullName, SHA256.HashData(original));
            }
            foreach (string path in dirty)
            {
                using var dest = output.CreateEntry(path).Open();
                loaded[path].Save(dest, SaveOptions.DisableFormatting);
            }
        }
        // Re-open everything including relationships. Compare all nodes of the intended
        // edits (including extension markup) and exact uncompressed hashes elsewhere.
        byte[] data = stream.ToArray();
        using var reopened = new Xlsx(data);
        foreach (var (path, digest) in hashes)
        {
            using var input = reopened.archive!.GetEntry(path)!.Open();
            if (!SHA256.HashData(input).SequenceEqual(digest)) throw new InvalidDataException();
        }
        foreach (string path in dirty)
        {
            var xml = reopened.loaded[path];
            foreach (var (actual, expected) in xml.Descendants().Zip(loaded[path].Descendants()))
                actual.Attributes().Where(a => a.IsNamespaceDeclaration && expected.Attribute(a.Name) == null).Remove();
            if (!XNode.DeepEquals(loaded[path], xml)) throw new InvalidDataException();
        }
        return data;
    }
}
