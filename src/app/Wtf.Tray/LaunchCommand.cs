namespace Wtf.Tray;

/// <summary>A program the tray starts. The tray itself is never elevated: what needs administrator rights is this program's
/// setup window, or one of the installed PowerShell scripts with Windows' own powershell.exe, through the UAC prompt. No
/// secret is ever part of it.</summary>
internal sealed record LaunchCommand(string File, string Arguments)
{
    /// <summary>Through the UAC prompt.</summary>
    public bool AsAdministrator { get; init; }

    /// <summary>Without a window.</summary>
    public bool Hidden { get; init; }

    public string? WorkingFolder { get; init; }

    /// <summary>Windows PowerShell by its full path, never what a search path finds.</summary>
    public static string PowerShell => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe");

    static string Explorer => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe");

    /// <summary>Set-Collection.ps1: pause or resume.</summary>
    public static LaunchCommand Collection(string trayFolder, bool pause) => new(PowerShell,
        $"-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File {Quote(CollectionScript(trayFolder))} -Action {(pause ? "Pause" : "Resume")}")
    { AsAdministrator = true, Hidden = true };

    /// <summary>Invoke-TrayBenchmark.ps1. The request is base64: nothing in it to quote.</summary>
    /// <param name="status">With a stop: <c>aborted</c> or <c>interrupted</c>; null for a completed one.</param>
    /// <param name="sid">Whose tray asks: the tray for every user acts for this account.</param>
    public static LaunchCommand Benchmark(string trayFolder, BenchmarkRequest? start, string? status, string sid) =>
        Benchmark(trayFolder, start is null ? "Stop" : "Start", (start is null ? "" : $" -Request {start.Encode()}") + (status is null ? "" : $" -Status {status}"), sid);

    /// <summary>Invoke-TrayBenchmark.ps1, to measure another program a finished benchmark recorded.</summary>
    public static LaunchCommand BenchmarkProgram(string trayFolder, BenchmarkChoice choice, string app, string sid) =>
        Benchmark(trayFolder, "Choose", $" -Request {choice.Encode(app)}", sid);

    static LaunchCommand Benchmark(string trayFolder, string action, string more, string sid) => new(PowerShell,
        $"-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File {Quote(BenchmarkScript(trayFolder))} -Action {action}{more} -User {sid}")
    { AsAdministrator = true, Hidden = true };

    /// <summary>Invoke-TrayExport.ps1, in a window that shows the progress.</summary>
    public static LaunchCommand Export(string trayFolder, ExportRequest request, string sid) => new(PowerShell,
        $"-NoProfile -ExecutionPolicy Bypass -File {Quote(ExportScript(trayFolder))} -Request {request.Encode()} -User {sid}")
    { AsAdministrator = true };

    /// <summary>A script of the setup folder, through Invoke-TrayAction.ps1: its window closes by itself when the script worked,
    /// and stays open when it failed or has something to read. A setup folder from before that script keeps it open.</summary>
    public static LaunchCommand Setup(string setupFolder, string script, string arguments)
    {
        var action = Path.Combine(setupFolder, @"scripts\Invoke-TrayAction.ps1");
        var run = System.IO.File.Exists(action) ? $"-File {Quote(action)} -Script {script}" : $"-NoExit -File {Quote(Path.Combine(setupFolder, script))}";
        return new(PowerShell, $"-NoProfile -ExecutionPolicy Bypass {run}{(arguments.Length > 0 ? " " + arguments : "")}")
        { AsAdministrator = true, WorkingFolder = setupFolder };
    }

    /// <summary>The setup window for a setup folder, at one of its actions (<c>upgrade</c>).</summary>
    /// <param name="program">wintelefluxana.exe, of the setup folder where it has one.</param>
    public static LaunchCommand SetupWindow(string program, string setupFolder, string start) => Window(program, "setup", setupFolder, $" --start {start}");

    /// <summary>The setup window of a new package, which upgrades with the recorded settings without asking first. From a program that has
    /// administrator rights: no UAC prompt.</summary>
    public static LaunchCommand RunUpgrade(string program, string setupFolder) => Window(program, "setup", setupFolder, " --start upgrade --now") with { AsAdministrator = false };

