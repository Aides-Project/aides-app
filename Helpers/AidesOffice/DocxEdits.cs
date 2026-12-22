using System.Text.Json;
using System.Xml.Linq;
using static DocxPackage;

internal static partial class Docx
{
    private static void Replace(XElement paragraph, string find, string replacement)
    {
        string original = Read(paragraph);
        int start = original.IndexOf(find, StringComparison.Ordinal);
        if (find.Length == 0 || start < 0 ||
            original.IndexOf(find, start + 1, StringComparison.Ordinal) >= 0) throw new InvalidDataException();

        // Use existing run boundaries. Keep both the untouched prefix/suffix and the
        // formatting on each piece when the replacement spans several runs.
        int offset = 0, consumed = 0, end = start + find.Length;
        foreach (var node in paragraph.Descendants(W + "t"))
        {
            var text = node.Value;
            int left = Math.Max(0, start - offset);
            int right = Math.Min(text.Length, end - offset);
            offset += text.Length;
            if (right <= left) continue;
            int last = offset >= end ? replacement.Length : Math.Min(replacement.Length, consumed + right - left);
            if (last < replacement.Length && last > 0 && char.IsHighSurrogate(replacement[last - 1])) last++;
            var updated = text[..left] + replacement[consumed..last] + text[right..];
            if (text != updated)
            {
                node.Value = updated;
                if (updated.Trim() != updated) node.SetAttributeValue(XNamespace.Xml + "space", "preserve");
            }
            consumed = last;
        }
        if (Read(paragraph) != original[..start] + replacement + original[end..]) throw new InvalidDataException();
    }

    private static void Edit(DocxPackage doc, JsonElement edits, Func<JsonElement, XElement[]> blocks)
    {
        if (edits.GetArrayLength() is < 1 or > 256) throw new FormatLimitException();
        var outline = new Outline(doc);
        var used = new HashSet<string>();
        var paragraphs = outline.Paragraphs.ToDictionary(p => p.Anchor);
        foreach (var edit in edits.EnumerateArray())
        {
            var type = Line(edit.GetProperty("type"));
            if (type is "header" or "footer")
            {
                Keys(edit, "type", "section", "scope", "find", "text");
                int section = edit.GetProperty("section").GetInt32();
                bool header = type == "header";
                var scope = outline.Scope(section, header);
                if (scope.Length == 0 || !scope.SequenceEqual(edit.GetProperty("scope").EnumerateArray().Select(i => i.GetInt32())))
                    throw new UnauthorizedAccessException();
                var story = outline.Sections[section];
                string path = (header ? story.Header : story.Footer) ?? throw new InvalidDataException();
                if (!used.Add(path)) throw new InvalidDataException();
                // A default story may also be shared with a first/even page.
                // Do not edit it if the advertised default scope is insufficient.
                if (doc.Body.Descendants(W + (type + "Reference")).Any(node =>
                    (string?)node.Attribute(W + "type") != "default" &&
                    doc.Reference(Required(node, R + "id"), type) == path)) throw new UnauthorizedAccessException();
                var root = doc.Part(path, edit: true);
                if (root.Name != W + (header ? "hdr" : "ftr") ||
                    root.Descendants(W + "fldChar").Any()) throw new UnauthorizedAccessException();
                string find = Line(edit.GetProperty("find"));
                var match = root.Elements(W + "p").Single(p => Read(p).Contains(find, StringComparison.Ordinal));
                if (UnsafeParagraph(match)) throw new UnauthorizedAccessException();
                Replace(match, find, Line(edit.GetProperty("text")));
                continue;
            }

            var anchor = Line(edit.GetProperty("anchor"));
            if (!used.Add(type + ":" + anchor) || !paragraphs.TryGetValue(anchor, out var item))
                throw new InvalidDataException();
            if (item.Blocked) throw new UnauthorizedAccessException();
            doc.Part(Main, edit: true);
            if (type == "replace")
            {
                Keys(edit, "type", "anchor", "find", "text");
                Replace(item.Element, Line(edit.GetProperty("find")), Line(edit.GetProperty("text")));
            }
            else if (type == "insert")
            {
                Keys(edit, "type", "anchor", "blocks");
                var added = blocks(edit.GetProperty("blocks"));
                if (added.Length == 0) throw new InvalidDataException();
                item.Element.AddAfterSelf(added);
            }
            else throw new InvalidDataException();
        }
    }

    private static void EnsureWritable(DocxPackage doc)
    {
        foreach (var link in doc.Relations)
        {
            var type = Required(link, "Type");
            if (type == R.NamespaceName + "/settings")
            {
                var settings = doc.Part(doc.Target(link));
                foreach (var setting in settings.Elements())
                    if (setting.Name.LocalName is "documentProtection" or "writeProtection" or "trackRevisions" or "mailMerge")
                        throw new UnauthorizedAccessException();
            }
            if (type == R.NamespaceName + "/header" || type == R.NamespaceName + "/footer" ||
                type == R.NamespaceName + "/footnotes" || type == R.NamespaceName + "/endnotes" ||
                type == R.NamespaceName + "/comments")
                CheckFields(doc.Part(doc.Target(link)));
        }
        CheckFields(doc.Body);
    }

    // Fields can be split across many runs. Never export external references
    // or commands even when the requested edit is elsewhere in the document.
    private static void CheckFields(XElement part)
    {
        var instruction = string.Concat(part.Descendants().Select(e =>
            e.Name == W + "instrText" || e.Name == W + "delInstrText" ? e.Value : (string?)e.Attribute(W + "instr")));
        string[] active = ["DDE", "INCLUDETEXT", "INCLUDEPICTURE", "LINK", "RD ", "DATABASE", "MACROBUTTON"];
        if (active.Any(keyword => instruction.Contains(keyword, StringComparison.OrdinalIgnoreCase)))
            throw new UnauthorizedAccessException();
    }
}
