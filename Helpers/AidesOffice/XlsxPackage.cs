using System.IO.Compression;
using System.Xml.Linq;

internal sealed partial class Xlsx
{
    private static readonly XNamespace Rel = "http://schemas.openxmlformats.org/package/2006/relationships";
    private static readonly XNamespace Types = "http://schemas.openxmlformats.org/package/2006/content-types";
    private readonly Dictionary<string, XDocument> loaded = new();
    private ZipArchive? archive;
    private bool hasDependentCaches;

    private XElement Part(string path)
    {
        if (!loaded.TryGetValue(path, out var doc))
        {
            if (!path.EndsWith(".xml") && !path.EndsWith(".rels")) throw new InvalidDataException();
            using var input = archive?.GetEntry(path)?.Open() ?? throw new InvalidDataException();
            doc = XDocument.Load(input, LoadOptions.PreserveWhitespace);
            loaded.Add(path, doc);
        }
        return doc.Root!;
    }

    private static string Target(string links, XElement relation)
    {
        string target = Attr(relation, "Target");
        var prefix = links == "_rels/.rels" ? "" : links[..(links.LastIndexOf("/_rels/", StringComparison.Ordinal) + 1)];
        var segments = new List<string>();
        foreach (var segment in (target.StartsWith('/') ? target[1..] : prefix + target).Split('/'))
        {
            if (segment == ".." && segments.Count > 0) segments.RemoveAt(segments.Count - 1);
            else if (segment != ".")
            {
                if (segment is "" or "..") throw new InvalidDataException();
                segments.Add(segment);
            }
        }
        return string.Join('/', segments);
    }

    private string? Optional(string type) =>
        Part(Links).Elements().SingleOrDefault(e => Attr(e, "Type") == R.NamespaceName + "/" + type) is { } rel
            ? Target(Links, rel) : null;

    private string Reference(string id, string type) => Target(Links, Part(Links).Elements().Single(e =>
        Attr(e, "Id") == id && Attr(e, "Type") == R.NamespaceName + "/" + type));

    private void Load(byte[] data)
    {
        archive = new ZipArchive(new MemoryStream(data, false));
        foreach (var entry in archive.Entries)
        {
            string path = entry.FullName;
            if (path.EndsWith(".rels"))
            {
                var links = Part(path);
                if (links.Name != Rel + "Relationships") throw new InvalidDataException();
                var ids = new HashSet<string>();
                foreach (var link in links.Elements())
                    if (link.Name != Rel + "Relationship" || !ids.Add(Attr(link, "Id")) ||
                        archive.GetEntry(Target(path, link)) == null)
                        throw new InvalidDataException();
            }
            if (!path.EndsWith(".xml")) continue;
            // Also inspect formulas stored outside cells (names, table formulas, validation, charts).
            foreach (var e in Part(path).DescendantsAndSelf())
            {
                if (e.Name == C + "numCache" || e.Name == C + "strCache" || e.Name == C + "multiLvlStrCache" ||
                    e.Name == S + "pivotCacheDefinition" || e.Name == S + "pivotTableDefinition")
                    hasDependentCaches = true;
                if (e.Name.LocalName is "connection" or "queryTable" or "externalReference" or "ddeLink" or
                    "webPublishItem" or "webPublishObject" or "externalData" or "oleLink" or "webExtension")
                    throw new UnauthorizedAccessException();
                if (e.Name.LocalName is "f" or "formula" or "formula1" or "formula2" or "definedName" or
                    "calculatedColumnFormula" or "totalsRowFormula")
                {
                    var f = string.Concat(e.Value.Where(c => !char.IsWhiteSpace(c))).ToUpperInvariant();
                    if (f.Length > 8192) throw new FormatLimitException();
                    if (f.IndexOfAny(['|', '[', ']']) >= 0 ||
                        new[] { "WEBSERVICE(", "HYPERLINK(", "RTD(", "DDE(", "CALL(", "EXEC(", "REGISTER(",
                            "REGISTER.ID(", "SQL.REQUEST(", "IMAGE(", "PY(" }.Any(f.Contains))
                        throw new UnauthorizedAccessException();
                }
            }
        }
        var root = Part("_rels/.rels").Elements().Single(e => Attr(e, "Type") == R.NamespaceName + "/officeDocument");
        var format = Part(Content).Elements(Types + "Override").SingleOrDefault(e => Attr(e, "PartName") == "/" + Main) ??
                     Part(Content).Elements(Types + "Default").Single(e => Attr(e, "Extension") == "xml");
        if (Target("_rels/.rels", root) != Main ||
            Attr(format, "ContentType") != "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml")
            throw new InvalidDataException();
    }

    public void Dispose() => archive?.Dispose();
}
