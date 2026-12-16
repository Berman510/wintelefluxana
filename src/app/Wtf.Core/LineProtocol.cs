using System.Globalization;
using System.Text;

namespace Wtf.Core;

/// <summary>How 2.0 stores a <see cref="CanonicalReading"/> in InfluxDB (docs/data-model.md): one
/// measurement, <see cref="Measurement"/>, one float field, <see cref="Field"/>, and the reading's
/// identity in tags: <c>component</c>, <c>sensor</c>, <c>reading</c>, <c>unit</c>, <c>source</c>, then
/// the mapper's instance tags (<c>coreIndex</c>, <c>gpuIndex</c>, <c>rail</c>, ...). Telegraf adds
/// <c>host</c>. A series is one quantity on one PC, as in 1.x's <c>hwinfo</c> measurement, so the
/// series count stays what 1.x has; tags that never change for a series (<c>unit</c>) add none.</summary>
public static class LineProtocol
{
    public const string Measurement = "wtf_sensor";
    public const string Field = "value";

    /// <summary>Tag keys the schema sets itself; a mapper's instance tag may not use one.</summary>
    public static readonly IReadOnlySet<string> ReservedTags =
        new HashSet<string>(StringComparer.Ordinal) { "component", "sensor", "reading", "unit", "source", "host" };

    /// <summary>The <c>unit</c> tag's value: short, ASCII, stable (dashboards map it to a Grafana unit).</summary>
    public static string UnitTag(CanonicalUnit unit) => unit switch
    {
        CanonicalUnit.None => "none",
        CanonicalUnit.Celsius => "celsius",
        CanonicalUnit.Volt => "volt",
        CanonicalUnit.Ampere => "ampere",
        CanonicalUnit.Watt => "watt",
        CanonicalUnit.Rpm => "rpm",
        CanonicalUnit.Mhz => "mhz",
        CanonicalUnit.Percent => "percent",
        CanonicalUnit.Bytes => "bytes",
        CanonicalUnit.BytesPerSecond => "bytes_per_second",
        CanonicalUnit.Milliseconds => "ms",
        CanonicalUnit.Seconds => "s",
        CanonicalUnit.FramesPerSecond => "fps",
        CanonicalUnit.Count => "count",
        CanonicalUnit.Text => "text",
        _ => throw new ArgumentOutOfRangeException(nameof(unit), unit, null),
    };

    /// <summary>The <c>component</c> tag's value (<see cref="ComponentKind"/> in lower case).</summary>
    public static string ComponentTag(ComponentKind component) => component.ToString().ToLowerInvariant();

    /// <summary>The <c>source</c> tag's value.</summary>
    public static string SourceTag(SensorSource source) => source.ToString().ToLowerInvariant();

    /// <summary>The tag set of a reading, sorted by key (InfluxDB's recommended order). Empty tag values
    /// are left out (line protocol has no empty tag).</summary>
    public static IReadOnlyList<KeyValuePair<string, string>> Tags(CanonicalReading reading)
    {
        ArgumentNullException.ThrowIfNull(reading);
        var tags = new SortedDictionary<string, string>(StringComparer.Ordinal)
        {
            ["component"] = ComponentTag(reading.Component),
            ["sensor"] = reading.Sensor,
            ["reading"] = reading.Reading,
            ["unit"] = UnitTag(reading.Unit),
            ["source"] = SourceTag(reading.Source),
        };
        foreach (var (key, value) in reading.Tags)
        {
            if (string.IsNullOrEmpty(value))
            {
                continue;
            }

            if (ReservedTags.Contains(key))
            {
                throw new InvalidOperationException($"The mapper gave reading '{reading.Reading}' the reserved tag '{key}'.");
            }

            tags[key] = value;
        }

        return tags.Where(t => t.Value.Length > 0).ToList();
    }

    /// <summary>One line of line protocol, or null when the reading has nothing to store: no value, a
    /// value that is not a finite number, or a text reading. <paramref name="timestamp"/> is written in
    /// nanoseconds; without it the server (or Telegraf) stamps the line.</summary>
    public static string? Format(CanonicalReading reading, DateTimeOffset? timestamp = null)
    {
        ArgumentNullException.ThrowIfNull(reading);
        if (reading.Value is not double value || !double.IsFinite(value) || reading.Unit == CanonicalUnit.Text)
        {
            return null;
        }

        var sb = new StringBuilder(160);
        sb.Append(Measurement);
        foreach (var (key, tagValue) in Tags(reading))
        {
            sb.Append(',');
            Escape(sb, key);
            sb.Append('=');
            Escape(sb, tagValue);
        }

        sb.Append(' ').Append(Field).Append('=').Append(value.ToString("R", CultureInfo.InvariantCulture));
        if (timestamp is { } t)
        {
            var ns = (t.UtcTicks - DateTimeOffset.UnixEpoch.UtcTicks) * 100;
            sb.Append(' ').Append(ns.ToString(CultureInfo.InvariantCulture));
        }

        return sb.ToString();
    }

    /// <summary>Escapes a tag key or value: comma, equals sign and space take a backslash, and a
    /// backslash itself is doubled (InfluxDB reads a lone one as escaping the character after it and
    /// drops it, so <c>a\b</c> would be stored as <c>ab</c>). Line breaks cannot be escaped in line
    /// protocol and become escaped spaces; a trailing backslash cannot end a tag value even escaped,
    /// so it becomes a slash (no sensor name needs one).</summary>
    static void Escape(StringBuilder sb, string s)
    {
        for (var i = 0; i < s.Length; i++)
        {
            var c = s[i];
            switch (c)
            {
                case ',':
                case '=':
                case ' ':
                    sb.Append('\\').Append(c);
                    break;
                case '\r':
                case '\n':
                case '\t':
                    sb.Append("\\ ");
                    break;
                case '\\':
                    if (i == s.Length - 1)
                    {
                        sb.Append('/'); // a trailing backslash cannot end a tag value, even escaped
                    }
                    else
                    {
                        sb.Append("\\\\"); // a literal backslash must be doubled
                    }
                    break;
                default:
                    sb.Append(c);
                    break;
            }
        }
    }
}
