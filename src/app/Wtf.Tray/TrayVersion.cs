using System.Text.RegularExpressions;
using Wtf.Branding;

namespace Wtf.Tray;

/// <summary>What the newest release means for this PC.</summary>
internal enum UpdateState
{
    /// <summary>A version is not MAJOR.MINOR.PATCH.</summary>
    Unknown,
    Current,

    /// <summary>Newer than everything here: its release page.</summary>
    Release,

    /// <summary>Its package, or a newer one, is already here and waits for setup: nothing to download.</summary>
    Setup,
}

internal static class TrayVersion
{
    public static bool IsVersion(string? text) => text is not null && Regex.IsMatch(text, @"^[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}\z");

    /// <summary>A version a release's package can have, and only as it is written in the names of its files: MAJOR.MINOR.PATCH without
    /// leading zeros, at most 255.255.65535 (Test-WtfMsiVersion in tools/Msi.psm1).</summary>
    public static bool IsPackageVersion(string? text) => text is not null && Regex.IsMatch(text, @"^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,4})\z")
        && System.Version.Parse(text) is { Major: <= 255, Minor: <= 255, Build: <= 65535 };

    /// <summary>Positive when <paramref name="latest"/> is newer than <paramref name="current"/>; null when they cannot be compared.</summary>
    public static int? Compare(string? current, string? latest)
    {
        var (c, l) = (Trim(current), Trim(latest));
        return IsVersion(c) && IsVersion(l) ? System.Version.Parse(l).CompareTo(System.Version.Parse(c)) : null;
    }

    public static string Trim(string? version) => (version ?? "").TrimStart('v');

    /// <summary>The release page, built from the checked version (never a link from the answer of a server).</summary>
    public static string ReleaseUrl(string version) => IsVersion(Trim(version))
        ? $"{Brand.ReleasesPage}/tag/v{Trim(version)}"
        : throw new ArgumentException($"Not a version: {version}", nameof(version));

    public static UpdateState State(string? installed, string? latest, PendingSetup? pending) => Compare(installed, latest) switch
    {
        null => UpdateState.Unknown,
        _ when pending is not null => Compare(pending.Version, latest) > 0 ? UpdateState.Release : UpdateState.Setup,
        > 0 => UpdateState.Release,
        _ => UpdateState.Current,
    };
}

/// <summary>What the Windows Installer package recorded about itself in the registry.</summary>
internal sealed record PackageRecord(string InstallFolder, string Version)
{
    /// <summary>The key only administrators write; Get-WtfPackageRegistration (Wtf.Common.psm1) reads the same one.</summary>
    public const string RegistryKey = @"SOFTWARE\wintelefluxana\Package";
}

/// <summary>An installed Windows Installer package newer than the collector: the package only brings the setup files, so the
/// old collector keeps running until setup is run too.</summary>
/// <param name="OpenSetup">The script that opens the package's setup and asks for administrator rights itself.</param>
internal sealed record PendingSetup(string Version, string Folder, string OpenSetup)
{
    public static PendingSetup? Find(string? installedVersion, PackageRecord? package)
    {
        if (package is null || !(TrayVersion.Compare(installedVersion, package.Version) > 0))
        {
            return null;
        }

        var folder = package.InstallFolder.TrimEnd('\\');
        if (!Regex.IsMatch(folder, @"^[A-Za-z]:\\[^\\]") || folder.AsSpan(2).IndexOfAny(":*?\"<>|%") >= 0)
        {
            return null;
        }

        var open = Path.Combine(folder, @"msi\Open-Setup.ps1");
        return File.Exists(open) ? new PendingSetup(TrayVersion.Trim(package.Version), folder, open) : null;
    }
}
