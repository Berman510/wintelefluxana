using Xunit;

namespace Wtf.Tray.Tests;

public class SettingsTests : IDisposable
{
    readonly TemporaryFolder folder = new();

    public void Dispose() => folder.Dispose();

    TraySettings Read(string json) => TraySettings.Read(folder.Write("tray.json", json));

    [Fact]
    public void Keeps_only_valid_values()
    {
        var s = Read("""
            { "version": "1.4.0", "dashboardUrl": "http://127.0.0.1:3000/d/wintelefluxana-gaming", "caseDisplayUrl": "javascript:alert(1)",
              "statusFile": "C:\\ProgramData\\wintelefluxana\\status\\collector.json", "setupDir": "\\\\server\\share\\setup", "serviceName": "svc & calc", "intervalSeconds": 10 }
            """);
        Assert.Equal(("1.4.0", "http://127.0.0.1:3000/d/wintelefluxana-gaming", null, null), (s.Version, s.DashboardUrl, s.CaseDisplayUrl, s.SetupFolder));
        Assert.Equal((false, "wintelefluxana-telegraf"), (s.Remote, s.ServiceName));
        Assert.Equal((@"C:\ProgramData\wintelefluxana", @"C:\ProgramData\wintelefluxana\status\collection.json"), (s.DataRoot, s.PauseFile));
    }

    [Fact]
    public void A_remote_install_without_a_link_has_none_also_from_the_objects_1_7_wrote()
    {
        var s = Read("""{ "version": "1.7.0", "dashboardUrl": { }, "caseDisplayUrl": { }, "remote": true, "intervalSeconds": 10 }""");
        Assert.Equal((null, null, true), (s.DashboardUrl, s.CaseDisplayUrl, s.Remote));
        Assert.Equal(new TrayItem("Dashboard: open it in your Grafana", Enabled: false), TrayView.Of(new TrayModel { Settings = s }, DateTimeOffset.UtcNow).Dashboard);
    }

    [Fact]
    public void Reads_the_source_and_the_missing_kinds_and_refuses_anything_else_there()
    {
        var s = Read("""{ "version": "2.0.0", "sensorSource": "lhm", "missingReadings": ["CPU power", "x\ny", "C:\\Users\\someone", "drive temperatures", 7, {}] }""");
        Assert.Equal("lhm", s.SensorSource);
        Assert.Equal(["CPU power", "drive temperatures"], s.MissingReadings);
        s = Read("""{ "version": "2.0.0", "sensorSource": "other", "missingReadings": "CPU power" }""");
        Assert.Equal("", s.SensorSource);
        Assert.Empty(s.MissingReadings);
    }

    [Theory]
    [InlineData("http://127.0.0.1:3000/d/x?kiosk&autofitpanels", true)]
    [InlineData("https://grafana.example/d/x", true)]
    [InlineData("file:///C:/Windows/System32/calc.exe", false)]
    [InlineData("javascript:alert(1)", false)]
    [InlineData("http://user:pw@host/", false)]
    [InlineData("/d/x", false)]
    [InlineData("calc.exe", false)]
    [InlineData("", false)]
    [InlineData(null, false)]
    public void Opens_only_absolute_web_links_without_credentials(string? url, bool ok) => Assert.Equal(ok, TrayLink.TryParse(url, out _));

    [Fact]
    public void Finds_its_files_from_the_programs_place_or_another_root()
    {
        var installed = TrayPaths.Installed(@"C:\Program Files\wintelefluxana\app\");
        Assert.Equal(@"C:\Program Files\wintelefluxana\tray\tray.json", installed.SettingsFile);
        Assert.Equal(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"wintelefluxana\tray-state.json"), installed.StateFile);
        var test = TrayPaths.Under(folder.Path);
        Assert.All([test.SettingsFile, test.StateFile, test.ExportFolder], p => Assert.StartsWith(folder.Path + "\\", p));
    }

