using System.Text.Json;
using System.Xml.Linq;
using static DocxPackage;

internal static partial class Docx
{
    private static XElement Value(string tag, object value) => new(W + tag, new XAttribute(W + "val", value));

    private sealed partial class Writer(DocxPackage doc, byte[][] images)
    {
        private readonly HashSet<string> styles = [];
        private int? numbering;
        private int count;

        private string Link(string type, string path)
        {
            if (!doc.Has(Links)) doc.Add(Links, new XElement(Rel + "Relationships"));
            var links = doc.Part(Links, edit: true);
            var reserved = links.Elements().Select(e => Required(e, "Id")).ToHashSet();
            int number = 1;
            while (reserved.Contains("rId" + number)) number++;
            var id = "rId" + number;
            links.Add(Relationship(id, type, path["word/".Length..]));
            return id;
        }

        private XElement Definitions(string type, bool edit = true)
        {
            var existing = doc.Relations.SingleOrDefault(e => Required(e, "Type") == R.NamespaceName + "/" + type);
            if (existing != null) return doc.Part(doc.Target(existing), edit);
            var path = "word/" + type + ".xml";
            doc.Add(path, new XElement(W + type, new XAttribute(XNamespace.Xmlns + "w", W.NamespaceName)));
            Link(type, path);
            doc.Part(Content, edit: true).Add(Override(path, type + "+xml"));
            return doc.Part(path);
        }

        private void Style(string id)
        {
            if (!styles.Add(id)) return;
            bool title = id == "Title";
            int level = Heading(new XElement(W + "p"), id, []);
            if (id != "Normal" && !title && (level == 0 || id != "Heading" + level)) throw new InvalidDataException();
            var root = Definitions("styles", edit: false);
            var existing = root.Elements(W + "style").SingleOrDefault(s => (string?)s.Attribute(W + "styleId") == id);
            if (existing != null)
            {
                if ((string?)existing.Attribute(W + "type") != "paragraph") throw new InvalidDataException();
                return;
            }
            Definitions("styles").Add(new XElement(W + "style", new XAttribute(W + "type", "paragraph"), new XAttribute(W + "styleId", id),
                Value("name", level > 0 ? "heading " + level : id),
                level > 0 ? new XElement(W + "pPr", new XElement(W + "keepNext"), Value("outlineLvl", level - 1)) : null,
                title || level > 0 ? new XElement(W + "rPr", new XElement(W + "b"),
                    Value("sz", title ? 44 : Math.Max(24, 36 - level * 2))) : null));
        }

        private int Bullets()
        {
            if (numbering.HasValue) return numbering.Value;
            var root = Definitions("numbering");
            int Next(string tag, string id) => checked(1 + root.Elements(W + tag)
                .Select(e => (int)e.Attribute(W + id)!).DefaultIfEmpty(0).Max());
            int definition = Next("abstractNum", "abstractNumId");
            int list = Next("num", "numId");
            var bullet = new XElement(W + "abstractNum", new XAttribute(W + "abstractNumId", definition),
                Value("multiLevelType", "singleLevel"), new XElement(W + "lvl", new XAttribute(W + "ilvl", 0),
                    Value("start", 1), Value("numFmt", "bullet"), Value("lvlText", "•"), Value("lvlJc", "left"),
                    new XElement(W + "pPr", new XElement(W + "ind", new XAttribute(W + "left", 720),
                        new XAttribute(W + "hanging", 360)))));
            var first = root.Elements().FirstOrDefault(e => e.Name == W + "num" || e.Name == W + "numIdMacAtCleanup");
            if (first == null) root.Add(bullet);
            else first.AddBeforeSelf(bullet);
            var num = new XElement(W + "num", new XAttribute(W + "numId", list), Value("abstractNumId", definition));
            if (root.Element(W + "numIdMacAtCleanup") is XElement cleanup) cleanup.AddBeforeSelf(num);
            else root.Add(num);
            numbering = list;
            return list;
        }

        private static XElement Table(JsonElement rows)
        {
            if (rows.GetArrayLength() is < 1 or > 256) throw new FormatLimitException();
            int columns = rows[0].GetArrayLength();
            if (columns is < 1 or > 32) throw new FormatLimitException();
            return new XElement(W + "tbl",
                new XElement(W + "tblPr", new XElement(W + "tblBorders",
                    new[] { "top", "left", "bottom", "right", "insideH", "insideV" }.Select(side =>
                        new XElement(W + side, new XAttribute(W + "val", "single"), new XAttribute(W + "sz", 4))))),
                new XElement(W + "tblGrid", Enumerable.Range(0, columns).Select(_ =>
                    new XElement(W + "gridCol", new XAttribute(W + "w", 8640 / columns)))),
                rows.EnumerateArray().Select(row => row.GetArrayLength() != columns ? throw new InvalidDataException() :
                    new XElement(W + "tr", row.EnumerateArray().Select(cell => new XElement(W + "tc",
                        new XElement(W + "p", new XElement(W + "r", Text(Line(cell)))))))));
        }

        internal XElement[] Blocks(JsonElement blocks)
        {
            var result = new List<XElement>();
            if (blocks.GetArrayLength() > 1024) throw new FormatLimitException();
            foreach (var block in blocks.EnumerateArray())
            {
                switch (Line(block.GetProperty("type")))
                {
                    case "paragraph":
                        Keys(block, "type", "style", "text");
                        string style = block.TryGetProperty("style", out var value) ? Line(value) : "Normal";
                        Style(style);
                        result.Add(new XElement(W + "p", new XElement(W + "pPr", Value("pStyle", style)),
                            new XElement(W + "r", Text(Line(block.GetProperty("text"))))));
                        break;
                    case "list":
                        Keys(block, "type", "items");
                        var items = block.GetProperty("items");
                        if (items.GetArrayLength() is < 1 or > 1024) throw new FormatLimitException();
                        foreach (var item in items.EnumerateArray())
                            result.Add(new XElement(W + "p", new XElement(W + "pPr", new XElement(W + "numPr",
                                Value("ilvl", 0), Value("numId", Bullets()))), new XElement(W + "r", Text(Line(item)))));
                        break;
                    case "image":
                        result.Add(Picture(block));
                        break;
                    case "table":
                        Keys(block, "type", "rows");
                        result.Add(Table(block.GetProperty("rows")));
                        break;
                    default: throw new InvalidDataException();
                }
                if (count + result.Count > 4096) throw new FormatLimitException();
            }
            count += result.Count;
            return result.ToArray();
        }
    }
}
