using System.IO.Compression;
using System.Xml.Linq;

internal sealed partial class Pptx : IDisposable
{
    private const string Main = "ppt/presentation.xml";
    private const string Types = "[Content_Types].xml";
    private const string Office = "application/vnd.openxmlformats-officedocument.";
    private const string Presentation = Office + "presentationml.";
    private static readonly XNamespace P = "http://schemas.openxmlformats.org/presentationml/2006/main";
    private static readonly XNamespace A = "http://schemas.openxmlformats.org/drawingml/2006/main";
    private static readonly XNamespace C = "http://schemas.openxmlformats.org/drawingml/2006/chart";
    private static readonly XNamespace R = "http://schemas.openxmlformats.org/officeDocument/2006/relationships";
    private static readonly XNamespace Rel = "http://schemas.openxmlformats.org/package/2006/relationships";
    private static readonly XNamespace T = "http://schemas.openxmlformats.org/package/2006/content-types";
    private readonly ZipArchive source;
    private readonly Dictionary<string, XDocument> loaded = [];
    private readonly Dictionary<string, Dictionary<string, Link>> outgoing = [];
    private readonly Dictionary<string, string> types = [];
    private readonly Dictionary<string, string> defaults = new(StringComparer.OrdinalIgnoreCase);
    private readonly record struct Link(string Type, string Path);

    private static string Attr(XElement node, XName name) =>
        (string?)node.Attribute(name) is { Length: > 0 } s ? s : throw new InvalidDataException();

    private XElement Part(string path)
    {
        if (!loaded.TryGetValue(path, out var xml))
        {
            if (!path.EndsWith(".xml") && !path.EndsWith(".rels")) throw new InvalidDataException();
            using var input = source.GetEntry(path)?.Open() ?? throw new InvalidDataException();
            loaded.Add(path, xml = XDocument.Load(input, LoadOptions.PreserveWhitespace));
        }
        return xml.Root ?? throw new InvalidDataException();
    }

    private static string Resolve(string parent, string target)
    {
        if (target.Contains('#') || target.Contains('?') || target.Contains('%')) throw new InvalidDataException();
        var parts = new List<string>();
        string path = target.StartsWith('/') ? target[1..] : parent[..(parent.LastIndexOf('/') + 1)] + target;
        foreach (string section in path.Split('/'))
        {
            if (section == ".." && parts.Count > 0) parts.RemoveAt(parts.Count - 1);
            else if (section != ".")
            {
                if (section is "" or "..") throw new InvalidDataException();
                parts.Add(section);
            }
        }
        return string.Join('/', parts);
    }

    private static string Relations(string parent) => parent.Insert(parent.LastIndexOf('/') + 1, "_rels/") + ".rels";

    private string ContentType(string path) => types.GetValueOrDefault(path)
        ?? defaults.GetValueOrDefault(path[(path.LastIndexOf('.') + 1)..]) ?? throw new InvalidDataException();

    private void LoadGraph()
    {
        foreach (var item in Part(Types).Elements())
        {
            if (item.Name == T + "Override") types.Add(Attr(item, "PartName")[1..], Attr(item, "ContentType"));
            else if (item.Name == T + "Default") defaults.Add(Attr(item, "Extension"), Attr(item, "ContentType"));
            else throw new InvalidDataException();
        }
        foreach (var entry in source.Entries.Where(e => e.FullName.EndsWith(".rels", StringComparison.OrdinalIgnoreCase)))
        {
            var path = entry.FullName;
            int start = path.LastIndexOf("_rels/", StringComparison.Ordinal);
            if (start < 0) throw new InvalidDataException();
            string parent = path[..^5].Remove(start, 6);
            if (Relations(parent) != path || parent != "" && source.GetEntry(parent) == null)
                throw new InvalidDataException();
            Dictionary<string, Link> links = [];
            outgoing.Add(parent, links);
            foreach (var node in Part(path).Elements())
            {
                string target = Resolve(parent, Attr(node, "Target"));
                if (node.Name != Rel + "Relationship" || source.GetEntry(target) == null)
                    throw new InvalidDataException();
                links.Add(Attr(node, "Id"), new Link(Attr(node, "Type"), target));
            }
        }
        if (Single("", "officeDocument") != Main || ContentType(Main) != Presentation + "presentation.main+xml" ||
            Part(Main).Name != P + "presentation") throw new InvalidDataException();
    }

    private string? Single(string parent, string type) => outgoing.GetValueOrDefault(parent)?.Values
        .Where(link => link.Type == R.NamespaceName + "/" + type).Select(link => link.Path).SingleOrDefault();

    private string Target(string parent, XElement node, string type, string attribute = "id")
    {
        var link = outgoing[parent][Attr(node, R + attribute)];
        if (link.Type != R.NamespaceName + "/" + type) throw new InvalidDataException();
        return link.Path;
    }

    public void Dispose() => source.Dispose();
}
