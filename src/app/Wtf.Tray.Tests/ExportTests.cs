using System.Diagnostics.Eventing.Reader;
using System.Globalization;
using System.Security.Cryptography;
using System.Text.Json;
using Xunit;

namespace Wtf.Tray.Tests;

public class ExportTests : IDisposable
{
    readonly TemporaryFolder folder = new();

    public void Dispose() => folder.Dispose();

    /// <summary>Thursday 2026-12-10 09:15 local time.</summary>
    static readonly DateTime Now = new(2026, 12, 10, 9, 15, 0, DateTimeKind.Local);

    [Theory]
    [InlineData("now", "2026-12-10 09:15:00")]
    [InlineData("30 minutes ago", "2026-12-10 08:45:00")]
    [InlineData("10 min ago", "2026-12-10 09:05:00")]
    [InlineData("90s ago", "2026-12-10 09:13:30")]
    [InlineData("2 hours ago", "2026-12-10 07:15:00")]
    [InlineData("an hour ago", "2026-12-10 08:15:00")]
    [InlineData("half an hour ago", "2026-12-10 08:45:00")]
    [InlineData("3 days ago", "2026-12-07 09:15:00")]
    [InlineData("a week ago", "2026-12-03 09:15:00")]
    [InlineData("today", "2026-12-10 00:00:00")]
    [InlineData("yesterday", "2026-12-09 00:00:00")]
    [InlineData("monday", "2026-12-07 00:00:00")]
    [InlineData("thursday", "2026-12-10 00:00:00")]
    [InlineData("last thursday", "2026-12-03 00:00:00")]
    [InlineData("last monday at 10pm", "2026-12-07 22:00:00")]
    [InlineData("Last Monday 22:30", "2026-12-07 22:30:00")]
    [InlineData("yesterday at 10pm", "2026-12-09 22:00:00")]
    [InlineData("10pm yesterday", "2026-12-09 22:00:00")]
    [InlineData("Yesterday 11:45 PM", "2026-12-09 23:45:00")]
    [InlineData("tuesday 14:30", "2026-12-08 14:30:00")]
    [InlineData("10pm", "2026-12-09 22:00:00")]
    [InlineData("8am", "2026-12-10 08:00:00")]
    [InlineData("9:30", "2026-12-09 09:30:00")]
    [InlineData("at 7:05:30 p.m.", "2026-12-09 19:05:30")]
    [InlineData("12 am", "2026-12-10 00:00:00")]
    [InlineData("noon", "2026-12-09 12:00:00")]
    [InlineData("midnight", "2026-12-10 00:00:00")]
    [InlineData("today at noon", "2026-12-10 12:00:00")]
    [InlineData("2026-12-08 21:14", "2026-12-08 21:14:00")]
    [InlineData("2026-12-08T21:14:05", "2026-12-08 21:14:05")]
    public void Understands(string text, string want) => Assert.Equal(want, TypedTime.Parse(text, Now).ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture));

    [Theory]
    [InlineData("")]
    [InlineData("blah")]
    [InlineData("25:00")]
    [InlineData("13pm")]
    [InlineData("10")]
    [InlineData("monday 10:61")]
    [InlineData("last")]
    [InlineData("5 parsecs ago")]
    [InlineData("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx")]
    public void Does_not_guess(string text) => Assert.Throws<InvalidRequestException>(() => TypedTime.Parse(text, Now));

    [Fact]
    public void The_elevated_script_reads_the_request_as_it_was_meant()
    {
        var now = DateTimeOffset.UtcNow;
        var r = ExportRequest.Create(now.AddMinutes(-30).LocalDateTime, now.UtcDateTime, ExportRequest.Last30Minutes, full: false, now);
        var full = ExportRequest.Create(now.AddMinutes(-5).UtcDateTime, now.UtcDateTime, ExportRequest.Crash, full: true, now);
        Assert.NotEqual(r.Id, full.Id);
        var got = Repository.TrayModule("@(ConvertFrom-TrayExportRequest -Encoded $env:WTF_TEST_0; ConvertFrom-TrayExportRequest -Encoded $env:WTF_TEST_1)", r.Encode(), full.Encode());
        static string Iso(DateTimeOffset t) => t.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture);
        Assert.Equal((Iso(now.AddMinutes(-30)), Iso(now), "last-30-min", "shareable", r.Id), (JsonText.Text(got[0], "start"), JsonText.Text(got[0], "end"),
            JsonText.Text(got[0], "label"), JsonText.Text(got[0], "privacy"), JsonText.Text(got[0], "id")));
        Assert.Equal(("crash", "full"), (JsonText.Text(got[1], "label"), JsonText.Text(got[1], "privacy")));
    }

    [Theory]
    [InlineData(0, -5, "after its start")]
    [InlineData(0, 60, "in the future")]
    [InlineData(-25 * 60, 0, "at most 24 hours")]
    [InlineData(-401 * 24 * 60, (-401 * 24 * 60) + 5, "400 days")]
    public void Refuses(int from, int to, string why) =>
        Assert.Contains(why, Assert.Throws<InvalidRequestException>(() => ExportRequest.Create(Now.AddMinutes(from), Now.AddMinutes(to), "custom", false, Now)).Message);

    [Fact]
    public void Shows_the_resolution_the_scripts_export_with()
    {
        int[] minutes = [5, 15, 16, 60, 61, 360, 361, 1440];
        var scripts = Repository.TrayModule($"@(foreach ($m in {string.Join(',', minutes)}) {{ Get-TrayExportResolution -Span ([TimeSpan]::FromMinutes($m)) }})").EnumerateArray().Select(e => e.GetString());
        Assert.Equal(scripts, minutes.Select(m => ExportRequest.Resolution(TimeSpan.FromMinutes(m))));
    }

    [Fact]
    public void Says_how_long_the_window_is()
    {
        Assert.Equal("30 min 00 s, HWiNFO readings per 10 seconds", ExportRequest.DescribeWindow(Now.AddMinutes(-30), Now));
        Assert.Equal("25 h 00 min: longer than 24 hours, the most one export holds", ExportRequest.DescribeWindow(Now.AddHours(-25), Now));
        Assert.Equal("The end must be after the start.", ExportRequest.DescribeWindow(Now, Now));
        Assert.Equal("", ExportRequest.DescribeWindow(null, Now));
    }

    ExportOutcome Finished(string name = "wintelefluxana-diagnostics.zip", string content = "zip")
    {
        var file = folder.Write($@"data\diagnostics\exports\{name}", content);
        return new ExportOutcome(true, "Exported", file, Convert.ToHexStringLower(SHA256.HashData(File.ReadAllBytes(file))));
    }

    [Fact]
    public void Reads_the_outcome_of_its_own_export_only()
    {
        const string id = "0123456789abcdef0123456789abcdef";
        folder.Write($@"diagnostics\tray\{id}.json", JsonSerializer.Serialize(new { ok = true, message = "Exported", path = @"C:\x.zip", sha256 = "ab" }));
        Assert.Equal(new ExportOutcome(true, "Exported", @"C:\x.zip", "ab"), ExportOutcome.Read(folder.Path, id));
        Assert.Null(ExportOutcome.Read(folder.Path, new string('0', 32)));
        Assert.Null(ExportOutcome.Read(folder.Path, @"..\tray\" + id));
    }

    [Fact]
    public void Copies_the_checked_export_and_never_replaces_one()
    {
        var o = Finished();
        Assert.Equal(folder[@"mine\wintelefluxana-diagnostics.zip"], o.CopyTo(folder["mine"], folder["data"]));
        Assert.Equal(folder[@"mine\wintelefluxana-diagnostics-2.zip"], o.CopyTo(folder["mine"], folder["data"]));
        Assert.Equal("zip", File.ReadAllText(folder[@"mine\wintelefluxana-diagnostics-2.zip"]));
    }

    [Fact]
    public void Keeps_nothing_of_a_copy_it_cannot_trust()
    {
        var o = Finished();
        Assert.Throws<InvalidDataException>(() => (o with { Sha256 = new string('0', 64) }).CopyTo(folder["mine"], folder["data"]));
        Assert.Throws<InvalidDataException>(() => (o with { Path = folder.Write("elsewhere.zip", "zip") }).CopyTo(folder["mine"], folder["data"]));
        Assert.Throws<InvalidDataException>(() => (o with { Path = folder[@"data\diagnostics\exports\..\..\..\elsewhere.zip"] }).CopyTo(folder["mine"], folder["data"]));
        Assert.Throws<InvalidDataException>(() => Finished("x.exe").CopyTo(folder["mine"], folder["data"]));
        Assert.Contains("free space", Assert.Throws<IOException>(() => o.CopyTo(folder["mine"], folder["data"], _ => 100L << 20)).Message);
        Assert.Empty(Directory.GetFiles(folder["mine"]));
    }

    [Fact]
    public void Lists_crashes_newest_first_named_by_what_they_are_without_paths()
    {
        var t = new DateTime(2026, 12, 10, 8, 0, 0);
        var r = CrashEvent.Newest([
            new("nvlddmkm", 153, 2, t.AddMinutes(-30), ""),
            new("Microsoft-Windows-WHEA-Logger", 17, 3, t.AddMinutes(-20), ""),
            new("Microsoft-Windows-Kernel-Power", 41, 1, t.AddMinutes(-10), ""),
            new("Application Error", 1000, 2, t, "Game.exe"),
            new("Application Error", 1000, 2, t.AddMinutes(-5), "C:\\Users\\someone\\evil\"name.exe"),
        ], 4);
        Assert.Equal(
        [
            new(t, "Application crashed", "Game.exe"),
            new(t.AddMinutes(-5), "Application crashed", "Application Error 1000"),
            new(t.AddMinutes(-10), "Restarted without shutting down", "Microsoft-Windows-Kernel-Power 41"),
            new(t.AddMinutes(-20), "Corrected hardware error (WHEA)", "Microsoft-Windows-WHEA-Logger 17"),
        ], r);
    }

    [Theory]
    [InlineData("Display", 4101, 3, "GPU driver timeout or reset")]
    [InlineData("nvlddmkm", 0, 2, "GPU driver error")]
    [InlineData("Microsoft-Windows-WHEA-Logger", 18, 2, "Hardware error (WHEA)")]
    [InlineData("EventLog", 6008, 2, "Unexpected shutdown")]
    [InlineData("Application Hang", 1002, 2, "Application stopped responding")]
    public void Names_the_other_events(string provider, int id, int level, string want) => Assert.Equal(want, CrashEvent.From(new(provider, id, level, Now, "")).What);

    [Fact]
    public void The_event_queries_are_understood_by_Windows()
    {
        foreach (var (log, query) in CrashEvent.Queries)
        {
            using var reader = new EventLogReader(new EventLogQuery(log, PathType.LogName, query));      // throws for a query Windows refuses
            using var e = reader.ReadEvent();
        }

        Assert.All(CrashEvent.ReadNewest(), e => Assert.InRange(e.Time, DateTime.Now.AddHours(-CrashEvent.Hours - 1), DateTime.Now.AddMinutes(5)));
    }
}
