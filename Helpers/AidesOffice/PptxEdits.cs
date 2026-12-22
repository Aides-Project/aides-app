using System.Text.Json;
using System.Xml.Linq;

internal sealed partial class Pptx
{
    private static string Value(JsonElement item)
    {
        string s = item.GetString() ?? throw new InvalidDataException();
        if (s.Length > 32768 || s.Count(c => c == '\n') > 512) throw new FormatLimitException();
        if (s.Any(c => c != '\n' && char.IsControl(c))) throw new InvalidDataException();
        return s;
    }

    private static void Replace(XElement shape, string text)
    {
        var body = shape.Element(P + "txBody")!;
        var paragraphs = body.Elements(A + "p").ToArray();
        string[] lines = text.Split('\n');
        if (lines.Length != paragraphs.Length)
        {
            // Reshape only uniform paragraphs. Never drop distinct styles, bullets or extensions.
            XElement Outline(XElement p)
            {
                var copy = new XElement(p);
                foreach (var t in copy.Descendants(A + "t")) t.Value = "";
                return copy;
            }
            if (paragraphs.Any(p => p.Descendants(A + "extLst").Any() ||
                !XNode.DeepEquals(Outline(p), Outline(paragraphs[0])))) throw new UnauthorizedAccessException();
            foreach (var p in paragraphs.Skip(lines.Length)) p.Remove();
            for (int i = paragraphs.Length; i < lines.Length; i++) body.Add(new XElement(paragraphs[0]));
        }
        foreach (var (p, line) in body.Elements(A + "p").Zip(lines))
        {
            if (p.Element(A + "r") is { } run) run.Element(A + "t")!.ReplaceNodes(line.Length == 0 ? null : line);
            else
            {
                var r = new XElement(A + "r", new XElement(A + "t", line.Length == 0 ? null : line));
                if (p.Element(A + "endParaRPr") is { } end) end.AddBeforeSelf(r);
                else p.Add(r);
            }
        }
    }

    private XElement List => Part(Main).Element(P + "sldIdLst")!;
    private void CheckOrder()
    {
        if (Part(Main).Descendants().Any(e => e.Name.LocalName is "sectionLst" or "custShowLst" or "modifyVerifier"))
            throw new UnauthorizedAccessException();
    }

    private void Order(JsonElement edit)
    {
        CheckOrder();
        Fields(edit, "op", "slides");
        var order = edit.GetProperty("slides").EnumerateArray().Select(x => x.GetUInt32()).ToArray();
        if (order.Length != slides.Count || order.Distinct().Count() != slides.Count) throw new InvalidDataException();
        var nodes = Edit(Main).Element(P + "sldIdLst")!.Elements(P + "sldId").ToArray();
        var byId = nodes.ToDictionary(Id);
        foreach (var (node, next) in nodes.Zip(order)) node.ReplaceWith(new XElement(byId[next]));
    }

    private void Remove(uint id, string path)
    {
        CheckOrder();
        string? note = Single(path, "notesSlide");
        if (slides.Count <= 1 || note != null && !includeNotes ||
            outgoing.Any(kv => kv.Key != path && kv.Key != note && kv.Key != Main &&
                kv.Value.Values.Any(l => l.Path == path || l.Path == note)))
            throw new UnauthorizedAccessException();
        var item = List.Elements(P + "sldId").Single(n => Id(n) == id);
        var link = Attr(item, R + "id");
        if (Part(Main).Descendants().Attributes(R + "id").Count(a => a.Value == link) != 1 ||
            outgoing[Main].Values.Count(l => l.Path == path) != 1) throw new UnauthorizedAccessException();
        Edit(Main);
        Disconnect(Main, link);
        item.Remove();
        slides.Remove(id);
    }

    private void Apply(JsonElement edits, byte[][] images)
    {
        if (edits.GetArrayLength() is < 1 or > 128) throw new FormatLimitException();
        if (Part(Main).Descendants().Any(e => e.Name.LocalName == "modifyVerifier")) throw new UnauthorizedAccessException();
        nextSlideId = checked(slides.Keys.DefaultIfEmpty(255u).Max() + 1);
        foreach (var e in edits.EnumerateArray())
        {
            var op = e.GetProperty("op").GetString();
            if (op == "add") { CheckOrder(); Add(e, images); continue; }
            if (op == "order") { Order(e); continue; }
            uint id = e.GetProperty("slide").GetUInt32();
            string path = slides[id];
            if (op == "remove")
            {
                Fields(e, "op", "slide");
                Remove(id, path);
                continue;
            }
            if (op == "notes")
            {
                Fields(e, "op", "slide", "text");
                if (!includeNotes) throw new UnauthorizedAccessException();
                if (Single(path, "notesSlide") is not { } note)
                {
                    AddNotes(path, Value(e.GetProperty("text")));
                    continue;
                }
                if (Single(note, "slide") != path) throw new InvalidDataException();
                var body = Shapes(Edit(note)).Single(s => Role(s) == "body");
                if (!Editable(Part(note), body)) throw new UnauthorizedAccessException();
                Replace(body, Value(e.GetProperty("text")));
                continue;
            }
            var root = Edit(path);
            var shape = Shapes(root).Single(s => Id(Info(s)) == e.GetProperty("shape").GetUInt32());
            if (!Editable(root, shape)) throw new UnauthorizedAccessException();
            if (op == "text" && shape.Name == P + "sp")
            {
                Fields(e, "op", "slide", "shape", "text");
                Replace(shape, Value(e.GetProperty("text")));
            }
            else if (op == "image" && shape.Name == P + "pic")
            {
                Fields(e, "op", "slide", "shape", "attachment");
                var blip = shape.Element(P + "blipFill")!.Element(A + "blip")!;
                string old = Attr(blip, R + "embed");
                Target(path, blip, "image", "embed");
                blip.SetAttributeValue(R + "embed", Connect(path, "image", Image(e, images)));
                if (!root.Descendants().Attributes().Any(a => a.Name.Namespace == R && a.Value == old))
                    Disconnect(path, old);
            }
            else throw new InvalidDataException();
        }
        if (slides.Count == 0 || imagePaths.Count != images.Length) throw new InvalidDataException();
    }
}
