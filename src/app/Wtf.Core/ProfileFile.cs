using System.Runtime.Versioning;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;

namespace Wtf.Core;

/// <summary>Writes the collector's profile (<c>--profile-out</c>) safely. The collector runs as SYSTEM
/// under the Telegraf service, so the write must not be redirectable into another file:
/// <list type="bullet">
/// <item>the path is absolute, and neither the file nor any folder above it is a reparse point
/// (junction, symbolic link, mount point);</item>
/// <item>when <c>requireProtectedFolder</c> is set (the collector running privileged), the folder
/// and its owner must be administrators-only: nobody else may create, replace or delete files there
/// or change its permissions; and nobody else may rename, replace or re-permission any folder above
/// it (<see cref="FolderProblem(string)"/>, <see cref="AncestorProblem(string)"/>). Then no part of the
/// path can be swapped for a link between these checks and the write;</item>
/// <item>the content goes to a new temporary file with an unpredictable name, created exclusively
/// (an existing file or link under that name fails the write instead of being followed), flushed to
/// disk, then moved over the profile in one step.</item>
/// </list>
/// Any failure leaves the previous profile as it was and removes the temporary file.</summary>
public static class ProfileFile
{
    const string TempSuffix = ".wtf-tmp";

    /// <exception cref="IOException">The path is not one the profile may be written to, or the write failed.</exception>
    /// <exception cref="UnauthorizedAccessException">The folder cannot be written.</exception>
    public static void Write(string path, string content, bool requireProtectedFolder)
    {
        ArgumentNullException.ThrowIfNull(path);
        ArgumentNullException.ThrowIfNull(content);
        if (!Path.IsPathFullyQualified(path))
        {
            throw new IOException($"The profile path '{path}' is not absolute; it is not written.");
        }

        var full = Path.GetFullPath(path);
        var dir = Path.GetDirectoryName(full) ?? throw new IOException($"The profile path '{full}' has no folder.");
        if (ReparsePointIn(full) is { } link)
        {
            throw new IOException($"'{link}' is a link or junction; the profile is not written through it.");
        }

        if (!Directory.Exists(dir))
        {
            throw new IOException($"The profile folder '{dir}' does not exist.");
        }

        if (requireProtectedFolder && OperatingSystem.IsWindows())
        {
            if (FolderProblem(dir) is { } problem)
            {
                throw new IOException($"The profile folder '{dir}' is not administrators-only ({problem}); the collector runs as SYSTEM and does not write there.");
            }

            for (var above = Path.GetDirectoryName(dir); !string.IsNullOrEmpty(above); above = Path.GetDirectoryName(above))
            {
                if (AncestorProblem(above) is { } ancestor)
                {
                    throw new IOException($"The profile folder '{dir}' is not administrators-only: '{above}' above it can be replaced ({ancestor}); the collector runs as SYSTEM and does not write there.");
                }
            }
        }

        var temp = Path.Combine(dir, "." + Path.GetFileName(full) + "." + Guid.NewGuid().ToString("N") + TempSuffix);
        try
        {
            using (var stream = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None, 4096, FileOptions.WriteThrough))
            {
                var bytes = new UTF8Encoding(false).GetBytes(content);
                stream.Write(bytes);
                stream.Flush(flushToDisk: true);
            }

            File.Move(temp, full, overwrite: true);
        }
        catch
        {
            TryDelete(temp);
            throw;
        }

        // Temporary files a crashed earlier run left behind (only this writer's own names). The profile
        // is written by now: a folder that cannot be listed leaves them for the next write, and does not
        // turn a successful write into a reported failure.
        try
        {
            foreach (var stale in Directory.EnumerateFiles(dir, "." + Path.GetFileName(full) + ".*" + TempSuffix))
            {
                TryDelete(stale);
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
        }
    }

    /// <summary>The first of the path and the folders above it that is a reparse point, or null.</summary>
    public static string? ReparsePointIn(string fullPath)
    {
        for (var p = fullPath; !string.IsNullOrEmpty(p); p = Path.GetDirectoryName(p))
        {
            var info = new FileInfo(p);
            if (info.Exists || Directory.Exists(p))
            {
                if (File.GetAttributes(p).HasFlag(FileAttributes.ReparsePoint))
                {
                    return p;
                }
            }
        }

        return null;
    }

    /// <summary>Why a non-administrator could change what is in <paramref name="dir"/>, or null when
    /// they cannot: its owner, and every allow entry granting a right to create, replace or delete
    /// files or change permissions, must be SYSTEM, Administrators or TrustedInstaller.</summary>
    [SupportedOSPlatform("windows")]
    public static string? FolderProblem(string dir) =>
        FolderProblem(new DirectoryInfo(dir).GetAccessControl(AccessControlSections.Access | AccessControlSections.Owner));

