using System.Diagnostics;
using System.Text.RegularExpressions;
using Wtf.Core;

namespace Wtf.Tray;

/// <summary>What says whether HWiNFO records the game's frames under the game's name.</summary>
/// <param name="Label">The program HWiNFO's PresentMon sensor names, without .exe.</param>
/// <param name="ProcessId">The program in front.</param>
/// <param name="Name">Its name.</param>
/// <param name="Gpu">Its share of the GPU in percent; null when not measured.</param>
/// <param name="LabelGpu">The share of the program HWiNFO names.</param>
internal sealed record FrameFact(string Label, int ProcessId, string Name, double? Gpu, double LabelGpu)
{
    /// <summary>The program the PresentMon sensor names, or null without that sensor.</summary>
    public static string? LabelOf(IEnumerable<HwinfoReading> readings) =>
        readings.Select(r => Regex.Match(r.SensorName, @"^PresentMon \[(.+?)(\.exe)?\]$", RegexOptions.IgnoreCase)).FirstOrDefault(m => m.Success)?.Groups[1].Value;

    /// <summary>The GPU is only measured when the names differ and the one in front may be a game.</summary>
    public static FrameFact From(string label, int processId, string name, Func<IReadOnlyDictionary<int, double>> gpuShare, Func<string, IEnumerable<int>> processesNamed)
    {
        if (name.Length == 0 || SameProgram(name, label) || !GameNames.MayBeGame(name))
        {
            return new FrameFact(label, processId, name, null, 0);
        }

        var share = gpuShare();
        return new FrameFact(label, processId, name, share.GetValueOrDefault(processId), processesNamed(label).Sum(id => share.GetValueOrDefault(id)));
    }

    public static bool SameProgram(string a, string b) => string.Equals(a, b, StringComparison.OrdinalIgnoreCase);
}

/// <summary>Whether a game's frames are recorded under another program's name (seen with HWiNFO 8.70: a game's frames stayed
/// under "powershell.exe" for hours, and the Gaming panels leave that out). The same rules as Update-TrayFrameState
/// (Tray.psm1).</summary>
internal sealed record FrameState(int Count, int ProcessId, string Game, string Label, string Problem)
{
    public const int Checks = 3;

    public static readonly FrameState None = new(0, 0, "", "", "");

    /// <summary>Suspicious: the program in front is no desktop app and keeps the GPU busy, while the program HWiNFO names does
    /// not use it, so it cannot be the one drawing. Said after <see cref="Checks"/> checks in a row; it then holds, also with
    /// another window in front, until HWiNFO names the game or the game has ended. Never for dwm: Windows' own compositor is
    /// named whenever nothing else is.</summary>
    /// <param name="fact">Null when it could not be read.</param>
    /// <param name="gameRuns">Whether the game this state is about still runs.</param>
    public FrameState Next(FrameFact? fact, bool gameRuns = true)
    {
        if (Problem.Length > 0)
        {
            return !gameRuns || (fact is not null && FrameFact.SameProgram(fact.Label, Game)) ? None : this;
        }

        if (fact is null || fact.Name.Length == 0 || FrameFact.SameProgram(fact.Label, fact.Name) || FrameFact.SameProgram(fact.Label, "dwm")
            || fact.Gpu is null or < 30 || fact.LabelGpu >= 5)
        {
            return None;
        }

        var n = ProcessId == fact.ProcessId && FrameFact.SameProgram(Label, fact.Label) ? Count + 1 : 1;
        return new FrameState(n, fact.ProcessId, fact.Name, fact.Label,
            n >= Checks ? $"restart HWiNFO: it records {fact.Name}'s frames as {fact.Label}" : "");
    }
}

