using System.Text.Json;
using Xunit;

namespace Wtf.Tray.Tests;

/// <summary>The tray's behaviour, with stand-ins for the window and the PC.</summary>
public sealed class ControllerTests : IDisposable
{
    readonly TemporaryFolder folder = new();
    readonly Ui ui = new();
    readonly Pc pc = new();
    readonly TrayPaths paths;
    readonly TrayController tray;

    public ControllerTests()
    {
        paths = TrayPaths.Under(folder.Path);
        foreach (var script in new[] { "Set-Collection.ps1", "Invoke-TrayBenchmark.ps1", "Invoke-TrayExport.ps1" })
        {
            folder.Write($@"tray\{script}", "x");
        }

        folder.Write(@"setup\install.ps1", "x");
        folder.Write(@"setup\rescan-hardware.ps1", "x");
        folder.Write(@"app\wintelefluxana.exe", "x");
        folder.Write(@"package\msi\Open-Setup.ps1", "x");
        WriteSettings("1.14.0");
        WriteStatus();
        tray = new TrayController(paths, ui, pc);
    }

    public void Dispose()
    {
        tray.Dispose();
        folder.Dispose();
    }

    void WriteSettings(string version, params string[] missing)
    {
        folder.Write(@"tray\tray.json", JsonSerializer.Serialize(new
        {
            version, dashboardUrl = "http://127.0.0.1:3000/d/x", statusFile = folder[@"data\status\collector.json"], setupDir = folder["setup"],
            sensorSource = "hwinfo", missingReadings = missing, intervalSeconds = 10,
        }));
        // Written again within the clock's resolution would look unchanged.
        File.SetLastWriteTimeUtc(paths.SettingsFile, DateTime.UtcNow.AddSeconds(writes++));
    }

    int writes;

    void WriteStatus(string state = "ok")
    {
        var t = pc.Now.ToUnixTimeSeconds() - 1;
        folder.Write(@"data\status\collector.json", Records.Lines([.. Records.Interval2(t - 20, state), .. Records.Interval2(t - 10, state), .. Records.Interval2(t, state)]));
    }

    /// <summary>A while later, with the collector still writing its status.</summary>
    async Task Later(int ticks = 1, string state = "ok")
    {
        for (var i = 0; i < ticks; i++)
        {
            pc.Now += TrayController.Period;
            WriteStatus(state);
            await tray.TickAsync();
        }
    }

    void Session(string status, DateTimeOffset start) => folder.Write(@"user\benchmarks\1\session.json",
        JsonSerializer.Serialize(new { id = "1", name = "Run", status, start = start.UtcDateTime.ToString("o") }));

    [Fact]
    public async Task Shows_health_and_says_once_when_it_gets_worse()
    {
        await tray.StartAsync();
        Assert.Equal((HealthState.Healthy, "HWiNFO: healthy - 420 readings in the last interval"), (ui.View.Icon, ui.View.Sensors.Text));
        await Later(state: "failed");
        await Later(state: "failed");
        Assert.Equal(HealthState.Degraded, ui.View.Icon);
        Assert.StartsWith("Collection needs attention: no new readings: HWiNFO closed", Assert.Single(ui.Balloons));
    }

    [Fact]
    public async Task Says_that_the_status_cannot_be_read_whatever_the_reason_and_shows_nothing_old_as_current()
    {
        await tray.StartAsync();
        pc.Fails = new InvalidOperationException("odd");
        await Later();
        Assert.Equal(("Status could not be read: odd", "HWiNFO: unknown", "InfluxDB: unknown"), (ui.View.Collector.Text, ui.View.Sensors.Text, ui.View.InfluxDb.Text));
        Assert.Equal((HealthState.Unknown, "wintelefluxana: status could not be read"), (ui.View.Icon, ui.View.Tooltip));
        pc.Fails = null;
        await Later();
        Assert.Equal((HealthState.Healthy, "Collector: healthy - running"), (ui.View.Icon, ui.View.Collector.Text));
    }

    [Fact]
    public async Task Shows_health_when_the_package_cannot_be_looked_up()
    {
        pc.PackageFails = new System.Security.SecurityException("no access");
        await tray.StartAsync();
        Assert.Equal((HealthState.Healthy, false), (ui.View.Icon, ui.View.Finish.Visible));
        await Later(8);
        Assert.Equal(1, pc.UpdateChecks);
    }

    [Fact]
    public async Task Is_quiet_during_a_game()
    {
        await tray.StartAsync();
        pc.IsQuiet = true;
        pc.Package = new PackageRecord(folder["package"], "1.15.0");
        await Later(20, "failed");
        Assert.Equal(HealthState.Degraded, ui.View.Icon);
        Assert.Empty(ui.Balloons);
        Assert.Equal(0, pc.UpdateChecks);
    }

    [Fact]
    public async Task Shows_unreadable_settings_and_recovers_when_the_installer_wrote_them()
    {
        File.Delete(paths.SettingsFile);
        await tray.StartAsync();
        Assert.StartsWith("Settings unreadable: ", ui.View.Collector.Text);
        Assert.Equal(HealthState.Unknown, ui.View.Icon);
        WriteSettings("1.14.0");
        await Later();
        Assert.Equal(HealthState.Healthy, ui.View.Icon);
    }

    [Fact]
    public async Task Reads_the_settings_again_after_a_hardware_scan()
    {
        WriteSettings("1.14.0", "drive temperatures");
        await tray.StartAsync();
        Assert.Equal(new TrayItem("Not measured: drive temperatures - HWiNFO did not list them..."), ui.View.Gap);
        tray.ShowGap();
        Assert.Contains("drive temperatures", Assert.Single(ui.Messages));
        WriteSettings("1.14.0");
        await Later();
        Assert.False(ui.View.Gap.Visible);
    }