    /// <summary>The same for a file: why a non-administrator could change it, or null.</summary>
    [SupportedOSPlatform("windows")]
    public static string? FileProblem(string path) =>
        ChangeProblem(new FileInfo(path).GetAccessControl(AccessControlSections.Access | AccessControlSections.Owner));

    /// <inheritdoc cref="FolderProblem(string)"/>
    [SupportedOSPlatform("windows")]
    public static string? FolderProblem(DirectorySecurity security) => ChangeProblem(security);

    [SupportedOSPlatform("windows")]
    static string? ChangeProblem(FileSystemSecurity security)
    {
        ArgumentNullException.ThrowIfNull(security);
        if (security.GetOwner(typeof(SecurityIdentifier)) is SecurityIdentifier owner && !Trusted(owner))
        {
            return $"owned by {Name(owner)}";
        }

        const FileSystemRights Changing = FileSystemRights.CreateFiles | FileSystemRights.AppendData | FileSystemRights.WriteData
            | FileSystemRights.DeleteSubdirectoriesAndFiles | FileSystemRights.Delete | FileSystemRights.ChangePermissions
            | FileSystemRights.TakeOwnership | FileSystemRights.WriteAttributes | FileSystemRights.WriteExtendedAttributes;
        const int GenericWriteOrAll = 0x40000000 | 0x10000000;
        foreach (FileSystemAccessRule rule in security.GetAccessRules(true, true, typeof(SecurityIdentifier)))
        {
            if (rule.AccessControlType != AccessControlType.Allow || rule.IdentityReference is not SecurityIdentifier sid || Trusted(sid))
            {
                continue;
            }

            if ((rule.FileSystemRights & Changing) != 0 || ((int)rule.FileSystemRights & GenericWriteOrAll) != 0)
            {
                return $"{Name(sid)} may change it";
            }
        }

        return null;
    }

    /// <summary>Why a non-administrator could rename, replace or re-permission <paramref name="dir"/>
    /// (a folder above the profile), or null: its owner must be trusted, and no allow entry that applies
    /// to the folder itself may give anyone else delete, delete-children, change-permissions or
    /// take-ownership. Creating new files there (as anyone may in C:\ProgramData) is not a problem.</summary>
    [SupportedOSPlatform("windows")]
    public static string? AncestorProblem(string dir) =>
        AncestorProblem(new DirectoryInfo(dir).GetAccessControl(AccessControlSections.Access | AccessControlSections.Owner));

    /// <inheritdoc cref="AncestorProblem(string)"/>
    [SupportedOSPlatform("windows")]
    public static string? AncestorProblem(DirectorySecurity security)
    {
        ArgumentNullException.ThrowIfNull(security);
        if (security.GetOwner(typeof(SecurityIdentifier)) is SecurityIdentifier owner && !Trusted(owner))
        {
            return $"owned by {Name(owner)}";
        }

        const FileSystemRights Replacing = FileSystemRights.Delete | FileSystemRights.DeleteSubdirectoriesAndFiles
            | FileSystemRights.ChangePermissions | FileSystemRights.TakeOwnership;
        const int GenericAll = 0x10000000;
        foreach (FileSystemAccessRule rule in security.GetAccessRules(true, true, typeof(SecurityIdentifier)))
        {
            if (rule.AccessControlType != AccessControlType.Allow || rule.PropagationFlags.HasFlag(PropagationFlags.InheritOnly)
                || rule.IdentityReference is not SecurityIdentifier sid || Trusted(sid) || sid.Value == CreatorOwner)
            {
                continue;   // an inherit-only entry applies to what is created inside, not to this folder
            }

            if ((rule.FileSystemRights & Replacing) != 0 || ((int)rule.FileSystemRights & GenericAll) != 0)
            {
                return $"{Name(sid)} may replace it";
            }
        }

        return null;
    }

    const string CreatorOwner = "S-1-3-0";

    [SupportedOSPlatform("windows")]
    static bool Trusted(SecurityIdentifier sid) =>
        sid.IsWellKnown(WellKnownSidType.LocalSystemSid)
        || sid.IsWellKnown(WellKnownSidType.BuiltinAdministratorsSid)
        || sid.Value == "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464";   // TrustedInstaller

    [SupportedOSPlatform("windows")]
    static string Name(SecurityIdentifier sid)
    {
        try
        {
            return sid.Translate(typeof(NTAccount)).Value;
        }
        catch (IdentityNotMappedException)
        {
            return sid.Value;
        }
    }

    static void TryDelete(string path)
    {
        try
        {
            File.Delete(path);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            // best effort: a leftover temporary file is removed by the next successful write
        }
    }
}
