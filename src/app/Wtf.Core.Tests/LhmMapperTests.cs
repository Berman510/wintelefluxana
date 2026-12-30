using Xunit;

namespace Wtf.Core.Tests;

/// <summary>LHM reading -> canonical schema. Exercises the normalisations the roadmap calls out:
/// LHM carries no unit (sensor type decides), LHM counts cores 1-based, and its NVIDIA load "GPU Power"
/// is a percentage, not watts.</summary>
public class LhmMapperTests
{
    static CanonicalReading MapLhm(string hardware, string hwType, string sensorId, string sensorType, string name, double? value = 1) =>
        LhmMapper.ToCanonical(new SensorReading(hardware, hwType, sensorId, sensorType, name, value));

    [Fact]
    public void Cpu_maps_to_cpu_with_instance_index()
    {
        var r = MapLhm("AMD Ryzen 7 9850X3D", "Cpu", "/amdcpu/0/temperature/22", "Temperature", "CPU Package", 65);
        Assert.Equal(ComponentKind.Cpu, r.Component);
        Assert.Equal("cpu", r.Sensor);
        Assert.Equal("0", r.Tags["cpuIndex"]);
        Assert.Equal("cpu_package_temperature", r.Reading);
    }

    [Fact]
    public void Lhm_core_index_is_one_based_and_normalised()
    {
        var r = MapLhm("AMD Ryzen 7 9850X3D", "Cpu", "/amdcpu/0/clock/1", "Clock", "Core #1 Clock", 5400);
        Assert.Equal(0, r.CoreIndex); // LHM "Core #1" is the 0-based core 0
        Assert.Equal("cpu_core_clock", r.Reading);
    }

    [Fact]
    public void A_corrupted_index_in_an_lhm_cpu_name_degrades_to_no_index_instead_of_throwing()
    {
        var core = MapLhm("AMD Ryzen 7 9850X3D", "Cpu", "/amdcpu/0/clock/1", "Clock", "Core #99999999999999 Clock", 5400);
        Assert.Null(core.CoreIndex);

        var logical = MapLhm("AMD Ryzen 7 9850X3D", "Cpu", "/amdcpu/0/cpu/0", "Load", "CPU Core #99999999999999", 50);
        Assert.False(logical.Tags.ContainsKey("logicalIndex"));
    }

    [Fact]
    public void Lhm_has_no_unit_so_sensor_type_decides()
    {
        Assert.Equal(CanonicalUnit.Celsius, MapLhm("x", "Cpu", "/amdcpu/0/temperature/1", "Temperature", "CPU").Unit);
        Assert.Equal(CanonicalUnit.Percent, MapLhm("x", "Cpu", "/amdcpu/0/load/1", "Load", "CPU Total").Unit);
        Assert.Equal(CanonicalUnit.Mhz, MapLhm("x", "Cpu", "/amdcpu/0/clock/1", "Clock", "Core Clock").Unit);
    }

    [Fact]
    public void Gpu_maps_to_gpu_with_index_and_discrete_kind()
    {
        var r = MapLhm("NVIDIA GeForce RTX 5090", "GpuNvidia", "/nvidia/0/temp/1", "Temperature", "GPU Core", 45);
        Assert.Equal(ComponentKind.Gpu, r.Component);
        Assert.Equal("gpu[0]", r.Sensor);
        Assert.Equal(0, r.GpuIndex);
        Assert.Equal("discrete", r.Tags["gpuKind"]);
        Assert.Equal("gpu_temperature", r.Reading);
    }

    [Fact]
    public void Intel_gpu_is_integrated()
    {
        var r = MapLhm("Intel UHD Graphics 770", "GpuIntel", "/gpuintel/0/temp/1", "Temperature", "GPU Core", 40);
        Assert.Equal("integrated", r.Tags["gpuKind"]);
    }

