using Xunit;

namespace Wtf.Core.Tests;

/// <summary>The phase-2 promise: the same physical quantity, reported by LHM or by HWiNFO, maps to
/// the same identity (sensor, reading, unit, tags, MetricKey), so dashboards, alerts and benchmarks
/// do not care which source runs. These tests pair real 1.x HWiNFO names with the LHM names for the
/// same quantity and assert the identities converge.</summary>
public class CrossSourceIdentityTests
{
    static CanonicalReading Hwinfo(string sensor, string reading, string type, string unit, double? value) =>
        HwinfoMapper.ToCanonical(new HwinfoReading(sensor, reading, type, unit, value));

    static CanonicalReading Lhm(string hardware, string hwType, string sensorId, string sensorType, string name, double? value) =>
        LhmMapper.ToCanonical(new SensorReading(hardware, hwType, sensorId, sensorType, name, value));

    [Fact]
    public void Cpu_package_temperature_is_the_same_quantity_from_either_source()
    {
        var hw = Hwinfo("CPU [#0]: AMD Ryzen 7 9850X3D", "CPU (Tctl/Tdie)", "temp", "°C", 65);
        var lhm = Lhm("AMD Ryzen 7 9850X3D", "Cpu", "/amdcpu/0/temperature/22", "Temperature", "CPU Package", 65);

        Assert.Equal(hw.Reading, lhm.Reading);
        Assert.Equal(hw.Sensor, lhm.Sensor);
        Assert.Equal(hw.Unit, lhm.Unit);
        Assert.Equal(hw.Value, lhm.Value);
        Assert.Equal(hw.MetricKey, lhm.MetricKey);
        Assert.Equal("cpu_package_temperature", hw.Reading);
    }

    [Fact]
    public void Core_clock_matches_despite_hwinfo_zero_based_vs_lhm_one_based()
    {
        // HWiNFO "Core 0" and LHM "Core #1" are the same physical core.
        var hw = Hwinfo("CPU [#0]: AMD Ryzen 7 9850X3D", "Core 0 Clock (perf #2)", "clock", "MHz", 5400);
        var lhm = Lhm("AMD Ryzen 7 9850X3D", "Cpu", "/amdcpu/0/clock/1", "Clock", "Core #1 Clock", 5400);

        Assert.Equal(0, hw.CoreIndex);
        Assert.Equal(0, lhm.CoreIndex);
        Assert.Equal(hw.Reading, lhm.Reading);
        Assert.Equal(hw.MetricKey, lhm.MetricKey);
        Assert.Equal("cpu_core_clock", hw.Reading);
    }

    [Fact]
    public void Gpu_power_in_watts_is_lhm_gpu_package()
    {
        var hw = Hwinfo("dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Power", "power", "W", 300);
        var lhm = Lhm("NVIDIA GeForce RTX 5090", "GpuNvidia", "/gpu-nvidia/0/power/0", "Power", "GPU Package", 300);

        Assert.Equal(CanonicalUnit.Watt, hw.Unit);
        Assert.Equal(CanonicalUnit.Watt, lhm.Unit);
        Assert.Equal(hw.Reading, lhm.Reading);
        Assert.Equal(hw.Sensor, lhm.Sensor);
        Assert.Equal(hw.MetricKey, lhm.MetricKey);
        Assert.Equal("gpu_power", hw.Reading);
    }

    [Fact]
    public void Metric_key_is_deterministic_and_orders_tags()
    {
        var a = Hwinfo("CPU [#0]: AMD Ryzen 7 9850X3D", "Core 0 Clock (perf #2)", "clock", "MHz", 5400);
        var b = Hwinfo("CPU [#0]: AMD Ryzen 7 9850X3D", "Core 0 Clock (perf #2)", "clock", "MHz", 5400);
        Assert.Equal(a.MetricKey, b.MetricKey);
        // Tags appear in ordinal key order regardless of insertion order.
        Assert.Equal("Cpu|cpu|cpu_core_clock|Mhz|coreIndex=0|cpuIndex=0", a.MetricKey);
    }

    [Fact]
    public void Different_cores_stay_distinct()
    {
        var c0 = Hwinfo("CPU [#0]: AMD Ryzen 7 9850X3D", "Core 0 Clock (perf #2)", "clock", "MHz", 5400);
        var c1 = Hwinfo("CPU [#0]: AMD Ryzen 7 9850X3D", "Core 1 Clock (perf #2)", "clock", "MHz", 5401);
        Assert.NotEqual(c0.MetricKey, c1.MetricKey);
    }

    [Fact]
    public void Component_and_unit_are_part_of_the_identity()
    {
        static CanonicalReading Reading(ComponentKind component, CanonicalUnit unit) =>
            new(component, "sensor", "temp", unit, SensorSource.Hwinfo, 1, "sensor", "temp",
                new Dictionary<string, string?>(StringComparer.Ordinal));

        // The same sensor and reading name on two components is two quantities, not one series.
        Assert.NotEqual(Reading(ComponentKind.Gpu, CanonicalUnit.Celsius).MetricKey,
            Reading(ComponentKind.Addon, CanonicalUnit.Celsius).MetricKey);

        // The same quantity in two units is not one series either.
        Assert.NotEqual(Reading(ComponentKind.Board, CanonicalUnit.Celsius).MetricKey,
            Reading(ComponentKind.Board, CanonicalUnit.None).MetricKey);
    }

    [Fact]
    public void A_delimiter_in_a_name_cannot_forge_a_part_boundary()
    {
        static CanonicalReading Reading(string sensor, string reading) =>
            new(ComponentKind.Board, sensor, reading, CanonicalUnit.Celsius, SensorSource.Hwinfo, 1,
                sensor, reading, new Dictionary<string, string?>(StringComparer.Ordinal));

        Assert.NotEqual(Reading("a|b", "temp").MetricKey, Reading("a", "b|temp").MetricKey);
        Assert.NotEqual(Reading("a\\|b", "temp").MetricKey, Reading("a", "\\b|temp").MetricKey);
    }

    [Fact]
    public void An_equals_sign_in_a_tag_cannot_forge_a_tag_boundary()
    {
        static string Key(params (string Key, string? Value)[] tags) =>
            new CanonicalReading(ComponentKind.Drive, "Drive", "temp", CanonicalUnit.Celsius, SensorSource.Lhm, 1, "", "",
                tags.ToDictionary(t => t.Key, t => t.Value, StringComparer.Ordinal)).MetricKey;

        Assert.NotEqual(Key(("driveId", "a=b")), Key(("driveId=a", "b")));
        Assert.NotEqual(Key(("driveId", "a|x=b")), Key(("driveId", "a"), ("x", "b")));
        Assert.NotEqual(Key(("driveId", "a\\"), ("x", "b")), Key(("driveId", "a\\|x=b")));
        Assert.Equal(Key(("driveId", "a"), ("x", "")), Key(("driveId", "a")));   // empty is absent, as in the stored line
    }
}