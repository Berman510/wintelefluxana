using Xunit;

namespace Wtf.Core.Tests;

/// <summary>The equivalence table (<see cref="CanonicalQuantity"/>) on the reference machine's real
/// readings: every reading gets its own identity from either source, and the quantities both sources
/// report converge on one <see cref="CanonicalReading.MetricKey"/> and unit.</summary>
public class EquivalenceTableTests
{
    [Fact]
    public void Every_hwinfo_reading_of_the_reference_machine_has_its_own_key()
    {
        // HWiNFO lists one reading twice ("GPU Core (NVVDD) Output Power", power, W): one series in 1.x
        // storage too, so a key may be shared only by rows that are the same sensor, name and type.
        var clashes = ReferenceData.Hwinfo
            .Select(r => (Row: r, Key: HwinfoMapper.ToCanonical(r).MetricKey))
            .GroupBy(x => x.Key)
            .Where(g => g.Select(x => (x.Row.SensorName, x.Row.ReadingName, x.Row.Type)).Distinct().Count() > 1)
            .Select(g => g.Key + ": " + string.Join(", ", g.Select(x => x.Row.SensorName + " / " + x.Row.ReadingName + " (" + x.Row.Type + ")")))
            .ToList();

        Assert.True(clashes.Count == 0, "Readings sharing a key:\n" + string.Join("\n", clashes));
        Assert.Equal(422, ReferenceData.Hwinfo.Count);
    }

    [Fact]
    public void Every_lhm_reading_of_the_reference_machine_has_its_own_key()
    {
        var context = ReferenceData.LhmContext;
        var clashes = ReferenceData.Lhm
            .Select(r => (Row: r, Key: LhmMapper.ToCanonical(r, context).MetricKey))
            .GroupBy(x => x.Key)
            .Where(g => g.Count() > 1)
            .Select(g => g.Key + ": " + string.Join(", ", g.Select(x => x.Row.Hardware + " / " + x.Row.Name + " (" + x.Row.SensorId + ")")))
            .ToList();

        Assert.True(clashes.Count == 0, "Readings sharing a key:\n" + string.Join("\n", clashes));
    }

