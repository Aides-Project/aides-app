using System.IO.Compression;
using System.Security.Cryptography;
using System.Xml.Linq;

internal sealed partial class Pptx
{
    private readonly HashSet<string> dirty = [];
    private readonly Dictionary<string, byte[]> added = [];
    private readonly HashSet<string> removed = [];
    private readonly HashSet<string> cleanup = [];
    private int serial;

    private XElement Edit(string path)
    {
        dirty.Add(path);
        return Part(path);
    }

    private void Define(string path, string type)
    {
        types.Add(path, type);
        Edit(Types).Add(new XElement(T + "Override", new XAttribute("PartName", "/" + path),
            new XAttribute("ContentType", type)));
    }

    private void Create(string path, XElement root)
    {
        if (source.GetEntry(path) != null) throw new InvalidDataException();
        loaded.Add(path, new XDocument(root));
        dirty.Add(path);
    }

    private string Allocate(string prefix, string suffix, string type)
    {
        string path;
        do { path = prefix + ++serial + suffix; } while (source.GetEntry(path) != null || types.ContainsKey(path));
        Define(path, type);
        return path;
    }

    private string Connect(string owner, string type, string path)
    {
        string links = Relations(owner);
        if (!outgoing.TryGetValue(owner, out var refs))
        {
            outgoing.Add(owner, refs = []);
            Create(links, new XElement(Rel + "Relationships"));
        }
        int n = 0;
        string id;
        do { id = "rId" + ++n; } while (refs.ContainsKey(id));
        string kind = R.NamespaceName + "/" + type;
        refs.Add(id, new Link(kind, path));
        string target = string.Concat(Enumerable.Repeat("../", owner.Count(c => c == '/'))) + path;
        Edit(links).Add(new XElement(Rel + "Relationship", new XAttribute("Id", id),
            new XAttribute("Type", kind), new XAttribute("Target", target)));
        return id;
    }

    private void Disconnect(string owner, string id)
    {
        if (!outgoing[owner].Remove(id, out var old)) throw new InvalidDataException();
        Edit(Relations(owner)).Elements().Single(e => Attr(e, "Id") == id).Remove();
        cleanup.Add(old.Path);
    }

    // Remove only parts orphaned by an explicit edit. Notes form a cycle with
    // their slide, and shared pictures must survive while any reference remains.
    private void Collect()
    {
        var reachable = new HashSet<string>();
        void Walk(string path, HashSet<string> seen)
        {
            var work = new Stack<string>();
            work.Push(path);
            while (work.TryPop(out var part))
                if (seen.Add(part) && outgoing.TryGetValue(part, out var links))
                    foreach (var link in links.Values) work.Push(link.Path);
        }
        Walk("", reachable);
        foreach (string path in cleanup) Walk(path, removed);
        removed.ExceptWith(reachable);
        foreach (string path in removed.ToArray())
        {
            if (outgoing.ContainsKey(path)) removed.Add(Relations(path));
            if (types.ContainsKey(path))
                Edit(Types).Elements(T + "Override").Single(e => Attr(e, "PartName") == "/" + path).Remove();
        }
        if (outgoing.Any(kv => !removed.Contains(kv.Key) && kv.Value.Values.Any(l => removed.Contains(l.Path))))
            throw new InvalidDataException();
    }

    private byte[] Save()
    {
        Collect();
        var hashes = new Dictionary<string, byte[]>();
        using var stream = new MemoryStream();
        using (var output = new ZipArchive(stream, ZipArchiveMode.Create, true))
        {
            foreach (var part in source.Entries)
            {
                if (removed.Contains(part.FullName) || dirty.Contains(part.FullName)) continue;
                using var input = part.Open();
                using var dst = output.CreateEntry(part.FullName).Open();
                input.CopyTo(dst);
                using var original = part.Open();
                hashes.Add(part.FullName, SHA256.HashData(original));
            }
            foreach (string path in dirty.Except(removed))
            {
                using var dst = output.CreateEntry(path).Open();
                loaded[path].Save(dst, SaveOptions.DisableFormatting);
            }
            foreach (var (path, bytes) in added)
            {
                if (removed.Contains(path)) continue;
                using var dst = output.CreateEntry(path).Open();
                dst.Write(bytes);
                hashes.Add(path, SHA256.HashData(bytes));
            }
        }
        if (stream.Length > 32 << 20) throw new FormatLimitException();
        using var copy = new ZipArchive(stream, ZipArchiveMode.Read, true);
        foreach (var (path, digest) in hashes)
        {
            using var input = copy.GetEntry(path)!.Open();
            if (!SHA256.HashData(input).SequenceEqual(digest)) throw new InvalidDataException();
        }
        // Compare every node of a changed part to the exact patched tree.
        foreach (string path in dirty.Except(removed))
        {
            using var input = copy.GetEntry(path)!.Open();
            var read = XDocument.Load(input, LoadOptions.PreserveWhitespace);
            foreach (var (actual, expected) in read.Descendants().Zip(loaded[path].Descendants()))
                actual.Attributes().Where(a => a.IsNamespaceDeclaration && expected.Attribute(a.Name) == null).Remove();
            if (!XNode.DeepEquals(loaded[path], read)) throw new InvalidDataException();
        }
        return stream.ToArray();
    }
}
