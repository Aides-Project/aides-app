using System.IO.Compression;
using System.Security.Cryptography;
using System.Xml.Linq;

// Patch individual OPC parts. Opening and saving the entire document through the
// SDK can normalize unknown markup and relationship targets in unrelated parts.
internal sealed class DocxPackage : IDisposable
{
    internal static readonly XNamespace W = "http://schemas.openxmlformats.org/wordprocessingml/2006/main";
    internal static readonly XNamespace R = "http://schemas.openxmlformats.org/officeDocument/2006/relationships";
    internal static readonly XNamespace Rel = "http://schemas.openxmlformats.org/package/2006/relationships";
    internal static readonly XNamespace Types = "http://schemas.openxmlformats.org/package/2006/content-types";
    internal const string Main = "word/document.xml";
    internal const string Links = "word/_rels/document.xml.rels";
    internal const string Content = "[Content_Types].xml";

    private readonly ZipArchive? source;
    private readonly Dictionary<string, XDocument> loaded = new();
    private readonly HashSet<string> dirty = new();
    private readonly Dictionary<string, byte[]> media = new();
    internal readonly XElement Body;

    internal DocxPackage(byte[]? data)
    {
        if (data != null)
        {
            source = new ZipArchive(new MemoryStream(data, false));
            foreach (var entry in source.Entries.Where(e => e.FullName.EndsWith(".rels", StringComparison.OrdinalIgnoreCase)))
            {
                var links = Part(entry.FullName);
                if (links.Name != Rel + "Relationships") throw new InvalidDataException();
                var ids = new HashSet<string>();
                foreach (var link in links.Elements())
                {
                    if (link.Name != Rel + "Relationship" || !ids.Add(Required(link, "Id")) ||
                        !Has(Resolve(entry.FullName, Required(link, "Target"))))
                        throw new InvalidDataException();
                }
            }
            var root = Part("_rels/.rels").Elements().Single(r => (string?)r.Attribute("Type") == R.NamespaceName + "/officeDocument");
            if (Resolve("_rels/.rels", Required(root, "Target")) != Main) throw new InvalidDataException();
            var format = Part(Content).Elements(Types + "Override").Single(e => Required(e, "PartName") == "/" + Main);
            if (Required(format, "ContentType") != Required(Override(Main, "document.main+xml"), "ContentType") ||
                Part(Main).Name != W + "document") throw new InvalidDataException();
        }
        else
        {
            Add(Content, new XElement(Types + "Types",
                new XElement(Types + "Default", new XAttribute("Extension", "rels"),
                    new XAttribute("ContentType", "application/vnd.openxmlformats-package.relationships+xml")),
                new XElement(Types + "Default", new XAttribute("Extension", "xml"), new XAttribute("ContentType", "application/xml")),
                Override(Main, "document.main+xml")));
            // Apple's textutil requires a relative target, even at the package root.
            Add("_rels/.rels", new XElement(Rel + "Relationships", Relationship("rId1", "officeDocument", Main)));
            Add(Main, new XElement(W + "document", new XAttribute(XNamespace.Xmlns + "w", W.NamespaceName),
                new XElement(W + "body", new XElement(W + "sectPr"))));
        }
        Body = Part(Main).Element(W + "body") ?? throw new InvalidDataException();
    }

    internal static XElement Relationship(string id, string type, string target) =>
        new(Rel + "Relationship", new XAttribute("Id", id),
            new XAttribute("Type", R.NamespaceName + "/" + type), new XAttribute("Target", target));

    internal static XElement Override(string path, string type) =>
        new(Types + "Override", new XAttribute("PartName", "/" + path),
            new XAttribute("ContentType", "application/vnd.openxmlformats-officedocument.wordprocessingml." + type));

    internal static string Required(XElement e, XName name) =>
        (string?)e.Attribute(name) is { Length: > 0 } value ? value : throw new InvalidDataException();

