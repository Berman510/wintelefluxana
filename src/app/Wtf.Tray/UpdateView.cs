namespace Wtf.Tray;

/// <summary>What the update window shows now.</summary>
/// <param name="Close">The button that closes the window, which Esc and the X do too.</param>
internal sealed record UpdateView(string Heading, string Text, string Close = "Close")
{
    /// <summary>What went wrong, or what is in the way.</summary>
    public string? Problem { get; init; }

    /// <summary>The release the window is about: its page is a link.</summary>
    public string? ReleaseVersion { get; init; }

    /// <summary>Something is under way.</summary>
    public bool Busy { get; init; }

    /// <summary>How much of it is done, when that is known.</summary>
    public int? Percent { get; init; }

    /// <summary>The button that goes on; null without one.</summary>
    public string? Action { get; init; }

    public bool ActionEnabled { get; init; } = true;

    /// <summary>False while Windows Installer works: stopping it halfway helps nobody.</summary>
    public bool CanClose { get; init; } = true;

    // ---------------------------------------------------------------- the tray's: is there an update?

    public static UpdateView Checking(string installed) => new("Checking for updates", $"Asking GitHub for the newest release. Installed version: {installed}.") { Busy = true };

    public static UpdateView Current(string installed, string latest) => new("You have the latest release",
        TrayVersion.Compare(installed, latest) == 0 ? $"Version {installed} is installed, and there is no newer one." : $"Version {installed} is installed. The newest release is {latest}.");

    public static UpdateView Available(string installed, string version, string? problem = null) => new($"Version {version} is available",
        $"Installed version: {installed}\nNew version: {version}\n\nUpdate asks for administrator rights, downloads the new version from GitHub, checks who signed it, and installs it with your settings. "
            + "Your history stays.", "Cancel")
    { ReleaseVersion = version, Action = "Update", Problem = problem };

    /// <summary>The UAC prompt is open.</summary>
    public static UpdateView Asking(string installed, string version) => Available(installed, version) with { ActionEnabled = false, Busy = true };

    /// <param name="problem">Why GitHub could not be asked; the update that is here can be finished without it.</param>
    public static UpdateView Pending(string installed, PendingSetup pending, string? problem = null) => new($"Version {pending.Version} is not set up yet",
        $"Its setup files are on this PC already, so nothing has to be downloaded. Until setup has run, collection still runs version {installed}.", "Cancel")
    { ReleaseVersion = pending.Version, Action = "Finish the update", Problem = problem };

    public static UpdateView NotComparable(string installed, string latest) => new("The versions could not be compared", $"Installed version: {installed}. Newest release: {latest}.") { Action = TryAgain };

    public static UpdateView CheckFailed(string installed, string problem) => new("Could not check for updates", $"Installed version: {installed}.") { Problem = problem, Action = TryAgain };

    // ---------------------------------------------------------------- the update's, as administrator

    public const string TryAgain = "Try again";

    public static UpdateView Of(string version, UpdateProgress progress) => progress.Phase switch
    {
        UpdatePhase.Preparing => new($"Updating to version {version}", "Looking at this PC.", "Cancel") { Busy = true },
        UpdatePhase.Downloading => new($"Downloading version {version}", progress.Percent is { } done ? $"{done}% of the download from GitHub is here." : "Asking GitHub for the download.", "Cancel")
        { Busy = true, Percent = progress.Percent },
        UpdatePhase.Checking => new("Checking the download", "Is it complete, signed by wintelefluxana's publisher, and the version that was asked for?", "Cancel") { Busy = true },
        UpdatePhase.Installing => new($"Installing version {version}", "Windows Installer puts the new setup files in place. This takes about a minute and cannot be stopped.") { Busy = true, CanClose = false },
        _ => new($"Starting setup of version {version}", "Its setup window does the rest.") { Busy = true, CanClose = false },
    };

    public static UpdateView Cancelling(string version) => new($"Updating to version {version}", "Stopping, and removing what was downloaded.") { Busy = true, CanClose = false };

    /// <summary>An update that did not get to the end: why, what state the PC is in, and what to do.</summary>
    public static UpdateView Of(string version, UpdateResult result)
    {
        var runs = result.Installed is { } installed ? $"collection still runs version {installed}" : "the installed version was not changed";
        var finish = $"choose '{TrayView.FinishText(version)}' in the tray's menu, or open 'wintelefluxana setup' in the Start menu";
        return result switch
        {
            { End: UpdateEnd.RestartWanted } => new("Windows has to restart first",
                $"The setup files of version {version} are installed, but Windows can only use all of them after a restart. Until the update is finished, {runs}.\n\nRestart this PC, then {finish}."),
            { PackageInPlace: true } => new("The update is not finished",
                $"The setup files of version {version} are on this PC, but setup did not start: {runs}.\n\nTo finish, choose Try again here. Or {finish}.") { Problem = result.Problem, Action = TryAgain },
            _ => new("The update was not installed", $"Nothing was installed: {runs}.") { Problem = result.Problem, Action = TryAgain },
        };
    }
}
