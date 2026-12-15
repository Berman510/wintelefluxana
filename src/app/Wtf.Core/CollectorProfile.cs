using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Wtf.Core;

/// <summary>One reading the collector writes for a PC: its 2.0 identity, the source that writes it,
/// and the source's own names (for people reading the profile, and for troubleshooting).</summary>
public sealed record ProfileReading(
    string MetricKey,
    string Component,
    string Sensor,
    string Reading,
    string Unit,
    string Source,
    IReadOnlyDictionary<string, string> Tags,
    string SourceSensorName,
    string SourceReadingName);

/// <summary>The 2.0 hardware profile of a PC (docs/data-model.md): every reading the collector writes
/// for it, after the one-source rule. The dashboard generator decides from it which panels and lines a
/// PC gets, as it does from the 1.x profile today. Written by the collector when the set changes.</summary>
public static class CollectorProfile
{
    public const int SchemaVersion = 1;

    static readonly JsonSerializerOptions Json = new()
    {
        WriteIndented = true,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
    };

    /// <summary>The profile's readings, one per series, sorted by key.</summary>
    public static IReadOnlyList<ProfileReading> From(IEnumerable<CanonicalReading> readings)
    {
        ArgumentNullException.ThrowIfNull(readings);
        return readings
            .DistinctBy(r => r.MetricKey, StringComparer.Ordinal)
            .OrderBy(r => r.MetricKey, StringComparer.Ordinal)
            .Select(r => new ProfileReading(
                r.MetricKey,
                LineProtocol.ComponentTag(r.Component),
                r.Sensor,
                r.Reading,
                LineProtocol.UnitTag(r.Unit),
                LineProtocol.SourceTag(r.Source),
                LineProtocol.Tags(r).Where(t => !LineProtocol.ReservedTags.Contains(t.Key)).ToDictionary(t => t.Key, t => t.Value, StringComparer.Ordinal),
                r.SourceSensorName,
                r.SourceReadingName))
            .ToList();
    }

    /// <summary>The profile as JSON.</summary>
    public static string ToJson(IReadOnlyList<ProfileReading> readings, DateTimeOffset generated)
    {
        var doc = new { schemaVersion = SchemaVersion, generatedUtc = generated.ToUniversalTime().ToString("O"), readings };
        return JsonSerializer.Serialize(doc, Json).Replace("\r\n", "\n", StringComparison.Ordinal) + "\n";
    }

    /// <summary>Writes the file whole or not at all (a reader never sees half a profile).</summary>
    public static void WriteAtomically(string path, string content)
    {
        var full = Path.GetFullPath(path);
        var temp = full + ".tmp";
        File.WriteAllText(temp, content, new UTF8Encoding(false));
        File.Move(temp, full, overwrite: true);
    }
}
