using System.IO.Compression;
using System.Text.Json;
using System.Xml.Linq;

internal sealed partial class Pptx
{
    private static XAttribute Ns(string name, XNamespace ns) => new(XNamespace.Xmlns + name, ns.NamespaceName);
    private static XElement Root(string name, params object[] content) =>
        new(P + name, Ns("p", P), Ns("a", A), Ns("r", R), content);

    private static XElement Canvas(string name, params XElement[] shapes) => new(P + "cSld",
        new XAttribute("name", name), new XElement(P + "spTree",
            new XElement(P + "nvGrpSpPr",
                new XElement(P + "cNvPr", new XAttribute("id", 1), new XAttribute("name", "")),
                new XElement(P + "cNvGrpSpPr"), new XElement(P + "nvPr")),
            new XElement(P + "grpSpPr"), shapes));

    private static XElement Theme()
    {
        string[] names = ["dk1", "lt1", "dk2", "lt2", "accent1", "accent2", "accent3", "accent4",
                          "accent5", "accent6", "hlink", "folHlink"];
        string[] colors = ["16191E", "FFFFFF", "323B50", "F2F3F5", "3356D5", "138475", "DE663A", "653DB8",
                           "A35E19", "A33256", "004CDD", "753DBA"];
        static XElement Font(string role) => new(A + role, new XElement(A + "latin", new XAttribute("typeface", "Arial")),
            new XElement(A + "ea", new XAttribute("typeface", "")), new XElement(A + "cs", new XAttribute("typeface", "")));
        XElement Fill() => new(A + "solidFill", new XElement(A + "schemeClr", new XAttribute("val", "phClr")));
        var styles = new XElement(A + "fmtScheme", new XAttribute("name", "Simple"),
            new XElement(A + "fillStyleLst", Fill(), Fill(), Fill()),
            new XElement(A + "lnStyleLst", Enumerable.Range(1, 3).Select(i =>
                new XElement(A + "ln", new XAttribute("w", i * Unit), Fill()))),
            new XElement(A + "effectStyleLst", Enumerable.Range(1, 3).Select(i =>
                new XElement(A + "effectStyle", new XElement(A + "effectLst")))),
            new XElement(A + "bgFillStyleLst", Fill(), Fill(), Fill()));
        return new XElement(A + "theme", Ns("a", A), new XAttribute("name", "Aides"),
            new XElement(A + "themeElements",
                new XElement(A + "clrScheme", new XAttribute("name", "Aides"),
                    names.Zip(colors).Select(c => new XElement(A + c.First,
                        new XElement(A + "srgbClr", new XAttribute("val", c.Second))))),
                new XElement(A + "fontScheme", new XAttribute("name", "Simple"), Font("majorFont"), Font("minorFont")),
                styles));
    }

    private static XElement Map() => new(P + "clrMap",
        new XAttribute("bg1", "lt1"), new XAttribute("tx1", "dk1"),
        new XAttribute("bg2", "lt2"), new XAttribute("tx2", "dk2"),
        Enumerable.Range(1, 6).Select(n => new XAttribute("accent" + n, "accent" + n)),
        new XAttribute("hlink", "hlink"), new XAttribute("folHlink", "folHlink"));

    private Pptx(bool notes)
    {
        includeNotes = notes;
        width = 960;
        height = 540;
        using var empty = new MemoryStream();
        using (new ZipArchive(empty, ZipArchiveMode.Create, true)) { }
        source = new ZipArchive(new MemoryStream(empty.ToArray()));
        Create(Types, new XElement(T + "Types",
            new XElement(T + "Default", new XAttribute("Extension", "rels"),
                new XAttribute("ContentType", "application/vnd.openxmlformats-package.relationships+xml")),
            new XElement(T + "Default", new XAttribute("Extension", "xml"), new XAttribute("ContentType", "application/xml"))));
        Define(Main, Presentation + "presentation.main+xml");
        Connect("", "officeDocument", Main);
        string master = "ppt/slideMasters/slideMaster1.xml", layout = "ppt/slideLayouts/slideLayout1.xml";
        string theme = "ppt/theme/theme1.xml";
        Define(master, Presentation + "slideMaster+xml");
        Define(layout, Presentation + "slideLayout+xml");
        Define(theme, Office + "theme+xml");
        layouts.Add(2147483649, layout);
        Create(theme, Theme());
        Create(Main, Root("presentation",
            new XElement(P + "sldMasterIdLst", new XElement(P + "sldMasterId", new XAttribute("id", 2147483648),
                new XAttribute(R + "id", Connect(Main, "slideMaster", master)))),
            new XElement(P + "sldIdLst"),
            new XElement(P + "sldSz", new XAttribute("cx", width * Unit), new XAttribute("cy", height * Unit)),
            new XElement(P + "notesSz", new XAttribute("cx", 540 * Unit), new XAttribute("cy", 720 * Unit))));
        Create(master, Root("sldMaster", Canvas("Aides"), Map(),
            new XElement(P + "sldLayoutIdLst", new XElement(P + "sldLayoutId", new XAttribute("id", 2147483649),
                new XAttribute(R + "id", Connect(master, "slideLayout", layout))))));
        Create(layout, Root("sldLayout", new XAttribute("type", "blank"), new XAttribute("preserve", "1"), Canvas("Blank")));
        Connect(layout, "slideMaster", master);
        Connect(master, "theme", theme);
        Connect(Main, "theme", theme);
    }

