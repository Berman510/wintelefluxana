using Xunit;

namespace Wtf.Core.Tests;

/// <summary>Unit classification, data-size conversion and core-index normalisation &mdash; the
/// deterministic rules both source mappers share.</summary>
public class SensorNormalizerTests
{
    [Theory]
    [InlineData("temp", "°C", CanonicalUnit.Celsius)]
    [InlineData("volt", "V", CanonicalUnit.Volt)]
    [InlineData("fan", "RPM", CanonicalUnit.Rpm)]
    [InlineData("clock", "MHz", CanonicalUnit.Mhz)]
    [InlineData("usage", "%", CanonicalUnit.Percent)]
    [InlineData("power", "W", CanonicalUnit.Watt)]
    [InlineData("current", "A", CanonicalUnit.Ampere)]
    public void ClassifyUnit_uses_reading_family(string field, string unit, CanonicalUnit expected) =>
        Assert.Equal(expected, SensorNormalizer.ClassifyUnit(field, unit));

    [Theory]
    [InlineData("%", CanonicalUnit.Percent)]
    [InlineData("FPS", CanonicalUnit.FramesPerSecond)]
    [InlineData("ms", CanonicalUnit.Milliseconds)]
    [InlineData("s", CanonicalUnit.Seconds)]
    [InlineData("KB", CanonicalUnit.Bytes)]
    [InlineData("MB", CanonicalUnit.Bytes)]
    [InlineData("GB", CanonicalUnit.Bytes)]
    [InlineData("MB/s", CanonicalUnit.BytesPerSecond)]
    [InlineData("", CanonicalUnit.None)]
    [InlineData("GT/s", CanonicalUnit.Count)]
    [InlineData("Yes/No", CanonicalUnit.Count)]
    public void ClassifyUnit_other_uses_unit_string(string unit, CanonicalUnit expected) =>
        Assert.Equal(expected, SensorNormalizer.ClassifyUnit("other", unit));

    [Theory]
    [InlineData("Temperature", CanonicalUnit.Celsius)]
    [InlineData("Voltage", CanonicalUnit.Volt)]
    [InlineData("Fan", CanonicalUnit.Rpm)]
    [InlineData("Clock", CanonicalUnit.Mhz)]
    [InlineData("Load", CanonicalUnit.Percent)]
    [InlineData("Power", CanonicalUnit.Watt)]
    [InlineData("Current", CanonicalUnit.Ampere)]
    [InlineData("Data", CanonicalUnit.Count)]
    public void ClassifyLhmUnit_maps_sensor_type(string sensorType, CanonicalUnit expected) =>
        Assert.Equal(expected, SensorNormalizer.ClassifyLhmUnit(sensorType));

    [Theory]
    [InlineData("KB", true)]
    [InlineData("MB", true)]
    [InlineData("GB", true)]
    [InlineData("TB", true)]
    [InlineData("MB/s", false)]
    [InlineData("%", false)]
    [InlineData("", false)]
    public void IsDataSize(string unit, bool expected) =>
        Assert.Equal(expected, SensorNormalizer.IsDataSize(unit));

    [Fact]
    public void ToBytes_converts_gb() =>
        Assert.Equal(16 * 1024L * 1024L * 1024L, SensorNormalizer.ToBytes(16, "GB"));

    [Fact]
    public void ToBytes_converts_mb() =>
        Assert.Equal(32000 * 1024L * 1024L, SensorNormalizer.ToBytes(32000, "MB"));

    [Fact]
    public void ToBytes_passes_null_through() =>
        Assert.Null(SensorNormalizer.ToBytes(null, "GB"));

    [Fact]
    public void ToBytes_same_quantity_in_gb_and_mb_converges()
    {
        // The roadmap's memory problem: one source reports 16 GB, the other 16384 MB.
        Assert.Equal(SensorNormalizer.ToBytes(16, "GB"), SensorNormalizer.ToBytes(16384, "MB"));
    }

    [Theory]
    [InlineData(1, true, 0)]
    [InlineData(0, false, 0)]
    [InlineData(7, true, 6)]
    [InlineData(3, false, 3)]
    public void NormalizeCoreIndex_is_zero_based(int index, bool oneBased, int expected) =>
        Assert.Equal(expected, SensorNormalizer.NormalizeCoreIndex(index, oneBased));

    [Theory]
    [InlineData("Core 0 Clock (perf #2)", 0)]
    [InlineData("Core #1", 1)]
    [InlineData("Core7", 7)]
    [InlineData("Core 15 T0 Usage", 15)]
    public void TryExtractCoreIndex(string name, int expected) =>
        Assert.Equal(expected, SensorNormalizer.TryExtractCoreIndex(name));

    [Theory]
    [InlineData("CPU Total")]
    [InlineData("GPU Core")]
    [InlineData("")]
    public void TryExtractCoreIndex_no_core(string name) =>
        Assert.Null(SensorNormalizer.TryExtractCoreIndex(name));

    [Theory]
    [InlineData("dGPU [#0]: NVIDIA GeForce RTX 5090", 0)]
    [InlineData("DDR5 DIMM [#3]: G.Skill", 3)]
    [InlineData("CPU [#12]: Threadripper", 12)]
    public void TryExtractBracketIndex(string name, int expected) =>
        Assert.Equal(expected, SensorNormalizer.TryExtractBracketIndex(name));

    [Fact]
    public void A_number_too_large_to_fit_degrades_to_no_index_instead_of_throwing()
    {
        Assert.Null(SensorNormalizer.TryExtractCoreIndex("Core 99999999999999 Usage"));
        Assert.Null(SensorNormalizer.TryExtractBracketIndex("dGPU [#99999999999999]: NVIDIA GeForce RTX 5090"));
    }
}