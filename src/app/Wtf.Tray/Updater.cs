using System.ComponentModel;
using System.Globalization;
using System.Security.Cryptography;

namespace Wtf.Tray;

/// <summary>What an update is doing.</summary>
internal enum UpdatePhase
{
    Preparing,
    Downloading,
    Checking,
    Installing,
    Starting,
}

/// <param name="Percent">How much is downloaded.</param>
internal sealed record UpdateProgress(UpdatePhase Phase, int? Percent = null);

internal enum UpdateEnd
{
    /// <summary>The new version's own setup window runs the rest.</summary>
    HandedOver,

    /// <summary>The package is installed, and Windows wants a restart. The rest was not started.</summary>
    RestartWanted,
    Cancelled,
    Failed,
}

/// <summary>How an update ended, and in what state the PC is.</summary>
/// <param name="Installed">The version that collects now; null when it is not known.</param>
/// <param name="PackageInPlace">The new version's setup files are on the PC: only setup is left.</param>
internal sealed record UpdateResult(UpdateEnd End, string? Installed, bool PackageInPlace, string Problem = "");

/// <summary>This PC as administrator, as an update needs it.</summary>
internal interface IUpdateSystem
{
    PackageRecord? InstalledPackage { get; }

    /// <summary><see cref="PathTrust.FindProblem"/>.</summary>
    string? FindPathProblem(string folder);

    /// <summary>Null when another update has it.</summary>
    IDisposable? TakeLock(string installRoot);

    /// <summary>A window of the app that runs from this folder is open.</summary>
    bool IsOpenFrom(string folder);

    /// <summary>A new, empty folder below another one, which only administrators can open or change.</summary>
    string CreateStagingFolder(string installRoot);

    /// <summary>A new file that only administrators can open or change; never one that was there.</summary>
    Stream CreateFile(string path);

    void RemoveStagingFolder(string folder);

    /// <summary>Where Windows Installer writes its log, in a folder only administrators can open or change.</summary>
    string PrepareLog(string dataRoot);

    /// <summary>Null when the file has no valid signature.</summary>
    PackageSignature? ReadSignature(string file);

    MsiIdentity ReadPackage(string file);

    /// <summary>Installs the package without a window and returns msiexec's exit code.</summary>
    Task<int> InstallAsync(string package, string log);

    /// <summary>Starts a program with the rights this one has.</summary>
    void Start(LaunchCommand command);
}

/// <summary><c>wintelefluxana.exe update</c> without its window: downloads the package of a version, checks it, installs it, and hands over to
/// the setup window of that package, which upgrades the collector, the tray and the dashboards. It runs as administrator and
/// takes nothing from the tray but the version: every address is made here, and everything it reads or starts must be changeable by
/// administrators only.</summary>
internal sealed class Updater(TrayPaths paths, IUpdateSystem system, ReleaseDownload web, Publisher publisher)
{
    /// <param name="version">What the tray asked for.</param>
    /// <param name="cancel">Has no effect from the moment Windows Installer starts.</param>
    public async Task<UpdateResult> RunAsync(string version, IProgress<UpdateProgress> progress, CancellationToken cancel)
    {
        string? installed = null;
        var inPlace = false;
        try
        {
            progress.Report(new(UpdatePhase.Preparing));
            var settings = ReadInstall();
            installed = settings.Version;
            if (!TrayVersion.IsPackageVersion(version) || TrayVersion.Compare(installed, version) is not > 0)
            {
                throw new UpdateStoppedException($"Version {version} is not newer than the installed {installed ?? "one"}.");
            }

            using var alone = system.TakeLock(paths.Root) ?? throw new UpdateStoppedException("Another update is running on this PC. Wait until it is done.");
            var package = system.InstalledPackage;
            switch (TrayVersion.Compare(package?.Version, version))
            {
                case 0:
                    break;      // installed before, and setup was not run or failed
                case < 0:
                    throw new UpdateStoppedException($"The setup files of version {package!.Version}, which is newer, are on this PC already. Choose 'Finish the update' in the tray's menu.");
                default:
                    if (package is not null && system.IsOpenFrom(package.InstallFolder))
                    {
                        throw new UpdateStoppedException("A setup or settings window of wintelefluxana is open. Close it, then choose Try again.");
                    }

                    if (await InstallPackageAsync(version, settings, progress, cancel))
                    {
                        return new(UpdateEnd.RestartWanted, installed, PackageInPlace: true);
                    }

                    break;
            }

            inPlace = true;
            progress.Report(new(UpdatePhase.Starting));
            HandOver(version, installed);
            return new(UpdateEnd.HandedOver, installed, PackageInPlace: true);
        }
        catch (OperationCanceledException) when (cancel.IsCancellationRequested)
        {
            return new(UpdateEnd.Cancelled, installed, inPlace);
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            // Whatever it is, nothing goes on after it, and the window says so.
            return new(UpdateEnd.Failed, installed, inPlace, ex.Message);
        }
    }