    [Fact]
    public async Task Offers_to_finish_an_update_says_it_once_and_takes_back_update_available()
    {
        pc.Latest = "v1.15.0";
        await tray.StartAsync();
        await tray.UpdateItemAsync();
        Assert.Equal("Update available: 1.15.0...", ui.View.Update.Text);
        ui.CloseUpdate(tray);
        ui.Balloons.Clear();

        pc.IsQuiet = true;
        pc.Package = new PackageRecord(folder["package"], "1.15.0");
        await Later();      // during a game: the menu only
        Assert.Equal((new TrayItem("Finish the update to 1.15.0..."), "Check for updates"), (ui.View.Finish, ui.View.Update.Text));
        Assert.Empty(ui.Balloons);

        pc.IsQuiet = false;
        await Later(2);
        Assert.StartsWith("Version 1.15.0 is on this PC, but not set up yet: collection still runs version 1.14.0.", Assert.Single(ui.Balloons));
        await tray.UpdateItemAsync();
        Assert.Equal(("Version 1.15.0 is not set up yet", "Finish the update"), (ui.Window!.Heading, ui.Window.Action));
        Assert.Contains("collection still runs version 1.14.0", ui.Window.Text);
        Assert.Empty(ui.Messages);

        await tray.UpdateActionAsync();
        Assert.Null(ui.Window);
        var c = Assert.Single(pc.Started);
        Assert.Equal((false, true, $"-NoProfile -ExecutionPolicy Bypass -File \"{folder[@"package\msi\Open-Setup.ps1"]}\""), (c.AsAdministrator, c.Hidden, c.Arguments));
        // A package with the app has a setup window.
        var window = folder.Write(@"package\app\wintelefluxana.exe", "x");
        await tray.FinishUpdateAsync();
        Assert.Equal(new LaunchCommand(window, $"setup --setup-dir \"{folder["package"]}\" --start upgrade") { AsAdministrator = true, WorkingFolder = Environment.SystemDirectory }, pc.Started[1]);

        WriteSettings("1.15.0");
        await Later();
        Assert.False(ui.View.Finish.Visible);
        Assert.Single(ui.Balloons);
    }

    [Fact]
    public async Task Asks_GitHub_again_before_it_announces_a_remembered_update()
    {
        new TrayMemory(paths.StateFile).SaveCheck("v1.15.0", pc.Now.AddMinutes(-30));
        pc.Latest = "v1.15.1";
        await tray.StartAsync();
        Assert.Equal("Update available: 1.15.0...", ui.View.Update.Text);
        Assert.Empty(ui.Balloons);
        await Later(7);
        Assert.Equal(0, pc.UpdateChecks);      // two minutes after the start, not at once
        await Later();
        Assert.Equal((1, "Update available: 1.15.1..."), (pc.UpdateChecks, ui.View.Update.Text));
        Assert.Equal("Version 1.15.1 is available. To install it, click here or choose 'Update available: 1.15.1...' in this menu.", Assert.Single(ui.Balloons));
        await Later(120);
        Assert.Equal(1, pc.UpdateChecks);
        await tray.UpdateItemAsync();
        Assert.Empty(pc.Links);
        await tray.OpenReleasePageAsync();
        Assert.Equal("https://github.com/Berman510/wintelefluxana/releases/tag/v1.15.1", Assert.Single(pc.Links));
    }

    [Fact]
    public async Task Checks_once_a_day_and_says_only_when_asked_that_it_failed()
    {
        pc.Latest = null;
        await tray.StartAsync();
        await Later(8);
        Assert.Equal(1, pc.UpdateChecks);
        Assert.Null(ui.Window);
        await tray.UpdateItemAsync();
        Assert.Equal(("Could not check for updates", "GitHub could not be asked: no network", "Try again"), (ui.Window!.Heading, ui.Window.Problem, ui.Window.Action));
        pc.Latest = "<html>";
        await tray.UpdateActionAsync();
        Assert.Equal("GitHub could not be asked: unexpected answer", ui.Window!.Problem);
        pc.Latest = "v1.14.0";
        await tray.UpdateActionAsync();
        Assert.Equal(("You have the latest release", "Version 1.14.0 is installed, and there is no newer one.", null, null, "Close"),
            (ui.Window!.Heading, ui.Window.Text, ui.Window.Action, ui.Window.Problem, ui.Window.Close));
        Assert.Empty(ui.Messages);
    }

    [Fact]
    public async Task Answers_when_asked_during_a_check_of_its_own()
    {
        await tray.StartAsync();
        await Later(7);
        pc.Answer = new TaskCompletionSource<string>();
        var own = Later();
        Assert.Equal(1, pc.UpdateChecks);
        await tray.UpdateItemAsync();
        Assert.Equal(("Checking for updates", true), (ui.Window!.Heading, ui.Window.Busy));
        pc.Answer.SetResult("v1.14.0");
        await own;
        Assert.Equal((1, "You have the latest release"), (pc.UpdateChecks, ui.Window.Heading));
        ui.CloseUpdate(tray);
        pc.Answer = null;
        pc.Now += TimeSpan.FromDays(1);
        await Later(40);
        Assert.Equal(2, pc.UpdateChecks);
        Assert.Null(ui.Window);      // its own checks stay silent
    }

    /// <summary>The update window with 1.15.0 to get.</summary>
    async Task OfferAsync()
    {
        pc.Latest = "v1.15.0";
        await tray.StartAsync();
        await tray.UpdateItemAsync();
    }

