using System.ComponentModel;
using System.Diagnostics;
using Microsoft.Win32;

namespace Wtf.Wizard;

/// <summary>
/// The command line of <c>wintelefluxana.exe setup</c> and <c>settings</c>: <c>--setup-dir &lt;folder&gt;</c> (where
/// install.ps1 is), <c>--start change|upgrade|repair|manage|local|remote|generate</c> (setup only: what is chosen on the
/// first page; <c>change</c> is the settings window), <c>--now</c> (with <c>--start upgrade</c>: upgrades without waiting
/// for a click when there is nothing to ask; the tray's update starts setup so) and <c>--snapshot &lt;folder&gt;</c>
/// (pictures of every page, for review; starts nothing).
/// </summary>
internal sealed record WizardOptions(string? SetupFolder = null, SetupAction? Start = null, string? SnapshotFolder = null, bool Now = false)
{
    /// <summary>The settings window, which is what changing an install is.</summary>
    public bool Settings => Start == SetupAction.Change;

    /// <summary>The options, or null when the arguments are not understood.</summary>
    /// <param name="settings">The arguments are those of <c>settings</c>, which has no <c>--start</c>.</param>
    public static WizardOptions? Parse(string[] args, bool settings = false)
    {
        var o = new WizardOptions(Start: settings ? SetupAction.Change : null);
        for (var i = 0; i < args.Length; i += 2)
        {
            if (args[i] == "--now" && !o.Now) { o = o with { Now = true }; i--; continue; }      // it has no value
            if (i + 1 >= args.Length || args[i + 1].Length == 0) return null;
            var value = args[i + 1];
            switch (args[i])
            {
                case "--setup-dir" when Path.IsPathFullyQualified(value): o = o with { SetupFolder = Path.GetFullPath(value) }; break;
                case "--snapshot": o = o with { SnapshotFolder = Path.GetFullPath(value) }; break;
                case "--start" when !settings && !value.Any(char.IsAsciiDigit) && Enum.TryParse<SetupAction>(value, ignoreCase: true, out var a): o = o with { Start = a }; break;
                default: return null;
            }
        }
        return o.Now && o.Start != SetupAction.Upgrade ? null : o;
    }
}

/// <summary>Finds the setup folder: install.ps1 with its scripts.</summary>
internal static class SetupFolder
{
    public static bool IsOne(string folder) =>
        File.Exists(Path.Combine(folder, "install.ps1")) && File.Exists(Path.Combine(folder, "scripts", "Invoke-Setup.ps1"));

    /// <summary>
    /// The folder given; else the one around the program (app\ next to install.ps1); else, for the installed program,
    /// the install's own setup folder or the installed Windows Installer package's.
    /// </summary>
    public static string? Find(string? given, string programFolder, string? packageFolder)
    {
        if (given is not null) return IsOne(given) ? given : null;
        var parent = Path.GetDirectoryName(Path.TrimEndingDirectorySeparator(Path.GetFullPath(programFolder)));
        string?[] places = [parent, parent is null ? null : Path.Combine(parent, "setup"), packageFolder];
        return places.FirstOrDefault(p => p is not null && Path.IsPathFullyQualified(p) && IsOne(p));
    }

    /// <summary>
    /// The setup folder's own copy of this program, when another one was started (the installed <c>&lt;InstallRoot&gt;\app</c>):
    /// it takes over. An install replaces the installed copy, which Windows does not allow while that runs; the setup
    /// folder it runs from is never replaced by an install started there. Null when this one goes on.
    /// </summary>
    public static string? Successor(string setupFolder, string programFolder)
    {
        var parent = Path.GetDirectoryName(Path.TrimEndingDirectorySeparator(Path.GetFullPath(programFolder)));
        var own = Path.TrimEndingDirectorySeparator(Path.GetFullPath(setupFolder));
        var program = Path.Combine(own, "app", "wintelefluxana.exe");
        // A program that is in some setup folder stays: only its own is where it belongs, and no two can send each other on.
        if (parent is not null && (string.Equals(parent, own, StringComparison.OrdinalIgnoreCase) || IsOne(parent))) return null;
        return File.Exists(program) ? program : null;
    }

    /// <summary>Where the Windows Installer package is (Wtf.Common.psm1, Get-WtfPackageRegistration); the installer checks that record itself.</summary>
    public static string? RegisteredPackage()
    {
        using var hive = RegistryKey.OpenBaseKey(RegistryHive.LocalMachine, RegistryView.Registry64);
        using var key = hive.OpenSubKey(@"SOFTWARE\wintelefluxana\Package");
        return key?.GetValue("InstallFolder", null, RegistryValueOptions.DoNotExpandEnvironmentNames) as string;
    }
}

/// <summary>Starts this program once more, at what was chosen: with administrator rights, which Windows asks for, or as it is.</summary>
internal static class Elevation
{
    public static ProcessStartInfo StartInfo(string program, string setupFolder, SetupAction action)
    {
        var info = Handover(program, setupFolder, action);
        info.UseShellExecute = true;
        info.Verb = "runas";
        return info;
    }

    /// <summary>The same setup in another copy of this program, with the rights this one has. Changing an install is the settings window.</summary>
    public static ProcessStartInfo Handover(string program, string setupFolder, SetupAction? action)
    {
        var info = new ProcessStartInfo(program) { UseShellExecute = false, WorkingDirectory = Environment.SystemDirectory };
        foreach (var a in (string[])[action == SetupAction.Change ? "settings" : "setup", "--setup-dir", setupFolder]) info.ArgumentList.Add(a);
        if (action is { } start and not SetupAction.Change) { info.ArgumentList.Add("--start"); info.ArgumentList.Add(start.ToString().ToLowerInvariant()); }
        return info;
    }

    /// <summary>Null when the elevated wizard was started; else why not: empty when the person said no, or Windows' own reason.</summary>
    public static string? Restart(string setupFolder, SetupAction action) => Start(StartInfo(Environment.ProcessPath!, setupFolder, action));

    /// <summary>The same without asking Windows: with the rights this program has.</summary>
    public static string? Continue(string setupFolder, SetupAction? action) => Start(Handover(Environment.ProcessPath!, setupFolder, action));

    internal static string? Start(ProcessStartInfo info)
    {
        const int cancelledByUser = 1223;
        try { using var p = Process.Start(info); return null; }
        catch (Win32Exception e) { return e.NativeErrorCode == cancelledByUser ? "" : e.Message; }
    }
}
