using System.Buffers.Binary;
using System.Text.Json;

internal sealed record OfficeResult(object Result, byte[]? Output = null);
internal sealed class FormatLimitException : Exception;

internal static class OfficeJob
{
    internal static bool HasSource { get; private set; }
    private const int MaxFile = 32 << 20;
    private static readonly JsonSerializerOptions Options = new() { MaxDepth = 34 };

    private static OfficeResult Receive(Stream input)
    {
        Span<byte> prefix = stackalloc byte[4];
        input.ReadExactly(prefix);
        int count = BinaryPrimitives.ReadInt32BigEndian(prefix);
        if (count is < 2 or > (514 << 10)) throw new FormatLimitException();
        byte[] header = new byte[count];
        input.ReadExactly(header);
        using var document = JsonDocument.Parse(header, new JsonDocumentOptions { MaxDepth = 34 });
        var request = document.RootElement;
        var profile = request.GetProperty("profile").GetString();
        var action = request.GetProperty("action").GetString();
        var parameters = request.GetProperty("params");
        var sizes = request.GetProperty("sizes");
        HasSource = request.GetProperty("hasSource").GetBoolean();
        if (profile is not ("docx" or "xlsx" or "pptx") ||
            action is not ("inspect" or "transform" or "render") ||
            parameters.ValueKind != JsonValueKind.Object ||
            sizes.GetArrayLength() > 16 || (HasSource && sizes.GetArrayLength() == 0))
            throw new InvalidDataException();

        int available = MaxFile;
        byte[][] files = new byte[sizes.GetArrayLength()][];
        int i = 0;
        foreach (var item in sizes.EnumerateArray())
        {
            int length = item.GetInt32();
            if (length < 0 || length > available) throw new FormatLimitException();
            available -= length;
            files[i] = new byte[length];
            input.ReadExactly(files[i++]);
        }
        if (HasSource) OfficeSafety.Check(profile, files[0], validate: false);
        var answer = profile switch
        {
            "docx" => Docx.Run(action, parameters, files),
            "xlsx" => Xlsx.Run(action, parameters, files),
            "pptx" => Pptx.Run(action, parameters, files),
            _ => throw new NotSupportedException()
        };
        if (action == "inspect")
        {
            if (answer.Output != null) throw new InvalidDataException();
        }
        else
        {
            if (answer.Output is not { Length: > 0 and <= MaxFile }) throw new FormatLimitException();
            if (action == "transform") OfficeSafety.Check(profile, answer.Output, validate: true);
            else if (!answer.Output.AsSpan().StartsWith("%PDF-"u8)) throw new InvalidDataException();
        }
        return answer;
    }

    private static void Main()
    {
        byte[] header;
        byte[]? output = null;
        try
        {
            var answer = Receive(Console.OpenStandardInput());
            header = JsonSerializer.SerializeToUtf8Bytes(new { result = answer.Result, size = answer.Output?.Length ?? 0 }, Options);
            if (header.Length > (960 << 10)) throw new FormatLimitException();
            output = answer.Output;
        }
        catch (Exception e)
        {
            string error = e switch
            {
                FormatLimitException or OutOfMemoryException => "limit",
                UnauthorizedAccessException => "denied",
                NotSupportedException => "unavailable",
                _ => "invalid"
            };
            header = JsonSerializer.SerializeToUtf8Bytes(new { error });
        }
        var stream = Console.OpenStandardOutput();
        Span<byte> prefix = stackalloc byte[4];
        BinaryPrimitives.WriteInt32BigEndian(prefix, header.Length);
        stream.Write(prefix);
        stream.Write(header);
        if (output != null) stream.Write(output);
        stream.Flush();
    }
}