    private static string Resolve(string links, string target)
    {
        string prefix = links == "_rels/.rels" ? "" : links[..(links.LastIndexOf("/_rels/", StringComparison.Ordinal) + 1)];
        var parts = new List<string>();
        foreach (var segment in (target.StartsWith('/') ? target[1..] : prefix + target).Split('/'))
        {
            if (segment == ".." && parts.Count > 0) parts.RemoveAt(parts.Count - 1);
            else if (segment != ".")
            {
                if (segment is "" or "..") throw new InvalidDataException();
                parts.Add(segment);
            }
        }
        return string.Join('/', parts);
    }

    internal IEnumerable<XElement> Relations => Has(Links) ? Part(Links).Elements() : [];
    internal string Target(XElement link) => Resolve(Links, Required(link, "Target"));
    internal string Reference(string id, string type) => Target(Relations.Single(link =>
        Required(link, "Id") == id && Required(link, "Type") == R.NamespaceName + "/" + type));

    internal bool Has(string path) => loaded.ContainsKey(path) || source?.GetEntry(path) != null || media.ContainsKey(path);
    internal void Add(string path, XElement root)
    {
        if (Has(path)) throw new InvalidDataException();
        loaded.Add(path, new XDocument(root));
        dirty.Add(path);
    }

    internal void AddImage(string path, byte[] png)
    {
        if (Has(path)) throw new InvalidDataException();
        media.Add(path, png);
    }

    internal XElement Part(string path, bool edit = false)
    {
        if (!loaded.TryGetValue(path, out var doc))
        {
            if (!path.EndsWith(".xml") && !path.EndsWith(".rels")) throw new InvalidDataException();
            using var input = source?.GetEntry(path)?.Open() ?? throw new InvalidDataException();
            doc = XDocument.Load(input, LoadOptions.PreserveWhitespace);
            loaded.Add(path, doc);
        }
        if (edit) dirty.Add(path);
        return doc.Root ?? throw new InvalidDataException();
    }

    internal byte[] Save()
    {
        var unchanged = new Dictionary<string, byte[]>();
        using var stream = new MemoryStream();
        using (var output = new ZipArchive(stream, ZipArchiveMode.Create, true))
        {
            if (source != null)
            {
                foreach (var entry in source.Entries.Where(e => !dirty.Contains(e.FullName)))
                {
                    using var input = entry.Open();
                    using var dest = output.CreateEntry(entry.FullName).Open();
                    input.CopyTo(dest);
                    using var again = entry.Open();
                    unchanged.Add(entry.FullName, SHA256.HashData(again));
                }
            }
            foreach (var path in dirty)
            {
                using var dest = output.CreateEntry(path).Open();
                loaded[path].Save(dest, SaveOptions.DisableFormatting);
            }
            foreach (var (path, bytes) in media)
            {
                using var dest = output.CreateEntry(path).Open();
                dest.Write(bytes);
                unchanged.Add(path, SHA256.HashData(bytes));
            }
        }

        // Compare the reopened archive to the exact node edits and original part hashes.
        stream.Position = 0;
        using var copy = new ZipArchive(stream, ZipArchiveMode.Read, true);
        foreach (var (path, digest) in unchanged)
        {
            using var input = copy.GetEntry(path)?.Open() ?? throw new InvalidDataException();
            if (!SHA256.HashData(input).SequenceEqual(digest)) throw new InvalidDataException();
        }
        foreach (var path in dirty)
        {
            using var input = copy.GetEntry(path)?.Open() ?? throw new InvalidDataException();
            var reopened = XDocument.Load(input, LoadOptions.PreserveWhitespace);
            // The serializer may supply namespace declarations for generated nodes.
            foreach (var (actual, expected) in reopened.Descendants().Zip(loaded[path].Descendants()))
                actual.Attributes().Where(a => a.IsNamespaceDeclaration && expected.Attribute(a.Name) == null).Remove();
            if (!XNode.DeepEquals(loaded[path], reopened))
                throw new InvalidDataException();
        }
        return stream.ToArray();
    }

    public void Dispose() => source?.Dispose();
}
