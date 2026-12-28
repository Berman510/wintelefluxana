using System.Globalization;
using System.Text.RegularExpressions;

namespace Wtf.Core;

/// <summary>What the LHM mapper needs to know about the whole machine, not one reading: the GPU index
/// each GPU gets. LHM numbers GPUs per vendor ("/gpu-nvidia/0", "/gpu-amd/0"), HWiNFO across the
/// machine ("dGPU [#0]", "iGPU [#1]"), so the index is assigned once from every GPU LHM reports:
/// discrete GPUs first, then integrated ones, each group in LHM's order. That is HWiNFO's numbering on
/// the reference machine; a machine where it differs passes its own map. Each physical GPU gets its
/// own index: two identical cards share a name but not the instance number LHM puts in their sensor
/// id ("/gpu-nvidia/0" against "/gpu-nvidia/1"), and grouping by name alone would give both the same
/// index and lose one card's readings to a collision. Indices are kept for the whole run
/// (<see cref="FromReadings(IEnumerable{SensorReading}, LhmContext?)"/>): a GPU that stops reporting
/// does not move the others onto its index, and gets its own back when it returns.
/// Drives are named by model; two drives of the same model also get LHM's drive number
/// (<see cref="DriveId"/>), so neither is lost to a collision.</summary>
public sealed class LhmContext
{
    const char Sep = '\0';

    readonly Dictionary<string, int> _gpuIndex;
    readonly HashSet<string> _sharedDriveNames;

    /// <summary>Builds a context from GPU indices keyed the way <see cref="FromReadings(IEnumerable{SensorReading})"/> keys them:
    /// a GPU's hardware name and the instance number from its sensor id, joined with a NUL. Prefer
    /// <see cref="FromReadings(IEnumerable{SensorReading})"/>; this constructor is for tests and tools holding their own map.</summary>
    public LhmContext(IReadOnlyDictionary<string, int> gpuIndexByKey)
        : this(gpuIndexByKey, [])
    {
    }

    LhmContext(IReadOnlyDictionary<string, int> gpuIndexByKey, IEnumerable<string> sharedDriveNames)
    {
        _gpuIndex = new Dictionary<string, int>(gpuIndexByKey, StringComparer.Ordinal);
        _sharedDriveNames = new HashSet<string>(sharedDriveNames, StringComparer.Ordinal);
    }

    /// <summary>A drive's <c>driveId</c>: its model, normalized; with " #" and LHM's drive number when
    /// another drive of this snapshot has the same model.</summary>
    public string DriveId(string? hardware, string? sensorId)
    {
        var name = HwinfoMapper.NormalizeName(hardware);
        return _sharedDriveNames.Contains(name) ? name + "#" + Instance(sensorId) : name;
    }

    static string Instance(string? sensorId)
    {
        var segments = (sensorId ?? "").Split('/', StringSplitOptions.RemoveEmptyEntries);
        return segments.Length > 1 ? segments[1] : "";
    }

    /// <summary>The GPU index of an LHM GPU, or null when it is not a known GPU. With
    /// <paramref name="sensorId"/> the instance number in the sensor id picks the exact GPU, so two
    /// identical cards keep distinct indices; a name alone is ambiguous when several instances share
    /// it, and then returns null rather than guessing.</summary>
    public int? GpuIndex(string? hardware, string? sensorId = null)
    {
        if (hardware is null)
        {
            return null;
        }

        if (sensorId is not null)
        {
            var segments = sensorId.Split('/', StringSplitOptions.RemoveEmptyEntries);
            var instance = segments.Length > 1 ? segments[1] : "";
            return _gpuIndex.TryGetValue(KeyOf(hardware, instance), out var exact) ? exact : null;
        }

        var prefix = hardware + Sep;
        var matches = _gpuIndex.Keys.Where(k => k.StartsWith(prefix, StringComparison.Ordinal)).Select(k => _gpuIndex[k]).ToList();
        return matches.Count == 1 ? matches[0] : null;
    }

    /// <summary>Assign GPU indices from every reading of one LHM snapshot.</summary>
    public static LhmContext FromReadings(IEnumerable<SensorReading> readings) => FromReadings(readings, null);