    // HWiNFO (sensor, reading, type) and LHM (hardware type, hardware, sensor type, name, optional id
    // prefix) of the same physical quantity on the reference machine.
    public static TheoryData<string, string, string, string, string, string, string> Pairs => new()
    {
        // CPU
        { "CPU [#0]: AMD Ryzen 7 9850X3D: Enhanced", "CPU (Tctl/Tdie)", "temp", "Cpu", "Temperature", "Core (Tctl/Tdie)", "" },
        { "CPU [#0]: AMD Ryzen 7 9850X3D: Enhanced", "CPU CCD1 (Tdie)", "temp", "Cpu", "Temperature", "CCD1 (Tdie)", "" },
        { "CPU [#0]: AMD Ryzen 7 9850X3D", "Core 0 Clock (perf #2)", "clock", "Cpu", "Clock", "Core #1", "" },
        { "CPU [#0]: AMD Ryzen 7 9850X3D", "Core 7 Clock (perf #6)", "clock", "Cpu", "Clock", "Core #8", "" },
        { "CPU [#0]: AMD Ryzen 7 9850X3D", "Core 3 Ratio", "other", "Cpu", "Factor", "Core #4", "" },
        { "CPU [#0]: AMD Ryzen 7 9850X3D", "Average Effective Clock", "clock", "Cpu", "Clock", "Cores (Average Effective)", "" },
        { "CPU [#0]: AMD Ryzen 7 9850X3D", "Bus Clock", "clock", "Cpu", "Clock", "Bus Speed", "" },
        { "CPU [#0]: AMD Ryzen 7 9850X3D", "Total CPU Usage", "usage", "Cpu", "Load", "CPU Total", "" },
        { "CPU [#0]: AMD Ryzen 7 9850X3D", "Max CPU/Thread Usage", "usage", "Cpu", "Load", "CPU Core Max", "" },
        { "CPU [#0]: AMD Ryzen 7 9850X3D: Enhanced", "CPU Package Power", "power", "Cpu", "Power", "Package", "" },
        { "CPU [#0]: AMD Ryzen 7 9850X3D: Enhanced", "Core 2 Power", "power", "Cpu", "Power", "Core #3 (SMU)", "" },
        { "CPU [#0]: AMD Ryzen 7 9850X3D", "Core 0 VID", "volt", "Cpu", "Voltage", "Core #1 VID", "" },
        // Discrete GPU: HWiNFO dGPU [#0], LHM's NVIDIA GPU
        { "dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Temperature", "temp", "GpuNvidia", "Temperature", "GPU Core", "" },
        { "dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Memory Junction Temperature", "temp", "GpuNvidia", "Temperature", "GPU Memory Junction", "" },
        { "dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Clock", "clock", "GpuNvidia", "Clock", "GPU Core", "" },
        { "dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Memory Clock", "clock", "GpuNvidia", "Clock", "GPU Memory", "" },
        { "dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Fan1", "fan", "GpuNvidia", "Fan", "GPU Fan 1", "" },
        { "dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Fan2", "other", "GpuNvidia", "Control", "GPU Fan 2", "" },
        { "dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Power", "power", "GpuNvidia", "Power", "GPU Package", "" },
        { "dGPU [#0]: NVIDIA GeForce RTX 5090", "Total GPU Power [% of TDP]", "other", "GpuNvidia", "Load", "GPU Power", "" },
        { "dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Core Load", "usage", "GpuNvidia", "Load", "GPU Core", "" },
        { "dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Memory Controller Load", "usage", "GpuNvidia", "Load", "GPU Memory Controller", "" },
        { "dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Video Engine Load", "usage", "GpuNvidia", "Load", "GPU Video Engine", "" },
        { "dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Bus Load", "usage", "GpuNvidia", "Load", "GPU Bus", "" },
        { "dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Memory Allocated", "other", "GpuNvidia", "SmallData", "GPU Memory Used", "" },
        { "dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Memory Available", "other", "GpuNvidia", "SmallData", "GPU Memory Free", "" },
        { "dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU D3D Memory Dedicated", "other", "GpuNvidia", "SmallData", "D3D Dedicated Memory Used", "" },
        { "dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU D3D Memory Dynamic", "other", "GpuNvidia", "SmallData", "D3D Shared Memory Used", "" },
        { "dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Core Voltage", "volt", "GpuNvidia", "Voltage", "GPU Core Voltage", "" },
        // Integrated GPU: HWiNFO iGPU [#1], LHM's AMD GPU
        { "iGPU [#1]: AMD Radeon", "GPU Clock", "clock", "GpuAmd", "Clock", "GPU Core", "" },
        { "iGPU [#1]: AMD Radeon", "GPU Memory Clock", "clock", "GpuAmd", "Clock", "GPU Memory", "" },
        { "iGPU [#1]: AMD Radeon", "GPU SoC Clock", "clock", "GpuAmd", "Clock", "GPU SoC", "" },
        { "iGPU [#1]: AMD Radeon", "GPU Core Power (VDDCR_GFX)", "power", "GpuAmd", "Power", "GPU Core", "" },
        { "iGPU [#1]: AMD Radeon", "GPU Core Voltage (VDDCR_GFX)", "volt", "GpuAmd", "Voltage", "GPU Core", "" },
        { "iGPU [#1]: AMD Radeon", "GPU Utilization", "usage", "GpuAmd", "Load", "GPU Core", "" },
        { "iGPU [#1]: AMD Radeon", "GPU D3D Memory Dedicated", "other", "GpuAmd", "SmallData", "D3D Dedicated Memory Used", "" },
        // DIMM slot 1, system memory
        { "DDR5 DIMM [#1]: G.Skill F5-6000J3636F16G (P0 CHANNEL A/DIMM 1)", "SPD Hub Temperature", "temp", "Memory", "Temperature", "DIMM #1", "/memory/dimm/1/" },
        { "System: ASUS ", "Physical Memory Used", "other", "Memory", "Data", "Memory Used", "/ram/" },
        { "System: ASUS ", "Physical Memory Available", "other", "Memory", "Data", "Memory Available", "/ram/" },
        { "System: ASUS ", "Physical Memory Load", "other", "Memory", "Load", "Memory", "/ram/" },
        { "System: ASUS ", "Virtual Memory Committed", "other", "Memory", "Data", "Memory Used", "/vram/" },
        { "System: ASUS ", "Virtual Memory Available", "other", "Memory", "Data", "Memory Available", "/vram/" },
        { "System: ASUS ", "Virtual Memory Load", "other", "Memory", "Load", "Memory", "/vram/" },
        // Board (Nuvoton NCT6701D): the rails both sources name
        { "ASUS ROG STRIX B850-F GAMING WIFI (Nuvoton NCT6701D)", "Vcore", "volt", "SuperIO", "Voltage", "Vcore", "" },
        { "ASUS ROG STRIX B850-F GAMING WIFI (Nuvoton NCT6701D)", "VBAT", "volt", "SuperIO", "Voltage", "CMOS Battery", "" },
        { "ASUS ROG STRIX B850-F GAMING WIFI (Nuvoton NCT6701D)", "3VCC", "volt", "SuperIO", "Voltage", "+3.3V", "" },
        { "ASUS ROG STRIX B850-F GAMING WIFI (Nuvoton NCT6701D)", "3VSB", "volt", "SuperIO", "Voltage", "+3V Standby", "" },
        { "ASUS ROG STRIX B850-F GAMING WIFI (Nuvoton NCT6701D)", "VTT", "volt", "SuperIO", "Voltage", "CPU Termination", "" },
        // Network adapter "Ethernet"
        { "Network: Intel Ethernet Controller I226-V (Raptor Lake PCH) - Ethernet", "Current DL rate", "other", "Network", "Throughput", "Download Speed", "" },
        { "Network: Intel Ethernet Controller I226-V (Raptor Lake PCH) - Ethernet", "Current UP rate", "other", "Network", "Throughput", "Upload Speed", "" },
        { "Network: Intel Ethernet Controller I226-V (Raptor Lake PCH) - Ethernet", "Total DL", "other", "Network", "Data", "Data Downloaded", "" },
        { "Network: Intel Ethernet Controller I226-V (Raptor Lake PCH) - Ethernet", "Total UP", "other", "Network", "Data", "Data Uploaded", "" },
    };