    private static XElement Transform(XNamespace ns, double x, double y, double w, double h) => new(ns + "xfrm",
        new XElement(A + "off", new XAttribute("x", (int)(x * Unit)), new XAttribute("y", (int)(y * Unit))),
        new XElement(A + "ext", new XAttribute("cx", (int)(w * Unit)), new XAttribute("cy", (int)(h * Unit))));

    private static XElement Props(string type, int id, string name, string? role = null) =>
        new(P + ("nv" + type + "Pr"), new XElement(P + "cNvPr", new XAttribute("id", id), new XAttribute("name", name)),
            new XElement(P + ("cNv" + type + "Pr")), new XElement(P + "nvPr",
                role == null ? null : new XElement(P + "ph", new XAttribute("type", role),
                    role == "body" ? new XAttribute("idx", 1) : null)));

    private static XElement Body(XNamespace ns, string text, int font) => new(ns + "txBody",
        new XElement(A + "bodyPr"), new XElement(A + "lstStyle"),
        text.Split('\n').Select(line => new XElement(A + "p", new XElement(A + "r",
            new XElement(A + "rPr", new XAttribute("sz", font * 100)),
            new XElement(A + "t", line.Length == 0 ? null : line)))));

    private static XElement Box(int id, string name, string text, string? role, XElement transform, int font) =>
        new(P + "sp", Props("Sp", id, name, role), new XElement(P + "spPr", transform,
            new XElement(A + "prstGeom", new XAttribute("prst", "rect"), new XElement(A + "avLst"))),
            Body(P, text, font));

    private void AddNotes(string path, string text)
    {
        if (!includeNotes) throw new UnauthorizedAccessException();
        var master = Single(Main, "notesMaster");
        XElement Speaker(string content) =>
            Box(2, "Speaker notes", content, "body", Transform(A, 36, 360, 468, 324), 14);
        if (master == null)
        {
            master = Allocate("ppt/notesMasters/notesMaster", ".xml", Presentation + "notesMaster+xml");
            Create(master, Root("notesMaster", Canvas("Notes", Speaker("")), Map()));
            string theme = Single(Main, "theme") ?? Single(Single(Single(path, "slideLayout")!, "slideMaster")!, "theme")!;
            Connect(master, "theme", theme);
            Edit(Main).Element(P + "sldMasterIdLst")!.AddAfterSelf(new XElement(P + "notesMasterIdLst",
                new XElement(P + "notesMasterId", new XAttribute(R + "id", Connect(Main, "notesMaster", master)))));
        }
        var notes = Allocate("ppt/notesSlides/notesSlide", ".xml", Presentation + "notesSlide+xml");
        Create(notes, Root("notes", Canvas("Notes", Speaker(text))));
        Connect(path, "notesSlide", notes);
        Connect(notes, "slide", path);
        Connect(notes, "notesMaster", master);
    }

    private uint nextSlideId;
    private void Add(JsonElement e, byte[][] images)
    {
        Fields(e, "op", "layout", "title", "body", "attachment", "table", "chart", "notes");
        if (slides.Count >= 200) throw new FormatLimitException();
        uint id = nextSlideId++;
        if (id >= 2147483648) throw new FormatLimitException();
        string layout = e.TryGetProperty("layout", out var selected) ? layouts[selected.GetUInt32()] : layouts.Values.First();
        string path = Allocate("ppt/slides/slide", ".xml", Presentation + "slide+xml");
        if (Part(Main).Element(P + "sldIdLst") == null)
            Edit(Main).Element(P + "sldSz")!.AddBeforeSelf(new XElement(P + "sldIdLst"));
        Edit(Main).Element(P + "sldIdLst")!.Add(new XElement(P + "sldId", new XAttribute("id", id),
            new XAttribute(R + "id", Connect(Main, "slide", path))));
        slides.Add(id, path);
        Connect(path, "slideLayout", layout);
        var title = Box(2, "Title", Value(e.GetProperty("title")), "title",
            Transform(A, width * .05, height * .05, width * .90, height * .15), 32);
        var root = Root("sld", Canvas("", title));
        Create(path, root);
        if (new[] { "body", "attachment", "table", "chart" }.Count(key => e.TryGetProperty(key, out _)) > 1)
            throw new InvalidDataException();
        var area = Transform(A, width * .05, height * .24, width * .90, height * .68);
        if (e.TryGetProperty("body", out var body))
            Tree(root).Add(Box(3, "Body", Value(body), null, area, 22));
        else if (e.TryGetProperty("table", out var table)) Tree(root).Add(Table(table));
        else if (e.TryGetProperty("chart", out var chart)) Tree(root).Add(Chart(path, chart));
        else if (e.TryGetProperty("attachment", out _))
        {
            string media = Image(e, images);
            var (w, h) = dimensions[media];
            double fit = Math.Min(width * .9 / w, height * .68 / h);
            var rect = Transform(A, (width - fit * w) / 2, height * .58 - fit * h / 2, fit * w, fit * h);
            Tree(root).Add(new XElement(P + "pic", Props("Pic", 3, "Picture"),
                new XElement(P + "blipFill", new XElement(A + "blip", new XAttribute(R + "embed", Connect(path, "image", media))),
                    new XElement(A + "stretch", new XElement(A + "fillRect"))),
                new XElement(P + "spPr", rect, new XElement(A + "prstGeom", new XAttribute("prst", "rect"),
                    new XElement(A + "avLst")))));
        }
        if (e.TryGetProperty("notes", out var notes)) AddNotes(path, Value(notes));
    }
}