    [Fact]
    public async Task The_update_window_offers_a_newer_release_and_starts_the_update_as_administrator()
    {
        await OfferAsync();
        Assert.Equal(("Version 1.15.0 is available", "1.15.0", "Update", "Cancel", 1), (ui.Window!.Heading, ui.Window.ReleaseVersion, ui.Window.Action, ui.Window.Close, ui.ToFront));
        Assert.Contains("Installed version: 1.14.0\nNew version: 1.15.0", ui.Window.Text);
        Assert.Empty(ui.Balloons);      // the window says it

        await tray.UpdateActionAsync();
        Assert.Equal(new LaunchCommand(folder[@"app\wintelefluxana.exe"], "update --version 1.15.0") { AsAdministrator = true, WorkingFolder = Environment.SystemDirectory }, Assert.Single(pc.Started));
        Assert.Null(ui.Window);
        Assert.Equal((new TrayItem("Updating to 1.15.0...", Enabled: false), true), (ui.View.Update, tray.Waiting));
        await tray.UpdateItemAsync();      // a balloon that was clicked now
        Assert.Null(ui.Window);

        // The package is in place, and its setup runs: no reason to say that it is not set up.
        pc.Package = new PackageRecord(folder["package"], "1.15.0");
        await Later();
        Assert.Equal(new TrayItem("Finish the update to 1.15.0...", Enabled: false), ui.View.Finish);
        pc.Programs[0].Exit(0);
        await tray.CheckActionsAsync();
        Assert.Equal((new TrayItem("Check for updates"), new TrayItem("Finish the update to 1.15.0..."), false), (ui.View.Update, ui.View.Finish, tray.Waiting));
        Assert.True(pc.Programs[0].Disposed);
        await Later();
        Assert.Empty(ui.Balloons);
        Assert.Empty(ui.Messages);
    }

    [Fact]
    public async Task No_to_the_administrator_prompt_returns_to_the_window_without_an_error()
    {
        await OfferAsync();
        var offered = ui.Window;
        pc.Cancel = true;
        await tray.UpdateActionAsync();
        Assert.Equal((offered, "Update available: 1.15.0...", false), (ui.Window, ui.View.Update.Text, tray.Waiting));
        Assert.Empty(ui.Messages);
        pc.Cancel = false;
        await tray.UpdateActionAsync();
        Assert.Single(pc.Started);
    }

    [Fact]
    public async Task A_second_click_during_the_administrator_prompt_does_nothing()
    {
        await OfferAsync();
        pc.Hold = new TaskCompletionSource();
        var first = tray.UpdateActionAsync();
        Assert.Equal((false, true), (ui.Window!.ActionEnabled, ui.Window.Busy));
        await tray.UpdateActionAsync();
        await tray.UpdateItemAsync();
        Assert.Equal((false, 2), (ui.Window!.ActionEnabled, ui.ToFront));
        pc.Hold.SetResult();
        await first;
        Assert.Single(pc.Started);
        Assert.Equal(1, pc.UpdateChecks);
    }

    [Fact]
    public async Task An_update_that_cannot_be_started_is_said_in_the_window_and_the_link_stays()
    {
        await OfferAsync();
        pc.Untrusted = folder["app"];
        await tray.UpdateActionAsync();
        Assert.Empty(pc.Started);
        Assert.Contains($"{pc.Untrusted} can be changed by someone", ui.Window!.Problem);
        Assert.Equal(("1.15.0", "Update", true), (ui.Window.ReleaseVersion, ui.Window.Action, ui.Window.ActionEnabled));
        pc.Untrusted = null;
        pc.StartFails = _ => new System.ComponentModel.Win32Exception(1260, "blocked");
        await tray.UpdateActionAsync();
        Assert.Equal("The update could not be started: blocked", ui.Window!.Problem);
        Assert.Empty(ui.Messages);
    }

    [Fact]
    public async Task A_version_no_package_can_have_is_not_passed_on()
    {
        pc.Latest = "v300.0.0";
        await tray.StartAsync();
        await tray.UpdateItemAsync();
        await tray.UpdateActionAsync();
        Assert.Empty(pc.Started);
        Assert.StartsWith("This version cannot be installed from here", ui.Window!.Problem);
    }

    [Fact]
    public async Task Only_a_balloon_about_an_update_opens_the_window()
    {
        await tray.StartAsync();
        await tray.BalloonClickedAsync();
        await Later(state: "failed");
        Assert.Single(ui.Balloons);
        await tray.BalloonClickedAsync();
        Assert.Null(ui.Window);
        pc.Latest = "v1.15.0";
        await Later(8);
        Assert.Equal(2, ui.Balloons.Count);
        await tray.BalloonClickedAsync();
        Assert.Equal("Version 1.15.0 is available", ui.Window!.Heading);
    }

    [Fact]
    public async Task An_update_on_this_PC_can_be_finished_when_GitHub_does_not_answer()
    {
        pc.Latest = null;
        pc.Package = new PackageRecord(folder["package"], "1.15.0");
        await tray.StartAsync();
        await tray.UpdateItemAsync();
        Assert.Equal(("Version 1.15.0 is not set up yet", "GitHub could not be asked: no network", "Finish the update"), (ui.Window!.Heading, ui.Window.Problem, ui.Window.Action));
        pc.Cancel = true;
        await tray.UpdateActionAsync();
        Assert.NotNull(ui.Window);
        pc.Cancel = false;
        await tray.UpdateActionAsync();
        Assert.Null(ui.Window);
        Assert.Single(pc.Started);
    }

