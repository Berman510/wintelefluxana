using System.Text.Json;
using System.Text.Json.Serialization;

namespace Wtf.Core;

/// <summary>One 1.x reading of a PC (a row of its hardware profile) and what it is in 2.0: the
/// transition dashboards read 1.x history from the <c>hwinfo</c> measurement through these, next to
/// 2.0's <c>wtf_sensor</c>, so a time range across the upgrade has no gap.</summary>
/// <param name="SensorName">1.x tag <c>sensorName</c>.</param>
/// <param name="ReadingName">1.x tag <c>readingName</c>.</param>
/// <param name="Field">1.x field (the reading type: temp, volt, clock, ...).</param>
/// <param name="Factor">With <paramref name="Offset"/>, converts the 1.x value into the 2.0 unit:
/// value * Factor + Offset (MB to bytes: 1048576 and 0; Fahrenheit to Celsius: 5/9 and -160/9).</param>
public sealed record TransitionEntry(
    string SensorName,
    string ReadingName,
    string Field,
    double Factor,
    double Offset,
    string Component,
    string Sensor,
    string Reading,
    string Unit,
    IReadOnlyDictionary<string, string> Tags,
    string MetricKey);

/// <summary>The transition map of a PC: every row of its 1.x hardware profile mapped to 2.0 (docs/data-model.md).</summary>
public static class TransitionMap
{
    static readonly JsonSerializerOptions Json = new()
    {
        WriteIndented = true,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.Never,
        Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
    };

    /// <summary>The rows of a 1.x hardware profile (Get-HardwareProfile.ps1): its <c>Readings</c>
    /// (Sensor, Reading, Field, Unit). The degree sign some profiles store mis-encoded (UTF-8 read as Latin-1) is repaired.</summary>
    public static IReadOnlyList<HwinfoReading> ReadProfile(string json)
    {
        using var doc = JsonDocument.Parse(json);
        return doc.RootElement.GetProperty("Readings").EnumerateArray()
            .Select(r => new HwinfoReading(
                r.GetProperty("Sensor").GetString() ?? "",
                r.GetProperty("Reading").GetString() ?? "",
                r.GetProperty("Field").GetString() ?? "",
                (r.TryGetProperty("Unit", out var u) ? u.GetString() ?? "" : "").Replace("\u00c2\u00b0", "\u00b0", StringComparison.Ordinal),
                null))
            .ToList();
    }

    /// <summary>Maps each distinct row (sensor, reading, field); a row listed twice is one 1.x series.</summary>
    public static IReadOnlyList<TransitionEntry> Build(IEnumerable<HwinfoReading> rows)
    {
        ArgumentNullException.ThrowIfNull(rows);
        return rows
            .DistinctBy(r => (r.SensorName, r.ReadingName, r.Type))
            .Select(r =>
            {
                // The conversion is linear (sizes, rates, Fahrenheit): two points give factor and offset.
                var zero = HwinfoMapper.ToCanonical(r with { Value = 0 }).Value ?? 0;
                var c = HwinfoMapper.ToCanonical(r with { Value = 1 });
                var tags = LineProtocol.Tags(c)
                    .Where(t => !LineProtocol.ReservedTags.Contains(t.Key))
                    .ToDictionary(t => t.Key, t => t.Value, StringComparer.Ordinal);
                return new TransitionEntry(
                    r.SensorName, r.ReadingName, r.Type, (c.Value ?? 1) - zero, zero,
                    LineProtocol.ComponentTag(c.Component), c.Sensor, c.Reading, LineProtocol.UnitTag(c.Unit),
                    tags, c.MetricKey);
            })
            .ToList();
    }

    /// <summary>The map as JSON (the file the dashboard generator reads).</summary>
    public static string ToJson(IReadOnlyList<TransitionEntry> entries, string source)
    {
        var doc = new { schemaVersion = 1, generatedFrom = source, entries };
        return JsonSerializer.Serialize(doc, Json).Replace("\r\n", "\n", StringComparison.Ordinal) + "\n";
    }
}
