using System.Text.RegularExpressions;

namespace Wtf.Core;

/// <summary>The canonical quantity of a reading and the tags that tell its instances apart (a rail,
/// a memory chip, an engine, an SMT thread, a C-state). <see cref="Name"/> is the reading's
/// <c>Reading</c> key; the tags join the mapper's own (component index, core index, ...).</summary>
public sealed record QuantityMatch(string Name, IReadOnlyDictionary<string, string> Tags);

/// <summary>The equivalence table: resolves the canonical quantity for a reading from its component,
/// its family (HWiNFO type / LHM sensor type) and its source name. Two sources that report the same
/// physical quantity resolve to the same quantity and tags, which is what makes
/// <see cref="CanonicalReading.MetricKey"/> a shared identity across LHM and HWiNFO.
///
/// Each rule names a physical quantity; named groups in its pattern become tags, with aliases where
/// the sources spell the same instance differently (HWiNFO "VBAT", LHM "CMOS Battery"). Rules list the
/// names both sources use for a quantity (from HWiNFO's reference profile in
/// <c>examples/hardware-profile.json</c> and an LHM dump of the same machine), so a pair maps to one key.
/// A reading no rule covers keeps its normalised source name, with its family appended when the name
/// does not already say it (<c>CPU IOD Hotspot</c> becomes <c>cpu_iod_hotspot_temperature</c>), so
/// readings that share a name across families ("Fan #1" as a speed, a current and a power) stay
/// distinct. Board sensors are positional in LHM ("Temperature #3"), so a board reading keeps a
/// family-level quantity and its name as a tag.</summary>
public static class CanonicalQuantity
{
    const RegexOptions Opts = RegexOptions.IgnoreCase | RegexOptions.CultureInvariant;

    sealed record Rule(ComponentKind Component, string[]? Families, Regex Pattern, string Quantity);

    static Rule R(ComponentKind c, string families, string pattern, string quantity) =>
        new(c, families == "*" ? null : families.Split(','), new Regex("^(?:" + pattern + ")$", Opts), quantity);

    // Tag values spelled differently by the two sources, per tag: source spelling (normalised) -> canonical.
    static readonly Dictionary<string, Dictionary<string, string>> Aliases = new(StringComparer.Ordinal)
    {
        ["rail"] = new(StringComparer.Ordinal)
        {
            ["cmos_battery"] = "vbat",
            ["3_3v"] = "3vcc",
            ["3v_standby"] = "3vsb",
            ["cpu_termination"] = "vtt",
            ["swa"] = "vdd",
            ["swb"] = "vddq",
            ["swc"] = "vpp",
        },
        ["op"] = new(StringComparer.Ordinal)
        {
            ["reads"] = "read",
            ["writes"] = "write",
            ["written"] = "write",
            ["dl"] = "download",
            ["downloaded"] = "download",
            ["up"] = "upload",
            ["uploaded"] = "upload",
        },
    };

