using DocumentFormat.OpenXml;
using DocumentFormat.OpenXml.Packaging;
using DocumentFormat.OpenXml.Wordprocessing;
using System.Text.Json;

internal static class Docx
{
    internal static OfficeResult Run(string action, JsonElement parameters, byte[][] files)
    {
        if (action == "inspect" && OfficeJob.HasSource && files.Length == 1 && !parameters.EnumerateObject().Any())
        {
            using var streamCopy = new MemoryStream(files[0].Length + 65536);
            streamCopy.Write(files[0]);
            streamCopy.Position = 0;
            using var source = WordprocessingDocument.Open(streamCopy, true, new OpenSettings { AutoSave = false });
            string text = source.MainDocumentPart?.Document?.Body?.InnerText ?? throw new InvalidDataException();
            return new OfficeResult(new { text });
        }
        if (action != "transform" || files.Length != 0 || parameters.EnumerateObject().Count() != 1 ||
            parameters.GetProperty("text").GetString() is not string value) throw new InvalidDataException();
        using var stream = new MemoryStream();
        using (var document = WordprocessingDocument.Create(stream, WordprocessingDocumentType.Document))
        {
            document.AddMainDocumentPart().Document =
                new Document(new Body(new Paragraph(new Run(new Text(value) { Space = SpaceProcessingModeValues.Preserve }))));
        }
        return new OfficeResult(new { text = value }, stream.ToArray());
    }
}
