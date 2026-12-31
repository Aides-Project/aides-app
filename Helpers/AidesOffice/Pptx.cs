using System.IO.Compression;
using System.Text.Json;
using System.Xml.Linq;

internal sealed partial class Pptx
{
    internal sealed record Layout(uint id, string name);
    internal sealed record Shape(uint id, string kind, string name, string text, bool editable,
                                double x, double y, double w, double h);
    private readonly Dictionary<uint, string> layouts = [];
    private readonly Dictionary<uint, string> slides = [];
    private readonly HashSet<string> warnings = ["structure-only", "fonts-unverified"];
    private readonly bool includeNotes;
    private readonly double width, height;
    private const int Unit = 12700;
    private static double Points(XElement? el, string name) => ((long?)el?.Attribute(name) ?? 0) / (double)Unit;
    private static uint Id(XElement el) => (uint)el.Attribute("id")!;
    private static XElement Tree(XElement root) => root.Element(P + "cSld")!.Element(P + "spTree")!;
    private static XElement Info(XElement shape) => shape.Elements().First().Element(P + "cNvPr")!;
    private static string? Role(XElement shape) =>
        (string?)shape.Elements().First().Element(P + "nvPr")?.Element(P + "ph")?.Attribute("type");
    private static IEnumerable<XElement> Shapes(XElement root) =>
        Tree(root).Elements().Where(e => e.Elements().FirstOrDefault()?.Element(P + "cNvPr") != null);
    private static string Text(XElement? body) => body == null ? "" : string.Join("\n",
        body.Elements(A + "p").Select(p => string.Concat(p.Descendants().Where(e =>
            e.Name == A + "t" || e.Name == A + "br").Select(e => e.Name == A + "br" ? "\n" : e.Value))));

    private static void Fields(JsonElement obj, params string[] keys)
    {
        var allowed = new HashSet<string>(keys);
        foreach (var item in obj.EnumerateObject())
            if (!allowed.Remove(item.Name)) throw new InvalidDataException();
    }

    private Pptx(byte[] data, bool notes)
    {
        includeNotes = notes;
        source = new ZipArchive(new MemoryStream(data, false));
        LoadGraph();
        var main = Part(Main);
        width = Points(main.Element(P + "sldSz"), "cx");
        height = Points(main.Element(P + "sldSz"), "cy");
        if (width is < 72 or > 4032 || height is < 72 or > 4032) throw new InvalidDataException();
        foreach (var master in main.Element(P + "sldMasterIdLst")!.Elements(P + "sldMasterId"))
        {
            var path = Target(Main, master, "slideMaster");
            CheckPart(path, "sldMaster", "slideMaster");
            foreach (var item in Part(path).Element(P + "sldLayoutIdLst")!.Elements(P + "sldLayoutId"))
            {
                var layout = Target(path, item, "slideLayout");
                CheckPart(layout, "sldLayout", "slideLayout");
                if (Single(layout, "slideMaster") != path) throw new InvalidDataException();
                layouts.Add(Id(item), layout);
                if (layouts.Count > 512) throw new FormatLimitException();
            }
        }
        foreach (var item in main.Element(P + "sldIdLst")?.Elements(P + "sldId") ?? [])
        {
            string path = Target(Main, item, "slide");
            CheckPart(path, "sld", "slide");
            if (Single(path, "notesSlide") is { } notesPath)
            {
                CheckPart(notesPath, "notes", "notesSlide");
                if (Single(notesPath, "slide") != path) throw new InvalidDataException();
            }
            slides.Add(Id(item), path);
            if (slides.Count > 200) throw new FormatLimitException();
        }
        if (slides.Values.Distinct().Count() != slides.Count || layouts.Values.Distinct().Count() != layouts.Count)
            throw new InvalidDataException();
    }