    [Fact]
    public async Task A_window_closed_during_the_check_stays_closed()
    {
        await tray.StartAsync();
        pc.Answer = new TaskCompletionSource<string>();
        var check = tray.UpdateItemAsync();
        ui.CloseUpdate(tray);
        pc.Answer.SetResult("v1.15.0");
        await check;
        Assert.Equal((null, "Update available: 1.15.0..."), (ui.Window, ui.View.Update.Text));
    }

    [Fact]
    public async Task Versions_that_cannot_be_compared_are_shown()
    {
        WriteSettings("dev");
        await tray.StartAsync();
        await tray.UpdateItemAsync();
        Assert.Equal(("The versions could not be compared", "Installed version: unknown. Newest release: 1.14.0."), (ui.Window!.Heading, ui.Window.Text));
    }

    [Fact]
    public async Task Notices_that_an_action_ended_while_a_message_about_another_is_open()
    {
        Session("running", pc.Now);
        await tray.StartAsync();
        await tray.CancelBenchmarkAsync();
        await tray.OpenSettingsAsync();
        pc.Programs[0].Exit(1);
        Session("aborted", pc.Now);
        await Later();
        await tray.PauseOrResumeAsync();
        pc.Programs[2].Exit(1);
        ui.OnMessage = () =>
        {
            // The pause's message is open, and the timer goes on.
            ui.OnMessage = null;
            Assert.True(tray.Waiting);
            Assert.True(tray.CheckActionsAsync().IsCompletedSuccessfully);
            Assert.False(tray.Waiting);
        };
        await tray.CheckActionsAsync();
        Assert.Equal(["Pause did not complete (exit code 1)", "The benchmark did not stop (exit code 1)"], ui.Messages.Select(m => m.Split('.')[0]));
    }

    [Fact]
    public async Task Shows_a_pause_that_ended_during_an_earlier_look()
    {
        await tray.StartAsync();
        await tray.PauseOrResumeAsync();
        pc.Hold = new TaskCompletionSource();
        var look = Later();      // sees the service running, and is slow
        pc.Service = "Stopped";
        folder.Write(@"data\status\collection.json", JsonSerializer.Serialize(new { state = "paused", pausedAt = pc.Now.UtcDateTime.ToString("o") }));
        pc.Programs[0].Exit(0);
        var done = tray.CheckActionsAsync();
        pc.Hold.SetResult();
        await Task.WhenAll(look, done);
        Assert.Equal((new TrayItem("Resume collection..."), HealthState.Paused), (ui.View.Pause, ui.View.Icon));
    }

    [Fact]
    public async Task Pauses_as_administrator_and_shows_it_until_it_is_done()
    {
        await tray.StartAsync();
        await tray.PauseOrResumeAsync();
        await tray.PauseOrResumeAsync();
        var c = Assert.Single(pc.Started);
        Assert.Equal((LaunchCommand.PowerShell, true, true), (c.File, c.AsAdministrator, c.Hidden));
        Assert.Equal($"-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{folder[@"tray\Set-Collection.ps1"]}\" -Action Pause", c.Arguments);
        Assert.Equal((new TrayItem("Pausing...", Enabled: false), true), (ui.View.Pause, tray.Waiting));
        await tray.CheckActionsAsync();
        Assert.Equal("Pausing...", ui.View.Pause.Text);

        pc.Service = "Stopped";
        folder.Write(@"data\status\collection.json", JsonSerializer.Serialize(new { state = "paused", pausedAt = pc.Now.UtcDateTime.ToString("o") }));
        pc.Programs[0].Exit(0);
        await tray.CheckActionsAsync();
        Assert.Equal((new TrayItem("Resume collection..."), HealthState.Paused, false), (ui.View.Pause, ui.View.Icon, tray.Waiting));
        Assert.Equal(new TrayItem("Start benchmark... (resume collection first)", Enabled: false), ui.View.Benchmark);
        Assert.Empty(ui.Messages);
        await tray.PauseOrResumeAsync();
        Assert.EndsWith("-Action Resume", pc.Started[^1].Arguments);
    }

    [Fact]
    public async Task A_cancelled_prompt_changes_nothing_and_a_failure_is_said()
    {
        await tray.StartAsync();
        pc.Cancel = true;
        await tray.PauseOrResumeAsync();
        Assert.Equal((new TrayItem("Pause collection..."), false), (ui.View.Pause, tray.Waiting));
        pc.Cancel = false;
        await tray.PauseOrResumeAsync();
        pc.Programs[0].Exit(1);
        await tray.CheckActionsAsync();
        Assert.StartsWith("Pause did not complete (exit code 1).", Assert.Single(ui.Messages));
        await tray.PauseOrResumeAsync();
        pc.Now = pc.Now.AddMinutes(4);      // one that never ends is not waited for for ever
        await tray.CheckActionsAsync();
        Assert.False(tray.Waiting);
        Assert.True(pc.Programs[1].Disposed);
    }

    [Fact]
    public async Task Starts_nothing_from_a_folder_others_can_change()
    {
        pc.PathProblem = "C:\\x can be changed by someone";
        pc.Package = new PackageRecord(folder["package"], "1.15.0");
        await tray.StartAsync();
        await tray.PauseOrResumeAsync();
        await tray.CancelBenchmarkAsync();
        await tray.ExportLast30MinutesAsync();
        await tray.OpenSettingsAsync();
        await tray.RescanHardwareAsync();
        await tray.FinishUpdateAsync();
        Assert.Empty(pc.Started);
        Assert.Equal(6, ui.Messages.Count);
        Assert.All(ui.Messages, m => Assert.Contains(pc.PathProblem, m));
        pc.PathProblem = null;
        File.Delete(folder[@"tray\Set-Collection.ps1"]);
        await tray.PauseOrResumeAsync();
        Assert.Contains("Set-Collection.ps1 is missing", ui.Messages[^1]);
        Assert.Empty(pc.Started);
    }

