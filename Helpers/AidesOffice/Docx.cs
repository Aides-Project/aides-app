using System.Security.Cryptography;
using System.Text.Json;
using System.Xml.Linq;
using static DocxPackage;

internal static partial class Docx
{
    private static void Keys(JsonElement value, params string[] allowed)
    {
        var names = new HashSet<string>(allowed);
        foreach (var item in value.EnumerateObject())
            if (!names.Remove(item.Name)) throw new InvalidDataException();
    }

    private static string Line(JsonElement value)
    {
        var text = value.GetString() ?? throw new InvalidDataException();
        if (text.Any(char.IsControl)) throw new InvalidDataException();
        return text;
    }

    private static XElement Text(string text) =>
        new(W + "t", new XAttribute(XNamespace.Xml + "space", "preserve"), text);

    private static string Read(XElement parent) =>
        string.Concat(parent.Descendants(W + "t").Select(t => t.Value));

    internal static OfficeResult Run(string action, JsonElement parameters, byte[][] files)
    {
        byte[]? input = OfficeJob.HasSource ? files[0] : null;
        using var doc = new DocxPackage(input);
        if (action == "inspect" && input != null && files.Length == 1)
        {
            if (!parameters.EnumerateObject().Any()) return new OfficeResult(new PlainText(Read(doc.Body)));
            Keys(parameters, "structure");
            if (!parameters.GetProperty("structure").GetBoolean()) throw new InvalidDataException();
            return new OfficeResult(Snapshot(input, doc));
        }
        if (action != "transform") throw new InvalidDataException();
        if (input == null && files.Length == 0 && parameters.TryGetProperty("text", out var simple))
        {
            Keys(parameters, "text");
            var text = simple.GetString() ?? throw new InvalidDataException();
            doc.Body.AddFirst(new XElement(W + "p", new XElement(W + "r", Text(text))));
            return new OfficeResult(new PlainText(text), doc.Save());
        }
        var writer = new Writer(doc, input == null ? files : files[1..]);
        if (input == null)
        {
            Keys(parameters, "blocks");
            var blocks = writer.Blocks(parameters.GetProperty("blocks"));
            if (blocks.Length == 0) doc.Body.AddFirst(new XElement(W + "p"));
            else doc.Body.AddFirst(blocks);
        }
        else
        {
            Keys(parameters, "version", "edits");
            if (Line(parameters.GetProperty("version")) != Version(input)) throw new UnauthorizedAccessException();
            EnsureWritable(doc);
            Edit(doc, parameters.GetProperty("edits"), writer.Blocks);
        }
        if (!writer.AllUsed) throw new InvalidDataException();
        byte[] output = doc.Save();
        using var copy = new DocxPackage(output);
        return new OfficeResult(Snapshot(output, copy), output);
    }

    private static string Version(byte[] data) => Convert.ToHexStringLower(SHA256.HashData(data));

    private static bool UnsafeParagraph(XElement p) => p.Elements().Any(child =>
        child.Name != W + "pPr" && (child.Name != W + "r" ||
            child.Elements().Any(run => run.Name != W + "t" && run.Name != W + "rPr"))) ||
        p.Descendants().Any(e => e.Name.LocalName is "pPrChange" or "rPrChange" or "del" or "ins" or "moveFrom" or "moveTo");

    private sealed record Paragraph(string Anchor, XElement Element, int Section, bool Blocked);
    private sealed record Section(string? Header, string? Footer);

    private sealed class Outline
    {
        internal readonly List<Paragraph> Paragraphs = [];
        internal readonly List<Section> Sections = [];

        internal Outline(DocxPackage doc)
        {
            string? header = null, footer = null;
            void AddSection(XElement? properties)
            {
                string? Resolve(string type, string? previous)
                {
                    var node = properties?.Elements(W + (type + "Reference")).SingleOrDefault(
                        e => (string?)e.Attribute(W + "type") == "default");
                    return node == null ? previous : doc.Reference(Required(node, R + "id"), type);
                }
                header = Resolve("header", header);
                footer = Resolve("footer", footer);
                Sections.Add(new(header, footer));
                if (Sections.Count > 256) throw new FormatLimitException();
            }

            int fields = 0;
            foreach (var child in doc.Body.Elements())
            {
                bool inside = fields != 0;
                foreach (var field in child.Descendants(W + "fldChar"))
                {
                    switch (Required(field, W + "fldCharType"))
                    {
                        case "begin": fields++; break;
                        case "end": if (--fields < 0) throw new InvalidDataException(); break;
                    }
                }
                if (child.Name != W + "p") continue;
                Paragraphs.Add(new("p" + Paragraphs.Count, child, Sections.Count, inside || UnsafeParagraph(child)));
                if (Paragraphs.Count > 10000) throw new FormatLimitException();
                if (child.Element(W + "pPr")?.Element(W + "sectPr") is XElement properties) AddSection(properties);
            }
            AddSection(doc.Body.Element(W + "sectPr"));
        }

