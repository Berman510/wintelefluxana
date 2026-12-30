using Xunit;

namespace Wtf.Core.Tests;

/// <summary>HWiNFO reading -> canonical schema, using the real sensor names from
/// examples/hardware-profile.json so the mapping is exercised against production-shaped input.</summary>
public class HwinfoMapperTests
{
    static CanonicalReading Map(string sensor, string reading = "Reading", string type = "other", string unit = "", double? value = 1) =>
        HwinfoMapper.ToCanonical(new HwinfoReading(sensor, reading, type, unit, value));

    // --- component detection -------------------------------------------------------------

    [Fact]
    public void Cpu_sensor_maps_to_cpu()
    {
        var r = Map("CPU [#0]: AMD Ryzen 7 9850X3D");
        Assert.Equal(ComponentKind.Cpu, r.Component);
        Assert.Equal("cpu", r.Sensor);
        Assert.Equal("0", r.Tags["cpuIndex"]);
    }

    [Fact]
    public void Cpu_subsensors_stay_cpu()
    {
        Assert.Equal(ComponentKind.Cpu, Map("CPU [#0]: AMD Ryzen 7 9850X3D: C-State Residency").Component);
        Assert.Equal(ComponentKind.Cpu, Map("CPU [#0]: AMD Ryzen 7 9850X3D: Enhanced").Component);
    }

    [Fact]
    public void Discrete_gpu_maps_to_gpu_with_index_and_kind()
    {
        var r = Map("dGPU [#0]: NVIDIA GeForce RTX 5090");
        Assert.Equal(ComponentKind.Gpu, r.Component);
        Assert.Equal("gpu[0]", r.Sensor);
        Assert.Equal(0, r.GpuIndex);
        Assert.Equal("discrete", r.Tags["gpuKind"]);
    }

    [Fact]
    public void Integrated_gpu_maps_to_gpu_integrated()
    {
        var r = Map("iGPU [#1]: AMD Radeon");
        Assert.Equal(ComponentKind.Gpu, r.Component);
        Assert.Equal("gpu[1]", r.Sensor);
        Assert.Equal(1, r.GpuIndex);
        Assert.Equal("integrated", r.Tags["gpuKind"]);
    }

    [Fact]
    public void Dimm_maps_to_dimm_with_slot()
    {
        var r = Map("DDR5 DIMM [#3]: G.Skill F5-6000J3636F16G (P0 CHANNEL B/DIMM 1)");
        Assert.Equal(ComponentKind.Dimm, r.Component);
        Assert.Equal("dimm[3]", r.Sensor);
        Assert.Equal("3", r.Tags["dimmSlot"]);
    }

    [Theory]
    [InlineData("Drive: Samsung SSD 980 PRO 2TB (XXXXXXXXXXXXXXX) [C:]")]
    [InlineData("S.M.A.R.T.: Samsung SSD 980 PRO 2TB (XXXXXXXXXXXXXXX) [C:]")]
    public void Drive_and_smart_map_to_drive_with_id(string sensor)
    {
        var r = Map(sensor);
        Assert.Equal(ComponentKind.Drive, r.Component);
        Assert.Equal("drive[C:]", r.Sensor);
        Assert.Equal("C:", r.DriveId);
    }

    [Theory]
    [InlineData("ASUS ROG STRIX B850-F GAMING WIFI (Nuvoton NCT6701D)")]
    [InlineData("ASUS ROG STRIX B850-F GAMING WIFI (AMD Chipset)")]
    public void Board_chip_sensor_maps_to_board(string sensor)
    {
        var r = Map(sensor);
        Assert.Equal(ComponentKind.Board, r.Component);
        Assert.Equal("board", r.Sensor);
    }

    [Fact]
    public void System_sensor_maps_to_system()
    {
        var r = Map("System: ASUS ");
        Assert.Equal(ComponentKind.System, r.Component);
        Assert.Equal("system", r.Sensor);
    }

    [Fact]
    public void Memory_timings_maps_to_memory()
    {
        var r = Map("Memory Timings");
        Assert.Equal(ComponentKind.Memory, r.Component);
        Assert.Equal("memory", r.Sensor);
    }