    [Fact]
    public async Task Opens_the_settings_window_from_the_setup_folder_or_else_the_installed_one()
    {
        await tray.StartAsync();
        await tray.OpenSettingsAsync();
        var own = folder.Write(@"setup\app\wintelefluxana.exe", "x");
        await tray.OpenSettingsAsync();
        LaunchCommand Window(string program) => new(program, $"settings --setup-dir \"{folder["setup"]}\"") { AsAdministrator = true, WorkingFolder = Environment.SystemDirectory };
        Assert.Equal([Window(folder[@"app\wintelefluxana.exe"]), Window(own)], pc.Started);

        Assert.Empty(ui.Messages);
        File.Delete(own);
        File.Delete(folder[@"app\wintelefluxana.exe"]);
        await tray.OpenSettingsAsync();
        Assert.Contains("wintelefluxana.exe is missing", Assert.Single(ui.Messages));
        Assert.Equal(2, pc.Started.Count);
    }

    [Fact]
    public async Task Checks_the_installed_app_too_before_it_opens_that_as_administrator()
    {
        await tray.StartAsync();
        pc.Untrusted = folder["app"];
        await tray.OpenSettingsAsync();
        Assert.Contains(folder["app"], Assert.Single(ui.Messages));
        Assert.Empty(pc.Started);
    }

    [Fact]
    public async Task Opens_the_hardware_scan_as_administrator()
    {
        await tray.StartAsync();
        await tray.RescanHardwareAsync();
        Assert.Equal($"-NoProfile -ExecutionPolicy Bypass -NoExit -File \"{folder[@"setup\rescan-hardware.ps1"]}\"", pc.Started[0].Arguments);
        folder.Write(@"setup\scripts\Invoke-TrayAction.ps1", "x");
        ui.Yes = false;
        await tray.RescanHardwareAsync();
        ui.Yes = true;
        await tray.RescanHardwareAsync();
        var action = $"-NoProfile -ExecutionPolicy Bypass -File \"{folder[@"setup\scripts\Invoke-TrayAction.ps1"]}\" -Script ";
        Assert.Equal([action + "rescan-hardware.ps1"], pc.Started.Skip(1).Select(c => c.Arguments));
        Assert.All(pc.Started, c => Assert.Equal((LaunchCommand.PowerShell, true, false, folder["setup"]), (c.File, c.AsAdministrator, c.Hidden, c.WorkingFolder)));
    }

    [Fact]
    public async Task Runs_a_benchmark_from_the_dialog_to_its_result()
    {
        await tray.StartAsync();
        var request = BenchmarkRequest.Create("Run", "", "", 0, 10);
        await tray.BenchmarkItemAsync();      // cancelled in the dialog
        Assert.Empty(pc.Started);
        ui.Benchmark = request;
        await tray.BenchmarkItemAsync();
        Assert.Equal($"-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{folder[@"tray\Invoke-TrayBenchmark.ps1"]}\" -Action Start -Request {request.Encode()} -User {pc.Sid}", pc.Started[0].Arguments);
        Assert.Equal(new TrayItem("Benchmark starts in 10 s: switch to the game", Enabled: false), ui.View.Benchmark);
        pc.Now = pc.Now.AddSeconds(4);
        await tray.CheckActionsAsync();
        Assert.Equal("Benchmark starts in 6 s: switch to the game", ui.View.Benchmark.Text);

        Session("running", pc.Now);
        pc.Now = pc.Now.AddSeconds(75);
        pc.Programs[0].Exit(0);
        await tray.CheckActionsAsync();
        Assert.Equal((new TrayItem("Stop benchmark: Run (1:15)..."), true), (ui.View.Benchmark, ui.View.CancelBenchmark.Visible));
        await tray.PauseOrResumeAsync();
        Assert.StartsWith("A benchmark is running (Run): stop it before pausing", Assert.Single(ui.Messages));

        await tray.BenchmarkItemAsync();
        Assert.EndsWith($"-Action Stop -User {pc.Sid}", pc.Started[1].Arguments);
        Assert.Equal(new TrayItem("Stopping the benchmark...", Enabled: false), ui.View.Benchmark);
        Session("completed", pc.Now);
        folder.Write(@"user\tray-benchmark.json", JsonSerializer.Serialize(new { ok = true, message = "completed: Run", at = pc.Now.UtcDateTime.ToString("o") }));
        pc.Programs[1].Exit(0);
        await tray.CheckActionsAsync();
        Assert.Equal(["completed: Run"], ui.Balloons);
        Assert.Equal(new TrayItem("Start benchmark..."), ui.View.Benchmark);
        Assert.Equal("Run", ui.Defaults!.Name == "Benchmark" ? new TrayMemory(paths.StateFile).Benchmark.Name : "");
    }

    const string TimeSpy = "20261210-080000-time-spy";

    /// <summary>A finished benchmark that recorded a launcher and the test it started.</summary>
    void Recorded(string used, string status = "completed") => folder.Write($@"user\benchmarks\{TimeSpy}\session.json", JsonSerializer.Serialize(new
    {
        id = TimeSpy, name = "Time Spy", status, start = pc.Now.UtcDateTime.ToString("o"), results = new { app = used, fps_avg = 90 },
        candidates = new[] { new { app = "3DMarkTimeSpy", frames = 9000, seconds = 100, fps = 90 }, new { app = "3DMark", frames = 2790, seconds = 93, fps = 30 } },
    }));

