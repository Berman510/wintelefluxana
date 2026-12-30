namespace Wtf.Tray;

/// <summary>Where the tray finds things: the install folder (scripts and settings only administrators can change) and
/// this user's own folder (remembered update check, benchmarks, exports), shared with the scripts and the 1.x tray.</summary>
internal sealed record TrayPaths(string Root, string UserFolder)
{
    /// <summary>The scripts the tray starts, and its public settings.</summary>
    public string TrayFolder => Path.Combine(Root, "tray");

    public string SettingsFile => Path.Combine(TrayFolder, "tray.json");

    public string StateFile => Path.Combine(UserFolder, "tray-state.json");

    /// <summary>The installer's own copy of PresentMon (Get-FrameCaptureDirectory) is there. Everybody can see that it is, and only
    /// administrators can put it there. In an install whose tray.json does not say whether benchmarks capture frames, they do then.</summary>
    public bool HasPresentMon => Directory.Exists(Path.Combine(Root, "presentmon"));

    public string ExportFolder => Path.Combine(UserFolder, "exports");

    /// <summary>The installed layout: this program is in <c>&lt;InstallRoot&gt;\app</c>.</summary>
    public static TrayPaths Installed(string programFolder)
    {
        var folder = Path.TrimEndingDirectorySeparator(Path.GetFullPath(programFolder));
        return new TrayPaths(Path.GetDirectoryName(folder) ?? folder,
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "wintelefluxana"));
    }

    /// <summary>Another root (<c>--root</c>, for tests): nothing of this user's own tray is read or changed.</summary>
    public static TrayPaths Under(string root)
    {
        var full = Path.TrimEndingDirectorySeparator(Path.GetFullPath(root));
        return new TrayPaths(full, Path.Combine(full, "user"));
    }
}

/// <summary>The arguments after <c>tray</c>.</summary>
/// <param name="Root"><c>--root</c>: another install folder, for tests.</param>
/// <param name="SnapshotFolder"><c>--snapshot</c> (not documented for users): render the menu and dialogs to PNG files and exit.</param>
/// <param name="Startup"><c>--startup</c>: Windows started it at sign-in, whoever that is.</param>
internal sealed record TrayArguments(string? Root, string? SnapshotFolder, bool Startup = false)
{
    /// <summary>Null when the arguments are not understood.</summary>
    public static TrayArguments? Parse(IReadOnlyList<string> args)
    {
        string? root = null, snapshot = null;
        var startup = false;
        for (var i = 0; i < args.Count; i += 2)
        {
            if (args[i] == "--startup" && !startup)
            {
                startup = true;
                i--;      // it has no value
                continue;
            }

            if (i + 1 >= args.Count || !Path.IsPathFullyQualified(args[i + 1]))
            {
                return null;
            }

            switch (args[i])
            {
                case "--root" when root is null: root = args[i + 1]; break;
                case "--snapshot" when snapshot is null: snapshot = args[i + 1]; break;
                default: return null;
            }
        }

        return new TrayArguments(root, snapshot, startup);
    }
}
