using System.Globalization;
using System.Text.Json;
using Xunit;

namespace Wtf.Core.Tests;

/// <summary>The 2.0 storage schema (<see cref="LineProtocol"/>): one measurement, one field, the
/// identity in tags, on the reference machine's readings from both sources.</summary>
public class LineProtocolTests
{
    static IEnumerable<CanonicalReading> AllReferenceReadings()
    {
        var context = ReferenceData.LhmContext;
        return ReferenceData.Hwinfo.Select(HwinfoMapper.ToCanonical)
            .Concat(ReferenceData.Lhm.Select(r => LhmMapper.ToCanonical(r, context)));
    }

    [Fact]
    public void A_reading_is_one_line_with_its_identity_in_sorted_tags()
    {
        var r = HwinfoMapper.ToCanonical(new HwinfoReading("CPU [#0]: AMD Ryzen 7 9850X3D", "Core 3 Clock (perf #1)", "clock", "MHz", 5225.5));
        var line = LineProtocol.Format(r, DateTimeOffset.FromUnixTimeMilliseconds(1_765_000_000_123));

        Assert.Equal(
            "wtf_sensor,component=cpu,coreIndex=3,cpuIndex=0,reading=cpu_core_clock,sensor=cpu,source=hwinfo,unit=mhz value=5225.5 1765000000123000000",
            line);
    }

    [Fact]
    public void Tag_values_are_escaped()
    {
        var r = new CanonicalReading(ComponentKind.Network, "nic[local_area_connection_2]", "nic_rate", CanonicalUnit.BytesPerSecond, SensorSource.Lhm, 10,
            "x", "y", new Dictionary<string, string?> { ["nicName"] = "Local Area Connection* 2", ["op"] = "a,b=c", ["empty"] = "" });
        var line = LineProtocol.Format(r);

        Assert.Equal(
            "wtf_sensor,component=network,nicName=Local\\ Area\\ Connection*\\ 2,op=a\\,b\\=c,reading=nic_rate,sensor=nic[local_area_connection_2],source=lhm,unit=bytes_per_second value=10",
            line);
    }