    /// <summary>Assign GPU indices from one LHM snapshot, keeping every index <paramref name="previous"/>
    /// assigned (also to a GPU missing from this snapshot); a new GPU gets the lowest free index, in the
    /// order of <see cref="FromReadings(IEnumerable{SensorReading})"/>.</summary>
    public static LhmContext FromReadings(IEnumerable<SensorReading> readings, LhmContext? previous)
    {
        ArgumentNullException.ThrowIfNull(readings);
        var list = readings as IReadOnlyCollection<SensorReading> ?? readings.ToList();
        var fresh = Assign(list);
        var gpus = new Dictionary<string, int>(previous?._gpuIndex ?? new Dictionary<string, int>(), StringComparer.Ordinal);
        foreach (var key in fresh.OrderBy(kv => kv.Value).Select(kv => kv.Key).Where(k => !gpus.ContainsKey(k)))
        {
            var free = 0;
            while (gpus.ContainsValue(free))
            {
                free++;
            }

            gpus[key] = free;
        }

        var shared = list
            .Where(r => string.Equals(r.HardwareType?.Trim(), "Storage", StringComparison.OrdinalIgnoreCase))
            .Select(r => (Name: HwinfoMapper.NormalizeName(r.Hardware), Instance: Instance(r.SensorId)))
            .Distinct()
            .GroupBy(d => d.Name, StringComparer.Ordinal)
            .Where(g => g.Count() > 1)
            .Select(g => g.Key);
        return new LhmContext(gpus, shared);
    }

    static Dictionary<string, int> Assign(IEnumerable<SensorReading> readings)
    {
        return readings
            .Where(r => LhmMapper.IsGpu(r.HardwareType))
            .Select(r =>
            {
                var id = r.SensorId ?? "";
                var segments = id.Split('/', StringSplitOptions.RemoveEmptyEntries);
                return (Hardware: r.Hardware ?? "", Instance: segments.Length > 1 ? segments[1] : "",
                        Integrated: LhmMapper.IsIntegratedGpu(r.HardwareType, r.Hardware), Order: id);
            })
            .GroupBy(g => (g.Hardware, g.Instance))
            .Select(g => g.First())
            .OrderBy(g => g.Integrated)
            .ThenBy(g => g.Order, StringComparer.Ordinal)
            .Select((g, i) => (Key: KeyOf(g.Hardware, g.Instance), i))
            .ToDictionary(x => x.Key, x => x.i, StringComparer.Ordinal);
    }

    static string KeyOf(string hardware, string instance) => hardware + Sep + instance;
}

/// <summary>Maps a LibreHardwareMonitor reading onto the 2.0 source-neutral schema, so the same
/// dashboards and alerts work whether the source is HWiNFO (the default, as in 1.x) or LHM (the
/// option without HWiNFO). LHM differs from HWiNFO in ways this mapper absorbs:
/// - LHM carries no unit per sensor, so the sensor type decides the unit, and its data sizes (Data in
///   GB, SmallData in MB) and rates convert to bytes;
/// - LHM labels cores 1-based ("Core #1"), normalised here to the 0-based index HWiNFO uses, and its
///   per-thread CPU loads ("CPU Core #1" to "#16" on 8 cores) are logical processors, not cores;
/// - LHM's NVIDIA load "GPU Power" is a percentage of the power limit (the watts are "GPU Package");
/// - LHM's Super I/O sensors are positional ("Temperature #3"), grouped here as board sensors;
/// - DIMMs ("/memory/dimm/N"), system memory ("/ram", "/vram") and each network adapter get the
///   component HWiNFO gives them (a DIMM slot, the system sensor, an adapter by its name).</summary>
public static class LhmMapper
{
    static readonly Regex CoreIndex = new(@"\bCore\s*#?\s*(?<n>\d+)\b", RegexOptions.IgnoreCase);
    static readonly Regex LogicalCpu = new(@"^CPU Core #(?<n>\d+)$", RegexOptions.IgnoreCase);
    static readonly Regex DimmId = new(@"^/memory/dimm/(?<slot>\d+)/", RegexOptions.IgnoreCase);
    static readonly Regex IntegratedAmd = new(@"^AMD Radeon\(TM\)(?: \d+M)? Graphics$|Radeon\(TM\) Graphics$", RegexOptions.IgnoreCase);