    void Done(string message = "completed: Time Spy") =>
        folder.Write(@"user\tray-benchmark.json", JsonSerializer.Serialize(new { ok = true, message, session = TimeSpy, at = pc.Now.UtcDateTime.ToString("o") }));

    [Fact]
    public async Task Asks_which_program_was_the_game_and_needs_nothing_more_to_keep_the_likely_one()
    {
        await tray.StartAsync();
        ui.Benchmark = BenchmarkRequest.Create("Time Spy", "", "3DMark", 60, 0);
        await tray.BenchmarkItemAsync();      // with a length: it stops by itself
        Assert.False(ui.Defaults!.CapturesFrames);
        Recorded("3DMarkTimeSpy");
        Done();
        ui.Game = "3DMarkTimeSpy";
        pc.Programs[0].Exit(0);
        await tray.CheckActionsAsync();
        Assert.Equal((TimeSpy, "3DMarkTimeSpy", 2), (Assert.Single(ui.Games).Session, ui.Games[0].Used, ui.Games[0].Programs.Count));
        Assert.Single(pc.Started);
        Assert.Empty(ui.Balloons);
        Assert.Equal("", new TrayMemory(paths.StateFile).Benchmark.Game);
        Assert.Equal(new TrayItem("Change the game of the last benchmark..."), ui.View.ChangeGame);
        await Later();
        Assert.Single(ui.Games);
    }

    [Fact]
    public async Task Has_another_recorded_program_measured_and_shows_its_result()
    {
        await tray.StartAsync();
        Assert.False(ui.View.ChangeGame.Visible);
        await tray.ChangeGameAsync();
        Assert.Empty(ui.Games);
        Recorded("3DMarkTimeSpy");
        ui.Game = "3DMark";
        await tray.ChangeGameAsync();
        Assert.EndsWith($"-Action Choose -Request {ui.Games[0].Encode("3DMark")} -User {pc.Sid}", Assert.Single(pc.Started).Arguments);
        Assert.True(pc.Started[0].AsAdministrator);
        Assert.Equal((new TrayItem("Measuring the other game...", Enabled: false), false), (ui.View.Benchmark, ui.View.ChangeGame.Visible));
        Recorded("3DMark");
        Done("completed: Time Spy - 30 fps average (exact, 3DMark)");
        pc.Programs[0].Exit(0);
        await tray.CheckActionsAsync();
        Assert.Equal(["completed: Time Spy - 30 fps average (exact, 3DMark)"], ui.Balloons);
        Assert.Single(ui.Games);      // answered: not asked again

        await tray.ChangeGameAsync();      // the measured one is chosen again
        Assert.Single(pc.Started);
        ui.Game = "3DMarkTimeSpy";
        pc.Now = pc.Now.AddMinutes(1);      // the outcome of the first one is old by now
        await tray.ChangeGameAsync();
        pc.Programs[1].Exit(1);
        await tray.CheckActionsAsync();
        Assert.StartsWith("The other game was not measured, and the result is as it was (exit code 1).", Assert.Single(ui.Messages));
    }

    [Fact]
    public async Task Asks_which_program_was_the_game_when_nothing_fills_the_screen_any_more()
    {
        Session("running", pc.Now);
        await tray.StartAsync();
        await tray.BenchmarkItemAsync();
        File.Delete(folder[@"user\benchmarks\1\session.json"]);
        Recorded("3DMarkTimeSpy");
        Done();
        pc.IsQuiet = true;
        pc.Programs[0].Exit(0);
        await tray.CheckActionsAsync();
        await Later();
        Assert.Empty(ui.Games);
        pc.IsQuiet = false;
        await Later();
        await Later();
        Assert.Single(ui.Games);
    }

    [Fact]
    public async Task Asks_nothing_about_a_benchmark_that_was_cancelled_or_recorded_one_program()
    {
        Session("running", pc.Now);
        await tray.StartAsync();
        await tray.CancelBenchmarkAsync();
        File.Delete(folder[@"user\benchmarks\1\session.json"]);
        Recorded("3DMarkTimeSpy", "aborted");
        Done("aborted: Time Spy");
        pc.Programs[0].Exit(0);
        await tray.CheckActionsAsync();
        Assert.Empty(ui.Games);
        Assert.Equal(["aborted: Time Spy"], ui.Balloons);
    }

    [Fact]
    public async Task Knows_from_the_installed_copy_whether_frames_are_captured()
    {
        folder.Write(@"presentmon\PresentMon.exe", "");
        await tray.StartAsync();
        await tray.BenchmarkItemAsync();
        Assert.True(ui.Defaults!.CapturesFrames);
    }

    /// <summary>The collector may use the same copy for the games' readings, without frame capture.</summary>
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Knows_from_the_settings_whether_frames_are_captured(bool captured)
    {
        folder.Write(@"presentmon\PresentMon.exe", "");
        folder.Write(@"tray\tray.json", JsonSerializer.Serialize(new { version = "2.0.0", sensorSource = "lhm", frameCapture = captured }));
        await tray.StartAsync();
        await tray.BenchmarkItemAsync();
        Assert.Equal(captured, ui.Defaults!.CapturesFrames);
    }

    [Fact]
    public async Task Cancels_a_benchmark_and_says_why_one_failed()
    {
        Session("running", pc.Now);
        await tray.StartAsync();
        await tray.CancelBenchmarkAsync();
        Assert.EndsWith($"-Action Stop -Status aborted -User {pc.Sid}", pc.Started[0].Arguments);
        folder.Write(@"user\tray-benchmark.json", JsonSerializer.Serialize(new { ok = false, message = "no data", at = pc.Now.UtcDateTime.ToString("o") }));
        pc.Programs[0].Exit(1);
        await tray.CheckActionsAsync();
        Assert.Equal(["The benchmark did not stop: no data"], ui.Messages);
    }

