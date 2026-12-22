using System.Buffers.Binary;
using System.IO.Compression;
using System.Text.Json;
using System.Xml.Linq;
using static DocxPackage;

internal static partial class Docx
{
    private sealed partial class Writer
    {
        private readonly HashSet<int> attachments = [];
        internal bool AllUsed => attachments.Count == images.Length;
        private int availablePixels = 24_000_000;
        private uint drawingId;

        private XElement Picture(JsonElement block)
        {
            Keys(block, "type", "attachment", "description");
            int index = block.GetProperty("attachment").GetInt32();
            if (!attachments.Add(index) || index < 0 || index >= images.Length) throw new InvalidDataException();
            string description = Line(block.GetProperty("description"));
            if (description.Length > 1024) throw new FormatLimitException();
            var bytes = images[index];
            var (width, height) = Png(bytes);

            XNamespace wp = "http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing";
            XNamespace a = "http://schemas.openxmlformats.org/drawingml/2006/main";
            XNamespace pic = "http://schemas.openxmlformats.org/drawingml/2006/picture";
            if (drawingId == 0) drawingId = doc.Body.Descendants(wp + "docPr")
                .Select(e => (uint)e.Attribute("id")!).DefaultIfEmpty(0u).Max();
            string path;
            do { path = "word/media/aides" + checked(++drawingId) + ".png"; } while (doc.Has(path));
            doc.AddImage(path, bytes);
            string id = Link("image", path);
            doc.Part(Content, edit: true).Add(new XElement(Types + "Override",
                new XAttribute("PartName", "/" + path), new XAttribute("ContentType", "image/png")));

            // At most five inches per side at 96 dpi. Use identical layout and
            // transform extents so the picture remains proportional.
            double scale = Math.Min(9525, 4572000d / Math.Max(width, height));
            XElement Size(XName name) => new(name, new XAttribute("cx", (int)(width * scale)),
                new XAttribute("cy", (int)(height * scale)));
            var picture = new XElement(pic + "pic", new XAttribute(XNamespace.Xmlns + "pic", pic.NamespaceName),
                new XElement(pic + "nvPicPr",
                    new XElement(pic + "cNvPr", new XAttribute("id", drawingId), new XAttribute("name", "Picture " + drawingId)),
                    new XElement(pic + "cNvPicPr")),
                new XElement(pic + "blipFill",
                    new XElement(a + "blip", new XAttribute(XNamespace.Xmlns + "r", R.NamespaceName), new XAttribute(R + "embed", id)),
                    new XElement(a + "stretch", new XElement(a + "fillRect"))),
                new XElement(pic + "spPr",
                    new XElement(a + "xfrm", new XElement(a + "off", new XAttribute("x", 0), new XAttribute("y", 0)), Size(a + "ext")),
                    new XElement(a + "prstGeom", new XAttribute("prst", "rect"), new XElement(a + "avLst"))));
            var inline = new XElement(wp + "inline", new XAttribute(XNamespace.Xmlns + "wp", wp.NamespaceName),
                Size(wp + "extent"),
                new XElement(wp + "docPr", new XAttribute("id", drawingId), new XAttribute("name", "Picture " + drawingId),
                    new XAttribute("descr", description)),
                new XElement(a + "graphic", new XAttribute(XNamespace.Xmlns + "a", a.NamespaceName),
                    new XElement(a + "graphicData", new XAttribute("uri", pic.NamespaceName), picture)));
            return new XElement(W + "p", new XElement(W + "r", new XElement(W + "drawing", inline)));
        }

        // Accept only bounded, non-interlaced 8-bit PNG. Check the compressed
        // stream, row shape, filters and chunk integrity before embedding.
        private (int Width, int Height) Png(byte[] bytes)
        {
            ReadOnlySpan<byte> data = bytes;
            if (data.Length > 8 << 20) throw new FormatLimitException();
            if (!data.StartsWith(new byte[] { 137, 80, 78, 71, 13, 10, 26, 10 })) throw new InvalidDataException();
            data = data[8..];
            int width = 0, height = 0, channels = 0, chunks = 0;
            using var pixels = new MemoryStream();
            while (data.Length >= 12)
            {
                if (++chunks > 4096) throw new FormatLimitException();
                int length = BinaryPrimitives.ReadInt32BigEndian(data);
                if (length < 0 || length > data.Length - 12) throw new InvalidDataException();
                var type = data.Slice(4, 4);
                var payload = data.Slice(8, length);
                uint crc = uint.MaxValue;
                foreach (var b in data.Slice(4, length + 4))
                {
                    crc ^= b;
                    for (int i = 0; i < 8; i++) crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xedb88320u : crc >> 1;
                }
                if (~crc != BinaryPrimitives.ReadUInt32BigEndian(data[(8 + length)..])) throw new InvalidDataException();
                data = data[(length + 12)..];
                if (chunks == 1)
                {
                    if (!type.SequenceEqual("IHDR"u8) || length != 13 || payload[8] != 8 ||
                        !payload[10..].SequenceEqual(new byte[] { 0, 0, 0 })) throw new InvalidDataException();
                    width = BinaryPrimitives.ReadInt32BigEndian(payload);
                    height = BinaryPrimitives.ReadInt32BigEndian(payload[4..]);
                    if (width is < 1 or > 8192 || height is < 1 or > 8192 ||
                        width * height > 16_000_000 || (availablePixels -= width * height) < 0) throw new FormatLimitException();
                    channels = payload[9] switch { 0 => 1, 2 => 3, 4 => 2, 6 => 4, _ => throw new InvalidDataException() };
                }
                else if (type.SequenceEqual("IDAT"u8)) pixels.Write(payload);
                else if (type.SequenceEqual("IEND"u8))
                {
                    if (length != 0 || data.Length != 0 || pixels.Length < 6) throw new InvalidDataException();
                    pixels.Position = 0;
                    using var zlib = new ZLibStream(pixels, CompressionMode.Decompress);
                    var row = new byte[width * channels + 1];
                    uint s1 = 1, s2 = 0;
                    for (int y = 0; y < height; y++)
                    {
                        zlib.ReadExactly(row);
                        if (row[0] > 4) throw new InvalidDataException();
                        foreach (var b in row)
                        {
                            s1 = (s1 + b) % 65521;
                            s2 = (s2 + s1) % 65521;
                        }
                    }
                    if (zlib.ReadByte() != -1 || (s2 << 16 | s1) != BinaryPrimitives.ReadUInt32BigEndian(
                        pixels.GetBuffer().AsSpan((int)pixels.Length - 4))) throw new InvalidDataException();
                    return (width, height);
                }
                else if (pixels.Length != 0 || !(type.SequenceEqual("sRGB"u8) && length == 1 ||
                    type.SequenceEqual("pHYs"u8) && length == 9 || type.SequenceEqual("gAMA"u8) && length == 4 ||
                    type.SequenceEqual("cHRM"u8) && length == 32)) throw new InvalidDataException();
            }
            throw new InvalidDataException();
        }
    }
}
