using System.Globalization;
using System.Text.Json;

namespace Wtf.Tray;

/// <summary>Reading JSON other programs wrote: a value that is missing or of another kind is "" or null, never an error.</summary>
internal static class JsonText
{
    /// <summary>The whole file, without blocking who writes it.</summary>
    /// <exception cref="IOException">Missing, or larger than <paramref name="maxBytes"/>.</exception>
    public static string ReadShared(string path, long maxBytes)
    {
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        if (stream.Length > maxBytes)
        {
            throw new IOException($"{path} is larger than expected.");
        }

        using var reader = new StreamReader(stream);
        return reader.ReadToEnd();
    }

    public static JsonElement? Get(JsonElement o, string name) =>
        o.ValueKind == JsonValueKind.Object && o.TryGetProperty(name, out var v) && v.ValueKind != JsonValueKind.Null ? v : null;

    /// <summary>A text, number or true/false as text; "" for anything else.</summary>
    public static string Text(JsonElement o, string name) => Get(o, name) is { } v ? Text(v) : "";

    public static string Text(JsonElement v) => v.ValueKind switch
    {
        JsonValueKind.String => v.GetString() ?? "",
        JsonValueKind.Number or JsonValueKind.True or JsonValueKind.False => v.GetRawText(),
        _ => "",
    };

    public static double? Number(JsonElement o, string name) =>
        Get(o, name) is { ValueKind: JsonValueKind.Number } v && v.TryGetDouble(out var d) && double.IsFinite(d) ? d : null;

    public static bool IsTrue(JsonElement o, string name) => Get(o, name)?.ValueKind == JsonValueKind.True;

    /// <summary>A time as the scripts write it (ISO 8601); without an offset it is UTC.</summary>
    public static DateTimeOffset? Time(JsonElement o, string name) =>
        DateTimeOffset.TryParse(Text(o, name), CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var t) ? t.ToUniversalTime() : null;
}