    static readonly Rule[] Rules =
    [
        // ---- CPU
        R(ComponentKind.Cpu, "temp", @"CPU \(Tctl/Tdie\)|Core \(Tctl/Tdie\)|CPU Package", "cpu_package_temperature"),
        R(ComponentKind.Cpu, "temp", @"(?:CPU )?CCD(?<ccd>\d+) \(Tdie\)", "cpu_ccd_temperature"),
        R(ComponentKind.Cpu, "temp", @"(?:CPU )?Core ?#?\d+(?: \(CCD(?<ccd>\d+)\))?", "cpu_core_temperature"),
        R(ComponentKind.Cpu, "temp", @"L3 Cache \(CCD(?<ccd>\d+)\)", "cpu_l3_temperature"),
        R(ComponentKind.Cpu, "clock", @"L3 Cache \(CCD(?<ccd>\d+)\)", "cpu_l3_clock"),
        R(ComponentKind.Cpu, "clock", @"Core ?#?\d+(?: Clock(?: \(perf #\d+\))?)?", "cpu_core_clock"),
        R(ComponentKind.Cpu, "clock", @"Core ?#?\d+ \(Effective\)", "cpu_core_effective_clock"),
        R(ComponentKind.Cpu, "clock", @"Core \d+ T(?<thread>\d+) Effective Clock", "cpu_thread_effective_clock"),
        R(ComponentKind.Cpu, "clock", @"Average Effective Clock|Cores \(Average Effective\)", "cpu_average_effective_clock"),
        R(ComponentKind.Cpu, "clock", @"Cores \(Average\)", "cpu_average_clock"),
        R(ComponentKind.Cpu, "clock", @"Bus Clock|Bus Speed", "cpu_bus_clock"),
        R(ComponentKind.Cpu, "other", @"Core ?#?\d+(?: Ratio)?", "cpu_core_ratio"),
        R(ComponentKind.Cpu, "usage", @"Core \d+ T(?<thread>\d+) Usage", "cpu_thread_usage"),
        R(ComponentKind.Cpu, "usage", @"Core \d+ T(?<thread>\d+) Utility", "cpu_thread_utility"),
        R(ComponentKind.Cpu, "usage", @"Logical Processor \d+", "cpu_logical_usage"),
        R(ComponentKind.Cpu, "usage", @"Total CPU Usage|CPU Total", "cpu_total_usage"),
        R(ComponentKind.Cpu, "usage", @"Total CPU Utility", "cpu_total_utility"),
        R(ComponentKind.Cpu, "usage", @"Max CPU/Thread Usage|CPU Core Max", "cpu_max_thread_usage"),
        R(ComponentKind.Cpu, "usage", @"Core \d+ C(?<cstate>\d+) Residency", "cpu_core_cstate_residency"),
        R(ComponentKind.Cpu, "usage", @"Package C(?<cstate>\d+) Residency", "cpu_package_cstate_residency"),
        R(ComponentKind.Cpu, "power", @"CPU Package Power|Package", "cpu_package_power"),
        R(ComponentKind.Cpu, "power", @"Core ?#?\d+ (?:Power|\(SMU\))", "cpu_core_power"),
        R(ComponentKind.Cpu, "volt", @"Core ?#?\d+ VID", "cpu_core_vid"),

        // ---- GPU
        R(ComponentKind.Gpu, "temp", @"GPU Temperature|GPU Core", "gpu_temperature"),
        R(ComponentKind.Gpu, "temp", @"GPU Hot ?Spot(?: Temperature)?", "gpu_hot_spot_temperature"),
        R(ComponentKind.Gpu, "temp", @"GPU Memory Junction(?: Temperature)?", "gpu_memory_junction_temperature"),
        R(ComponentKind.Gpu, "temp", @"GPU Memory (?<chip>[A-Z]\d) Temperature", "gpu_memory_chip_temperature"),
        R(ComponentKind.Gpu, "clock", @"GPU Clock|GPU Core", "gpu_core_clock"),
        R(ComponentKind.Gpu, "clock", @"GPU Memory(?: Clock)?", "gpu_memory_clock"),
        R(ComponentKind.Gpu, "clock", @"GPU Effective Clock|GPU Clock \(Effective\)", "gpu_effective_clock"),
        R(ComponentKind.Gpu, "clock", @"GPU SoC(?: Clock)?", "gpu_soc_clock"),
        R(ComponentKind.Gpu, "fan", @"(?:GPU )?Fan ?(?<fan>\d*)", "gpu_fan_speed"),
        R(ComponentKind.Gpu, "other,control", @"(?:GPU )?Fan ?(?<fan>\d*)", "gpu_fan_duty"),
        R(ComponentKind.Gpu, "power", @"GPU Power|GPU Package", "gpu_power"),
        R(ComponentKind.Gpu, "power", @"GPU Core(?: Power)?(?: \(VDDCR_GFX\))?", "gpu_core_power"),
        R(ComponentKind.Gpu, "power", @"GPU SoC(?: Power)?", "gpu_soc_power"),
        R(ComponentKind.Gpu, "other,usage", @"Total GPU Power \[% of TDP\]|GPU Power", "gpu_power_percent_of_tdp"),
        R(ComponentKind.Gpu, "usage", @"GPU Core Load|GPU Core|GPU Utilization", "gpu_core_usage"),
        R(ComponentKind.Gpu, "usage", @"GPU Memory Controller(?: Load)?", "gpu_memory_controller_usage"),
        R(ComponentKind.Gpu, "usage", @"GPU Video Engine(?: Load)?", "gpu_video_engine_usage"),
        R(ComponentKind.Gpu, "usage", @"GPU Bus(?: Load)?", "gpu_bus_usage"),
        R(ComponentKind.Gpu, "usage", @"GPU Memory(?: Usage)?", "gpu_memory_usage"),
        R(ComponentKind.Gpu, "usage", @"GPU D3D Usage", "gpu_d3d_usage"),
        R(ComponentKind.Gpu, "usage", @"D3D (?<engine>.+?)(?: (?<instance>\d+))?", "gpu_d3d_engine_usage"),
        R(ComponentKind.Gpu, "other", @"GPU Memory Allocated|GPU Memory Used", "gpu_memory_used"),
        R(ComponentKind.Gpu, "other", @"GPU Memory Available|GPU Memory Free", "gpu_memory_free"),
        R(ComponentKind.Gpu, "other", @"GPU Memory Total", "gpu_memory_total"),
        R(ComponentKind.Gpu, "other", @"GPU D3D Memory Dedicated|D3D Dedicated Memory Used", "gpu_d3d_dedicated_memory_used"),
        R(ComponentKind.Gpu, "other", @"GPU D3D Memory Dynamic|D3D Shared Memory Used", "gpu_d3d_shared_memory_used"),
        R(ComponentKind.Gpu, "volt", @"GPU Core(?: Voltage)?(?: \(VDDCR_GFX\))?", "gpu_core_voltage"),
        R(ComponentKind.Gpu, "other", @"PCIe Lane (?<lane>\d+) Errors", "gpu_pcie_lane_errors"),

        // ---- DIMM
        R(ComponentKind.Dimm, "temp", @"SPD Hub Temperature|DIMM #\d+", "dimm_temperature"),
        R(ComponentKind.Dimm, "volt", @"(?<rail>VDD|VDDQ|VPP) \((?:SWA|SWB|SWC)\) Voltage", "dimm_voltage"),
        R(ComponentKind.Dimm, "volt", @"(?<rail>VIN) Voltage", "dimm_voltage"),
        R(ComponentKind.Dimm, "volt", @"(?<rail>\d\.\dV VOUT) Voltage", "dimm_voltage"),
        R(ComponentKind.Dimm, "power", @"Total Power", "dimm_power"),
        R(ComponentKind.Dimm, "other", @"Capacity", "dimm_capacity"),

        // ---- System memory (HWiNFO's System sensor; LHM's Total Memory and Virtual Memory)
        R(ComponentKind.System, "other", @"Physical Memory Used", "system_memory_used"),
        R(ComponentKind.System, "other", @"Physical Memory Available", "system_memory_available"),
        R(ComponentKind.System, "other,usage", @"Physical Memory(?: Load)?", "system_memory_load"),
        R(ComponentKind.System, "other", @"Virtual Memory (?:Committed|Used)", "system_virtual_memory_used"),
        R(ComponentKind.System, "other", @"Virtual Memory Available", "system_virtual_memory_available"),
        R(ComponentKind.System, "other,usage", @"Virtual Memory(?: Load)?", "system_virtual_memory_load"),

        // ---- Drives
        R(ComponentKind.Drive, "temp", @"Drive Temperature|Composite Temperature", "drive_temperature"),
        R(ComponentKind.Drive, "usage", @"(?<op>Read|Write|Total) Activity", "drive_activity"),
        R(ComponentKind.Drive, "usage", @"Used Space", "drive_used_space"),
        R(ComponentKind.Drive, "other,throughput", @"(?<op>Read|Write) Rate", "drive_rate"),
        R(ComponentKind.Drive, "other", @"Total Host (?<op>Reads|Writes)|Data (?<op>Read)|Data (?<op>Written)", "drive_host_data_total"),
        R(ComponentKind.Drive, "other,level,usage", @"Drive Remaining Life|Life", "drive_remaining_life"),
        R(ComponentKind.Drive, "other,level,usage", @"Drive Available Spare|Available Spare", "drive_available_spare"),

        // ---- Network adapters
        R(ComponentKind.Network, "other,throughput", @"Current (?<op>DL|UP) rate|(?<op>Download|Upload) Speed", "nic_rate"),
        R(ComponentKind.Network, "other", @"Total (?<op>DL|UP)|Data (?<op>Downloaded|Uploaded)", "nic_data_total"),
    ];

