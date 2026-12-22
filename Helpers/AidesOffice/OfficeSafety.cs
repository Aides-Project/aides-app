using DocumentFormat.OpenXml;
using DocumentFormat.OpenXml.Packaging;
using DocumentFormat.OpenXml.Validation;
using System.IO.Compression;
using System.Xml;

/// Apply the same budgets before the SDK sees the source and on the completed copy.
/// Only a chart's embedded workbook may nest another OPC document.
internal static class OfficeSafety
{
    private sealed class Budget
    {
        public long Remaining = 64 << 20;
        public int Entries = 4096;
        public int Nodes = 1_000_000;
    }

    internal static void Check(string profile, byte[] bytes, bool validate)
    {
        CheckPackage(profile, bytes, new Budget(), nested: false);
        // Packaging may rewrite the ZIP directory on Dispose, even with AutoSave off.
        // An expandable, private copy prevents valid compressed inputs from failing
        // when their recompressed entries grow. The copy is discarded, never returned.
        using var stream = new MemoryStream(checked(bytes.Length + 65536));
        stream.Write(bytes);
        stream.Position = 0;
        var settings = new OpenSettings { AutoSave = false, MaxCharactersInPart = 16 << 20 };
        using OpenXmlPackage document = profile switch
        {
            "docx" => WordprocessingDocument.Open(stream, true, settings),
            "xlsx" => SpreadsheetDocument.Open(stream, true, settings),
            "pptx" => PresentationDocument.Open(stream, true, settings),
            _ => throw new InvalidDataException()
        };
        if (validate && new OpenXmlValidator(FileFormatVersions.Microsoft365) { MaxNumberOfErrors = 1 }
                .Validate(document).Any()) throw new InvalidDataException();
    }

    private static void CheckPackage(string profile, byte[] bytes, Budget budget, bool nested)
    {
        if (!bytes.AsSpan().StartsWith("PK\x03\x04"u8)) throw new InvalidDataException();
        using var archive = new ZipArchive(new MemoryStream(bytes, writable: false));
        var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var entry in archive.Entries)
        {
            string name = entry.FullName;
            if (--budget.Entries < 0 || entry.Length > 16 << 20 || (budget.Remaining -= entry.Length) < 0 ||
                entry.Length > (1 << 20) + entry.CompressedLength * 256L) throw new FormatLimitException();
            if (name.Length is 0 or > 512 || !names.Add(name.Normalize()) ||
                name.Split('/').Any(segment => segment is "" or "." or "..") ||
                name.Any(c => char.IsControl(c) || c is '\\' or ':' or '%' or '?'))
                throw new InvalidDataException();

            string path = name.ToLowerInvariant();
            if (path.Contains("vbaproject") || path.Contains("activex") || path.Contains("externallinks/") ||
                path.EndsWith(".bin") || path.StartsWith("_xmlsignatures/")) throw new UnauthorizedAccessException();
            using var source = entry.Open();
            byte[] part = new byte[(int)entry.Length];
            source.ReadExactly(part);
            if (source.ReadByte() != -1) throw new InvalidDataException();
            if (path.EndsWith(".xml") || path.EndsWith(".rels") || path.EndsWith(".vml"))
                CheckXml(part, budget);
            else if (!nested && profile == "pptx" && path.StartsWith("ppt/embeddings/") && path.EndsWith(".xlsx"))
                CheckPackage("xlsx", part, budget, nested: true);
            else if (!path.EndsWith(".png") && !path.EndsWith(".jpg") && !path.EndsWith(".jpeg") &&
                     !path.EndsWith(".gif") && !path.EndsWith(".emf") && !path.EndsWith(".wmf") &&
                     !path.EndsWith(".odttf") && !path.EndsWith(".fntdata"))
                throw new UnauthorizedAccessException();
        }
        string main = profile switch
        {
            "docx" => "word/document.xml",
            "xlsx" => "xl/workbook.xml",
            "pptx" => "ppt/presentation.xml",
            _ => throw new InvalidDataException()
        };
        if (!names.Contains("[Content_Types].xml") || !names.Contains("_rels/.rels") || !names.Contains(main))
            throw new InvalidDataException();
    }

    private static void CheckXml(byte[] data, Budget budget)
    {
        using var reader = XmlReader.Create(new MemoryStream(data, writable: false), new XmlReaderSettings
        {
            DtdProcessing = DtdProcessing.Prohibit, XmlResolver = null, MaxCharactersInDocument = 16 << 20
        });
        while (reader.Read())
        {
            if (--budget.Nodes < 0 || reader.Depth > 128 || reader.AttributeCount > 512)
                throw new FormatLimitException();
            if (reader.NodeType == XmlNodeType.ProcessingInstruction) throw new UnauthorizedAccessException();
            if (reader.NodeType != XmlNodeType.Element) continue;
            if (reader.LocalName is "OLEObject" or "oleObject" or "altChunk" or "updateFields")
            {
                if (reader.LocalName != "updateFields" ||
                    reader.GetAttribute("val", reader.NamespaceURI) is not ("false" or "0" or "off"))
                    throw new UnauthorizedAccessException();
            }
            while (reader.MoveToNextAttribute())
            {
                if (reader.LocalName == "TargetMode" && reader.Value != "Internal") throw new UnauthorizedAccessException();
                if (reader.LocalName == "Target" && (reader.Value.Contains(':') || reader.Value.StartsWith("//") ||
                    reader.Value.Contains('\\'))) throw new UnauthorizedAccessException();
                if (reader.LocalName is "ContentType" or "Type")
                {
                    var value = reader.Value.ToLowerInvariant();
                    if (value.Contains("macroenabled") || value.Contains("vba") || value.Contains("oleobject") ||
                        value.Contains("activex") || value.Contains("macrosheet") || value.Contains("externallink"))
                        throw new UnauthorizedAccessException();
                }
            }
        }
    }
}