    // A relationship type alone cannot authorize interpreting a notes slide as
    // a visible slide. Verify the content type, XML role and notes backlink too.
    private void CheckPart(string path, string tag, string role)
    {
        if (ContentType(path) != Presentation + role + "+xml" || Part(path).Name != P + tag)
            throw new InvalidDataException();
        foreach (var node in Part(path).Descendants().Where(e =>
            e.Name == A + "hlinkClick" || e.Name == A + "hlinkMouseOver"))
        {
            if (node.Attribute("action") is { } action &&
                action.Value is not ("ppaction://hlinksldjump" or "ppaction://noaction") &&
                !action.Value.StartsWith("ppaction://hlinkshowjump?jump=", StringComparison.Ordinal))
                throw new UnauthorizedAccessException();
            if ((string?)node.Attribute(R + "id") is { Length: > 0 })
                Target(path, node, "slide");
        }
    }

    // Only ordinary text runs with a single style can safely be rewritten.
    private static bool Plain(XElement? body)
    {
        if (body == null || !body.Elements(A + "p").Any()) return false;
        XElement? style = null;
        foreach (var p in body.Elements(A + "p"))
        {
            if (p.Elements().Any(e => e.Name != A + "r" && e.Name != A + "pPr" && e.Name != A + "endParaRPr") ||
                p.Elements(A + "r").Count() > 1) return false;
            if (p.Element(A + "r") is not { } run) continue;
            if (run.Element(A + "t") == null || run.Descendants().Any(e => e.Name == A + "hlinkClick" ||
                e.Name == A + "hlinkMouseOver" || e.Name == A + "extLst")) return false;
            var props = run.Element(A + "rPr") ?? new XElement(A + "rPr");
            style ??= props;
            if (!XNode.DeepEquals(style, props)) return false;
        }
        return true;
    }

    private static bool Editable(XElement root, XElement shape) =>
        !root.Descendants(P + "timing").Any() && !shape.Descendants(P + "extLst").Any() &&
        !shape.Descendants().Attributes().Any(a => (a.Name.LocalName is "noTextEdit" or "noSelect" or "noChangeShapeType") &&
            a.Value is "1" or "true") &&
        (shape.Name == P + "sp" && Plain(shape.Element(P + "txBody")) ||
         shape.Name == P + "pic" && shape.Descendants(A + "blip").Count() == 1 &&
            !shape.Descendants(A + "extLst").Any());

    private static bool Overflow(string text, double w, double h, double size) =>
        text.Split('\n').Sum(s => Math.Max(1, Math.Ceiling(s.Sum(c => c <= 127 ? 0.60 : 1.0) * size /
            Math.Max(1, w - 14)))) * size * 1.2 > h - 6;

    private Shape Describe(uint slide, string path, XElement shape)
    {
        uint id = Id(Info(shape));
        string name = (string?)Info(shape).Attribute("name") ?? "";
        string kind = "other", text = "";
        var transform = shape.Element(P + "spPr")?.Element(A + "xfrm") ?? shape.Element(P + "xfrm");
        var offset = transform?.Element(A + "off");
        var size = transform?.Element(A + "ext");
        double x = Points(offset, "x"), y = Points(offset, "y"), w = Points(size, "cx"), h = Points(size, "cy");
        if (size == null || offset == null) warnings.Add($"bounds-unverified:{slide}:{id}");
        else if (x < 0 || y < 0 || w <= 0 || h <= 0 || x + w > width + 0.001 || y + h > height + 0.001)
            warnings.Add($"out-of-bounds:{slide}:{id}");
        if (shape.Name == P + "sp" && shape.Element(P + "txBody") is { } body)
        {
            kind = "text";
            text = Text(body);
            double font = ((int?)body.Descendants(A + "rPr").FirstOrDefault()?.Attribute("sz") ?? 2400) / 100d;
            if (Overflow(text, w > 0 ? w : width, h > 0 ? h : height, font))
                warnings.Add($"text-overflow:{slide}:{id}");
        }
        else if (shape.Name == P + "pic")
        {
            kind = "image";
            var media = Target(path, shape.Element(P + "blipFill")!.Element(A + "blip")!, "image", "embed");
            if (!ContentType(media).StartsWith("image/", StringComparison.Ordinal)) throw new InvalidDataException();
            warnings.Add($"image-fit-unverified:{slide}:{id}");
        }
        else if (shape.Name == P + "graphicFrame" && shape.Descendants(A + "tbl").SingleOrDefault() is { } table)
        {
            kind = "table";
            double[] cols = table.Element(A + "tblGrid")!.Elements(A + "gridCol").Select(e => Points(e, "w")).ToArray();
            var lines = new List<string>();
            double total = 0;
            foreach (var row in table.Elements(A + "tr"))
            {
                var cells = row.Elements(A + "tc").Select(c => Text(c.Element(A + "txBody"))).ToArray();
                total += Points(row, "h");
                if (cells.Length != cols.Length || cells.Where((s, i) => Overflow(s, cols[i], Points(row, "h"), 16)).Any())
                    warnings.Add($"table-overflow:{slide}:{id}");
                lines.Add(string.Join("\t", cells));
            }
            if (total > h + 0.01 || cols.Sum() > w + 0.01) warnings.Add($"table-overflow:{slide}:{id}");
            text = string.Join("\n", lines);
        }
        else if (shape.Name == P + "graphicFrame" && shape.Descendants(C + "chart").SingleOrDefault() is { } chart)
        {
            kind = "chart";
            string chartPath = Target(path, chart, "chart");
            var part = Part(chartPath);
            text = string.Concat(part.Descendants(C + "title").Take(1).Descendants(A + "t").Select(x => x.Value));
            if (ReadSeries(chartPath, part) is { } lines) text += "\n" + lines;
            else warnings.Add($"chart-unverified:{slide}:{id}");
        }
        return new Shape(id, kind, name, text, Editable(Part(path), shape), x, y, w, h);
    }

