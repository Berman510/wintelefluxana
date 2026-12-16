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
            "x", "y", new Dictionary<string, string?> { ["nicName"] = "Local Area Connection* 2", ["op"] = "a,b=c", ["odd"] = "x\\", ["empty"] = "" });
        var line = LineProtocol.Format(r);

        Assert.Equal(
            "wtf_sensor,component=network,nicName=Local\\ Area\\ Connection*\\ 2,odd=x/,op=a\\,b\\=c,reading=nic_rate,sensor=nic[local_area_connection_2],source=lhm,unit=bytes_per_second value=10",
            line);
    }

    [Fact]
    public void A_backslash_inside_a_tag_value_is_doubled()
    {
        // InfluxDB reads a lone backslash as escaping the character after it and drops it, so a\b
        // would be stored as ab and collide with a sensor actually named ab. A literal backslash must
        // be doubled; a trailing one still cannot end a tag value, so it stays a slash
        // (Tag_values_are_escaped above).
        var r = new CanonicalReading(ComponentKind.Network, "nic[local_area_connection_2]", "nic_rate", CanonicalUnit.BytesPerSecond, SensorSource.Lhm, 10,
            "x", "y", new Dictionary<string, string?> { ["devicePath"] = "\\Device\\Ndis\\NIC", ["name"] = "a\\b" });
        var line = LineProtocol.Format(r);

        Assert.Contains("devicePath=\\\\Device\\\\Ndis\\\\NIC,", line);
        Assert.Contains(",name=a\\\\b,", line);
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
