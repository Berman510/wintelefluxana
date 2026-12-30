using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace Wtf.Core;

/// <summary>Maps a 1.x HWiNFO reading (the shape the hwinfo Telegraf plugin stores) onto the 2.0
/// source-neutral schema. Component detection and the sensor-name patterns mirror the 1.x hardware
/// profile builder (src/scripts/HardwareProfile.psm1) so a reading that 1.x grouped one way lands in
/// the same 2.0 component. The mapping is deterministic and pure, so it is fully unit-testable and
/// can be replayed over existing 1.x history during the transition.</summary>
public static class HwinfoMapper
{
    static readonly Regex Cpu = new(@"^CPU \[#(?<i>\d+)\]", RegexOptions.IgnoreCase);
    static readonly Regex Gpu = new(@"^(?<kind>dGPU|iGPU|GPU) \[#(?<i>\d+)\]", RegexOptions.IgnoreCase);
    static readonly Regex Dimm = new(@"^DDR\d DIMM \[#(?<slot>\d+)\]", RegexOptions.IgnoreCase);
    static readonly Regex Smart = new(@"^S\.M\.A\.R\.T\.:", RegexOptions.IgnoreCase);
    static readonly Regex Drive = new(@"^Drive:", RegexOptions.IgnoreCase);
    static readonly Regex SystemSensor = new(@"^System:", RegexOptions.IgnoreCase);
    static readonly Regex MemTimings = new(@"^Memory Timings\s*$", RegexOptions.IgnoreCase);
    static readonly Regex Network = new(@"^Network:", RegexOptions.IgnoreCase);
    static readonly Regex PresentMon = new(@"^PresentMon \[(?<proc>.+)\]$", RegexOptions.IgnoreCase);
    static readonly Regex BoardChip = new(@"\((?<chip>Nuvoton|ITE|Fintek|NCT\d+|IT\d{4}|F\d{5}|AMD Chipset)[^)]*\)\s*$", RegexOptions.IgnoreCase);
    static readonly Regex TrailingId = new(@"\[(?<id>[^\]]+)\]\s*$");
    static readonly Regex AddonVendor = new(@"^(?<vendor>Aqua Computer|Corsair Link|Aqua Suite|MoRus|Hardware Info)", RegexOptions.IgnoreCase);

    /// <summary>Map one HWiNFO reading onto the canonical schema.</summary>
    public static CanonicalReading ToCanonical(HwinfoReading reading)
    {
        ArgumentNullException.ThrowIfNull(reading);

        var (component, sensor, tags) = ParseComponent(reading.SensorName);

        // Per-core readings carry a core index; HWiNFO counts cores 0-based, so it stays as-is.
        int? coreIndex = SensorNormalizer.TryExtractCoreIndex(reading.ReadingName);
        if (coreIndex is not null)
        {
            tags["coreIndex"] = SensorNormalizer.NormalizeCoreIndex(coreIndex.Value, oneBased: false)
                .ToString(CultureInfo.InvariantCulture);
        }

        var unit = SensorNormalizer.ClassifyUnit(reading.Type, reading.Unit);
        double? value = reading.Value;

        // Data sizes and rates: normalise to bytes (per second) so a quantity reported in one unit here
        // and another unit by LHM compares equal (the roadmap's memory GB-vs-MB problem).
        if (SensorNormalizer.IsDataSize(reading.Unit))
        {
            value = SensorNormalizer.ToBytes(value, reading.Unit);
            unit = CanonicalUnit.Bytes;
        }
        else if (SensorNormalizer.IsDataRate(reading.Unit))
        {
            value = SensorNormalizer.ToBytes(value, reading.Unit?.Trim()[..^2]);
            unit = CanonicalUnit.BytesPerSecond;
        }
        else if (unit == CanonicalUnit.Celsius && reading.Unit?.Trim() is "\u00b0F" or "F")
        {
            // HWiNFO can be set to show Fahrenheit; 1.x stored what it showed. 2.0 stores Celsius.
            value = (value - 32) * 5 / 9;
        }

        var quantity = CanonicalQuantity.Resolve(component, reading.Type?.Trim().ToLowerInvariant() ?? "other", reading.ReadingName);
        foreach (var (k, v) in quantity.Tags)
        {
            tags[k] = v;
        }

        return new CanonicalReading(
            Component: component,
            Sensor: sensor,
            Reading: quantity.Name,
            Unit: unit,
            Source: SensorSource.Hwinfo,
            Value: value,
            SourceSensorName: reading.SensorName,
            SourceReadingName: reading.ReadingName,
            Tags: tags);
    }