    /// <param name="component">The component the reading belongs to.</param>
    /// <param name="family">The reading family: "temp", "volt", "fan", "clock", "usage", "power",
    /// "current", "control", "throughput", "level" or "other".</param>
    /// <param name="sourceName">The reading's name as its source reports it.</param>
    public static QuantityMatch Resolve(ComponentKind component, string family, string sourceName)
    {
        sourceName = (sourceName ?? "").Trim();
        foreach (var rule in Rules)
        {
            if (rule.Component != component || (rule.Families is not null && !rule.Families.Contains(family)))
            {
                continue;
            }

            var m = rule.Pattern.Match(sourceName);
            if (m.Success)
            {
                return new QuantityMatch(rule.Quantity, TagsFrom(rule.Pattern, m));
            }
        }

        if (component == ComponentKind.Board)
        {
            // LHM's Super I/O names are positional, so a board reading cannot be matched by name: one
            // quantity per family, the source name as the tag that tells the rails, probes and headers apart.
            var (quantity, tag) = family switch
            {
                "temp" => ("board_temperature", "probe"),
                "volt" => ("board_voltage", "rail"),
                "fan" => ("board_fan_speed", "header"),
                "control" => ("board_fan_duty", "header"),
                _ => ("board_" + family, "name"),
            };
            return new QuantityMatch(quantity, new Dictionary<string, string> { [tag] = Alias(tag, HwinfoMapper.NormalizeName(sourceName)) });
        }

        return new QuantityMatch(Fallback(family, HwinfoMapper.NormalizeName(sourceName)), new Dictionary<string, string>());
    }