    [Theory]
    [InlineData("Network: Intel Ethernet Controller I226-V (Raptor Lake PCH) - Ethernet", "Ethernet")]
    [InlineData("Network: MediaTek MT7925 Wi-Fi 7 Wireless LAN Card - Wi-Fi", "Wi-Fi")]
    [InlineData("Network: MediaTek MT7925 Wi-Fi 7 Wireless LAN Card - Local Area Connection* 2", "Local Area Connection* 2")]
    public void Network_maps_to_nic_with_adapter_name(string sensor, string adapter)
    {
        var r = Map(sensor);
        Assert.Equal(ComponentKind.Network, r.Component);
        Assert.Equal(adapter, r.Tags["nicName"]);
    }

    [Fact]
    public void Addon_vendor_maps_to_addon()
    {
        var r = Map("Aqua Computer Octo");
        Assert.Equal(ComponentKind.Addon, r.Component);
        Assert.Equal("Aqua Computer", r.Tags["addonVendor"]);
    }

    [Fact]
    public void PresentMon_maps_to_other_with_process()
    {
        var r = Map("PresentMon [dwm.exe]");
        Assert.Equal(ComponentKind.Other, r.Component);
        Assert.Equal("dwm.exe", r.Tags["process"]);
    }

    [Fact]
    public void Whea_maps_to_other() =>
        Assert.Equal(ComponentKind.Other, Map("Windows Hardware Errors (WHEA)").Component);

    // --- units and value normalisation ----------------------------------------------------

    [Theory]
    [InlineData("temp", "°C", CanonicalUnit.Celsius)]
    [InlineData("volt", "V", CanonicalUnit.Volt)]
    [InlineData("fan", "RPM", CanonicalUnit.Rpm)]
    [InlineData("clock", "MHz", CanonicalUnit.Mhz)]
    [InlineData("usage", "%", CanonicalUnit.Percent)]
    [InlineData("power", "W", CanonicalUnit.Watt)]
    public void Units_come_from_reading_family(string type, string unit, CanonicalUnit expected) =>
        Assert.Equal(expected, Map("CPU [#0]: AMD Ryzen 7 9850X3D", "X", type, unit).Unit);

    [Fact]
    public void Data_size_gb_converts_to_bytes()
    {
        var r = Map("Memory Timings", "Used", "other", "GB", 16);
        Assert.Equal(CanonicalUnit.Bytes, r.Unit);
        Assert.Equal(16 * 1024L * 1024L * 1024L, r.Value);
    }

    [Fact]
    public void Data_size_mb_converts_to_bytes()
    {
        var r = Map("Memory Timings", "Used", "other", "MB", 16384);
        Assert.Equal(CanonicalUnit.Bytes, r.Unit);
        Assert.Equal(16384 * 1024L * 1024L, r.Value);
    }

    // --- core index and canonical quantity -------------------------------------------------

    [Fact]
    public void Hwinfo_core_index_is_zero_based()
    {
        var r = Map("CPU [#0]: AMD Ryzen 7 9850X3D", "Core 0 Clock (perf #2)", "clock", "MHz", 5400);
        Assert.Equal(0, r.CoreIndex);
        Assert.Equal("cpu_core_clock", r.Reading);
    }

    [Fact]
    public void Per_core_temperature_resolves_to_core_temperature()
    {
        var r = Map("CPU [#0]: AMD Ryzen 7 9850X3D", "Core 7 (CCD1)", "temp", "°C", 61);
        Assert.Equal(7, r.CoreIndex);
        Assert.Equal("cpu_core_temperature", r.Reading);
    }

    [Fact]
    public void Package_temperature_resolves_to_package_temperature()
    {
        var r = Map("CPU [#0]: AMD Ryzen 7 9850X3D", "CPU (Tctl/Tdie)", "temp", "°C", 65);
        Assert.Null(r.CoreIndex);
        Assert.Equal("cpu_package_temperature", r.Reading);
    }

    [Fact]
    public void Gpu_fan_resolves_to_fan_speed()
    {
        var r = Map("dGPU [#0]: NVIDIA GeForce RTX 5090", "Fan", "fan", "RPM", 1200);
        Assert.Equal("gpu_fan_speed", r.Reading);
        Assert.Equal(CanonicalUnit.Rpm, r.Unit);
    }
}