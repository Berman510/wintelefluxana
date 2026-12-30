using System.Text.RegularExpressions;

namespace Wtf.Core;

/// <summary>Which programs count as games, for the tray and for the collector's own frame readings.</summary>
public static class GamePrograms
{
    /// <summary>Programs whose frames the dashboards leave out: they draw, but are not games. The same list as in Tray.psm1 and
    /// HardwareProfile.psm1 (a test compares them). Regular expressions, without ".exe".</summary>
    public static readonly IReadOnlyList<string> NotGames =
    [
        "dwm", "explorer", "ApplicationFrameHost", "ShellHost", "SearchHost", "StartMenuExperienceHost", "LockApp", "SystemSettings",
        "TextInputHost", "smartscreen", "backgroundTaskHost", "StoreDesktopExtension", "csrss", "audiodg", "WindowsTerminal", "powershell", "pwsh",
        "firefox", "chrome", "msedge", "msedgewebview2", "opera", "brave", "vivaldi", "Discord", "Slack", "Teams", "ms-teams", "Spotify", "Code", "claude",
        "1Password", "steamwebhelper", "Steam", "EpicWebHelper", "EpicGamesLauncher", @"Battle\.net", "EADesktop", "EACefSubProcess", "Link2EA",
        "Launcher", "REDlauncher", "SocialClubHelper", "RockstarService", "GalaxyClient", "UbisoftConnect", "upc", "Overwolf", "obs64",
        "lghub", "lghub_software_manager", "iCUE", "SignalRgb", "FanControl", "HWiNFO64", "MSIAfterburner", "RTSS", "RadeonSoftware",
        "NVIDIA App", "NVIDIA Overlay", "aquasuite", "vlc", "mpc-hc64", "CrashReportClient", "Vortex",
    ];

    static readonly Regex NotGame = new($"^({string.Join('|', NotGames)})$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

    /// <summary>Whether a program's frames may be a game's.</summary>
    /// <param name="name">The program's name, without ".exe".</param>
    public static bool MayBeGame(string name)
    {
        ArgumentNullException.ThrowIfNull(name);
        return name.Length > 0 && !NotGame.IsMatch(name);
    }

    /// <summary>The same list as file names ("Battle.net.exe"), as PresentMon's <c>--exclude</c> takes them.</summary>
    public static IEnumerable<string> NotGameFiles() => NotGames.Select(n => Regex.Replace(n, @"\\(.)", "$1") + ".exe");

    /// <summary>A program's file name without ".exe".</summary>
    public static string WithoutExe(string file)
    {
        ArgumentNullException.ThrowIfNull(file);
        return file.EndsWith(".exe", StringComparison.OrdinalIgnoreCase) ? file[..^4] : file;
    }
}