    const double Mb = 1024d * 1024d;
    const double Gb = Mb * 1024d;

    /// <summary>Map one LHM reading onto the canonical schema. Pass the snapshot's
    /// <see cref="LhmContext"/> so GPUs are numbered as HWiNFO numbers them; without it, a GPU's index is
    /// LHM's own per-vendor one.</summary>
    public static CanonicalReading ToCanonical(SensorReading reading, LhmContext? context = null)
    {
        ArgumentNullException.ThrowIfNull(reading);

        var id = reading.SensorId ?? "";
        var hwType = reading.HardwareType?.Trim().ToLowerInvariant() ?? "";
        var name = reading.Name ?? "";
        var tags = new Dictionary<string, string?>();
        var segments = id.Split('/', StringSplitOptions.RemoveEmptyEntries);
        var instanceIndex = segments.Length > 1 ? segments[1] : null;

        var component = ComponentFor(hwType, id);
        string sensor;
        string resolveName = name;

        switch (component)
        {
            case ComponentKind.Cpu:
                tags["cpuIndex"] = instanceIndex ?? "0";
                sensor = "cpu";
                break;
            case ComponentKind.Gpu:
                var gpuIndex = context?.GpuIndex(reading.Hardware, reading.SensorId)?.ToString(CultureInfo.InvariantCulture) ?? instanceIndex ?? "?";
                tags["gpuIndex"] = gpuIndex;
                tags["gpuKind"] = IsIntegratedGpu(reading.HardwareType, reading.Hardware) ? "integrated" : "discrete";
                sensor = "gpu[" + gpuIndex + "]";
                break;
            case ComponentKind.Dimm:
                var slot = DimmId.Match(id).Groups["slot"].Value;
                tags["dimmSlot"] = slot;
                sensor = "dimm[" + slot + "]";
                break;
            case ComponentKind.System:
                // LHM's two memory hardware use the same reading names; HWiNFO's System sensor says which.
                resolveName = (id.StartsWith("/vram/", StringComparison.OrdinalIgnoreCase) ? "Virtual " : "Physical ") + name;
                sensor = "system";
                break;
            case ComponentKind.Drive:
                tags["driveId"] = context?.DriveId(reading.Hardware, reading.SensorId) ?? HwinfoMapper.NormalizeName(reading.Hardware);
                sensor = "drive[" + tags["driveId"] + "]";
                break;
            case ComponentKind.Network:
                tags["nicName"] = (reading.Hardware ?? "").Trim();
                sensor = "nic[" + HwinfoMapper.NormalizeName(reading.Hardware) + "]";
                break;
            case ComponentKind.Board:
                sensor = "board";
                break;
            case ComponentKind.Addon:
                sensor = "addon[" + HwinfoMapper.NormalizeName(reading.Hardware) + "]";
                break;
            default:
                sensor = "other[" + HwinfoMapper.NormalizeName(reading.Hardware) + "]";
                break;
        }

        var family = FamilyFor(reading.SensorType);
        var unit = SensorNormalizer.ClassifyLhmUnit(reading.SensorType);
        double? value = reading.Value;
        switch (reading.SensorType)
        {
            case "Data":
                unit = CanonicalUnit.Bytes;
                value = value * Gb;
                break;
            case "SmallData":
                unit = CanonicalUnit.Bytes;
                value = value * Mb;
                break;
            case "Factor":
                unit = CanonicalUnit.Count;
                break;
        }

        var logical = component == ComponentKind.Cpu && family == "usage" ? LogicalCpu.Match(name) : Match.Empty;
        if (logical.Success && int.TryParse(logical.Groups["n"].Value, CultureInfo.InvariantCulture, out var logicalN))
        {
            // Per logical processor, 1-based: not a core index (16 of them on an 8-core SMT CPU). A
            // number too large to fit (a corrupt name) leaves the reading without its index tag
            // rather than failing the poll.
            tags["logicalIndex"] = (logicalN - 1).ToString(CultureInfo.InvariantCulture);
            resolveName = "Logical Processor " + (logicalN - 1).ToString(CultureInfo.InvariantCulture);
        }
        else if (component == ComponentKind.Cpu && CoreIndex.Match(name) is { Success: true } core
            && int.TryParse(core.Groups["n"].Value, CultureInfo.InvariantCulture, out var coreN))
        {
            tags["coreIndex"] = SensorNormalizer.NormalizeCoreIndex(coreN, oneBased: true)
                .ToString(CultureInfo.InvariantCulture);
        }

        var quantity = CanonicalQuantity.Resolve(component, family, resolveName);
        foreach (var (k, v) in quantity.Tags)
        {
            tags[k] = v;
        }

        // LHM repeats some names within one GPU ("D3D Copy" six times, one per engine): its sensor
        // index tells them apart.
        if (quantity.Name == "gpu_d3d_engine_usage" && segments.Length > 0)
        {
            tags["lhmSensor"] = segments[^1];
        }

        return new CanonicalReading(
            Component: component,
            Sensor: sensor,
            Reading: quantity.Name,
            Unit: unit,
            Source: SensorSource.Lhm,
            Value: value,
            SourceSensorName: reading.Hardware ?? "",
            SourceReadingName: name,
            Tags: tags);
    }

