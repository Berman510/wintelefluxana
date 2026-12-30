using System.Text.Json;
using Xunit;

namespace Wtf.Tray.Tests;

public class BenchmarkTests : IDisposable
{
    readonly TemporaryFolder folder = new();

    public void Dispose() => folder.Dispose();

    [Fact]
    public void The_elevated_script_reads_the_request_as_it_was_meant()
    {
        const string notes = "after driver 621.47 'quoted' \"double\" & | ; \u00e9\u4e16 \\ </x>";
        var r = BenchmarkRequest.Create("  Cyberpunk built-in, RT  ", notes, "Cyberpunk2077.exe", 70, 10);
        Assert.Equal(("Cyberpunk built-in, RT", "Cyberpunk2077"), (r.Name, r.Game));
        Assert.Matches("^[A-Za-z0-9+/]+={0,2}$", r.Encode());
        var got = Repository.TrayModule("ConvertFrom-TrayBenchmarkRequest -Encoded $env:WTF_TEST_0", r.Encode());
        Assert.Equal((r.Name, notes, "Cyberpunk2077", 70, 10), (JsonText.Text(got, "name"), JsonText.Text(got, "notes"), JsonText.Text(got, "game"),
            got.GetProperty("durationSeconds").GetInt32(), got.GetProperty("delaySeconds").GetInt32()));
    }

    [Theory]
    [InlineData("  ", "", "", 0, 0, "Give the benchmark a name")]
    [InlineData("a\nb", "", "", 0, 0, "one line")]
    [InlineData("a", "x\ty", "", 0, 0, "one line")]
    [InlineData("a", "", @"C:\Games\x.exe", 0, 0, "not a process name")]
    [InlineData("a", "", "x\"; calc", 0, 0, "not a process name")]
    [InlineData("a", "", "", 3, 0, "5 to 7200")]
    [InlineData("a", "", "", 7201, 0, "5 to 7200")]
    [InlineData("a", "", "", 0, 601, "1 to 600")]
    public void Refuses(string name, string notes, string game, int duration, int delay, string why) =>
        Assert.Contains(why, Assert.Throws<InvalidRequestException>(() => BenchmarkRequest.Create(name, notes, game, duration, delay)).Message);

    [Fact]
    public void Refuses_what_is_too_long_for_the_script()
    {
        Assert.Contains("100", Assert.Throws<InvalidRequestException>(() => BenchmarkRequest.Create(new string('x', 101), "", "", 0, 0)).Message);
        Assert.Contains("500", Assert.Throws<InvalidRequestException>(() => BenchmarkRequest.Create("a", new string('x', 501), "", 0, 0)).Message);
        Assert.InRange(BenchmarkRequest.Create(new string('\u4e16', 100), new string('\u4e16', 500), "", 0, 0).Encode().Length, 1, 4096);
    }

    void Session(string root, string id, string status, string start, object? results = null) => folder.Write($@"{root}\{id}\session.json",
        JsonSerializer.Serialize(new { id, name = $"run {id}", status, start, end = (string?)null, game = "Game", results }));

    const string Two = """[{"app":"Test","frames":9000,"seconds":100.5,"fps":89.6},{"app":"Tom's Launcher & co","frames":100,"seconds":10,"fps":10}]""";

    static BenchmarkChoice? Choice(string candidates, string id = "20261209-100000-a", string used = "Test") =>
        BenchmarkChoice.Read(JsonDocument.Parse($$$"""{"id":"{{{id}}}","name":"Run","results":{"app":"{{{used}}}"},"candidates":{{{candidates}}}}""").RootElement);

    [Fact]
    public void Offers_the_recorded_programs_and_the_elevated_script_reads_the_choice()
    {
        var c = Choice(Two, used: "test")!;
        Assert.Equal(("Test", new RecordedProgram("Test", 9000, 100.5, 89.6)), (c.Used, c.Programs[0]));
        var got = Repository.TrayModule("ConvertFrom-TrayBenchmarkChoice -Encoded $env:WTF_TEST_0", c.Encode("Tom's Launcher & co"));
        Assert.Equal(("20261209-100000-a", "Tom's Launcher & co"), (JsonText.Text(got, "session"), JsonText.Text(got, "app")));
        Assert.Throws<InvalidRequestException>(() => c.Encode("other"));
    }

