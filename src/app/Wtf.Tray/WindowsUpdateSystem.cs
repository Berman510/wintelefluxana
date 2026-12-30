using System.ComponentModel;
using System.Diagnostics;
using System.Security.AccessControl;
using System.Security.Principal;

namespace Wtf.Tray;

/// <summary>This PC, for real, for an update that runs as administrator.</summary>
internal sealed class WindowsUpdateSystem(WindowsPlatform pc) : IUpdateSystem
{
    const string SystemAccount = "S-1-5-18", Administrators = "S-1-5-32-544";

    public PackageRecord? InstalledPackage => pc.InstalledPackage;

    public string? FindPathProblem(string folder) => pc.FindPathProblem(folder);

    public void Start(LaunchCommand command) => pc.Start(command)?.Dispose();

    public PackageSignature? ReadSignature(string file) => PackageSignature.Read(file);

    public MsiIdentity ReadPackage(string file) => MsiIdentity.Read(file);

    /// <summary>A file in the install folder, where only administrators can make one, that is gone when this program ends, however it ends.</summary>
    public IDisposable? TakeLock(string installRoot)
    {
        try
        {
            return new FileStream(Path.Combine(installRoot, "update.lock"), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None, 1, FileOptions.DeleteOnClose);
        }
        catch (IOException)
        {
            return null;
        }
    }

    public bool IsOpenFrom(string folder)
    {
        var program = Path.GetFullPath(LaunchCommand.AppProgram(folder));
        var open = false;
        foreach (var p in Process.GetProcessesByName(Path.GetFileNameWithoutExtension(program)))
        {
            using (p)
            {
                try
                {
                    open |= string.Equals(p.MainModule?.FileName, program, StringComparison.OrdinalIgnoreCase);
                }
                catch (Exception ex) when (ex is Win32Exception or InvalidOperationException)
                {
                    // it ended meanwhile
                }
            }
        }

        return open;
    }

    /// <summary>With a name that installs, upgrades and the uninstaller know (Remove-CollectorStagingLeftover in Wtf.Common.psm1): they
    /// remove one that stayed because the PC was switched off.</summary>
    public string CreateStagingFolder(string installRoot) => CreateFolder(Path.Combine(installRoot, $"app.staging-{Guid.NewGuid():N}"), isNew: true);

    public Stream CreateFile(string path) =>
        new FileInfo(path).Create(FileMode.CreateNew, FileSystemRights.WriteData | FileSystemRights.ReadAttributes | FileSystemRights.Synchronize, FileShare.None, 128 * 1024, FileOptions.Asynchronous, (FileSecurity)Protect(new FileSecurity()));

    public void RemoveStagingFolder(string folder)
    {
        for (var tries = 10; ; tries--)
        {
            try
            {
                Directory.Delete(folder, recursive: true);
                return;
            }
            catch (DirectoryNotFoundException)
            {
                return;
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                if (tries == 0)
                {
                    return;      // held by a virus scanner, say: the next install removes it
                }
            }

            Thread.Sleep(300);
        }
    }

    /// <summary>One log, of the last update, with the diagnostics: the uninstaller removes it with them.</summary>
    public string PrepareLog(string dataRoot)
    {
        var diagnostics = Path.Combine(dataRoot, "diagnostics");
        if (!Directory.Exists(diagnostics))
        {
            CreateFolder(diagnostics, isNew: false);
        }

        // Made here, so that it belongs to the administrators whoever this is: Windows Installer writes into it.
        var log = Path.Combine(CreateFolder(Path.Combine(diagnostics, "update"), isNew: false), "msi.log");
        File.Delete(log);
        CreateFile(log).Dispose();
        return log;
    }

    /// <summary>A folder that only administrators can open or change, from the moment it exists.</summary>
    /// <param name="isNew">One that is there already is refused. Otherwise it is used when only administrators can change it.</param>
    string CreateFolder(string path, bool isNew)
    {
        if (!Directory.Exists(path))
        {
            new DirectoryInfo(path).Create((DirectorySecurity)Protect(new DirectorySecurity()));
        }
        else if (isNew)
        {
            throw new IOException($"{path} already exists.");
        }

        // Also what is above it, and that nobody was quicker.
        if (FindPathProblem(path) is { } why)
        {
            throw new UpdateStoppedException($"No protected folder could be made for the update: {why}.");
        }

        return !isNew || !Directory.EnumerateFileSystemEntries(path).Any() ? path : throw new IOException($"{path} is not empty.");
    }

    /// <summary>Only SYSTEM and Administrators, and nothing inherited. The owner is the group, never the account: its programs without
    /// administrator rights share that, and an owner can always change the permissions.</summary>
    internal static FileSystemSecurity Protect(FileSystemSecurity security)
    {
        security.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
        security.SetOwner(new SecurityIdentifier(Administrators));
        var inherit = security is DirectorySecurity ? InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit : InheritanceFlags.None;
        foreach (var who in new[] { SystemAccount, Administrators })
        {
            security.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(who), FileSystemRights.FullControl, inherit, PropagationFlags.None, AccessControlType.Allow));
        }

        return security;
    }

    public async Task<int> InstallAsync(string package, string log)
    {
        using var msiexec = Process.Start(Installer(package, log)) ?? throw new UpdateStoppedException("Windows Installer could not be started.");
        await msiexec.WaitForExitAsync(CancellationToken.None);
        return msiexec.ExitCode;
    }

    /// <summary>Windows Installer by its full path, without a window and without a restart.</summary>
    internal static ProcessStartInfo Installer(string package, string log)
    {
        var start = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "msiexec.exe")) { UseShellExecute = false, WorkingDirectory = Environment.SystemDirectory };
        foreach (var a in new[] { "/i", package, "/qn", "/norestart", "/l*v", log })
        {
            start.ArgumentList.Add(a);
        }

        // The account's own folder for temporary files is one its other programs can write in.
        start.Environment["TEMP"] = start.Environment["TMP"] = Path.GetDirectoryName(package)!;
        return start;
    }
}