    internal static bool IsGpu(string? hardwareType) =>
        hardwareType?.Trim().ToLowerInvariant() is "gpunvidia" or "gpuamd" or "gpuintel" or "gpu";

    /// <summary>Intel's discrete cards: Arc A- and B-series (A310 to A770, B570, B580) and Arc Pro. The
    /// integrated Arc GPUs carry no such model ("Intel(R) Arc(TM) Graphics", "Arc(TM) 140V GPU", "130T").</summary>
    static readonly Regex DiscreteIntel = new(@"\bArc\(TM\)\s+(?:Pro\s+)?[AB]\d{2,3}\b", RegexOptions.IgnoreCase);

    internal static bool IsIntegratedGpu(string? hardwareType, string? hardware) => hardwareType?.Trim().ToLowerInvariant() switch
    {
        "gpuintel" => !DiscreteIntel.IsMatch((hardware ?? "").Trim()),
        "gpuamd" => IntegratedAmd.IsMatch((hardware ?? "").Trim()),
        _ => false,
    };

    static ComponentKind ComponentFor(string hwType, string sensorId)
    {
        if (DimmId.IsMatch(sensorId))
        {
            return ComponentKind.Dimm;
        }

        return hwType switch
        {
            "cpu" or "mobilecpu" => ComponentKind.Cpu,
            "gpunvidia" or "gpuamd" or "gpuintel" or "gpu" => ComponentKind.Gpu,
            "superio" or "supermarketio" or "motherboard" or "embeddedcontroller" => ComponentKind.Board,
            "memory" or "ram" when sensorId.StartsWith("/ram/", StringComparison.OrdinalIgnoreCase)
                                || sensorId.StartsWith("/vram/", StringComparison.OrdinalIgnoreCase) => ComponentKind.System,
            "memory" or "ram" => ComponentKind.Memory,
            "hdd" or "ssd" or "hybrid" or "storage" => ComponentKind.Drive,
            "network" => ComponentKind.Network,
            "cooler" or "powermonitor" => ComponentKind.Addon,
            "psu" => ComponentKind.Psu,
            "battery" => ComponentKind.Battery,
            _ => ComponentKind.Other,
        };
    }

    static string FamilyFor(string? sensorType) => sensorType switch
    {
        "Temperature" => "temp",
        "Voltage" => "volt",
        "Fan" => "fan",
        "Clock" => "clock",
        "Load" => "usage",
        "Power" => "power",
        "Current" => "current",
        "Control" => "control",
        "Throughput" => "throughput",
        "Level" => "level",
        _ => "other",
    };
}