    /// <summary>The update to a version, as administrator, by the installed program: the package it installs replaces the setup folder, not
    /// the one this runs from. The version is all it is told.</summary>
    /// <param name="root">The install folder.</param>
    public static LaunchCommand Update(string root, string version) => TrayVersion.IsPackageVersion(version)
        ? new(AppProgram(root), $"update --version {version}") { AsAdministrator = true, WorkingFolder = Environment.SystemDirectory }
        : throw new ArgumentException($"Not a version: {version}", nameof(version));

    /// <summary>The tray itself, as this user. Its working folder is Windows' own, for the same reason as the windows'.</summary>
    public static LaunchCommand Tray(string program) => new(program, "tray") { WorkingFolder = Environment.SystemDirectory };

    /// <summary>The settings window of an install, as administrator, or why it is not started: only what only administrators can change
    /// is. From the setup folder when that has the app: an install can then replace the installed app, which it could not while a
    /// window ran from there. Slow.</summary>
    /// <param name="findProblem"><see cref="PathTrust.FindProblem"/>.</param>
    public static (LaunchCommand? Command, string Problem) FindSettingsWindow(string root, string? setupFolder, Func<string, string?> findProblem)
    {
        if (setupFolder is null)
        {
            return (null, "no installer folder is recorded");
        }

        var program = AppProgram(setupFolder);
        var why = Problem(setupFolder, Path.Combine(setupFolder, "install.ps1"), findProblem);
        if (why is null && !System.IO.File.Exists(program))
        {
            program = AppProgram(root);
            why = Problem(Path.GetDirectoryName(program)!, program, findProblem);
        }

        return why is null ? (SettingsWindow(program, setupFolder), "") : (null, why);
    }

    /// <summary>Why a program of a folder is not started as administrator; null when it can be.</summary>
    public static string? Problem(string folder, string file, Func<string, string?> findProblem)
    {
        try
        {
            return findProblem(folder) ?? (System.IO.File.Exists(file) ? null : $"{file} is missing");
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return $"{folder} could not be checked ({ex.Message})";
        }
    }

    public static string CannotStartSetup(string why) =>
        $"The installer cannot be started from here: {why}.\n\nTo change settings, open PowerShell as administrator and run install.ps1 again "
            + @"(for example .\install.ps1 -Interactive) from the folder you installed from. See docs/tray.md.";

    /// <summary>The settings window, which applies with the installer of a setup folder.</summary>
    /// <param name="program">wintelefluxana.exe, of the setup folder where it has one.</param>
    public static LaunchCommand SettingsWindow(string program, string setupFolder) => Window(program, "settings", setupFolder, "");

    /// <summary>Its working folder is Windows' own: an install may have to rename the setup folder.</summary>
    static LaunchCommand Window(string program, string mode, string setupFolder, string more) =>
        new(program, $"{mode} --setup-dir {Quote(Path.TrimEndingDirectorySeparator(setupFolder))}{more}")
        { AsAdministrator = true, WorkingFolder = Environment.SystemDirectory };

    /// <summary>The app's program in a setup or install folder.</summary>
    public static string AppProgram(string folder) => Path.Combine(folder, @"app\wintelefluxana.exe");

    /// <summary>The setup of a package without the app. Not elevated: the script checks the package again and asks for administrator rights
    /// itself, as the Start menu entry does.</summary>
    public static LaunchCommand PackageSetup(PendingSetup pending) => new(PowerShell, $"-NoProfile -ExecutionPolicy Bypass -File {Quote(pending.OpenSetup)}") { Hidden = true };

    public static LaunchCommand ShowFolder(string folder) => new(Explorer, Quote(folder));

    public static LaunchCommand ShowFile(string file) => new(Explorer, $"/select,{Quote(file)}");

    public static string CollectionScript(string trayFolder) => Path.Combine(trayFolder, "Set-Collection.ps1");

    public static string BenchmarkScript(string trayFolder) => Path.Combine(trayFolder, "Invoke-TrayBenchmark.ps1");

    public static string ExportScript(string trayFolder) => Path.Combine(trayFolder, "Invoke-TrayExport.ps1");

    // Paths cannot hold a quote; one that does is not a path.
    static string Quote(string path) => path.Contains('"', StringComparison.Ordinal) ? throw new ArgumentException($"Not a path: {path}", nameof(path)) : $"\"{path}\"";
}
