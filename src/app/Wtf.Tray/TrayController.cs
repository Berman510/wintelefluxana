namespace Wtf.Tray;

internal enum Severity
{
    Information,
    Warning,
}

/// <summary>What the tray shows and asks. All calls are on the UI thread.</summary>
internal interface ITrayUi
{
    void Show(TrayView view);

    void Balloon(int milliseconds, string title, string text, Severity severity);

    void Message(string text, Severity severity = Severity.Information);

    /// <summary>Opens the update window or changes what is in it; null closes it. Unlike the other windows it does not wait: its buttons
    /// call <see cref="TrayController.UpdateActionAsync"/> and <see cref="TrayController.OpenReleasePageAsync"/>, and when it is closed
    /// <see cref="TrayController.UpdateWindowClosed"/> is called.</summary>
    /// <param name="toFront">Somebody just asked for it.</param>
    void ShowUpdate(UpdateView? view, bool toFront);

    /// <summary>A question with a Yes (or OK) that starts something.</summary>
    /// <param name="yesNo">Yes and No, not OK and Cancel.</param>
    bool Ask(string text, bool yesNo = false);

    /// <summary>The benchmark dialog; null when cancelled.</summary>
    BenchmarkRequest? AskBenchmark(BenchmarkDefaults defaults);

    /// <summary>Which of the recorded programs was the benchmark; null when cancelled.</summary>
    string? AskGame(BenchmarkChoice choice);

    /// <summary>The export dialog, filled in; null when cancelled.</summary>
    ExportRequest? AskExport(ExportQuestion question);

    void ShowCrashes(IReadOnlyList<CrashEvent> events);

    void Exit();
}

/// <summary>What an export dialog starts with.</summary>
internal sealed record ExportQuestion(string Title, string Label, string From, string To);

/// <summary>A program the tray started and waits for.</summary>
internal interface IStartedProgram : IDisposable
{
    bool HasExited { get; }

    /// <summary>Null when it still runs or Windows does not say.</summary>
    int? ExitCode { get; }
}

/// <summary>This PC, as the tray sees it. Nothing here is on the UI thread unless its name says so.</summary>
internal interface ITrayPlatform
{
    DateTimeOffset Now { get; }

    /// <summary>The account whose tray this is, as a SID.</summary>
    string Sid { get; }

    /// <summary>When Windows started; null when it does not say.</summary>
    DateTimeOffset? BootTime { get; }

    /// <summary>A game or presentation fills the screen: no balloons (UI thread; quick).</summary>
    bool IsQuiet { get; }

    /// <summary>The program in front (UI thread; quick).</summary>
    int ForegroundProcess { get; }

    /// <summary>Slow (up to seconds). Null without HWiNFO or its PresentMon sensor.</summary>
    FrameFact? ReadFrames(int foregroundProcess);

    bool IsRunning(int processId, string name);

    /// <summary>The state of a service as Windows names it, or <see cref="TrayHealth.ServiceMissing"/>.</summary>
    string ServiceState(string name);

    bool PawnIoInstalled { get; }

    PackageRecord? InstalledPackage { get; }

    /// <summary>Slow: <see cref="PathTrust.FindProblem"/>.</summary>
    string? FindPathProblem(string folder);

    IReadOnlyList<CrashEvent> ReadCrashes();

    /// <summary>Null when the UAC prompt was cancelled.</summary>
    IStartedProgram? Start(LaunchCommand command);

    void OpenLink(Uri link);

    /// <summary>The tag of the newest release on GitHub.</summary>
    Task<string> LatestReleaseAsync(CancellationToken cancel);

    /// <summary>Runs slow work off the UI thread; what follows the await is on it again.</summary>
    Task<T> Slow<T>(Func<T> work);
}

/// <summary>What the tray does and when, without any window: Start-Tray.ps1's behaviour. All of it runs on the UI thread,
/// except what goes through <see cref="ITrayPlatform.Slow"/>. Every 15 seconds it looks at the status file; what is slower
/// is done less often.</summary>
internal sealed class TrayController(TrayPaths paths, ITrayUi ui, ITrayPlatform platform) : IDisposable
{
    /// <summary>How often <see cref="TickAsync"/> is called.</summary>
    public static readonly TimeSpan Period = TimeSpan.FromSeconds(15);

    /// <summary>How often <see cref="CheckActionsAsync"/> is called while <see cref="Waiting"/>.</summary>
    public static readonly TimeSpan ActionPeriod = TimeSpan.FromMilliseconds(500);