    /// <summary>The installed version, from files that only administrators can change: also this program's own folder, or it is a copy somebody
    /// else put somewhere.</summary>
    TraySettings ReadInstall()
    {
        foreach (var folder in new[] { Path.GetDirectoryName(LaunchCommand.AppProgram(paths.Root))!, paths.TrayFolder })
        {
            if (system.FindPathProblem(folder) is { } why)
            {
                throw new UpdateStoppedException($"The installed wintelefluxana cannot be used for an update: {why}.");
            }
        }

        return TraySettings.Read(paths.SettingsFile);
    }

    /// <summary>True when Windows wants a restart.</summary>
    async Task<bool> InstallPackageAsync(string version, TraySettings settings, IProgress<UpdateProgress> progress, CancellationToken cancel)
    {
        var log = system.PrepareLog(settings.DataRoot ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "wintelefluxana"));
        var staging = system.CreateStagingFolder(paths.Root);
        try
        {
            progress.Report(new(UpdatePhase.Downloading));
            var checksum = ReleaseFiles.ParseChecksum(await web.ReadTextAsync(ReleaseFiles.Checksum(version), ReleaseFiles.MaxChecksumBytes, cancel), version);
            var file = Path.Combine(staging, ReleaseFiles.PackageName(version));
            await using (var to = system.CreateFile(file))
            {
                await web.SaveAsync(ReleaseFiles.Package(version), to, ReleaseFiles.MaxPackageBytes, p => progress.Report(new(UpdatePhase.Downloading, p)), cancel);
            }

            progress.Report(new(UpdatePhase.Checking));
            await CheckAsync(file, checksum, version, cancel);
            cancel.ThrowIfCancellationRequested();
            progress.Report(new(UpdatePhase.Installing));
            return WantsRestart(await system.InstallAsync(file, log), log);
        }
        finally
        {
            system.RemoveStagingFolder(staging);      // before setup starts
        }
    }

    /// <summary>The checksum only shows that the download is whole: it comes from the same place. Who made the package is what the signature
    /// says. All of it is asked of the file that is installed, where only administrators can change it.</summary>
    async Task CheckAsync(string file, string checksum, string version, CancellationToken cancel)
    {
        await using (var bytes = File.OpenRead(file))
        {
            if (Convert.ToHexStringLower(await SHA256.HashDataAsync(bytes, cancel)) != checksum)
            {
                throw new UpdateStoppedException("The download is damaged: its SHA-256 is not the one of the release.");
            }
        }

        if (system.ReadSignature(file) is not { } signature)
        {
            throw new UpdateStoppedException("The downloaded package has no valid signature.");
        }

        using (signature.Signer)
        {
            if (!publisher.Signed(signature.Signer))
            {
                throw new UpdateStoppedException($"The downloaded package is signed by '{signature.Signer.Subject}', not by {publisher.Name} (signing identity {publisher.Identity}).");
            }

            if (signature.Problem is { } why)
            {
                throw new UpdateStoppedException($"This PC does not trust the signature of the downloaded package ({why}).");
            }
        }

        var (product, itsVersion) = system.ReadPackage(file);
        if (!string.Equals(product, MsiIdentity.OwnUpgradeCode, StringComparison.OrdinalIgnoreCase) || itsVersion != version)
        {
            throw new UpdateStoppedException($"The downloaded package is not wintelefluxana {version}.");
        }
    }

    /// <summary>What msiexec's exit code means: false when it is done, true when Windows wants a restart.</summary>
    internal static bool WantsRestart(int code, string log) => code switch
    {
        0 => false,
        3010 or 1641 => true,
        1618 => throw new UpdateStoppedException("Windows is installing or removing another program, and does one at a time. Wait until that is done, then choose Try again."),
        1602 => throw new UpdateStoppedException("The installation of the package was cancelled."),
        1625 or 1644 => throw new UpdateStoppedException($"A policy of this PC does not allow installing the package ({Code(code)})."),
        1601 => throw new UpdateStoppedException($"The Windows Installer service could not be used ({Code(code)})."),
        _ => throw new UpdateStoppedException($"Windows Installer could not install the package ({Code(code)}). Its log, for administrators: {log}"),
    };

    static string Code(int code) => string.Create(CultureInfo.InvariantCulture, $"error {code}");

    /// <summary>The rest is the new version's own work. This program must end right after: it runs from the folder setup replaces.</summary>
    void HandOver(string version, string? installed)
    {
        if (PendingSetup.Find(installed, system.InstalledPackage) is not { } pending || pending.Version != version)
        {
            throw new UpdateStoppedException($"The setup files of version {version} were not found where Windows Installer should have put them. Repair or reinstall the wintelefluxana package.");
        }

        var program = LaunchCommand.AppProgram(pending.Folder);
        if (LaunchCommand.Problem(pending.Folder, program, system.FindPathProblem) is { } why)
        {
            throw new UpdateStoppedException($"Setup was not started: {why}. Repair or reinstall the wintelefluxana package.");
        }

        try
        {
            system.Start(LaunchCommand.RunUpgrade(program, pending.Folder));
        }
        catch (Win32Exception ex)
        {
            throw new UpdateStoppedException($"Setup could not be started: {ex.Message}");
        }
    }
}
