using System.Buffers.Binary;
using System.IO.Compression;
using System.Text.Json;

internal sealed partial class Pptx
{
    private readonly Dictionary<string, (int Width, int Height)> dimensions = [];
    private int availablePixels = 24_000_000;
    private readonly Dictionary<int, string> imagePaths = [];

    private string Image(JsonElement edit, byte[][] images)
    {
        int index = edit.GetProperty("attachment").GetInt32();
        if (index < 0 || index >= images.Length) throw new InvalidDataException();
        if (!imagePaths.TryGetValue(index, out var path))
        {
            var size = Png(images[index]);
            path = Allocate("ppt/media/aides", ".png", "image/png");
            dimensions.Add(path, size);
            added.Add(path, images[index]);
            imagePaths.Add(index, path);
        }
        return path;
    }

    // Same attachment policy as DocxImages.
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
