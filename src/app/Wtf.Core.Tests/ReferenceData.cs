using System.Text.Json;

namespace Wtf.Core.Tests;

/// <summary>The reference machine as both sources see it: HWiNFO's readings from the 1.x hardware
/// profile in <c>examples/hardware-profile.json</c>, and LHM's from the sanitised dump in
/// <c>Fixtures/lhm-reference.json</c> (the same machine). Read from the repository, so the tests see
/// the files the docs and the published mapping are made from.</summary>
static class ReferenceData
{
    static readonly Lazy<string> Root = new(() =>
    {
        for (var dir = new DirectoryInfo(AppContext.BaseDirectory); dir is not null; dir = dir.Parent)
        {
            if (File.Exists(Path.Combine(dir.FullName, "src", "app", "Wtf.slnx")))
            {
                return dir.FullName;
            }
        }

        throw new InvalidOperationException("The repository root (with src/app/Wtf.slnx) is not above " + AppContext.BaseDirectory);
    });

    public static string RepoPath(params string[] parts) => Path.Combine([Root.Value, .. parts]);

    static readonly Lazy<IReadOnlyList<HwinfoReading>> HwinfoLazy = new(() =>
    {
        using var doc = JsonDocument.Parse(File.ReadAllText(RepoPath("examples", "hardware-profile.json")));
        return doc.RootElement.GetProperty("Readings").EnumerateArray()
            .Select(r => new HwinfoReading(
                r.GetProperty("Sensor").GetString() ?? "",
                r.GetProperty("Reading").GetString() ?? "",
                r.GetProperty("Field").GetString() ?? "",
                (r.GetProperty("Unit").GetString() ?? "").Replace("Â°", "°", StringComparison.Ordinal),
                null))
            .ToList();
    });

    static readonly Lazy<IReadOnlyList<SensorReading>> LhmLazy = new(() =>
    {
        using var doc = JsonDocument.Parse(File.ReadAllText(RepoPath("src", "app", "Wtf.Core.Tests", "Fixtures", "lhm-reference.json")));
        return doc.RootElement.GetProperty("readings").EnumerateArray()
            .Select(r => new SensorReading(
                r.GetProperty("Hardware").GetString() ?? "",
                r.GetProperty("HardwareType").GetString() ?? "",
                r.GetProperty("SensorId").GetString() ?? "",
                r.GetProperty("SensorType").GetString() ?? "",
                r.GetProperty("Name").GetString() ?? "",
                r.GetProperty("Value").ValueKind == JsonValueKind.Number ? r.GetProperty("Value").GetDouble() : null))
            .ToList();
    });

    /// <summary>HWiNFO's 422 readings of the reference machine (no values: the profile records names only).</summary>
    public static IReadOnlyList<HwinfoReading> Hwinfo => HwinfoLazy.Value;

    /// <summary>LHM's readings of the reference machine.</summary>
    public static IReadOnlyList<SensorReading> Lhm => LhmLazy.Value;

    public static LhmContext LhmContext => Wtf.Core.LhmContext.FromReadings(Lhm);
}
