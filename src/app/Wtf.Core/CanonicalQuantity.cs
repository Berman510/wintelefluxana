namespace Wtf.Core;

/// <summary>Resolves the canonical quantity (the <c>Reading</c> key) for a reading from its component,
/// its family (HWiNFO type / LHM sensor type) and a normalised name. Two sources that report the same
/// physical quantity resolve to the same key, which is what makes <see cref="CanonicalReading.MetricKey"/>
/// a shared identity across LHM and HWiNFO.
///
/// This first cut seeds the quantities the phase-1 comparison already matched (CPU package/core
/// temperature and clock, GPU temperature/clock/fan/power/usage, board and drive basics). The complete
/// 1.x-to-2.0 equivalence table ships with the published mapping (roadmap phase 2 follow-up); readings
/// with no rule fall back to their normalised source name rather than guessing.</summary>
public static class CanonicalQuantity
{
    /// <param name="component">The component the reading belongs to.</param>
    /// <param name="family">The reading family: "temp", "volt", "fan", "clock", "usage", "power",
    /// "current" or "other".</param>
    /// <param name="normalizedName">The reading name lower-cased, non-alphanumerics folded to '_'.</param>
    /// <param name="perCore">True when the reading carries a normalised core index.</param>
    public static string Resolve(ComponentKind component, string family, string normalizedName, bool perCore)
    {
        switch (component)
        {
            case ComponentKind.Cpu:
                return ResolveCpu(family, normalizedName, perCore);
            case ComponentKind.Gpu:
                return ResolveGpu(family, normalizedName);
            case ComponentKind.Board:
                return ResolveBoard(family);
            case ComponentKind.Dimm:
            case ComponentKind.Memory:
                return ResolveMemory(family, normalizedName);
            case ComponentKind.Drive:
                return ResolveDrive(family);
            default:
                return normalizedName;
        }
    }

    static string ResolveCpu(string family, string name, bool perCore) => family switch
    {
        "temp" when Contains(name, "tctl", "tdie", "package", "die") => "cpu_package_temperature",
        "temp" when perCore => "cpu_core_temperature",
        "temp" => "cpu_temperature",
        "clock" when perCore => "cpu_core_clock",
        "clock" when Contains(name, "bus") => "cpu_bus_clock",
        "clock" => "cpu_clock",
        "usage" when perCore => "cpu_core_usage",
        "usage" when Contains(name, "total") => "cpu_total_usage",
        "usage" => "cpu_usage",
        "power" => "cpu_package_power",
        "volt" => "cpu_voltage",
        "current" => "cpu_current",
        _ => null,
    } ?? name;

    static string ResolveGpu(string family, string name) => family switch
    {
        "temp" => "gpu_temperature",
        "clock" => "gpu_core_clock",
        "fan" => "gpu_fan_speed",
        "power" => "gpu_power",
        "usage" => "gpu_usage",
        "volt" => "gpu_voltage",
        _ => null,
    } ?? name;

    static string ResolveBoard(string family) => family switch
    {
        "temp" => "board_temperature",
        "fan" => "board_fan_speed",
        "volt" => "board_voltage",
        "clock" => "board_clock",
        _ => null,
    } ?? "board_" + family;

    static string ResolveMemory(string family, string name) => family switch
    {
        "temp" => "memory_temperature",
        "volt" => "memory_voltage",
        "power" => "memory_power",
        "other" when Contains(name, "used") => "memory_used",
        "other" when Contains(name, "available") => "memory_available",
        _ => null,
    } ?? name;

    static string ResolveDrive(string family) => family switch
    {
        "temp" => "drive_temperature",
        "usage" => "drive_used",
        _ => null,
    } ?? "drive_" + family;

    static bool Contains(string name, params string[] needles) =>
        needles.Any(name.Contains);
}