    [Fact]
    public void Offers_nothing_that_the_script_would_refuse()
    {
        Assert.Null(Choice(Two, id: "../../Windows"));
        Assert.Null(Choice(Two, used: "NotRecorded"));
        Assert.Null(Choice("null"));
        Assert.Null(Choice("""{"app":"Test"}"""));
        Assert.Null(Choice("""[{"app":"Test","frames":9000,"seconds":100,"fps":90}]"""));
        Assert.Null(Choice("""[{"app":"Test","frames":9000,"seconds":100,"fps":90},{"app":"C:\\x","frames":1,"seconds":1,"fps":1},{"app":"a\nb","frames":1,"seconds":1,"fps":1},{"app":"x","frames":"1","seconds":1,"fps":1}, 5]"""));
        var many = string.Join(',', Enumerable.Range(0, 50).Select(i => $$"""{"app":"{{(i == 0 ? "Test" : $"P{i}")}}","frames":1,"seconds":1,"fps":1}"""));
        Assert.Equal(8, Choice($"[{many}]")!.Programs.Count);
    }

    [Fact]
    public void Names_the_measured_program()
    {
        Session("b", "20261209-100000-a", "completed", "2026-12-09T10:00:00Z", new { fps_avg = 90, app = "3DMarkTimeSpy" });
        Assert.Equal("completed: run 20261209-100000-a - 90 fps average (exact, 3DMarkTimeSpy)", BenchmarkState.Read([folder["b"]], Morning).LastSummary);
    }

    static readonly DateTimeOffset Morning = new(2026, 12, 9, 8, 0, 0, TimeSpan.Zero);

    [Fact]
    public void Finds_nothing_without_sessions() => Assert.Equal(BenchmarkState.None, BenchmarkState.Read([folder["none"]], Morning));

    [Fact]
    public void Reports_the_running_session_and_the_newest_finished_one()
    {
        Session("b", "20261208-100000-0", "aborted", "2026-12-08T10:00:00Z");
        Session("b", "20261209-100000-a", "completed", "2026-12-09T10:00:00Z", new { sampled_fps_avg = 141.6, sampled_fps_1pct_low = 97.2, gpu_temp_max_c = 68.4, session_duration_s = 300 });
        Session("b", "20261209-120000-b", "running", "2026-12-09T12:00:00Z");
        var s = BenchmarkState.Read([folder["b"]], Morning);
        Assert.Equal(new RunningBenchmark("20261209-120000-b", "run 20261209-120000-b", Morning.AddHours(4)), s.Running);
        Assert.Equal((false, true, "completed: run 20261209-100000-a - 142 fps average, 1% low 97 (sampled), GPU 68 C max, 5 min"), (s.Interrupted, s.Active, s.LastSummary));
    }

    [Fact]
    public void A_restart_after_its_start_cut_it_short()
    {
        Session("b", "20261209-120000-b", "running", "2026-12-09T12:00:00Z");
        var s = BenchmarkState.Read([folder["b"]], Morning.AddHours(4.5));
        Assert.Equal(("run 20261209-120000-b", true, false), (s.Running!.Name, s.Interrupted, s.Active));
    }

    [Fact]
    public void Reads_the_profile_and_the_accounts_store_together()
    {
        Session("profile", "20261209-100000-a", "completed", "2026-12-09T10:00:00Z", new { fps_avg = 200, fps_1pct_low = 150 });
        Session("store", "20261209-120000-b", "running", "2026-12-09T12:00:00Z");
        var s = BenchmarkState.Read([folder["profile"], folder["store"], folder["none"]], Morning);
        Assert.Equal("20261209-120000-b", s.Running!.Id);
        Assert.Contains("20261209-100000-a", s.LastSummary);
    }

    [Fact]
    public void A_session_of_the_store_is_not_changed_by_one_of_the_same_id_in_the_profile()
    {
        Session("store", "20261209-100000-a", "completed", "2026-12-09T10:00:00Z", new { fps_avg = 90 });
        Session("profile", "20261209-100000-a", "running", "2026-12-09T10:00:00Z");
        var s = BenchmarkState.Read([folder["store"], folder["profile"]], Morning);
        Assert.Null(s.Running);
        Assert.Contains("90 fps", s.LastSummary);
        // Without a readable record in the store, the other place counts.
        folder.Write(@"store\20261209-100000-a\session.json", "{");
        Assert.NotNull(BenchmarkState.Read([folder["store"], folder["profile"]], Morning).Running);
    }