    internal sealed record SlideView(uint id, uint layout, string title, bool hasNotes, string notes, Shape[] shapes);
    internal sealed record DeckView(double width, double height, Layout[] layouts, SlideView[] slides,
                                    string[] warnings) : OfficeView;

    private SlideView Page(uint id, string path)
    {
        var root = Part(path);
        var selected = Single(path, "slideLayout");
        uint layout = layouts.Single(l => l.Value == selected).Key;
        var nodes = Shapes(root).ToArray();
        if (nodes.Length > 512) throw new FormatLimitException();
        if (nodes.Select(s => Id(Info(s))).Distinct().Count() != nodes.Length) throw new InvalidDataException();
        var shapes = nodes.Select(e => Describe(id, path, e)).ToArray();
        string title = nodes.Where(e => Role(e) is "title" or "ctrTitle")
            .Select(e => Text(e.Element(P + "txBody"))).FirstOrDefault() ?? "";
        var note = Single(path, "notesSlide");
        if (note != null && Single(note, "slide") != path) throw new InvalidDataException();
        string notes = includeNotes && note != null
            ? Text(Shapes(Part(note)).SingleOrDefault(e => Role(e) == "body")?.Element(P + "txBody")) : "";
        return new SlideView(id, layout, title, note != null, notes, shapes);
    }

    private DeckView Project() => new(
        width, height,
        layouts.Select(kv => new Layout(kv.Key,
            (string?)Part(kv.Value).Element(P + "cSld")?.Attribute("name") ?? $"Layout {kv.Key}")).ToArray(),
        slides.Select(kv => Page(kv.Key, kv.Value)).ToArray(),
        warnings.ToArray());

    internal static OfficeResult Run(string action, JsonElement parameters, byte[][] files)
    {
        bool notes = parameters.TryGetProperty("includeNotes", out var flag) && flag.GetBoolean();
        if (action == "transform")
        {
            Fields(parameters, "includeNotes", "edits");
            using var original = OfficeJob.HasSource ? new Pptx(files[0], notes) : new Pptx(notes);
            original.Apply(parameters.GetProperty("edits"), OfficeJob.HasSource ? files[1..] : files);
            var output = original.Save();
            using var readback = new Pptx(output, notes);
            return new OfficeResult(readback.Project(), output);
        }
        if (action != "inspect") throw new NotSupportedException();
        Fields(parameters, "includeNotes");
        if (files.Length != 1 || !OfficeJob.HasSource) throw new InvalidDataException();
        using var deck = new Pptx(files[0], notes);
        return new OfficeResult(deck.Project());
    }
}