    [Fact]
    public void The_identity_counts_the_published_mapping_states_hold()
    {
        // docs/sensor-mapping.md, Known limitations: update it when these change.
        var context = ReferenceData.LhmContext;
        var hw = ReferenceData.Hwinfo.Select(r => HwinfoMapper.ToCanonical(r).MetricKey).Distinct().ToList();
        var lhm = ReferenceData.Lhm.Select(r => LhmMapper.ToCanonical(r, context).MetricKey).Distinct().ToList();
        Assert.Equal(421, hw.Count);
        Assert.Equal(310, ReferenceData.Lhm.Count);
        Assert.Equal(310, lhm.Count);
        Assert.Equal(92, hw.Intersect(lhm).Count());
    }

    [Theory]
    [MemberData(nameof(Pairs))]
    public void Both_sources_give_the_same_key_and_unit(string hwSensor, string hwReading, string hwType, string lhmHwType, string lhmSensorType, string lhmName, string lhmIdPrefix)
    {
        var hwRow = Assert.Single(ReferenceData.Hwinfo, r => r.SensorName == hwSensor && r.ReadingName == hwReading && r.Type == hwType);
        var lhmRow = Assert.Single(ReferenceData.Lhm, r =>
            r.HardwareType == lhmHwType && r.SensorType == lhmSensorType && r.Name == lhmName
            && r.SensorId.StartsWith(lhmIdPrefix, StringComparison.Ordinal)
            && (lhmHwType != "Network" || r.Hardware == "Ethernet"));

        var hw = HwinfoMapper.ToCanonical(hwRow);
        var lhm = LhmMapper.ToCanonical(lhmRow, ReferenceData.LhmContext);

        Assert.Equal(hw.MetricKey, lhm.MetricKey);
        Assert.Equal(hw.Unit, lhm.Unit);
        Assert.Equal(hw.Component, lhm.Component);
    }