    [Fact]
    public void Gpu_power_typed_as_load_is_a_percentage_of_the_power_limit()
    {
        // LHM's NVIDIA load "GPU Power" is the share of the power limit; the watts are "GPU Package".
        var r = MapLhm("NVIDIA GeForce RTX 5090", "GpuNvidia", "/gpu-nvidia/0/load/4", "Load", "GPU Power", 8.4);
        Assert.Equal(CanonicalUnit.Percent, r.Unit);
        Assert.Equal("gpu_power_percent_of_tdp", r.Reading);
        var w = MapLhm("NVIDIA GeForce RTX 5090", "GpuNvidia", "/gpu-nvidia/0/power/0", "Power", "GPU Package", 47.7);
        Assert.Equal(CanonicalUnit.Watt, w.Unit);
        Assert.Equal("gpu_power", w.Reading);
    }

    [Fact]
    public void Super_io_maps_to_board()
    {
        var r = MapLhm("Nuvoton NCT6701D", "SuperMarketIO", "/superio/0/temperature/1", "Temperature", "Temperature #3", 50);
        Assert.Equal(ComponentKind.Board, r.Component);
        Assert.Equal("board", r.Sensor);
    }

    [Fact]
    public void Storage_maps_to_drive_with_model_id()
    {
        var r = MapLhm("Samsung SSD 980 PRO 2TB", "Ssd", "/ssd/0/temperature/1", "Temperature", "Temperature", 40);
        Assert.Equal(ComponentKind.Drive, r.Component);
        Assert.Equal("samsung_ssd_980_pro_2tb", r.DriveId);
        Assert.StartsWith("drive[", r.Sensor);
    }

    [Fact]
    public void Provenance_keeps_source_names()
    {
        var r = MapLhm("Nuvoton NCT6701D", "SuperMarketIO", "/superio/0/temperature/1", "Temperature", "Temperature #3", 50);
        Assert.Equal(SensorSource.Lhm, r.Source);
        Assert.Equal("Nuvoton NCT6701D", r.SourceSensorName);
        Assert.Equal("Temperature #3", r.SourceReadingName);
    }

    [Fact]
    public void Two_identical_gpus_get_distinct_indices()
    {
        // Two RTX 4090s: LHM tells them apart only by the instance number in their sensor ids.
        var readings = new[]
        {
            new SensorReading("NVIDIA GeForce RTX 4090", "GpuNvidia", "/gpu-nvidia/0/temperature/1", "Temperature", "GPU Core", 45),
            new SensorReading("NVIDIA GeForce RTX 4090", "GpuNvidia", "/gpu-nvidia/1/temperature/1", "Temperature", "GPU Core", 52),
        };
        var context = LhmContext.FromReadings(readings);
        Assert.Equal(0, context.GpuIndex("NVIDIA GeForce RTX 4090", "/gpu-nvidia/0/temperature/1"));
        Assert.Equal(1, context.GpuIndex("NVIDIA GeForce RTX 4090", "/gpu-nvidia/1/temperature/1"));
        Assert.Null(context.GpuIndex("NVIDIA GeForce RTX 4090")); // ambiguous by name alone
    }

    [Fact]
    public void Two_identical_gpus_keep_distinct_identities_and_both_survive_selection()
    {
        var readings = new[]
        {
            new SensorReading("NVIDIA GeForce RTX 4090", "GpuNvidia", "/gpu-nvidia/0/temperature/1", "Temperature", "GPU Core", 45),
            new SensorReading("NVIDIA GeForce RTX 4090", "GpuNvidia", "/gpu-nvidia/1/temperature/1", "Temperature", "GPU Core", 52),
        };
        var context = LhmContext.FromReadings(readings);
        var mapped = readings.Select(r => LhmMapper.ToCanonical(r, context)).ToList();
        Assert.Equal(new[] { "gpu[0]", "gpu[1]" }, mapped.Select(r => r.Sensor).OrderBy(s => s, StringComparer.Ordinal));
        Assert.NotEqual(mapped[0].MetricKey, mapped[1].MetricKey);
        var selection = SourceSelection.Pick(mapped, SensorSource.Lhm);
        Assert.Empty(selection.Collisions);
        Assert.Equal(new double?[] { 45, 52 }, selection.Kept.Select(r => r.Value).OrderBy(v => v));
    }
}