    [Fact]
    public void A_place_that_cannot_be_listed_does_not_hide_the_other()
    {
        Session("profile", "20261209-120000-b", "running", "2026-12-09T12:00:00Z");
        // A junction to a folder that is gone: it exists, and listing it fails.
        using (var p = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("cmd.exe", $"/c mklink /J \"{folder["store"]}\" \"{folder["gone"]}\"") { CreateNoWindow = true, RedirectStandardOutput = true })!)
        {
            p.WaitForExit();
        }

        Assert.True(Directory.Exists(folder["store"]));
        Assert.ThrowsAny<IOException>(() => Directory.GetDirectories(folder["store"]));
        Assert.Equal("20261209-120000-b", BenchmarkState.Read([folder["store"], folder["profile"]], Morning).Running!.Id);
        Directory.Delete(folder["store"]);
    }

    [Fact]
    public void Skips_unreadable_and_oversized_records()
    {
        Session("b", "20261209-100000-a", "completed", "2026-12-09T10:00:00Z", new { fps_avg = 200, fps_1pct_low = 150 });
        folder.Write(@"b\20261209-130000-bad\session.json", "{ not json");
        folder.Write(@"b\20261209-140000-big\session.json", $$"""{"id":"x","status":"running","start":"2026-12-09T14:00:00Z","pad":"{{new string('x', 2_200_000)}}"}""");
        var s = BenchmarkState.Read([folder["b"]], Morning);
        Assert.Null(s.Running);
        Assert.Equal("completed: run 20261209-100000-a - 200 fps average, 1% low 150 (exact)", s.LastSummary);
    }

    [Fact]
    public void Looks_in_the_accounts_store_for_a_persons_account_only()
    {
        Assert.Equal(@"C:\D\users\S-1-5-21-1-2-3-1001", BenchmarkPlaces.Of(@"C:\U", @"C:\D", "S-1-5-21-1-2-3-1001").Store);
        Assert.Equal(@"C:\D\users\S-1-12-1-1-2-3-4", BenchmarkPlaces.Of(@"C:\U", @"C:\D", "S-1-12-1-1-2-3-4").Store);
        Assert.Equal([@"C:\D\users\S-1-12-1-1-2-3-4\benchmarks", @"C:\U\benchmarks"], BenchmarkPlaces.Of(@"C:\U", @"C:\D", "S-1-12-1-1-2-3-4").Sessions);
        Assert.All(["S-1-5-18", "", @"S-1-5-21-1-2\..\x"], sid => Assert.Null(BenchmarkPlaces.Of(@"C:\U", @"C:\D", sid).Store));
        Assert.Equal([@"C:\U\benchmarks"], BenchmarkPlaces.Of(@"C:\U", null, "S-1-5-21-1-2-3-1001").Sessions);
    }

    [Fact]
    public void Takes_the_newest_outcome_since_the_action_started()
    {
        var a = folder.Write("a.json", """{"ok":false,"message":"old","at":"2026-12-09T07:00:00Z"}""");
        var b = folder.Write("b.json", """{"ok":true,"message":"done","at":"2026-12-09T08:00:30Z"}""");
        Assert.Equal(new BenchmarkOutcome(true, "done", Morning.AddSeconds(30)), BenchmarkOutcome.Read([a, b, folder["none.json"]], Morning));
        Assert.Null(BenchmarkOutcome.Read([a, folder.Write("c.json", "{")], Morning));
    }

    static readonly RunningProgram[] Running =
    [
        new("SWZeroCompany", "STAR WARS Zero Company\u2122  "), new("SWZeroCompany", ""), new("firefox", "News"), new("chrome", "News"), new("svc", ""),
    ];

    [Theory]
    [InlineData("SWZeroCompany", "SWZeroCompany")]
    [InlineData("swzerocompany.exe", "SWZeroCompany")]
    [InlineData("Star Wars - Zero Company", "SWZeroCompany")]
    [InlineData("News", null)]
    [InlineData("Zero Company", null)]
    [InlineData("- -", null)]
    [InlineData("Cyberpunk2077", null)]
    public void Finds_the_program_a_game_means(string game, string? want) => Assert.Equal(want, GameNames.Resolve(game, Running));

    [Fact]
    public void Offers_programs_with_a_window_and_not_Windows_own() =>
        Assert.Equal(["chrome", "Game"], RunningProgram.WithWindows([.. new[] { "Game", "game", "explorer", "chrome", "wintelefluxana" }.Select(n => new RunningProgram(n, "") { HasWindow = true }), new("svc", "")]));
}