internal static class GameNames
{
    /// <summary>Programs whose frames the dashboards leave out: they draw, but are not games. The same list as in Tray.psm1 and
    /// HardwareProfile.psm1 (a test compares them). Regular expressions, without ".exe".</summary>
    public static readonly string[] NotGames =
    [
        "dwm", "explorer", "ApplicationFrameHost", "ShellHost", "SearchHost", "StartMenuExperienceHost", "LockApp", "SystemSettings",
        "TextInputHost", "smartscreen", "backgroundTaskHost", "StoreDesktopExtension", "csrss", "audiodg", "WindowsTerminal", "powershell", "pwsh",
        "firefox", "chrome", "msedge", "msedgewebview2", "opera", "brave", "vivaldi", "Discord", "Slack", "Teams", "ms-teams", "Spotify", "Code", "claude",
        "1Password", "steamwebhelper", "Steam", "EpicWebHelper", "EpicGamesLauncher", @"Battle\.net", "EADesktop", "EACefSubProcess", "Link2EA",
        "Launcher", "REDlauncher", "SocialClubHelper", "RockstarService", "GalaxyClient", "UbisoftConnect", "upc", "Overwolf", "obs64",
        "lghub", "lghub_software_manager", "iCUE", "SignalRgb", "FanControl", "HWiNFO64", "MSIAfterburner", "RTSS", "RadeonSoftware",
        "NVIDIA App", "NVIDIA Overlay", "aquasuite", "vlc", "mpc-hc64", "CrashReportClient", "Vortex",
    ];

    public static bool MayBeGame(string name) =>
        name.Length > 0 && !Regex.IsMatch(name, $"^({string.Join('|', NotGames)})$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

    /// <summary>The running program a benchmark's game means: its program name, or the title of its window ("Star Wars - Zero
    /// Company" is SWZeroCompany's; only letters and digits count, and only one program may match). Null when none is
    /// running. The same as Resolve-TrayBenchmarkGame (Tray.psm1).</summary>
    public static string? Resolve(string game, IReadOnlyList<RunningProgram> running)
    {
        var name = BenchmarkRequest.WithoutExe(game.Trim());
        if (running.FirstOrDefault(p => FrameFact.SameProgram(p.Name, name)) is { } exact)
        {
            return exact.Name;
        }

        var want = Plain(name);
        if (want.Length < 3)
        {
            return null;
        }

        var names = running.Where(p => p.WindowTitle.Length > 0 && Plain(p.WindowTitle) == want).Select(p => p.Name).Distinct(StringComparer.OrdinalIgnoreCase).ToList();
        return names.Count == 1 ? names[0] : null;
    }

    static string Plain(string text) => Regex.Replace(text, @"[^\p{L}\p{Nd}]", "").ToLowerInvariant();
}

/// <summary>A running program with, when it has a window, its title.</summary>
internal sealed record RunningProgram(string Name, string WindowTitle)
{
    // Windows' own and helper windows, not offered as the game of a benchmark.
    static readonly HashSet<string> Skip = new(StringComparer.OrdinalIgnoreCase)
    {
        "explorer", "ApplicationFrameHost", "TextInputHost", "SystemSettings", "ShellExperienceHost", "SearchHost", "StartMenuExperienceHost",
        "powershell", "pwsh", "WindowsTerminal", "HWiNFO64", "conhost", "wintelefluxana",
    };

    public bool HasWindow { get; init; }

    public static IReadOnlyList<RunningProgram> All()
    {
        var found = new List<RunningProgram>();
        foreach (var p in Process.GetProcesses())
        {
            using (p)
            {
                try
                {
                    var window = p.MainWindowHandle != IntPtr.Zero;
                    found.Add(new RunningProgram(p.ProcessName, window ? p.MainWindowTitle : "") { HasWindow = window });
                }
                catch (Exception ex) when (ex is InvalidOperationException or System.ComponentModel.Win32Exception)
                {
                    // ended meanwhile
                }
            }
        }

        return found;
    }

    /// <summary>The names to choose a benchmark's game from.</summary>
    public static IReadOnlyList<string> WithWindows(IEnumerable<RunningProgram> running) =>
        [.. running.Where(p => p.HasWindow && !Skip.Contains(p.Name)).Select(p => p.Name).Distinct(StringComparer.OrdinalIgnoreCase).Order(StringComparer.OrdinalIgnoreCase)];
}