        internal int[] Scope(int index, bool header)
        {
            string? Path(Section s) => header ? s.Header : s.Footer;
            var path = Path(Sections[index]);
            return path == null ? [] : Enumerable.Range(0, Sections.Count)
                .Where(i => Path(Sections[i]) == path).ToArray();
        }
    }

    private static int Heading(XElement paragraph, string style, Dictionary<string, int> headings)
    {
        if ((int?)paragraph.Element(W + "pPr")?.Element(W + "outlineLvl")?.Attribute(W + "val") is int level)
            return level is >= 0 and < 9 ? level + 1 : 0;
        if (headings.TryGetValue(style, out int found)) return found;
        return style.Length == 8 && style.StartsWith("Heading", StringComparison.OrdinalIgnoreCase)
            && style[7] is >= '1' and <= '9' ? style[7] - '0' : 0;
    }

    internal sealed record PlainText(string text) : OfficeView;
    internal sealed record ParagraphView(string anchor, string text, string style, int level, bool blocked, int section);
    internal sealed record TableView(IEnumerable<IEnumerable<string>> rows);
    internal sealed record ImageView(string id, string description);
    internal sealed record SectionView(int section, string header, string footer, int[] headerScope, int[] footerScope);
    internal sealed record OutlineView(string version, ParagraphView[] paragraphs, IEnumerable<TableView> tables,
                                       ImageView[] images, SectionView[] sections, HashSet<string> warnings) : OfficeView;

    private static OutlineView Snapshot(byte[] input, DocxPackage doc)
    {
        var outline = new Outline(doc);
        var headings = new Dictionary<string, int>();
        var links = doc.Relations.Where(link => Required(link, "Type") == R.NamespaceName + "/styles");
        if (links.SingleOrDefault() is XElement styles)
        {
            foreach (var style in doc.Part(doc.Target(styles)).Elements(W + "style"))
                if ((int?)style.Element(W + "pPr")?.Element(W + "outlineLvl")?.Attribute(W + "val") is int level &&
                    level is >= 0 and < 9) headings[Required(style, W + "styleId")] = level + 1;
        }
        var warnings = new HashSet<string>();
        var seen = new Dictionary<int, string>();
        int previous = 0;
        var paragraphs = outline.Paragraphs.Select(item =>
        {
            var node = item.Element;
            var style = (string?)node.Element(W + "pPr")?.Element(W + "pStyle")?.Attribute(W + "val") ?? "Normal";
            var level = Heading(node, style, headings);
            if (level > 0)
            {
                if (level > previous + 1) warnings.Add("headingGap");
                previous = level;
            }
            if (!seen.TryAdd(level, style) && seen[level] != style) warnings.Add("mixedStyles");
            if (item.Blocked) warnings.Add("readOnlyParagraphs");
            return new ParagraphView(item.Anchor, Read(node), style, level, item.Blocked, item.Section);
        }).ToArray();
        var tables = doc.Body.Elements(W + "tbl").Select(table => new TableView(
            table.Elements(W + "tr").Select(row => row.Elements(W + "tc").Select(Read))));
        XNamespace a = "http://schemas.openxmlformats.org/drawingml/2006/main";
        XNamespace wp = "http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing";
        var images = doc.Body.Descendants(a + "blip").Select(image =>
        {
            var id = Required(image, R + "embed");
            doc.Reference(id, "image");
            var props = image.Ancestors(W + "drawing").FirstOrDefault()?.Descendants(wp + "docPr").FirstOrDefault();
            return new ImageView(id, (string?)props?.Attribute("descr") ?? "");
        });
        var stories = new Dictionary<string, string>();
        int remaining = 960 << 10;
        string Story(string? path)
        {
            if (path == null) return "";
            if (!stories.TryGetValue(path, out string? story))
                stories[path] = story = string.Join("\n", doc.Part(path).Elements(W + "p").Select(Read));
            if ((remaining -= story.Length) < 0) throw new FormatLimitException();
            return story;
        }
        var sections = outline.Sections.Select((part, section) => new SectionView(
            section, Story(part.Header), Story(part.Footer), outline.Scope(section, true), outline.Scope(section, false)));
        // Materialize before the source archive is disposed.
        return new OutlineView(Version(input), paragraphs, tables, images.ToArray(), sections.ToArray(), warnings);
    }
}
