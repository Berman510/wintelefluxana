using System.Globalization;

namespace Wtf.Core;

/// <summary>Pure helpers shared by the source mappers: classifying a reading's unit, converting
/// data sizes into one canonical unit (the roadmap's GB-vs-MB memory problem), and normalising core
/// indices (HWiNFO counts cores 0-based, LHM 1-based). All functions are deterministic and free of
/// hardware access, which is what makes the mappers unit-testable without a machine.</summary>
public static class SensorNormalizer
{
    const long Kb = 1024L;
    const long Mb = Kb * 1024L;
    const long Gb = Mb * 1024L;

    /// <summary>Classify a reading's unit. The HWiNFO reading <c>Type</c> (which is also the 1.x
    /// InfluxDB field name) is the reliable family signal, so it decides the unit for every family
    /// except <c>other</c>; for <c>other</c> the display unit string is consulted. LHM carries no
    /// per-sensor unit, so its sensor type decides.</summary>
    public static CanonicalUnit ClassifyUnit(string field, string unit)
    {
        switch (field?.Trim().ToLowerInvariant())
        {
            case "temp": return CanonicalUnit.Celsius;
            case "volt": return CanonicalUnit.Volt;
            case "fan": return CanonicalUnit.Rpm;
            case "clock": return CanonicalUnit.Mhz;
            case "usage": return CanonicalUnit.Percent;
            case "power": return CanonicalUnit.Watt;
            case "current": return CanonicalUnit.Ampere;
            default: return ClassifyUnitString(unit);
        }
    }

    /// <summary>Classify an LHM sensor type (LHM sensor types are Temperature, Voltage, Fan, Clock,
    /// Load, Power, Current, Level, Control, Data, Flow, Throughput).</summary>
    public static CanonicalUnit ClassifyLhmUnit(string sensorType) => sensorType switch
    {
        "Temperature" => CanonicalUnit.Celsius,
        "Voltage" => CanonicalUnit.Volt,
        "Fan" => CanonicalUnit.Rpm,
        "Clock" => CanonicalUnit.Mhz,
        "Load" => CanonicalUnit.Percent,
        "Power" => CanonicalUnit.Watt,
        "Current" => CanonicalUnit.Ampere,
        "Flow" => CanonicalUnit.Count,
        "Throughput" => CanonicalUnit.BytesPerSecond,
        "Data" => CanonicalUnit.Count,
        "Level" => CanonicalUnit.Percent,
        "Control" => CanonicalUnit.Percent,
        _ => CanonicalUnit.None,
    };

    static CanonicalUnit ClassifyUnitString(string? unit) => unit?.Trim() switch
    {
        null or "" => CanonicalUnit.None,
        "%" => CanonicalUnit.Percent,
        "FPS" => CanonicalUnit.FramesPerSecond,
        "ms" => CanonicalUnit.Milliseconds,
        "s" => CanonicalUnit.Seconds,
        "KB" or "MB" or "GB" or "TB" => CanonicalUnit.Bytes,
        "KB/s" or "MB/s" or "GB/s" => CanonicalUnit.BytesPerSecond,
        _ => CanonicalUnit.Count,
    };

    /// <summary>True when the unit string names a plain data size (KB/MB/GB/TB), as opposed to a rate.</summary>
    public static bool IsDataSize(string? unit) => unit?.Trim() is "KB" or "MB" or "GB" or "TB";

    /// <summary>True when the unit string names a data rate (KB/s, MB/s, GB/s).</summary>
    public static bool IsDataRate(string? unit) => unit?.Trim() is "KB/s" or "MB/s" or "GB/s";

    /// <summary>Convert a data-size value into bytes so a quantity reported in one unit by one source
    /// and another unit by the other source compares equal (memory: LHM reports GB, HWiNFO MB).</summary>
    public static double? ToBytes(double? value, string? unit)
    {
        if (value is null)
        {
            return null;
        }

        long factor = unit?.Trim() switch
        {
            "KB" => Kb,
            "MB" => Mb,
            "GB" => Gb,
            "TB" => Gb * 1024L,
            _ => 1L,
        };

        return value.Value * factor;
    }

    /// <summary>Normalise a core index to 0-based. HWiNFO labels cores 0-based ("Core 0"); LHM labels
    /// them 1-based ("Core #1"). Passing <paramref name="oneBased"/> tells the normaliser which
    /// convention the source used, so the same physical core maps to the same index from either.</summary>
    public static int NormalizeCoreIndex(int index, bool oneBased) => oneBased ? index - 1 : index;

    /// <summary>Extract the first integer that follows a core label ("Core 0", "Core #1", "Core7").
    /// Returns null when the name carries no core index, or when its number is too large to fit.</summary>
    public static int? TryExtractCoreIndex(string? name)
    {
        if (string.IsNullOrEmpty(name))
        {
            return null;
        }

        var match = System.Text.RegularExpressions.Regex.Match(
            name, @"\bCore\s*#?\s*(\d+)\b", System.Text.RegularExpressions.RegexOptions.IgnoreCase);
        return match.Success && int.TryParse(match.Groups[1].Value, CultureInfo.InvariantCulture, out var index) ? index : null;
    }

    /// <summary>Extract a bracketed index such as "[#0]" or "[0]" (GPU, DIMM, CPU numbering).
    /// Returns null when there is none, or when its number is too large to fit.</summary>
    public static int? TryExtractBracketIndex(string? name)
    {
        if (string.IsNullOrEmpty(name))
        {
            return null;
        }

        var match = System.Text.RegularExpressions.Regex.Match(name, @"\[#?\s*(\d+)\s*\]");
        return match.Success && int.TryParse(match.Groups[1].Value, CultureInfo.InvariantCulture, out var index) ? index : null;
    }
}