    [Fact]
    public async Task Finishes_a_benchmark_a_restart_cut_short()
    {
        Session("running", pc.Now.AddHours(-2));
        pc.BootTime = pc.Now.AddHours(-1);
        await tray.StartAsync();
        Assert.StartsWith("The benchmark 'Run' was cut short by a restart.", Assert.Single(ui.Balloons));
        Assert.Equal((new TrayItem("Finish benchmark cut short by a restart: Run..."), false), (ui.View.Benchmark, ui.View.CancelBenchmark.Visible));
        await tray.BenchmarkItemAsync();
        Assert.EndsWith($"-Action Stop -Status interrupted -User {pc.Sid}", pc.Started[0].Arguments);
    }

    [Fact]
    public async Task Exports_and_copies_the_result()
    {
        await tray.StartAsync();
        await tray.ExportLast30MinutesAsync();
        Assert.Empty(pc.Started);
        Assert.Equal(new ExportQuestion("Export the last 30 minutes", "last-30-min", "30 minutes ago", "now"), ui.Question);
        var request = ui.Export = ExportRequest.Create(pc.Now.AddMinutes(-30).UtcDateTime, pc.Now.UtcDateTime, "last-30-min", false, pc.Now);
        await tray.ExportLast30MinutesAsync();
        var c = Assert.Single(pc.Started);
        Assert.Equal((true, false, $"-NoProfile -ExecutionPolicy Bypass -File \"{folder[@"tray\Invoke-TrayExport.ps1"]}\" -Request {request.Encode()} -User {pc.Sid}"), (c.AsAdministrator, c.Hidden, c.Arguments));
        Assert.Equal("Exporting diagnostics...", ui.View.Export.Text);
        await tray.ExportCustomRangeAsync();
        Assert.Equal("An export is running: wait for it to finish.", Assert.Single(ui.Messages));

        var zip = folder.Write(@"data\diagnostics\exports\x.zip", "zip");
        folder.Write($@"data\diagnostics\tray\{request.Id}.json", JsonSerializer.Serialize(new
        {
            ok = true, message = "Exported 30 min", path = zip,
            sha256 = Convert.ToHexStringLower(System.Security.Cryptography.SHA256.HashData(File.ReadAllBytes(zip))),
        }));
        pc.Programs[0].Exit(0);
        await tray.CheckActionsAsync();
        Assert.True(File.Exists(folder[@"user\exports\x.zip"]));
        Assert.Contains("x.zip", Assert.Single(ui.Questions));
        Assert.Equal($"/select,\"{folder[@"user\exports\x.zip"]}\"", pc.Started[1].Arguments);
        Assert.Equal("Export diagnostics", ui.View.Export.Text);
    }

    [Fact]
    public async Task Offers_the_window_around_a_crash()
    {
        var crash = CrashEvent.From(new LoggedEvent("nvlddmkm", 153, 2, pc.Now.LocalDateTime.AddMinutes(-1), ""));
        pc.Crashes = [crash];
        await tray.ListCrashesAsync();
        Assert.Equal([crash], ui.Crashes);
        await tray.ExportCrashAsync(crash);
        static string Text(DateTimeOffset t) => t.LocalDateTime.ToString("yyyy-MM-dd HH:mm:ss", System.Globalization.CultureInfo.InvariantCulture);
        Assert.Equal(new ExportQuestion("Export around a crash", "crash", Text(pc.Now.AddMinutes(-11)), Text(pc.Now)), ui.Question);
    }

    [Fact]
    public async Task Says_once_that_a_game_is_recorded_under_another_name_when_it_no_longer_fills_the_screen()
    {
        pc.Frames = new FrameFact("powershell", 7, "SomeGame", 90, 0);
        pc.IsQuiet = true;
        await tray.StartAsync();
        await Later(8);
        Assert.Equal((2, HealthState.Healthy), (pc.FrameChecks, ui.View.Icon));      // once a minute
        await Later(2);
        Assert.Equal((HealthState.Degraded, "HWiNFO: degraded - restart HWiNFO: it records SomeGame's frames as powershell"), (ui.View.Icon, ui.View.Sensors.Text));
        Assert.Empty(ui.Balloons);
        pc.IsQuiet = false;
        await Later(3);
        Assert.StartsWith("HWiNFO records the frames of SomeGame as powershell", Assert.Single(ui.Balloons));
        pc.GameRuns = false;
        await Later(5);
        Assert.Equal(HealthState.Healthy, ui.View.Icon);
        Assert.Single(ui.Balloons);
    }

    [Fact]
    public async Task Opens_the_dashboard_and_the_exports_folder()
    {
        await tray.StartAsync();
        tray.OpenDashboard();
        tray.OpenCaseDisplay();      // not configured
        Assert.Equal(["http://127.0.0.1:3000/d/x"], pc.Links);
        await tray.OpenExportsAsync();
        Assert.True(Directory.Exists(folder[@"user\exports"]));
        Assert.Equal((false, $"\"{folder[@"user\exports"]}\""), (pc.Started[0].AsAdministrator, pc.Started[0].Arguments));
    }

    sealed class Ui : ITrayUi
    {
        public TrayView View { get; private set; } = null!;
        public List<string> Balloons { get; } = [];
        public List<string> Messages { get; } = [];
        public List<string> Questions { get; } = [];
        public bool Yes { get; set; } = true;
        public BenchmarkDefaults? Defaults { get; private set; }
        public BenchmarkRequest? Benchmark { get; set; }
        public ExportQuestion? Question { get; private set; }
        public ExportRequest? Export { get; set; }
        public IReadOnlyList<CrashEvent> Crashes { get; private set; } = [];

