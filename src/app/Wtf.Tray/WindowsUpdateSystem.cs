using System.ComponentModel;
using System.Diagnostics;
using System.Security.AccessControl;
using System.Security.Principal;

namespace Wtf.Tray;

/// <summary>This PC, for real, for an update that runs as administrator. It has nothing of <see cref="WindowsPlatform"/> that starts or opens
/// something: that goes through the shell, which follows what the account registered.</summary>
internal sealed class WindowsUpdateSystem : IUpdateSystem
{
    const string SystemAccount = "S-1-5-18", Administrators = "S-1-5-32-544";

    public PackageRecord? InstalledPackage => WindowsPlatform.ReadPackageRecord();

    public string? FindPathProblem(string folder) => PathTrust.FindProblem(folder);

    public void Start(LaunchCommand command)
    {
        using var started = Process.Start(Direct(command)) ?? throw new UpdateStoppedException("Windows did not start setup.");
    }

    /// <summary>Exactly this program file, without the shell, with the rights this program has.</summary>
    internal static ProcessStartInfo Direct(LaunchCommand command)
    {
        if (command.AsAdministrator || !Path.IsPathFullyQualified(command.File))
        {
            throw new ArgumentException($"Not a program an update starts: {command.File}", nameof(command));
        }

        var start = new ProcessStartInfo(command.File, command.Arguments) { UseShellExecute = false, WorkingDirectory = command.WorkingFolder ?? Environment.SystemDirectory };
        // Windows' own folder for temporary files: what an administrator makes there, others cannot change.
        CleanEnvironment(start.Environment, Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "Temp"));
        return start;
    }

    /// <summary>What loads code into a program: profilers and settings of .NET, and PowerShell's modules.</summary>
    static readonly string[] CodeLoaders = ["COR_", "CORECLR_", "COMPlus_", "DOTNET_", "PSModulePath", "__COMPAT_LAYER"];

    /// <summary>The account's variables are in every program it starts, also as administrator, and any of its programs can set them. What this
    /// program starts gets none that load code, and Windows' folders as Windows itself has them.</summary>
    /// <param name="temporary">A folder in which others cannot change what an administrator makes.</param>
    internal static void CleanEnvironment(IDictionary<string, string?> variables, string temporary)
    {
        foreach (var name in variables.Keys.Where(k => CodeLoaders.Any(c => k.StartsWith(c, StringComparison.OrdinalIgnoreCase))).ToList())
        {
            variables.Remove(name);
        }

        static string Folder(Environment.SpecialFolder folder) => Environment.GetFolderPath(folder);
        var (windows, system) = (Folder(Environment.SpecialFolder.Windows), Environment.SystemDirectory);
        variables["SystemRoot"] = variables["windir"] = windows;
        variables["SystemDrive"] = Path.GetPathRoot(windows)!.TrimEnd('\\');
        variables["ComSpec"] = Path.Combine(system, "cmd.exe");
        variables["ProgramData"] = variables["ALLUSERSPROFILE"] = Folder(Environment.SpecialFolder.CommonApplicationData);
        variables["ProgramFiles"] = variables["ProgramW6432"] = Folder(Environment.SpecialFolder.ProgramFiles);
        variables["ProgramFiles(x86)"] = Folder(Environment.SpecialFolder.ProgramFilesX86);
        variables["TEMP"] = variables["TMP"] = temporary;
        // Windows' own programs only. Setup looks for nothing else by its name alone.
        variables["Path"] = string.Join(';', system, windows, Path.Combine(system, "Wbem"), Path.Combine(system, @"WindowsPowerShell\v1.0"));
    }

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

    public Stream CreateFile(string path) => CreateFile(path, (FileSecurity)Protect(new FileSecurity()));

    /// <summary>With these permissions from the moment it exists, and never one that is there already.</summary>
    internal static Stream CreateFile(string path, FileSecurity security) =>
        new FileInfo(path).Create(FileMode.CreateNew, FileSystemRights.WriteData | FileSystemRights.ReadAttributes | FileSystemRights.Synchronize, FileShare.None, 128 * 1024, FileOptions.Asynchronous, security);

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

        CleanEnvironment(start.Environment, Path.GetDirectoryName(package)!);
        return start;
    }
}