    [Fact]
    public void A_backslash_is_written_as_is_unless_it_precedes_an_escaped_character()
    {
        // Telegraf (and InfluxDB) keep a backslash that does not precede a comma, equals sign or space:
        // doubling it would store two (checked against the pinned Telegraf; Telegraf_parses_every_tag_back_unchanged).
        var r = new CanonicalReading(ComponentKind.Network, "nic[local_area_connection_2]", "nic_rate", CanonicalUnit.BytesPerSecond, SensorSource.Lhm, 10,
            "x", "y", new Dictionary<string, string?> { ["devicePath"] = "\\Device\\Ndis\\NIC", ["name"] = "a\\,b" });
        var line = LineProtocol.Format(r);

        Assert.Contains("devicePath=\\Device\\Ndis\\NIC,", line, StringComparison.Ordinal);
        Assert.Contains(",name=a\\\\,b,", line, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("x\\")]
    [InlineData("a\nb")]
    [InlineData("a\rb")]
    [InlineData("a\tb")]
    [InlineData("a\u0001b")]
    public void A_tag_line_protocol_cannot_carry_is_refused_not_altered(string value)
    {
        // Before, "x\\" was written as "x/" and line breaks as spaces: two different sensors could be
        // stored as one series. Now the reading is refused with the reason.
        var r = new CanonicalReading(ComponentKind.Drive, "drive", "drive_temp", CanonicalUnit.Celsius, SensorSource.Lhm, 30, "Drive", "Temp",
            new Dictionary<string, string?> { ["driveId"] = value });
        var ex = Assert.Throws<InvalidOperationException>(() => LineProtocol.Format(r));
        Assert.Contains("cannot carry", ex.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void A_tag_with_half_a_character_is_refused()
    {
        // UTF-8 has none: two such names would both be stored with a replacement character, as one series.
        foreach (var value in new[] { "a\ud83d", "\ude00b", "\ude00\ud83d" })      // not InlineData: an attribute's text is UTF-8
        {
            var ex = Assert.Throws<InvalidOperationException>(() => LineProtocol.Format(Reading(("driveId", value))));
            Assert.Contains("not valid Unicode", ex.Message, StringComparison.Ordinal);
        }
    }

    [Fact]
    public void A_tag_without_a_name_is_refused() =>
        Assert.Contains("without a name", Assert.Throws<InvalidOperationException>(() => LineProtocol.Format(Reading(("", "x")))).Message, StringComparison.Ordinal);

    static CanonicalReading Reading((string Key, string? Value) tag, double value = 1.5) =>
        new(ComponentKind.Drive, "drive", "drive_temp", CanonicalUnit.Celsius, SensorSource.Lhm, value, "Drive", "Temp", new Dictionary<string, string?> { [tag.Key] = tag.Value });

    /// <summary>tests/fixtures/line-protocol-cases.json, which the scripts' writer (ConvertTo-LineProtocol) is tested with too: one policy.</summary>
    [Theory]
    [InlineData("en-US")]
    [InlineData("de-DE")]
    [InlineData("sv-SE")]      // has a minus sign of its own
    public void Writes_the_shared_cases_as_the_scripts_do(string culture)
    {
        using var cases = JsonDocument.Parse(File.ReadAllText(ReferenceData.RepoPath("tests", "fixtures", "line-protocol-cases.json")));
        var before = CultureInfo.CurrentCulture;
        CultureInfo.CurrentCulture = CultureInfo.GetCultureInfo(culture);
        try
        {
            foreach (var c in cases.RootElement.GetProperty("names").EnumerateArray())
            {
                var name = c.GetProperty("name").GetString()!;
                if (c.TryGetProperty("refused", out var why))
                {
                    foreach (var tag in new[] { ("driveId", name), (name, "v") })
                    {
                        Assert.Contains(why.GetString()!, Assert.Throws<InvalidOperationException>(() => LineProtocol.Format(Reading(tag))).Message, StringComparison.Ordinal);
                    }
                }
                else
                {
                    var written = c.GetProperty("written").GetString();
                    Assert.Contains($",driveId={written},reading=", LineProtocol.Format(Reading(("driveId", name))), StringComparison.Ordinal);
                    Assert.Contains($",{written}=v", LineProtocol.Format(Reading((name, "v"))), StringComparison.Ordinal);
                }
            }

            foreach (var c in cases.RootElement.GetProperty("numbers").EnumerateArray())
            {
                var line = LineProtocol.Format(Reading(("driveId", "x"), double.Parse(c.GetProperty("value").GetString()!, CultureInfo.InvariantCulture)));
                Assert.Equal(c.GetProperty("written").GetString(), line?.Split(" value=")[1]);
            }

            foreach (var c in cases.RootElement.GetProperty("times").EnumerateArray())
            {
                var at = DateTimeOffset.UnixEpoch.AddTicks(long.Parse(c.GetProperty("ticks").GetString()!, CultureInfo.InvariantCulture));
                if (c.GetProperty("written").GetString() is { } written)
                {
                    Assert.EndsWith(" value=1.5 " + written, LineProtocol.Format(Reading(("driveId", "x")), at), StringComparison.Ordinal);
                }
                else
                {
                    Assert.Throws<ArgumentOutOfRangeException>(() => LineProtocol.Format(Reading(("driveId", "x")), at));
                }
            }
        }
        finally
        {
            CultureInfo.CurrentCulture = before;
        }
    }

    [Fact]
    public void A_time_line_protocol_cannot_carry_is_refused()
    {
        var r = new CanonicalReading(ComponentKind.Cpu, "cpu", "cpu_package_power", CanonicalUnit.Watt, SensorSource.Lhm, 1, "x", "y", new Dictionary<string, string?>());
        Assert.EndsWith(" -9223372036854775800", LineProtocol.Format(r, LineProtocol.MinTime), StringComparison.Ordinal);
        Assert.EndsWith(" 9223372036854775800", LineProtocol.Format(r, LineProtocol.MaxTime), StringComparison.Ordinal);
        Assert.Throws<ArgumentOutOfRangeException>(() => LineProtocol.Format(r, DateTimeOffset.MaxValue));
        Assert.Throws<ArgumentOutOfRangeException>(() => LineProtocol.Format(r, new DateTimeOffset(1600, 1, 1, 0, 0, 0, TimeSpan.Zero)));
    }

    [Fact]
    public void Telegraf_parses_every_tag_back_unchanged()
    {
        if (TelegrafParser.Find() is not { } telegraf)
        {
            return;   // locally without WTF_TELEGRAF; CI always sets it (TelegrafParser.Find fails there without it)
        }

        var values = new[] { "a\\b", "a\\,b", "a\\ b", "a\\=b", "\\Device\\Ndis", "a,b=c d", "\u00b0C \u00e9", "x\\\\y", "=", ",", " lead", "trail " };
        var readings = values.Select((v, i) => new CanonicalReading(ComponentKind.Drive, "drive " + v, "drive_temp", CanonicalUnit.Celsius, SensorSource.Lhm, i, "Drive", "Temp",
            new Dictionary<string, string?> { ["driveId"] = v, ["k=" + i] = "v" })).ToList();
        var at = DateTimeOffset.FromUnixTimeMilliseconds(1_765_000_000_123).AddTicks(4567);
        var parsed = TelegrafParser.Parse(telegraf, readings.Select(r => LineProtocol.Format(r, at)!));

        Assert.Equal(readings.Count, parsed.Count);
        foreach (var (r, p) in readings.Zip(parsed.OrderBy(p => p.Value)))
        {
            Assert.Equal(LineProtocol.Measurement, p.Name);
            Assert.Equal(LineProtocol.Tags(r).ToDictionary(t => t.Key, t => t.Value), p.Tags);
            Assert.Equal((at.UtcTicks - DateTimeOffset.UnixEpoch.UtcTicks) * 100, p.TimestampNs);
        }
    }

    [Fact]
    public void Telegraf_parses_every_reference_line()
    {
        if (TelegrafParser.Find() is not { } telegraf)
        {
            return;
        }

        var lines = AllReferenceReadings().Select(r => LineProtocol.Format(r, DateTimeOffset.FromUnixTimeSeconds(1_765_000_000))).OfType<string>().ToList();
        var parsed = TelegrafParser.Parse(telegraf, lines);
        Assert.Equal(lines.Count, parsed.Count);
        Assert.Equal(
            AllReferenceReadings().Where(r => LineProtocol.Format(r) is not null).Select(r => string.Join(",", LineProtocol.Tags(r).Select(t => t.Key + "=" + t.Value))).Order(StringComparer.Ordinal),
            parsed.Select(p => string.Join(",", p.Tags.OrderBy(t => t.Key, StringComparer.Ordinal).Select(t => t.Key + "=" + t.Value))).Order(StringComparer.Ordinal));
    }

    [Theory]
    [InlineData(null)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public void Nothing_is_written_without_a_finite_value(double? value)
    {
        var r = new CanonicalReading(ComponentKind.Cpu, "cpu", "cpu_package_power", CanonicalUnit.Watt, SensorSource.Lhm, value, "x", "y", new Dictionary<string, string?>());
        Assert.Null(LineProtocol.Format(r));
    }

    [Fact]
    public void A_mapper_tag_may_not_overwrite_the_schema()
    {
        var r = new CanonicalReading(ComponentKind.Cpu, "cpu", "cpu_package_power", CanonicalUnit.Watt, SensorSource.Lhm, 1, "x", "y", new Dictionary<string, string?> { ["unit"] = "W" });
        Assert.Throws<InvalidOperationException>(() => LineProtocol.Format(r));
    }

    [Fact]
    public void Every_reference_reading_formats_and_no_mapper_uses_a_reserved_tag()
    {
        var readings = AllReferenceReadings().ToList();
        Assert.All(readings, r => Assert.DoesNotContain(r.Tags.Keys, LineProtocol.ReservedTags.Contains));
        Assert.All(readings.Where(r => r.Value is not null), r => Assert.NotNull(LineProtocol.Format(r)));
    }

    [Fact]
    public void The_tag_columns_stay_few()
    {
        // InfluxDB 3 stores the measurement as one table with a column per tag key (and caps the
        // columns per table). A new instance tag is a schema change: raise this on purpose.
        var keys = AllReferenceReadings().SelectMany(r => LineProtocol.Tags(r).Select(t => t.Key)).Distinct().ToList();
        Assert.True(keys.Count <= 40, "Tag keys: " + string.Join(", ", keys.OrderBy(k => k, StringComparer.Ordinal)));
    }

    [Fact]
    public void One_series_per_reading_of_the_reference_machine()
    {
        // A series is measurement + tag set (+ host from Telegraf). Every reading its own series, as
        // MetricKey promises; the duplicate HWiNFO row is the one shared series, as in 1.x.
        var hw = ReferenceData.Hwinfo.Select(HwinfoMapper.ToCanonical).Select(SeriesKey).Distinct().Count();
        var context = ReferenceData.LhmContext;
        var lhm = ReferenceData.Lhm.Select(r => LhmMapper.ToCanonical(r, context)).Select(SeriesKey).Distinct().Count();
        Assert.Equal(421, hw);
        Assert.Equal(ReferenceData.Lhm.Count, lhm);
    }

    static string SeriesKey(CanonicalReading r) => string.Join(",", LineProtocol.Tags(r).Select(t => t.Key + "=" + t.Value));

    [Fact]
    public void Unit_tags_are_distinct()
    {
        var tags = Enum.GetValues<CanonicalUnit>().Select(LineProtocol.UnitTag).ToList();
        Assert.Equal(tags.Count, tags.Distinct().Count());
    }
}