        public void Show(TrayView view)
        {
            View = view;
            Assert.InRange(view.Tooltip.Length, 1, TrayView.MaxTooltip);
        }

        public void Balloon(int milliseconds, string title, string text, Severity severity) => Balloons.Add(text);

        /// <summary>What the update window shows; null while it is closed.</summary>
        public UpdateView? Window { get; private set; }

        /// <summary>How often it was brought to the front.</summary>
        public int ToFront { get; private set; }

        public void ShowUpdate(UpdateView? view, bool toFront) => (Window, ToFront) = (view, ToFront + (toFront ? 1 : 0));

        /// <summary>The X of the window.</summary>
        public void CloseUpdate(TrayController tray)
        {
            Window = null;
            tray.UpdateWindowClosed();
        }

        public Action? OnMessage { get; set; }

        public void Message(string text, Severity severity)
        {
            Messages.Add(text);
            OnMessage?.Invoke();
        }

        public bool Ask(string text, bool yesNo)
        {
            Questions.Add(text);
            return Yes;
        }

        public BenchmarkRequest? AskBenchmark(BenchmarkDefaults defaults)
        {
            Defaults = defaults;
            return Benchmark;
        }

        /// <summary>The answer, and every question.</summary>
        public string? Game { get; set; }

        public List<BenchmarkChoice> Games { get; } = [];

        public string? AskGame(BenchmarkChoice choice)
        {
            Games.Add(choice);
            return Game;
        }

        public ExportRequest? AskExport(ExportQuestion question)
        {
            Question = question;
            return Export;
        }

        public void ShowCrashes(IReadOnlyList<CrashEvent> events) => Crashes = events;

        public void Exit()
        {
        }
    }
}

/// <summary>A PC where everything is as the test says.</summary>
internal sealed class Pc : ITrayPlatform
{
    public DateTimeOffset Now { get; set; } = new(2026, 12, 10, 9, 15, 0, TimeSpan.Zero);
    public string Sid => "S-1-5-21-1-2-3-1001";
    public DateTimeOffset? BootTime { get; set; }
    public bool IsQuiet { get; set; }
    public int ForegroundProcess => 7;
    public FrameFact? Frames { get; set; }
    public int FrameChecks { get; private set; }
    public bool GameRuns { get; set; } = true;
    public string Service { get; set; } = TrayHealth.ServiceRunning;
    public bool PawnIoInstalled => false;
    public PackageRecord? Package { get; set; }
    public Exception? PackageFails { get; set; }
    public PackageRecord? InstalledPackage => PackageFails is null ? Package : throw PackageFails;
    public Exception? Fails { get; set; }

    /// <summary>GitHub's answer, when the test gives it later.</summary>
    public TaskCompletionSource<string>? Answer { get; set; }

    /// <summary>Slow work that has its result, but takes until the test ends this.</summary>
    public TaskCompletionSource? Hold { get; set; }
    public string? PathProblem { get; set; }

    /// <summary>One folder others can change.</summary>
    public string? Untrusted { get; set; }
    public IReadOnlyList<CrashEvent> Crashes { get; set; } = [];
    public bool Cancel { get; set; }

    /// <summary>Why Windows does not start a program.</summary>
    public Func<LaunchCommand, Exception?>? StartFails { get; set; }
    public List<LaunchCommand> Started { get; } = [];
    public List<Program> Programs { get; } = [];
    public List<string> Links { get; } = [];
    public string? Latest { get; set; } = "v1.14.0";
    public int UpdateChecks { get; private set; }

    public FrameFact? ReadFrames(int foregroundProcess)
    {
        FrameChecks++;
        return GameRuns ? Frames : null;
    }

    public bool IsRunning(int processId, string name) => GameRuns;

    public string ServiceState(string name)
    {
        LookedOn.Add(Environment.CurrentManagedThreadId);
        return Fails is null ? Service : throw Fails;
    }

    public string? FindPathProblem(string folder) => folder == Untrusted ? $"{folder} can be changed by someone" : PathProblem;

    public IReadOnlyList<CrashEvent> ReadCrashes() => Crashes;

    public IStartedProgram? Start(LaunchCommand command)
    {
        if (Cancel)
        {
            return null;
        }

        if (StartFails?.Invoke(command) is { } failure)
        {
            throw failure;
        }

        Started.Add(command);
        Programs.Add(new Program());
        return Programs[^1];
    }

    public void OpenLink(Uri link) => Links.Add(link.AbsoluteUri);

    public Task<string> LatestReleaseAsync(CancellationToken cancel)
    {
        UpdateChecks++;
        return Answer is not null ? Answer.Task : Latest is null ? throw new HttpRequestException("no network") : Task.FromResult(Latest);
    }

    /// <summary>Do slow work on other threads, as the real one does.</summary>
    public bool Threads { get; set; }

    /// <summary>The threads the service was looked up on.</summary>
    public System.Collections.Concurrent.ConcurrentBag<int> LookedOn { get; } = [];

    public async Task<T> Slow<T>(Func<T> work)
    {
        if (Threads)
        {
            return await Task.Run(work);
        }

        var result = work();
        if (Hold is { Task.IsCompleted: false } hold)
        {
            await hold.Task;
        }

        return result;
    }

    public sealed class Program : IStartedProgram
    {
        public bool HasExited { get; private set; }
        public int? ExitCode { get; private set; }
        public bool Disposed { get; private set; }

        public void Exit(int code) => (HasExited, ExitCode) = (true, code);

        public void Dispose() => Disposed = true;
    }
}