    [Fact]
    public void Understands_its_arguments_and_nothing_else()
    {
        Assert.Equal(new TrayArguments(null, null), TrayArguments.Parse([]));
        Assert.Equal(new TrayArguments(@"C:\a", @"C:\b"), TrayArguments.Parse(["--snapshot", @"C:\b", "--root", @"C:\a"]));
        Assert.Equal(new TrayArguments(null, null, Startup: true), TrayArguments.Parse(["--startup"]));
        Assert.Equal(new TrayArguments(@"C:\a", null, Startup: true), TrayArguments.Parse(["--startup", "--root", @"C:\a"]));
        Assert.Equal(new TrayArguments(@"C:\a", null, Startup: true), TrayArguments.Parse(["--root", @"C:\a", "--startup"]));
        foreach (var bad in new[] { new[] { "--root" }, ["--startup", "--startup"], ["--startup", @"C:\a"], ["--root", "--startup"], ["--root", "relative"], ["--other", @"C:\a"], [@"C:\a"], ["--root", @"C:\a", "--root", @"C:\b"] })
        {
            Assert.Null(TrayArguments.Parse(bad));
        }

        Assert.Equal(2, TrayEntry.Run(["--root"]));
    }

    [Theory]
    [InlineData("""{ "startFor": "*" }""", true)]
    [InlineData("""{ "startFor": "S-1-5-21-1-2-3-1001" }""", true)]
    [InlineData("""{ "startFor": "s-1-5-21-1-2-3-1001" }""", true)]
    [InlineData("""{ "startFor": "S-1-5-21-1-2-3-1002" }""", false)]
    [InlineData("""{ "startFor": "S-1-5-21-1-2-3-10011" }""", false)]
    [InlineData("""{ "startFor": "" }""", false)]
    [InlineData("""{ "startFor": ["*"] }""", false)]
    [InlineData("""{ "startFor": null }""", true)]
    [InlineData("""{ "version": "1.15.0" }""", true)]      // from before there was a startup entry
    [InlineData("not json", true)]      // the tray starts, and says that it cannot read its settings
    public void Windows_starts_it_only_for_the_account_it_is_for(string json, bool starts) =>
        Assert.Equal(starts, TrayEntry.StartsFor(folder.Write("tray.json", json), "S-1-5-21-1-2-3-1001"));

    [Fact]
    public async Task Another_accounts_tray_ends_at_sign_in_without_a_window()
    {
        folder.Write(@"tray\tray.json", """{ "startFor": "S-1-5-21-1-2-3-1002" }""");
        // A message box would keep it from ending.
        Assert.Equal(0, await Task.Run(() => TrayEntry.Run(["--startup", "--root", folder.Path])).WaitAsync(TimeSpan.FromSeconds(20)));
        Assert.False(Directory.Exists(folder["user"]));
    }
}

public class VersionTests : IDisposable
{
    readonly TemporaryFolder folder = new();

    public VersionTests() => folder.Write(@"msi\Open-Setup.ps1", "x");

    public void Dispose() => folder.Dispose();

    [Theory]
    [InlineData("1.3.0", "v1.4.0", 1)]
    [InlineData("1.10.0", "1.9.0", -1)]
    [InlineData("1.3.0", "v1.3.0", 0)]
    [InlineData("1.3.0", "latest; rm", null)]
    [InlineData("99999999999.0.0", "1.0.0", null)]
    [InlineData(null, "1.0.0", null)]
    public void Compares_versions(string? current, string latest, int? want) => Assert.Equal(want, TrayVersion.Compare(current, latest));

    [Fact]
    public void The_release_page_is_built_from_the_version_only()
    {
        Assert.Equal("https://github.com/Berman510/wintelefluxana/releases/tag/v1.4.0", TrayVersion.ReleaseUrl("v1.4.0"));
        Assert.Throws<ArgumentException>(() => TrayVersion.ReleaseUrl("v1.4.0/../../evil"));
    }

