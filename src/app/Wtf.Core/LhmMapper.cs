using System.Globalization;
using System.Text.RegularExpressions;

namespace Wtf.Core;

/// <summary>Maps a LibreHardwareMonitor reading onto the 2.0 source-neutral schema, so the same
/// dashboards and alerts work whether the source is LHM (the 2.0 default) or HWiNFO (the 1.x and
/// optional source). LHM differs from HWiNFO in ways this mapper absorbs:
/// - LHM carries no unit per sensor, so the sensor type decides the unit;
/// - LHM labels cores 1-based ("Core #1"), normalised here to the 0-based index HWiNFO uses;
/// - some LHM GPU power sensors are typed as Load, re-classified here to power/watt;
/// - LHM's Super I/O sensors are positional ("Temperature #3"), grouped here as board sensors.</summary>
public static class LhmMapper
{
    static readonly Regex CoreIndex = new(@"\bCore\s*#?\s*(?<n>\d+)\b", RegexOptions.IgnoreCase);

    /// <summary>Map one LHM reading onto the canonical schema.</summary>
    public static CanonicalReading ToCanonical(SensorReading reading)
    {
        ArgumentNullException.ThrowIfNull(reading);

        var component = ComponentFor(reading.HardwareType);
        var tags = new Dictionary<string, string?>();
        var name = reading.Name ?? "";

        // Instance index from the LHM sensor id. LHM ids look like "/amdcpu/0/temperature/22" or
        // "/nvidia/0/temp/1": the segment after the hardware identifier is the instance index.
        var segments = (reading.SensorId ?? "").Split('/', StringSplitOptions.RemoveEmptyEntries);
        var instanceIndex = segments.Length > 1 ? segments[1] : null;

        if (component == ComponentKind.Cpu && instanceIndex is not null)
        {
            tags["cpuIndex"] = instanceIndex;
        }

        if (component == ComponentKind.Gpu && instanceIndex is not null)
        {
            tags["gpuIndex"] = instanceIndex;
            // LHM does not say whether an AMD GPU is discrete or an APU's integrated one, so AMD is
            // treated as discrete here; the published mapping refines this (known normalization gap).
            var hw = reading.HardwareType?.ToLowerInvariant() ?? "";
            tags["gpuKind"] = hw switch
            {
                var t when t.Contains("intel") => "integrated",
                var t when t.Contains("nvidia") || t.Contains("amd") => "discrete",
                _ => "other",
            };
        }

        if (component == ComponentKind.Drive)
        {
            tags["driveId"] = HwinfoMapper.NormalizeName(reading.Hardware);
        }

        // Per-core readings: LHM counts cores 1-based, normalise to 0-based.
        var core = CoreIndex.Match(name);
        bool perCore = core.Success;
        if (perCore)
        {
            tags["coreIndex"] = SensorNormalizer.NormalizeCoreIndex(
                int.Parse(core.Groups["n"].Value, CultureInfo.InvariantCulture), oneBased: true)
                .ToString(CultureInfo.InvariantCulture);
        }

        var family = FamilyFor(reading.SensorType);
        var unit = SensorNormalizer.ClassifyLhmUnit(reading.SensorType);

        // Roadmap normalisation: some LHM GPU power readings are typed as Load. Re-classify a GPU
        // Load sensor whose name says "power" to power/watt so it matches HWiNFO's power typing.
        if (component == ComponentKind.Gpu && family == "usage" && name.Contains("power", StringComparison.OrdinalIgnoreCase))
        {
            family = "power";
            unit = CanonicalUnit.Watt;
        }

        var normalizedName = HwinfoMapper.NormalizeName(name);
        var quantity = CanonicalQuantity.Resolve(component, family, normalizedName, perCore);

        return new CanonicalReading(
            Component: component,
            Sensor: SensorIdentity(component, tags, reading),
            Reading: quantity,
            Unit: unit,
            Source: SensorSource.Lhm,
            Value: reading.Value,
            SourceSensorName: reading.Hardware,
            SourceReadingName: name,
            Tags: tags);
    }

    static ComponentKind ComponentFor(string? hardwareType) => hardwareType?.Trim().ToLowerInvariant() switch
    {
        "cpu" or "mobilecpu" => ComponentKind.Cpu,
        "gpunvidia" or "gpuamd" or "gpuintel" or "gpu" => ComponentKind.Gpu,
        "supermarketio" or "motherboard" or "superio" => ComponentKind.Board,
        "ram" or "memory" => ComponentKind.Memory,
        "hdd" or "ssd" or "hybrid" or "storage" => ComponentKind.Drive,
        "network" => ComponentKind.Network,
        _ => ComponentKind.Other,
    };

    static string FamilyFor(string? sensorType) => sensorType switch
    {
        "Temperature" => "temp",
        "Voltage" => "volt",
        "Fan" => "fan",
        "Clock" => "clock",
        "Load" => "usage",
        "Power" => "power",
        "Current" => "current",
        _ => "other",
    };

    static string SensorIdentity(ComponentKind component, Dictionary<string, string?> tags, SensorReading reading) => component switch
    {
        ComponentKind.Cpu => "cpu",
        ComponentKind.Gpu => "gpu[" + (tags.GetValueOrDefault("gpuIndex") ?? "?") + "]",
        ComponentKind.Board => "board",
        ComponentKind.Memory => "memory",
        ComponentKind.Drive => "drive[" + tags.GetValueOrDefault("driveId") + "]",
        ComponentKind.Network => "network",
        _ => "other[" + HwinfoMapper.NormalizeName(reading.Hardware) + "]",
    };
}