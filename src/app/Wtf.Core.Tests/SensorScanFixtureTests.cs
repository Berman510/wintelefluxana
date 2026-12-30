using System.Text.RegularExpressions;
using Xunit;

namespace Wtf.Core.Tests;

/// <summary>The scan the PowerShell tests build the 2.0 hardware profile from
/// (<c>tests/fixtures/scans/lhm-reference-scan.json</c>): what <c>Wtf.Collector profile --source lhm</c>
/// writes for the reference machine's readings. <c>examples/sensor-profile-lhm.json</c> is made from it
/// by <c>SensorProfile.psm1</c> (<c>tests/SensorProfile.Tests.ps1</c>).</summary>
public sealed class SensorScanFixtureTests : IDisposable
{
    static readonly DateTimeOffset Time = new(2026, 12, 27, 12, 0, 0, TimeSpan.Zero);

    readonly DirectoryInfo dir = Directory.CreateTempSubdirectory("wtf-scan-fixture-");

    public void Dispose() => dir.Delete(recursive: true);

    /// <summary>The installer refuses a scan with a component or unit its checks do not list, so
    /// <c>ReadingSchema.ps1</c> lists every one the collector can write.</summary>
    [Fact]
    public void The_profile_checks_know_every_component_and_unit_the_collector_writes()
    {
        var script = File.ReadAllText(ReferenceData.RepoPath("src", "scripts", "ReadingSchema.ps1"));
        string[] Listed(string variable) => Regex.Match(script, @"\$" + variable + @" = @\((?<items>[^)]*)\)")
            .Groups["items"].Value.Split(',').Select(v => v.Trim().Trim('\'')).Order(StringComparer.Ordinal).ToArray();

        Assert.Equal(Enum.GetValues<ComponentKind>().Select(LineProtocol.ComponentTag).Order(StringComparer.Ordinal), Listed("ReadingComponents"));
        // Text readings are never written (LineProtocol.Format).
        Assert.Equal(
            Enum.GetValues<CanonicalUnit>().Where(u => u != CanonicalUnit.Text).Select(LineProtocol.UnitTag).Order(StringComparer.Ordinal),
            Listed("ReadingUnits"));
    }

    [Fact]
    public void The_reference_scan_fixture_is_what_the_scan_writes()
    {
        var path = Path.Combine(dir.FullName, "scan.json");
        // The reference CPU is Zen 5, whose core VID the collector leaves out.
        var source = new LhmReadingSource(() => (ReferenceData.Lhm, []), untrustedCoreVid: true);
        var now = TimeSpan.Zero;
        using var output = new StringWriter();
        using var error = new StringWriter();

        var exit = ProfileScan.Run(
            source, new ProfileScan.Request(source.Source, path, 1), false, output, error, () => now, wait => now += wait, () => Time);

        Assert.Equal(ProfileScan.Success, exit);
        Assert.Equal("", error.ToString());
        var actual = File.ReadAllText(path);
        var fixture = ReferenceData.RepoPath("tests", "fixtures", "scans", "lhm-reference-scan.json");
        var expected = File.Exists(fixture) ? File.ReadAllText(fixture).Replace("\r\n", "\n", StringComparison.Ordinal) : "";
        if (actual != expected && Environment.GetEnvironmentVariable("WTF_UPDATE_SENSOR_SCAN") == "1")
        {
            Directory.CreateDirectory(Path.GetDirectoryName(fixture)!);
            File.WriteAllText(fixture, actual);
            expected = actual;
        }

        Assert.True(actual == expected,
            "tests/fixtures/scans/lhm-reference-scan.json differs from the scan: set WTF_UPDATE_SENSOR_SCAN=1, run this test and review the diff, "
            + "then update examples/sensor-profile-lhm.json (WTF_UPDATE_SENSOR_PROFILE=1, tests/SensorProfile.Tests.ps1).");
    }
}