    readonly TrayMemory memory = new(paths.StateFile);
    readonly CancellationTokenSource exit = new();

    TrayModel model = new();
    DateTime settingsWritten;
    int ticks, misnamedSaid;
    bool checkingHealth, healthAgain, checkingFrames, checkingUpdate, askAgain, balloonIsUpdate;
    HealthState? lastOverall;
    FrameState frames = FrameState.None;
    string? pendingSaid;
    string? askGameOf;

    UpdateView? window;      // what the update window shows; null while it is closed
    Func<Task> windowAction = () => Task.CompletedTask;

    readonly HashSet<string> starting = new(StringComparer.Ordinal);
    Running<CollectionAction>? collection;
    Running<BenchmarkAction>? benchmark;
    Running<ExportRequest>? export;
    Running<string>? update;

    /// <summary>A started program and what it is for.</summary>
    sealed record Running<T>(IStartedProgram Program, T What, DateTimeOffset Started, TimeSpan Limit) : IDisposable
    {
        public bool Over(DateTimeOffset now) => Program.HasExited || now - Started >= Limit;

        public void Dispose() => Program.Dispose();
    }

    TrayModel Model
    {
        get => model;
        set
        {
            model = value;
            ui.Show(TrayView.Of(model, platform.Now));
        }
    }

    BenchmarkPlaces Places => BenchmarkPlaces.Of(paths.UserFolder, Model.Settings?.DataRoot, platform.Sid);

    /// <summary>Something runs as administrator whose end should be noticed soon.</summary>
    public bool Waiting => collection is not null || benchmark is not null || export is not null || update is not null;

    public event Action? WaitingChanged;

    // ---------------------------------------------------------------- when

    public async Task StartAsync()
    {
        LoadSettings();
        await UpdatePendingAsync();
        if (memory.Latest is { Length: > 0 } latest)
        {
            ShowUpdate(latest, remembered: true);
        }

        await UpdateHealthAsync();
        await UpdateBenchmarkAsync();
        if (Model.Benchmark is { Interrupted: true, Running: { } session } && !platform.IsQuiet)
        {
            Balloon(10000, "wintelefluxana benchmark", $"The benchmark '{session.Name}' was cut short by a restart. Finish it from this menu to keep it as interrupted.", Severity.Warning);
        }
    }

    /// <summary>Every <see cref="Period"/>.</summary>
    public async Task TickAsync()
    {
        var tick = ticks++;
        if (tick % 4 == 0 && !Model.Paused)
        {
            _ = CheckFramesAsync();
        }

        LoadSettings();
        await UpdateHealthAsync();
        await UpdateBenchmarkAsync();
        await AskGameWhenQuietIsOverAsync();
        await UpdatePendingAsync();

        // First automatic check about 2 minutes after start, then daily (sooner to confirm a remembered update); never while a
        // game runs.
        if (ticks >= 8 && ticks % 40 == 8 && !platform.IsQuiet && (askAgain || memory.CheckIsDue(platform.Now)))
        {
            await CheckForUpdateAsync();
        }
    }

    /// <summary>Every <see cref="ActionPeriod"/> while <see cref="Waiting"/>, also while a message about an earlier action is
    /// still open: each is taken off the list before anything is said about it, so it is said once.</summary>
    public async Task CheckActionsAsync()
    {
        await CompleteCollectionAsync();
        await CompleteBenchmarkAsync();
        await CompleteExportAsync();
        await CompleteUpdateAsync();
    }

    /// <summary>The menu opens: the elapsed time of a benchmark at once, what is on disk a moment later.</summary>
    public Task MenuOpeningAsync()
    {
        Model = model;
        return UpdateBenchmarkAsync();
    }

    public void Dispose()
    {
        exit.Cancel();
        exit.Dispose();
        collection?.Dispose();
        benchmark?.Dispose();
        export?.Dispose();
        update?.Dispose();
    }

    /// <param name="isUpdate">Clicking it opens the update window.</param>
    void Balloon(int milliseconds, string title, string text, Severity severity, bool isUpdate = false)
    {
        balloonIsUpdate = isUpdate;
        ui.Balloon(milliseconds, title, text, severity);
    }

    /// <summary>The last balloon was clicked.</summary>
    public Task BalloonClickedAsync() => balloonIsUpdate ? UpdateItemAsync() : Task.CompletedTask;

    // ---------------------------------------------------------------- health