    /// <summary>Classify a HWiNFO sensor name into a component, a canonical sensor identity and tags.
    /// Patterns follow the 1.x hardware profile builder so grouping stays consistent.</summary>
    internal static (ComponentKind Component, string Sensor, Dictionary<string, string?> Tags) ParseComponent(string sensorName)
    {
        var tags = new Dictionary<string, string?>();
        sensorName ??= "";

        var m = Cpu.Match(sensorName);
        if (m.Success)
        {
            tags["cpuIndex"] = m.Groups["i"].Value;
            return (ComponentKind.Cpu, "cpu", tags);
        }

        m = Gpu.Match(sensorName);
        if (m.Success)
        {
            tags["gpuIndex"] = m.Groups["i"].Value;
            tags["gpuKind"] = m.Groups["kind"].Value.ToLowerInvariant() == "igpu" ? "integrated" : "discrete";
            return (ComponentKind.Gpu, "gpu[" + m.Groups["i"].Value + "]", tags);
        }

        m = Dimm.Match(sensorName);
        if (m.Success)
        {
            tags["dimmSlot"] = m.Groups["slot"].Value;
            return (ComponentKind.Dimm, "dimm[" + m.Groups["slot"].Value + "]", tags);
        }

        if (Smart.IsMatch(sensorName) || Drive.IsMatch(sensorName))
        {
            var id = TrailingId.Match(sensorName);
            var driveId = id.Success ? id.Groups["id"].Value : null;
            if (driveId is not null)
            {
                tags["driveId"] = driveId;
            }

            return (ComponentKind.Drive, "drive[" + (driveId ?? "?") + "]", tags);
        }

        if (SystemSensor.IsMatch(sensorName))
        {
            return (ComponentKind.System, "system", tags);
        }

        if (MemTimings.IsMatch(sensorName))
        {
            return (ComponentKind.Memory, "memory", tags);
        }

        if (Network.IsMatch(sensorName))
        {
            var adapter = sensorName;
            var dash = sensorName.LastIndexOf(" - ", StringComparison.Ordinal);
            if (dash >= 0)
            {
                adapter = sensorName[(dash + 3)..];
            }

            tags["nicName"] = adapter.Trim();
            return (ComponentKind.Network, "nic[" + NormalizeName(adapter) + "]", tags);
        }

        if (PresentMon.IsMatch(sensorName))
        {
            tags["process"] = PresentMon.Match(sensorName).Groups["proc"].Value;
            return (ComponentKind.Other, "other[presentmon_" + NormalizeName(tags["process"] ?? "") + "]", tags);
        }

        if (BoardChip.IsMatch(sensorName))
        {
            return (ComponentKind.Board, "board", tags);
        }

        m = AddonVendor.Match(sensorName);
        if (m.Success)
        {
            tags["addonVendor"] = m.Groups["vendor"].Value;
            return (ComponentKind.Addon, "addon[" + NormalizeName(sensorName) + "]", tags);
        }

        return (ComponentKind.Other, "other[" + NormalizeName(sensorName) + "]", tags);
    }

    /// <summary>Lower-case a reading name and fold runs of non-alphanumerics to a single '_'.</summary>
    internal static string NormalizeName(string? name)
    {
        if (string.IsNullOrEmpty(name))
        {
            return "";
        }

        var sb = new StringBuilder(name.Length);
        foreach (var ch in name.ToLowerInvariant())
        {
            sb.Append(char.IsLetterOrDigit(ch) ? ch : '_');
        }

        return Regex.Replace(sb.ToString(), "_+", "_").Trim('_');
    }
}