using System.ComponentModel;

namespace Wtf.Tray;

/// <summary>What <c>wintelefluxana.exe open</c> runs, which is the entry in the Start menu: the tray icon when it is not there, then the
/// settings window as the tray's Settings opens it.</summary>
public static class OpenEntry
{
    /// <summary>0: done, or answered with No; 1: the settings could not be opened; 2: arguments not understood.</summary>
    /// <param name="showWindow">Brings a settings window that is open to the front; false when there is none.</param>
    /// <param name="findSettings">Opens the settings on an install without the tray, whose setup folder is not in a tray.json.</param>
    public static int Run(string[] args, Func<bool> showWindow, Func<int> findSettings)
    {
        ArgumentNullException.ThrowIfNull(args);
        if (args.Length > 0)
        {
            return 2;
        }

        using var platform = new WindowsPlatform();
        return new Opener(TrayPaths.Installed(AppContext.BaseDirectory), platform)
        {
            Elevated = Environment.IsPrivilegedProcess,
            TrayRuns = () => SingleInstance.IsTaken(TrayEntry.InstanceName),
            Warn = text => MessageBox.Show(text, "wintelefluxana", MessageBoxButtons.OK, MessageBoxIcon.Warning),
            ShowWindow = showWindow,
            FindSettings = findSettings,
        }.Run();
    }
}

/// <summary>The same without Windows: what is started, and when.</summary>
internal sealed class Opener(TrayPaths paths, ITrayPlatform platform)
{
    /// <summary>The tray never runs as administrator, and would be started so.</summary>
    public bool Elevated { get; init; }

    public required Func<bool> TrayRuns { get; init; }

    public required Action<string> Warn { get; init; }

    public required Func<bool> ShowWindow { get; init; }

    public required Func<int> FindSettings { get; init; }

    public int Run()
    {
        var settings = ReadSettings();
        StartTray();
        // An open window has its administrator rights already: no question from Windows for it.
        if (ShowWindow())
        {
            return 0;
        }

        if (settings?.SetupFolder is not { } folder)
        {
            return FindSettings();
        }

        var (command, problem) = LaunchCommand.FindSettingsWindow(paths.Root, folder, platform.FindPathProblem);
        if (command is null)
        {
            Warn(LaunchCommand.CannotStartSetup(problem));
            return 1;
        }

        try
        {
            platform.Start(command)?.Dispose();
        }
        catch (System.ComponentModel.Win32Exception ex)
        {
            Warn(LaunchCommand.CannotStartSetup(ex.Message));      // Windows, a policy or an antivirus refused it
            return 1;
        }

        return 0;
    }

    /// <summary>For whoever asks: also an account the tray does not start for by itself. Not when the install has no tray.</summary>
    void StartTray()
    {
        var program = LaunchCommand.AppProgram(paths.Root);
        if (Elevated || !File.Exists(paths.SettingsFile) || !File.Exists(program) || TrayRuns())
        {
            return;
        }

        try
        {
            platform.Start(LaunchCommand.Tray(program))?.Dispose();
        }
        catch (Win32Exception ex)
        {
            Warn($"The tray icon could not be started: {ex.Message}");      // the settings may still open
        }
    }

    TraySettings? ReadSettings()
    {
        try
        {
            return TraySettings.Read(paths.SettingsFile);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Text.Json.JsonException)
        {
            return null;
        }
    }
}