    void LoadSettings()
    {
        try
        {
            // Read again when the installer or a hardware scan wrote it.
            var written = File.GetLastWriteTimeUtc(paths.SettingsFile);
            if (Model.Settings is null || written != settingsWritten)
            {
                var read = TraySettings.Read(paths.SettingsFile);
                settingsWritten = written;
                Model = model with { Settings = read, SettingsError = null };
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Text.Json.JsonException)
        {
            if (Model.Settings is null)
            {
                Model = model with { SettingsError = ex.Message };
            }
        }
    }

    async Task UpdateHealthAsync()
    {
        if (checkingHealth)
        {
            healthAgain = true;      // that look may have begun before what this one is about, such as a pause
            return;
        }

        checkingHealth = true;
        try
        {
            do
            {
                healthAgain = false;
                await LookAtHealthAsync();
            }
            while (healthAgain);
        }
        finally
        {
            checkingHealth = false;
        }
    }

    async Task LookAtHealthAsync()
    {
        if (Model.Settings is not { } settings)
        {
            return;
        }

        try
        {
            var problem = frames.Problem;
            var (health, installed, gap) = await platform.Slow(() =>
            {
                var service = platform.ServiceState(settings.ServiceName);
                var status = settings.StatusFile is { } f ? StatusFile.Read(f, platform.Now) : StatusFile.Missing;
                var h = TrayHealth.Evaluate(new HealthInput(status.Records, service, platform.Now)
                {
                    IntervalSeconds = settings.IntervalSeconds,
                    StatusFileExists = status.Exists,
                    Pause = settings.PauseFile is { } p ? CollectionPause.Read(p) : null,
                    FrameProblem = problem,
                    SensorSource = settings.SensorSource,
                });
                return (h, service != TrayHealth.ServiceMissing, settings.MissingReadings.Count > 0 ? SensorGap.Find(settings, platform.PawnIoInstalled) : null);
            });
            Model = model with { Health = health, HealthError = null, ServiceInstalled = installed, Gap = gap };
            AnnounceHealth(health);
            lastOverall = health.Overall;
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            // Whatever it is, it is said: the last known state must not stay on the menu as if it were now.
            Model = model with { HealthError = ex.Message };
        }
    }

    void AnnounceHealth(TrayHealth h)
    {
        if (frames.Problem.Length > 0)
        {
            // Found while a game fills the screen, so said when it no longer does; once for each start of the game.
            if (misnamedSaid != frames.ProcessId && !platform.IsQuiet)
            {
                misnamedSaid = frames.ProcessId;
                Balloon(10000, "wintelefluxana", $"HWiNFO records the frames of {frames.Game} as {frames.Label}, so the Gaming panels do not show them. Restart HWiNFO to fix it.", Severity.Warning);
            }
        }
        else if (lastOverall == HealthState.Healthy && h.Overall >= HealthState.Degraded && !platform.IsQuiet)
        {
            var worst = new[] { h.Collector, h.Sensors, h.InfluxDb }.First(l => l.State == h.Overall);
            Balloon(8000, "wintelefluxana", $"Collection needs attention: {worst.Detail}", Severity.Warning);
        }
    }

    /// <summary>Once a minute: does HWiNFO record the game in front under its own name?</summary>
    async Task CheckFramesAsync()
    {
        if (checkingFrames || Model.Settings?.SensorSource == "lhm")
        {
            return;      // no HWiNFO, no frame rates to misname
        }

        checkingFrames = true;
        try
        {
            var (front, before) = (platform.ForegroundProcess, frames);
            var (fact, runs) = await platform.Slow(() =>
                (platform.ReadFrames(front), before.ProcessId == 0 || platform.IsRunning(before.ProcessId, before.Game)));
            frames = before.Next(fact, runs);
        }
        finally
        {
            checkingFrames = false;
        }
    }

    // ---------------------------------------------------------------- links

    public void OpenDashboard() => OpenLink(Model.Settings?.DashboardUrl);

    public void OpenCaseDisplay() => OpenLink(Model.Settings?.CaseDisplayUrl);

    void OpenLink(string? url)
    {
        if (TrayLink.TryParse(url, out var link))
        {
            platform.OpenLink(link);
        }
        else if (url is not null)
        {
            ui.Message($"Not opening '{url}': only http and https links are opened.", Severity.Warning);
        }
    }

    public void ShowGap()
    {
        if (Model.Gap is { } gap)
        {
            ui.Message(gap.Detail);
        }
    }

    // ---------------------------------------------------------------- updates

    /// <summary>Opens the update window, which asks GitHub again also when an update is known: a newer one may be out by now.</summary>
    public Task UpdateItemAsync()
    {
        if (update is not null)
        {
            return Task.CompletedTask;
        }

        if (window is not null)
        {
            ui.ShowUpdate(window, toFront: true);
            return Task.CompletedTask;
        }

        return CheckInWindowAsync();
    }

    /// <summary>The button of the update window that goes on: Update, Finish the update or Try again.</summary>
    public Task UpdateActionAsync() => window is { ActionEnabled: true } ? windowAction() : Task.CompletedTask;

    /// <summary>The link in the update window.</summary>
    public Task OpenReleasePageAsync()
    {
        if (window?.ReleaseVersion is { } version)
        {
            OpenLink(TrayVersion.ReleaseUrl(version));
        }

        return Task.CompletedTask;
    }

    /// <summary>The update window is closed. A check that is under way goes on, and only changes the menu.</summary>
    public void UpdateWindowClosed() => window = null;

    string Installed => Model.Settings?.Version ?? "unknown";

    void ShowWindow(UpdateView view, Func<Task>? action = null, bool toFront = false)
    {
        window = view;
        windowAction = action ?? (() => Task.CompletedTask);
        ui.ShowUpdate(view, toFront);
    }

    void CloseWindow()
    {
        if (window is not null)
        {
            window = null;
            ui.ShowUpdate(null, toFront: false);
        }
    }

    Task CheckInWindowAsync()
    {
        ShowWindow(UpdateView.Checking(Installed), toFront: true);
        return CheckForUpdateAsync();      // a check of the tray's own may be under way: its answer comes to the window
    }

    async Task CheckForUpdateAsync()
    {
        if (checkingUpdate)
        {
            return;
        }

        checkingUpdate = true;
        try
        {
            string latest;
            using (var limit = CancellationTokenSource.CreateLinkedTokenSource(exit.Token))
            {
                limit.CancelAfter(TimeSpan.FromSeconds(30));
                latest = await platform.LatestReleaseAsync(limit.Token);
            }

            if (!TrayVersion.IsVersion(TrayVersion.Trim(latest)))
            {
                throw new InvalidDataException("unexpected answer");
            }

            memory.SaveCheck(latest, platform.Now);
            ShowUpdate(latest, remembered: false);
        }
        catch (OperationCanceledException) when (exit.IsCancellationRequested)
        {
            // the tray is closing
        }
        catch (Exception ex) when (ex is HttpRequestException or OperationCanceledException or InvalidDataException or IOException or System.Text.Json.JsonException)
        {
            if (window is null || starting.Contains(Updating))
            {
                return;      // a check of the tray's own says nothing
            }

            var why = ex is OperationCanceledException ? "There was no answer from GitHub." : $"GitHub could not be asked: {ex.Message}";
            if (Model.Pending is { } pending)
            {
                ShowWindow(UpdateView.Pending(Installed, pending, why), FinishUpdateAsync);
            }
            else
            {
                ShowWindow(UpdateView.CheckFailed(Installed, why), CheckInWindowAsync);
            }
        }
        finally
        {
            checkingUpdate = false;
        }
    }

    /// <param name="remembered">The answer of an earlier check, up to a day old. A newer release may be out by now, so an update
    /// in it only changes the menu and is asked for again soon; the balloon waits for that answer.</param>
    void ShowUpdate(string latest, bool remembered)
    {
        askAgain = false;
        var version = TrayVersion.Trim(latest);
        var state = TrayVersion.State(Model.Settings?.Version, latest, Model.Pending);
        if (state != UpdateState.Unknown)
        {
            // With its files here already there is nothing to get, only to finish.
            Model = model with { NewVersion = state == UpdateState.Release ? version : null };
        }

        if (remembered)
        {
            askAgain = state == UpdateState.Release;
            return;
        }

        if (window is not null)
        {
            if (!starting.Contains(Updating))      // the window waits for the UAC prompt, about the version it shows
            {
                AnswerInWindow(state, version);
            }
        }
        else if (state == UpdateState.Release && update is null && !platform.IsQuiet)
        {
            Balloon(8000, "wintelefluxana", $"Version {version} is available. To install it, click here or choose '{TrayView.Of(model, platform.Now).Update.Text}' in this menu.", Severity.Information, isUpdate: true);
        }
    }

    void AnswerInWindow(UpdateState state, string latest)
    {
        switch (state)
        {
            case UpdateState.Release:
                ShowWindow(UpdateView.Available(Installed, latest), () => StartUpdateAsync(latest));
                break;
            case UpdateState.Setup:
                ShowWindow(UpdateView.Pending(Installed, Model.Pending!), FinishUpdateAsync);
                break;
            case UpdateState.Current:
                ShowWindow(UpdateView.Current(Installed, latest));
                break;
            default:
                ShowWindow(UpdateView.NotComparable(Installed, latest), CheckInWindowAsync);
                break;
        }
    }

    const string Updating = "update";

    /// <summary>Starts this program's update as administrator. It is told the version and nothing else: it finds and checks everything
    /// itself. No to the UAC prompt is an answer, not an error.</summary>
    Task StartUpdateAsync(string version) => OnceAsync(Updating, async () =>
    {
        var installed = Installed;
        string? problem = null;
        ShowWindow(UpdateView.Asking(installed, version));
        try
        {
            if (!TrayVersion.IsPackageVersion(version))
            {
                problem = "This version cannot be installed from here: see its release page.";
            }
            else if (await FindProblemAsync(Path.GetDirectoryName(LaunchCommand.AppProgram(paths.Root))!, LaunchCommand.AppProgram(paths.Root)) is { } why)
            {
                problem = $"The update was not started: {why}. Install the new version from its release page.";
            }
            else if (await StartAsync(LaunchCommand.Update(paths.Root, version)) is { } program)
            {
                update = new(program, version, platform.Now, TimeSpan.FromHours(2));
                pendingSaid = version;      // that it is not set up yet is what the update is about to change
                Model = model with { Updating = version };
                CloseWindow();
                WaitingChanged?.Invoke();
                return;
            }
        }
        catch (Exception ex) when (ex is System.ComponentModel.Win32Exception or IOException)
        {
            problem = $"The update could not be started: {ex.Message}";
        }

        if (window is not null)
        {
            ShowWindow(UpdateView.Available(installed, version, problem), () => StartUpdateAsync(version));
        }
    });

    /// <summary>The update ended: its own window said how, or setup's window goes on.</summary>
    Task CompleteUpdateAsync()
    {
        if (update is not { } u || !u.Over(platform.Now))
        {
            return Task.CompletedTask;
        }

        update = null;
        u.Dispose();
        Model = model with { Updating = null };
        WaitingChanged?.Invoke();
        LoadSettings();
        return UpdatePendingAsync();
    }

    /// <summary>The Windows Installer package only brings the setup files. When it is newer than the collector (a silent install,
    /// or setup closed or cancelled), the menu offers to finish, and a balloon says so once per tray start.</summary>
    async Task UpdatePendingAsync()
    {
        var installed = Model.Settings?.Version;
        var pending = await platform.Slow(() =>
        {
            try
            {
                return PendingSetup.Find(installed, platform.InstalledPackage);
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Security.SecurityException)
            {
                return null;      // not known: nothing to offer
            }
        });
        var before = Model.Pending;
        if (pending != before)
        {
            Model = model with { Pending = pending };
            if (pending is not null && pending.Version != before?.Version && memory.Latest is { Length: > 0 } latest)
            {
                ShowUpdate(latest, remembered: true);      // 'Update available' may be this version
            }
        }

        if (pending is not null && pendingSaid != pending.Version && window is null && update is null && !platform.IsQuiet)
        {
            pendingSaid = pending.Version;
            Balloon(10000, "wintelefluxana", $"Version {pending.Version} is on this PC, but not set up yet: collection still runs version {Model.Version}. Choose '{TrayView.FinishText(pending.Version)}' in this menu.", Severity.Information, isUpdate: true);
        }
    }

    public Task FinishUpdateAsync() => OnceAsync("package", async () =>
    {
        if (Model.Pending is not { } pending)
        {
            return;
        }

        // The package's own setup window when it has the app; the script else.
        var program = LaunchCommand.AppProgram(pending.Folder);
        var hasApp = File.Exists(program);
        if (await FindProblemAsync(pending.Folder, hasApp ? program : pending.OpenSetup) is { } why)
        {
            ui.Message($"Setup was not started: {why}.\n\nRepair or reinstall the wintelefluxana package.", Severity.Warning);
            return;
        }

        if (await StartAsync(hasApp ? LaunchCommand.SetupWindow(program, pending.Folder, "upgrade") : LaunchCommand.PackageSetup(pending)) is { } setup)
        {
            setup.Dispose();
            CloseWindow();
        }
    });

    // ---------------------------------------------------------------- the installer, as administrator

    /// <summary>The settings window, as administrator.</summary>
    public Task OpenSettingsAsync() => OnceAsync("setup", async () =>
    {
        var folder = Model.Settings?.SetupFolder;
        var (command, problem) = await platform.Slow(() => LaunchCommand.FindSettingsWindow(paths.Root, folder, platform.FindPathProblem));
        if (command is null)
        {
            CannotStartSetup(problem);
            return;
        }

        (await StartAsync(command))?.Dispose();
    });

    public Task RescanHardwareAsync() => ui.Ask("Scans this PC's hardware again (after adding or changing a GPU, a WireView, a fan controller...) "
        + "and rebuilds its dashboards with the panels for every device found, as administrator. Collection is not interrupted.\n\n"
        + "With your own Grafana, they are sent there when the install has a saved Grafana token; otherwise the window says which files to import.")
        ? StartSetupAsync("rescan-hardware.ps1", "") : Task.CompletedTask;

    Task StartSetupAsync(string script, string arguments) => OnceAsync("setup", async () =>
    {
        var folder = Model.Settings?.SetupFolder;
        var why = folder is null ? "no installer folder is recorded" : await FindProblemAsync(folder, Path.Combine(folder, script));
        if (why is not null)
        {
            CannotStartSetup(why);
            return;
        }

        (await StartAsync(LaunchCommand.Setup(folder!, script, arguments)))?.Dispose();
    });

    void CannotStartSetup(string why) => ui.Message(LaunchCommand.CannotStartSetup(why), Severity.Warning);

    /// <summary>Only a script that only administrators can change is started as administrator.</summary>
    Task<string?> FindProblemAsync(string folder, string script) => platform.Slow(() => LaunchCommand.Problem(folder, script, platform.FindPathProblem));

    Task<IStartedProgram?> StartAsync(LaunchCommand command) => platform.Slow(() => platform.Start(command));

    /// <summary>One UAC prompt for a second click on the same item, not two.</summary>
    async Task OnceAsync(string what, Func<Task> action)
    {
        if (!starting.Add(what))
        {
            return;
        }

        try
        {
            await action();
        }
        finally
        {
            starting.Remove(what);
        }
    }

    // ---------------------------------------------------------------- pause and resume: Set-Collection.ps1

    public Task PauseOrResumeAsync() => OnceAsync("collection", async () =>
    {
        if (collection is not null)
        {
            return;
        }

        var pause = !Model.Paused;
        if (pause && Model.Benchmark is { Active: true, Running: { } session })
        {
            ui.Message($"A benchmark is running ({session.Name}): stop it before pausing collection, or it would have no data.", Severity.Warning);
            return;
        }

        if (await FindProblemAsync(paths.TrayFolder, LaunchCommand.CollectionScript(paths.TrayFolder)) is { } why)
        {
            ui.Message($"Collection cannot be paused or resumed from here: {why}. See docs/tray.md.", Severity.Warning);
            return;
        }

        if (await StartAsync(LaunchCommand.Collection(paths.TrayFolder, pause)) is { } program)
        {
            collection = new(program, new CollectionAction(pause), platform.Now, TimeSpan.FromMinutes(3));
            Model = model with { CollectionAction = collection.What };
            WaitingChanged?.Invoke();
        }
    });

    async Task CompleteCollectionAsync()
    {
        if (collection is not { } c || !c.Over(platform.Now))
        {
            return;
        }

        collection = null;
        var code = c.Program.ExitCode;
        c.Dispose();
        Model = model with { CollectionAction = null };
        WaitingChanged?.Invoke();
        if (code is not (null or 0))
        {
            var action = c.What.Pause ? "Pause" : "Resume";
            ui.Message($@"{action} did not complete (exit code {code}). Run scripts\Set-Collection.ps1 -Action {action} from an elevated PowerShell to see why.", Severity.Warning);
        }

        await UpdateHealthAsync();
    }

    // ---------------------------------------------------------------- benchmarks: Invoke-TrayBenchmark.ps1

    /// <summary>The sessions are files, so the menu always shows what is on disk.</summary>
    async Task UpdateBenchmarkAsync()
    {
        var sessions = Places.Sessions.ToList();
        var state = await platform.Slow(() => BenchmarkState.Read(sessions, platform.BootTime));
        Model = model with { Benchmark = state };
    }

    /// <summary>Starts one, stops the running one, or finishes the one a restart cut short.</summary>
    public Task BenchmarkItemAsync() => OnceAsync("benchmark item", async () =>
    {
        await UpdateBenchmarkAsync();
        if (Model.Benchmark.Running is not null)
        {
            await RunBenchmarkAsync(null, Model.Benchmark.Interrupted ? "interrupted" : null);
            return;
        }

        if (Model.Paused)
        {
            ui.Message("Collection is paused: resume it first, or the benchmark would have no data.", Severity.Warning);
            return;
        }

        if (ui.AskBenchmark(memory.Benchmark with { CapturesFrames = Model.Settings?.CapturesFrames ?? paths.HasPresentMon }) is { } request)
        {
            askGameOf = null;      // whatever was left to ask about the last one
            memory.SaveBenchmark(request);
            await RunBenchmarkAsync(request, null);
        }
    });

    public Task CancelBenchmarkAsync() => RunBenchmarkAsync(null, "aborted");

    /// <summary>The last benchmark's recorded programs, to have another one measured.</summary>
    public Task ChangeGameAsync() => OnceAsync("game", async () =>
    {
        await UpdateBenchmarkAsync();
        if (Model.Benchmark is { Running: null, Choice: { } choice } && benchmark is null)
        {
            askGameOf = null;
            if (ui.AskGame(choice) is { } app && app != choice.Used)
            {
                await RunBenchmarkAsync(LaunchCommand.BenchmarkProgram(paths.TrayFolder, choice, app, platform.Sid), new(false, platform.Now, 0) { Choosing = true }, 0);
            }
        }
    });

    /// <summary>A benchmark ended while a game filled the screen: the question waits until it no longer does.</summary>
    Task AskGameWhenQuietIsOverAsync()
    {
        if (askGameOf is not { } session || platform.IsQuiet)
        {
            return Task.CompletedTask;
        }

        askGameOf = null;
        return Model.Benchmark.Choice?.Session == session ? ChangeGameAsync() : Task.CompletedTask;
    }

    Task RunBenchmarkAsync(BenchmarkRequest? start, string? status) => RunBenchmarkAsync(LaunchCommand.Benchmark(paths.TrayFolder, start, status, platform.Sid),
        new(start is not null, platform.Now, start?.DelaySeconds ?? 0) { Aborting = status == "aborted" }, (start?.DurationSeconds ?? 0) + (start?.DelaySeconds ?? 0));

    /// <param name="seconds">How long the action takes by itself: a timed session's process waits for its length.</param>
    Task RunBenchmarkAsync(LaunchCommand command, BenchmarkAction action, int seconds) => OnceAsync("benchmark", async () =>
    {
        if (benchmark is { } running && !running.Program.HasExited && (running.What.Starting == action.Starting || action.Choosing))
        {
            if (action.Choosing)
            {
                ui.Message("A benchmark is starting or stopping: choose the other game again when it is done.");
            }

            return;
        }

        if (await FindProblemAsync(paths.TrayFolder, LaunchCommand.BenchmarkScript(paths.TrayFolder)) is { } why)
        {
            ui.Message($"Benchmarks cannot be run from here: {why}. Use Start-Benchmark.ps1 / Stop-Benchmark.ps1 (docs/benchmarks.md).", Severity.Warning);
            return;
        }

        if (await StartAsync(command) is { } program)
        {
            benchmark?.Dispose();
            benchmark = new(program, action with { Started = platform.Now }, platform.Now, TimeSpan.FromMinutes(5) + TimeSpan.FromSeconds(seconds));
            Model = model with { BenchmarkAction = benchmark.What };
            WaitingChanged?.Invoke();
            await UpdateBenchmarkAsync();
        }
    });

    async Task CompleteBenchmarkAsync()
    {
        if (benchmark is not { } b)
        {
            return;
        }

        if (!b.Over(platform.Now))
        {
            if (b.What.Starting && Model.Benchmark.Running is null)
            {
                Model = model;      // the countdown
            }

            return;
        }

        benchmark = null;
        var (exited, code) = (b.Program.HasExited, b.Program.ExitCode);
        b.Dispose();
        Model = model with { BenchmarkAction = null };
        WaitingChanged?.Invoke();
        var files = Places.Outcomes.ToList();
        var failure = b.What.Choosing ? "The other game was not measured, and the result is as it was" : $"The benchmark did not {(b.What.Starting ? "start" : "stop")}";
        var outcome = await platform.Slow(() => BenchmarkOutcome.Read(files, b.Started));
        await UpdateBenchmarkAsync();
        switch (outcome)
        {
            case { Ok: false } failed:
                ui.Message($"{failure}: {failed.Message}", Severity.Warning);
                break;
            case null when exited && code is not (null or 0):
                ui.Message($"{failure} (exit code {code}). See docs/tray.md.", Severity.Warning);
                break;
            case { Ok: true } done when !done.Message.StartsWith("Benchmark started", StringComparison.OrdinalIgnoreCase):
                await ShowResultAsync(done, ask: !b.What.Choosing && !b.What.Aborting);
                break;
        }
    }

    /// <summary>The result; with more than one recorded program, as the question which of them it should be about.</summary>
    async Task ShowResultAsync(BenchmarkOutcome done, bool ask)
    {
        var choice = Model.Benchmark.Choice is { } c && c.Session == done.Session ? c : null;
        if (choice is not null && memory.Benchmark.Game is { Length: > 0 } named && !named.Equals(choice.Used, StringComparison.OrdinalIgnoreCase))
        {
            memory.ForgetGame();
        }

        if (ask && choice is not null)
        {
            askGameOf = choice.Session;
            await AskGameWhenQuietIsOverAsync();
        }
        else if (!platform.IsQuiet)
        {
            Balloon(10000, "wintelefluxana benchmark", done.Message, Severity.Information);
        }
    }

    // ---------------------------------------------------------------- diagnostics: Invoke-TrayExport.ps1

    public Task ExportLast30MinutesAsync() => ExportAsync(new("Export the last 30 minutes", ExportRequest.Last30Minutes, "30 minutes ago", "now"));

    public Task ExportCustomRangeAsync() => ExportAsync(new("Export diagnostics", ExportRequest.Custom, "1 hour ago", "now"));

    public Task ExportCrashAsync(CrashEvent crash)
    {
        var (start, end) = crash.Window(platform.Now.LocalDateTime);
        static string Text(DateTime t) => t.ToString("yyyy-MM-dd HH:mm:ss", System.Globalization.CultureInfo.InvariantCulture);
        return ExportAsync(new("Export around a crash", ExportRequest.Crash, Text(start), Text(end)));
    }

    /// <summary>The window is chosen here; the export runs as administrator, because reading InfluxDB needs the collector's
    /// credentials, in the administrators-only diagnostics folder. This program then copies the checked ZIP.</summary>
    Task ExportAsync(ExportQuestion question) => OnceAsync("export", async () =>
    {
        if (export is not null)
        {
            ui.Message("An export is running: wait for it to finish.");
            return;
        }

        if (await FindProblemAsync(paths.TrayFolder, LaunchCommand.ExportScript(paths.TrayFolder)) is { } why)
        {
            ui.Message($@"Diagnostics cannot be exported from here: {why}. Use scripts\Export-Diagnostics.ps1 (docs/tray.md).", Severity.Warning);
            return;
        }

        if (ui.AskExport(question) is { } request && await StartAsync(LaunchCommand.Export(paths.TrayFolder, request, platform.Sid)) is { } program)
        {
            export = new(program, request, platform.Now, TimeSpan.FromMinutes(60));
            Model = model with { Exporting = true };
            WaitingChanged?.Invoke();
        }
    });

    async Task CompleteExportAsync()
    {
        if (export is not { } e || !e.Over(platform.Now))
        {
            return;
        }

        export = null;
        e.Dispose();
        Model = model with { Exporting = false };
        WaitingChanged?.Invoke();
        if (Model.Settings?.DataRoot is not { } dataRoot || await platform.Slow(() => ExportOutcome.Read(dataRoot, e.What.Id)) is not { Ok: true } outcome)
        {
            return;      // cancelled, or the export's own window shows why and waits
        }

        string copy;
        try
        {
            copy = await platform.Slow(() => outcome.CopyTo(paths.ExportFolder, dataRoot));
        }
        catch (Exception ex) when (ex is IOException or InvalidDataException or UnauthorizedAccessException or ArgumentException)
        {
            ui.Message($"The export was made, but could not be copied to your exports folder: {ex.Message}", Severity.Warning);
            return;
        }

        if (ui.Ask($"{outcome.Message}.\n\n{Path.GetFileName(copy)}\n\nShow it in File Explorer?", yesNo: true))
        {
            (await StartAsync(LaunchCommand.ShowFile(copy)))?.Dispose();
        }
    }

    public async Task OpenExportsAsync()
    {
        Directory.CreateDirectory(paths.ExportFolder);
        (await StartAsync(LaunchCommand.ShowFolder(paths.ExportFolder)))?.Dispose();
    }

    /// <summary>The crash menu opens.</summary>
    public async Task ListCrashesAsync() => ui.ShowCrashes(await platform.Slow(platform.ReadCrashes));

    public void Exit() => ui.Exit();
}