    static IReadOnlyDictionary<string, string> TagsFrom(Regex pattern, Match m)
    {
        var tags = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var name in pattern.GetGroupNames())
        {
            if (int.TryParse(name, out _))
            {
                continue;
            }

            var g = m.Groups[name];
            if (g.Success && g.Value.Length > 0)
            {
                tags[name] = Alias(name, name == "chip" ? g.Value.ToUpperInvariant() : HwinfoMapper.NormalizeName(g.Value));
            }
        }

        return tags;
    }

    static string Alias(string tag, string value) =>
        Aliases.TryGetValue(tag, out var map) && map.TryGetValue(value, out var canonical) ? canonical : value;

    static readonly Dictionary<string, string> FamilyWord = new(StringComparer.Ordinal)
    {
        ["temp"] = "temperature",
        ["volt"] = "voltage",
        ["fan"] = "fan_speed",
        ["clock"] = "clock",
        ["usage"] = "usage",
        ["power"] = "power",
        ["current"] = "current",
        ["control"] = "duty",
        ["throughput"] = "rate",
    };

    /// <summary>The quantity of a reading no rule covers: its normalised name, plus its family when the
    /// name does not already end with it.</summary>
    static string Fallback(string family, string normalizedName)
    {
        if (!FamilyWord.TryGetValue(family, out var word) || normalizedName.EndsWith(word, StringComparison.Ordinal))
        {
            return normalizedName;
        }

        return normalizedName.Length == 0 ? word : normalizedName + "_" + word;
    }
}
