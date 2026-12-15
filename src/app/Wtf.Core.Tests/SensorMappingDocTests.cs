using System.Text;
using Xunit;

namespace Wtf.Core.Tests;

/// <summary>Keeps the published mapping (<c>docs/sensor-mapping.md</c>) in step with the mapper: its
/// tables, from "## CPU" up to "## Readings with no hardware-component equivalent", are exactly what
/// <see cref="HwinfoMapper"/> produces for the reference profile. After a mapper change, regenerate
/// them: set WTF_UPDATE_SENSOR_MAPPING=1 and run this test, then review the diff.</summary>
public class SensorMappingDocTests
{
    const string Start = "## CPU\n";
    const string End = "## Readings with no hardware-component equivalent\n";

    static readonly (ComponentKind Kind, string Heading)[] Sections =
    [
        (ComponentKind.Cpu, "CPU"),
        (ComponentKind.Gpu, "GPU"),
        (ComponentKind.Board, "Board (Super I/O)"),
        (ComponentKind.Memory, "Memory"),
        (ComponentKind.Dimm, "DIMM"),
        (ComponentKind.Drive, "Drives"),
        (ComponentKind.System, "System"),
        (ComponentKind.Network, "Network adapters"),
        (ComponentKind.Addon, "Add-on devices"),
        (ComponentKind.Other, "Other (no hardware component)"),
    ];

    static string UnitLabel(CanonicalUnit u) => u switch
    {
        CanonicalUnit.None => "\u2013",
        CanonicalUnit.Celsius => "\u00b0C",
        CanonicalUnit.Volt => "V",
        CanonicalUnit.Ampere => "A",
        CanonicalUnit.Watt => "W",
        CanonicalUnit.Rpm => "RPM",
        CanonicalUnit.Mhz => "MHz",
        CanonicalUnit.Percent => "%",
        CanonicalUnit.Bytes => "B",
        CanonicalUnit.BytesPerSecond => "B/s",
        CanonicalUnit.Milliseconds => "ms",
        CanonicalUnit.Seconds => "s",
        CanonicalUnit.FramesPerSecond => "FPS",
        CanonicalUnit.Count => "count",
        _ => "text",
    };

    /// <summary>The generated part of the document: one section per component, one table per 1.x sensor.</summary>
    internal static string Tables()
    {
        var rows = ReferenceData.Hwinfo.Select(r => (Source: r, Mapped: HwinfoMapper.ToCanonical(r))).ToList();
        var sb = new StringBuilder();
        foreach (var (kind, heading) in Sections)
        {
            var sensors = rows.Where(x => x.Mapped.Component == kind).GroupBy(x => x.Source.SensorName).ToList();
            if (sensors.Count == 0)
            {
                continue;
            }

            sb.Append("## ").Append(heading).Append("\n\n");
            foreach (var sensor in sensors)
            {
                var list = sensor.ToList();
                // Tags with the same value on every row are stated once, above the table.
                var fixedTags = list[0].Mapped.Tags
                    .Where(t => !string.IsNullOrEmpty(t.Value) && list.All(x => x.Mapped.Tags.TryGetValue(t.Key, out var v) && v == t.Value))
                    .OrderBy(t => t.Key, StringComparer.Ordinal)
                    .ToList();
                var fixedKeys = fixedTags.Select(t => t.Key).ToHashSet(StringComparer.Ordinal);

                sb.Append("### `").Append(sensor.Key).Append("`\n\n");
                sb.Append("2.0 sensor `").Append(list[0].Mapped.Sensor).Append('`');
                if (fixedTags.Count > 0)
                {
                    sb.Append(", fixed tags ").Append(string.Join(", ", fixedTags.Select(t => "`" + t.Key + "=" + t.Value + "`")));
                }

                sb.Append(".\n\n");
                sb.Append("| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |\n");
                sb.Append("|---|---|---|---|---|---|\n");
                foreach (var (source, mapped) in list)
                {
                    var tags = mapped.Tags
                        .Where(t => !string.IsNullOrEmpty(t.Value) && !fixedKeys.Contains(t.Key))
                        .OrderBy(t => t.Key, StringComparer.Ordinal)
                        .Select(t => t.Key + "=" + t.Value)
                        .ToList();
                    sb.Append("| ").Append(source.ReadingName)
                        .Append(" | ").Append(source.Type)
                        .Append(" | ").Append(source.Unit)
                        .Append(" | ").Append(mapped.Reading)
                        .Append(" | ").Append(UnitLabel(mapped.Unit))
                        .Append(" | ").Append(tags.Count > 0 ? string.Join(", ", tags) : "\u2013")
                        .Append(" |\n");
                }

                sb.Append('\n');
            }
        }

        return sb.ToString();
    }

    [Fact]
    public void The_published_mapping_tables_are_what_the_mapper_produces()
    {
        var path = ReferenceData.RepoPath("docs", "sensor-mapping.md");
        var raw = File.ReadAllText(path);
        var crlf = raw.Contains("\r\n", StringComparison.Ordinal);
        var doc = raw.Replace("\r\n", "\n", StringComparison.Ordinal);
        var start = doc.IndexOf(Start, StringComparison.Ordinal);
        var end = doc.IndexOf(End, StringComparison.Ordinal);
        Assert.True(start >= 0 && end > start, "docs/sensor-mapping.md lost its \"## CPU\" or \"## Readings with no hardware-component equivalent\" heading");

        var expected = Tables();
        var actual = doc[start..end];
        if (actual != expected && Environment.GetEnvironmentVariable("WTF_UPDATE_SENSOR_MAPPING") == "1")
        {
            var updated = doc[..start] + expected + doc[end..];
            File.WriteAllText(path, crlf ? updated.Replace("\n", "\r\n", StringComparison.Ordinal) : updated, new UTF8Encoding(false));
            return;
        }

        Assert.True(actual == expected,
            "docs/sensor-mapping.md's tables differ from the mapper's output: set WTF_UPDATE_SENSOR_MAPPING=1, run this test and review the diff.\n"
            + FirstDifference(expected, actual));
    }

    static string FirstDifference(string expected, string actual)
    {
        var e = expected.Split('\n');
        var a = actual.Split('\n');
        for (var i = 0; i < Math.Max(e.Length, a.Length); i++)
        {
            var el = i < e.Length ? e[i] : "(end)";
            var al = i < a.Length ? a[i] : "(end)";
            if (el != al)
            {
                return $"first difference at table line {i + 1}:\n  mapper: {el}\n  doc:    {al}";
            }
        }

        return "";
    }
}