    [Fact]
    public void A_newer_package_is_pending_with_the_script_that_opens_its_setup() =>
        Assert.Equal(new PendingSetup("1.15.0", folder.Path, folder[@"msi\Open-Setup.ps1"]), PendingSetup.Find("1.14.0", new PackageRecord(folder.Path + @"\", "1.15.0")));

    [Theory]
    [InlineData("1.14.0", "1.14.0")]
    [InlineData("1.14.0", "1.13.1")]
    [InlineData("1.14.0", "dev")]
    [InlineData("1.14.0", "")]
    [InlineData(null, "1.15.0")]
    [InlineData("dev", "1.15.0")]
    public void Not_pending_without_a_comparable_newer_version(string? installed, string package)
    {
        Assert.Null(PendingSetup.Find(installed, new PackageRecord(folder.Path, package)));
        Assert.Null(PendingSetup.Find(installed, null));
    }

    [Theory]
    [InlineData("")]
    [InlineData(@"\\server\share\wtfa")]
    [InlineData("C:")]
    [InlineData("C:\\a\"b")]
    [InlineData(@"C:\does\not\exist")]
    public void Offers_nothing_it_could_not_open(string where) => Assert.Null(PendingSetup.Find("1.14.0", new PackageRecord(where, "1.15.0")));

    [Theory]
    [InlineData("1.14.0", "v1.15.0", true, "Setup")]
    [InlineData("1.14.0", "v1.14.0", true, "Setup")]
    [InlineData("1.14.0", "v1.16.0", true, "Release")]
    [InlineData("1.14.0", "v1.15.0", false, "Release")]
    [InlineData("1.15.0", "v1.15.0", false, "Current")]
    [InlineData(null, "v1.15.0", true, "Unknown")]
    public void Sends_nobody_to_the_release_page_for_a_version_that_is_already_here(string? installed, string latest, bool pending, string want) =>
        Assert.Equal(want, TrayVersion.State(installed, latest, pending ? new PendingSetup("1.15.0", "", "") : null).ToString());

    [Fact]
    public void Reads_the_registry_keys_the_package_and_the_installer_use()
    {
        Assert.All([@"msi\Package.wxs", @"src\scripts\Wtf.Common.psm1", @"src\scripts\Tray.psm1"], f => Assert.Contains(PackageRecord.RegistryKey, Repository.Read(f)));
        Assert.All(WindowsPlatform.PawnIoKeys, k => Assert.Contains($@"'HKLM:\{k}'", Repository.Read(@"src\scripts\CollectorInstall.psm1")));
    }
}

public class MemoryTests
{
    [Fact]
    public void Remembers_the_check_and_the_benchmark_and_keeps_what_it_does_not_know()
    {
        using var d = new TemporaryFolder();
        var now = new DateTimeOffset(2026, 12, 10, 9, 0, 0, TimeSpan.Zero);
        var m = new TrayMemory(d[@"user\tray-state.json"]);
        Assert.Equal(("", true, new BenchmarkDefaults("Benchmark", "", 0, 10)), (m.Latest, m.CheckIsDue(now), m.Benchmark));
        d.Write(@"user\tray-state.json", """{ "later": { "a": 1 }, "benchDelay": "nonsense", "benchDuration": 90000 }""");
        Assert.Equal((7200, 10), (m.Benchmark.DurationSeconds, m.Benchmark.DelaySeconds));
        m.SaveCheck("v1.15.0", now);
        m.SaveBenchmark(BenchmarkRequest.Create("a & b", "notes are not kept", "x.exe", 60, 5));
        Assert.Equal(("v1.15.0", false, true), (m.Latest, m.CheckIsDue(now.AddHours(23)), m.CheckIsDue(now.AddHours(24))));
        Assert.Equal(new BenchmarkDefaults("a & b", "x", 60, 5), m.Benchmark);
        Assert.Contains("\"later\"", File.ReadAllText(d[@"user\tray-state.json"]));
        Assert.Single(Directory.GetFiles(d["user"]));
        d.Write(@"user\tray-state.json", "{ broken");
        m.SaveCheck("v1.16.0", now);
        Assert.Equal("v1.16.0", m.Latest);
    }

    [Fact]
    public void Reads_the_check_the_1_x_tray_saved()
    {
        using var d = new TemporaryFolder();
        var m = new TrayMemory(d.Write("s.json", """{ "lastCheckUtc": "2026-12-10T08:00:00.0000000Z", "latest": "v1.13.0" }"""));
        Assert.False(m.CheckIsDue(new DateTimeOffset(2026, 12, 10, 9, 0, 0, TimeSpan.Zero)));
        Assert.True(m.CheckIsDue(new DateTimeOffset(2026, 12, 11, 9, 0, 0, TimeSpan.Zero)));
    }
}