    // HWiNFO (sensor prefix, reading, type) and LHM (sensor type, name) of the same drive quantity. The two
    // sources identify a drive differently (letter against model), so the name, unit and tags are compared.
    [Theory]
    [InlineData("S.M.A.R.T.: ", "Drive Remaining Life", "usage", "Level", "Life", "drive_remaining_life", CanonicalUnit.Percent, null)]
    [InlineData("S.M.A.R.T.: ", "Drive Available Spare", "usage", "Level", "Available Spare", "drive_available_spare", CanonicalUnit.Percent, null)]
    [InlineData("S.M.A.R.T.: ", "Total Host Reads", "other", "Data", "Data Read", "drive_host_data_total", CanonicalUnit.Bytes, "read")]
    [InlineData("S.M.A.R.T.: ", "Total Host Writes", "other", "Data", "Data Written", "drive_host_data_total", CanonicalUnit.Bytes, "write")]
    public void Both_sources_name_a_drive_quantity_the_same(string hwSensorPrefix, string hwReading, string hwType, string lhmSensorType, string lhmName,
        string quantity, CanonicalUnit unit, string? op)
    {
        var hw = HwinfoMapper.ToCanonical(Assert.Single(ReferenceData.Hwinfo,
            r => r.SensorName.StartsWith(hwSensorPrefix, StringComparison.Ordinal) && r.ReadingName == hwReading && r.Type == hwType));
        var lhm = LhmMapper.ToCanonical(Assert.Single(ReferenceData.Lhm,
            r => r.HardwareType == "Storage" && r.Hardware == "Samsung SSD 980 PRO 2TB" && r.SensorType == lhmSensorType && r.Name == lhmName),
            ReferenceData.LhmContext);

        Assert.All(new[] { hw, lhm }, r =>
        {
            Assert.Equal(ComponentKind.Drive, r.Component);
            Assert.Equal(quantity, r.Reading);
            Assert.Equal(unit, r.Unit);
            Assert.Equal(op, r.Tags.GetValueOrDefault("op"));
        });
    }

    [Fact]
    public void Lhm_gpu_power_load_is_a_percentage_and_the_watts_are_gpu_package()
    {
        var context = ReferenceData.LhmContext;
        var load = LhmMapper.ToCanonical(ReferenceData.Lhm.Single(r => r.HardwareType == "GpuNvidia" && r.SensorType == "Load" && r.Name == "GPU Power"), context);
        var watts = LhmMapper.ToCanonical(ReferenceData.Lhm.Single(r => r.HardwareType == "GpuNvidia" && r.SensorType == "Power" && r.Name == "GPU Package"), context);

        Assert.Equal("gpu_power_percent_of_tdp", load.Reading);
        Assert.Equal(CanonicalUnit.Percent, load.Unit);
        Assert.Equal("gpu_power", watts.Reading);
        Assert.Equal(CanonicalUnit.Watt, watts.Unit);
        Assert.True(watts.Value > load.Value, "In the reference dump the package draws more watts than the load reports percent");
    }

    [Fact]
    public void Lhm_cpu_loads_are_per_logical_processor_not_per_core()
    {
        var loads = ReferenceData.Lhm.Where(r => r.HardwareType == "Cpu" && r.SensorType == "Load" && r.Name.StartsWith("CPU Core #", StringComparison.Ordinal))
            .Select(r => LhmMapper.ToCanonical(r)).ToList();

        Assert.Equal(16, loads.Count); // 8 cores, 2 threads each
        Assert.All(loads, r => Assert.Null(r.CoreIndex));
        Assert.All(loads, r => Assert.Equal("cpu_logical_usage", r.Reading));
        Assert.Equal(Enumerable.Range(0, 16).Select(i => i.ToString(System.Globalization.CultureInfo.InvariantCulture)),
            loads.Select(r => r.Tags["logicalIndex"] ?? "").OrderBy(s => int.Parse(s, System.Globalization.CultureInfo.InvariantCulture)));
    }

