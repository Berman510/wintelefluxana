using System.Text;
using Xunit;

namespace Wtf.Core.Tests;

/// <summary>The transition map: each 1.x profile row and its 2.0 identity, which the transition
/// dashboards read 1.x history through. <c>examples/transition-map.json</c> is the reference
/// machine's map (the dashboard generator's tests read it); it is kept in step with the mapper here.</summary>
public class TransitionMapTests
{
    static IReadOnlyList<TransitionEntry> Reference => TransitionMap.Build(ReferenceData.Hwinfo);

    [Fact]
    public void The_committed_example_map_is_what_the_mapper_produces()
    {
        var path = ReferenceData.RepoPath("examples", "transition-map.json");
        var expected = TransitionMap.ToJson(Reference, "examples/hardware-profile.json");
        var actual = File.Exists(path) ? File.ReadAllText(path).Replace("\r\n", "\n", StringComparison.Ordinal) : "";
        if (actual != expected && Environment.GetEnvironmentVariable("WTF_UPDATE_TRANSITION_MAP") == "1")
        {
            File.WriteAllText(path, expected, new UTF8Encoding(false));
            return;
        }

        Assert.True(actual == expected, "examples/transition-map.json differs from the mapper: set WTF_UPDATE_TRANSITION_MAP=1, run this test and review the diff.");
    }

    [Fact]
    public void Every_distinct_row_is_mapped_once()
    {
        Assert.Equal(421, Reference.Count);
        Assert.Equal(Reference.Count, Reference.Select(e => (e.SensorName, e.ReadingName, e.Field)).Distinct().Count());
        Assert.Equal(Reference.Count, Reference.Select(e => e.MetricKey).Distinct().Count());
    }

    [Fact]
    public void An_entry_carries_the_1x_series_and_the_2_0_tags()
    {
        var e = Assert.Single(Reference, x => x.ReadingName == "Core 3 Clock (perf #1)" && x.Field == "clock");
        Assert.Equal("cpu_core_clock", e.Reading);
        Assert.Equal("cpu", e.Sensor);
        Assert.Equal("cpu", e.Component);
        Assert.Equal("mhz", e.Unit);
        Assert.Equal("3", e.Tags["coreIndex"]);
        Assert.DoesNotContain("reading", e.Tags.Keys);
        Assert.Equal((1d, 0d), (e.Factor, e.Offset));
    }

    [Fact]
    public void Sizes_and_rates_carry_their_factor()
    {
        var mb = Assert.Single(Reference, x => x.ReadingName == "Physical Memory Used");
        Assert.Equal(1048576d, mb.Factor);
        Assert.Equal("bytes", mb.Unit);
        var rate = Reference.First(x => x.ReadingName == "Current DL rate");
        Assert.Equal(1024d, rate.Factor);
        Assert.Equal("bytes_per_second", rate.Unit);
    }

    [Fact]
    public void Fahrenheit_is_stored_as_celsius_and_its_1x_history_converts()
    {
        var f = new HwinfoReading("CPU [#0]: AMD Ryzen 7 9850X3D: Enhanced", "CPU (Tctl/Tdie)", "temp", "°F", 212);
        Assert.Equal(100, HwinfoMapper.ToCanonical(f).Value!.Value, 9);

        var e = Assert.Single(TransitionMap.Build([f]));
        Assert.Equal(100, 212 * e.Factor + e.Offset, 9);
        Assert.Equal("celsius", e.Unit);
    }

    [Fact]
    public void A_profile_with_the_degree_sign_mis_encoded_reads_as_celsius()
    {
        var rows = TransitionMap.ReadProfile("""{ "Readings": [ { "Sensor": "S", "Reading": "R", "Field": "temp", "Unit": "Â°C" } ] }""");
        Assert.Equal("°C", Assert.Single(rows).Unit);
    }
}
