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

    /// <summary>The earliest and latest times line protocol can carry (signed 64-bit nanoseconds
    /// since 1970, 1677-09-21 to 2262-04-11).</summary>
    public static readonly DateTimeOffset MinTime = DateTimeOffset.UnixEpoch.AddTicks(-(long.MaxValue - 1) / 100);

    /// <inheritdoc cref="MinTime"/>
    public static readonly DateTimeOffset MaxTime = DateTimeOffset.UnixEpoch.AddTicks((long.MaxValue - 1) / 100);

    /// <summary>One line of line protocol, or null when the reading has nothing to store: no value, a
    /// value that is not a finite number, or a text reading (its tags are checked all the same). <paramref name="timestamp"/> is written in
    /// nanoseconds; without it the server (or Telegraf) stamps the line. Every tag is written so that
    /// it parses back to exactly the reading's tag (<see cref="Escape"/>); a tag that cannot be written
    /// that way is refused, not altered, so two readings can never be stored as one series.</summary>
    /// <exception cref="InvalidOperationException">A tag the line cannot carry unchanged, or a mapper tag that overwrites the schema.</exception>
    /// <exception cref="ArgumentOutOfRangeException"><paramref name="timestamp"/> is outside <see cref="MinTime"/>..<see cref="MaxTime"/>.</exception>
    public static string? Format(CanonicalReading reading, DateTimeOffset? timestamp = null)
    {
        ArgumentNullException.ThrowIfNull(reading);

        // Tags first, even for a reading with nothing to store now: a series whose tags cannot be
        // written is refused whether or not it has a value this poll, so it never enters the profile
        // as a series that could not be stored.
        var sb = new StringBuilder(160);
        sb.Append(Measurement);
        foreach (var (key, tagValue) in Tags(reading))
        {
            sb.Append(',');
            Escape(sb, key, reading);
            sb.Append('=');
            Escape(sb, tagValue, reading);
        }

        if (reading.Value is not double value || !double.IsFinite(value) || reading.Unit == CanonicalUnit.Text)
        {
            return null;
        }

        if (timestamp is { } at && (at < MinTime || at > MaxTime))
        {
            throw new ArgumentOutOfRangeException(nameof(timestamp), at, $"Line protocol carries times from {MinTime:O} to {MaxTime:O}.");
        }

        sb.Append(' ').Append(Field).Append('=').Append(value.ToString("R", CultureInfo.InvariantCulture));
        if (timestamp is { } t)
        {
            var ns = (t.UtcTicks - DateTimeOffset.UnixEpoch.UtcTicks) * 100;
            sb.Append(' ').Append(ns.ToString(CultureInfo.InvariantCulture));
        }

        return sb.ToString();
    }

    /// <summary>Writes a tag key or value so that it parses back unchanged. The pinned Telegraf's
    /// parser (checked on 1.40.4, the same rule as InfluxDB's) turns a backslash before a comma, equals
    /// sign or space into that character and keeps every other backslash as it is: so those three take
    /// a backslash and nothing else is escaped (<c>a\b</c> is written as is; <c>a\,b</c> becomes
    /// <c>a\\,b</c>). Control characters (line breaks end the line, a tab is a separator), a
    /// trailing backslash (it would escape the separator after it) and half a surrogate pair (UTF-8 has none: it would
    /// be stored as another character) cannot be carried; such a tag is refused with the reason rather than altered.
    /// The scripts' ConvertTo-LineProtocol (Influx.psm1) has the same rule; tests/fixtures/line-protocol-cases.json is
    /// run through both.</summary>
    static void Escape(StringBuilder sb, string s, CanonicalReading reading)
    {
        if (s.Length == 0)
        {
            throw new InvalidOperationException($"Reading '{reading.SourceSensorName}' / '{reading.SourceReadingName}' has a tag without a name, which line protocol cannot carry; it is not written.");
        }

        for (var i = 0; i < s.Length; i++)
        {
            var c = s[i];
            if (char.IsControl(c))
            {
                throw new InvalidOperationException($"Reading '{reading.SourceSensorName}' / '{reading.SourceReadingName}' has a tag with a control character (U+{(int)c:X4}), which line protocol cannot carry; it is not written.");
            }

            if (char.IsSurrogate(c))
            {
                if (i + 1 == s.Length || !char.IsSurrogatePair(c, s[i + 1]))
                {
                    throw new InvalidOperationException($"Reading '{reading.SourceSensorName}' / '{reading.SourceReadingName}' has a tag that is not valid Unicode (U+{(int)c:X4} alone), which line protocol cannot carry; it is not written.");
                }

                sb.Append(c);
                c = s[++i];
            }
            else if (c is ',' or '=' or ' ')
            {
                sb.Append('\\');
            }

            sb.Append(c);
        }

        if (s.EndsWith('\\'))
        {
            throw new InvalidOperationException($"Reading '{reading.SourceSensorName}' / '{reading.SourceReadingName}' has a tag ending in a backslash ('{s}'), which line protocol cannot carry; it is not written.");
        }
    }
}