    [Fact]
    public void Lhm_gpus_are_numbered_as_hwinfo_numbers_them()
    {
        var context = ReferenceData.LhmContext;
        Assert.Equal(0, context.GpuIndex("NVIDIA GeForce RTX 5090"));
        Assert.Equal(1, context.GpuIndex("AMD Radeon(TM) Graphics"));
        var igpu = LhmMapper.ToCanonical(ReferenceData.Lhm.First(r => r.HardwareType == "GpuAmd"), context);
        Assert.Equal("gpu[1]", igpu.Sensor);
        Assert.Equal("integrated", igpu.Tags["gpuKind"]);
    }

    [Fact]
    public void Data_rates_and_sizes_convert_to_bytes_from_either_source()
    {
        var hw = HwinfoMapper.ToCanonical(new HwinfoReading("Network: Intel Ethernet Controller I226-V (Raptor Lake PCH) - Ethernet", "Current DL rate", "other", "KB/s", 2));
        Assert.Equal(CanonicalUnit.BytesPerSecond, hw.Unit);
        Assert.Equal(2048, hw.Value);

        var lhm = LhmMapper.ToCanonical(new SensorReading("Total Memory", "Memory", "/ram/data/0", "Data", "Memory Used", 2));
        Assert.Equal(CanonicalUnit.Bytes, lhm.Unit);
        Assert.Equal(2d * 1024 * 1024 * 1024, lhm.Value);

        var small = LhmMapper.ToCanonical(new SensorReading("NVIDIA GeForce RTX 5090", "GpuNvidia", "/gpu-nvidia/0/smalldata/1", "SmallData", "GPU Memory Used", 3));
        Assert.Equal(3d * 1024 * 1024, small.Value);
    }

    [Theory]
    [InlineData("ASUS ROG STRIX B850-F GAMING WIFI (Nuvoton NCT6701D)", "CPU", "temp", "board_temperature", "probe", "cpu")]
    [InlineData("ASUS ROG STRIX B850-F GAMING WIFI (Nuvoton NCT6701D)", "CPU", "fan", "board_fan_speed", "header", "cpu")]
    [InlineData("ASUS ROG STRIX B850-F GAMING WIFI (Nuvoton NCT6701D)", "VIN7", "volt", "board_voltage", "rail", "vin7")]
    [InlineData("dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Memory C1 Temperature", "temp", "gpu_memory_chip_temperature", "chip", "C1")]
    [InlineData("CPU [#0]: AMD Ryzen 7 9850X3D", "Core 5 T1 Usage", "usage", "cpu_thread_usage", "thread", "1")]
    [InlineData("CPU [#0]: AMD Ryzen 7 9850X3D: C-State Residency", "Core 2 C6 Residency", "usage", "cpu_core_cstate_residency", "cstate", "6")]
    [InlineData("DDR5 DIMM [#3]: G.Skill F5-6000J3636F16G (P0 CHANNEL B/DIMM 1)", "VDDQ (SWB) Voltage", "volt", "dimm_voltage", "rail", "vddq")]
    [InlineData("CPU [#0]: AMD Ryzen 7 9850X3D: Enhanced", "L3 Cache (CCD1)", "clock", "cpu_l3_clock", "ccd", "1")]
    public void Instances_of_one_quantity_are_told_apart_by_a_tag(string sensor, string reading, string type, string quantity, string tag, string value)
    {
        var r = HwinfoMapper.ToCanonical(ReferenceData.Hwinfo.First(x => x.SensorName == sensor && x.ReadingName == reading && x.Type == type));
        Assert.Equal(quantity, r.Reading);
        Assert.Equal(value, r.Tags[tag]);
    }

    [Fact]
    public void A_reading_no_rule_covers_keeps_its_name_and_family()
    {
        var r = HwinfoMapper.ToCanonical(new HwinfoReading("CPU [#0]: AMD Ryzen 7 9850X3D: Enhanced", "CPU IOD Hotspot", "temp", "\u00b0C", 50));
        Assert.Equal("cpu_iod_hotspot_temperature", r.Reading);
        var same = HwinfoMapper.ToCanonical(new HwinfoReading("CPU [#0]: AMD Ryzen 7 9850X3D: Enhanced", "Thermal Limit", "usage", "%", 50));
        Assert.Equal("thermal_limit_usage", same.Reading);
    }
}
