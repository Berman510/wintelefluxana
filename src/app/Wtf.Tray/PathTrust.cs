using System.Security.AccessControl;
using System.Security.Principal;

namespace Wtf.Tray;

/// <summary>Why a folder whose scripts are started as administrator could be changed by someone other than an
/// administrator: a link or junction anywhere in it or on the way to it, an owner that is not SYSTEM, Administrators or
/// TrustedInstaller, or an entry that lets anyone else write. The signed-in user does not count as an administrator: their
/// own programs run without elevation. Folders above it must not let others replace it. The same check as
/// Find-TrayPathProblem (Tray.psm1).</summary>
internal static class PathTrust
{
    static readonly HashSet<string> Administrators = new(StringComparer.Ordinal)
    {
        "S-1-5-18", "S-1-5-32-544", "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464",
    };

    const string CreatorOwner = "S-1-3-0";
    const int GenericAll = 0x10000000, GenericWrite = 0x40000000;

    internal const int Change = (int)(FileSystemRights.CreateFiles | FileSystemRights.AppendData | FileSystemRights.WriteExtendedAttributes | FileSystemRights.WriteAttributes
        | FileSystemRights.Delete | FileSystemRights.DeleteSubdirectoriesAndFiles | FileSystemRights.ChangePermissions | FileSystemRights.TakeOwnership) | GenericAll | GenericWrite;

    internal const int Replace = (int)(FileSystemRights.Delete | FileSystemRights.DeleteSubdirectoriesAndFiles | FileSystemRights.ChangePermissions | FileSystemRights.TakeOwnership) | GenericAll;

    /// <summary>Null when only administrators can change <paramref name="folder"/> and everything in it.</summary>
    public static string? FindProblem(string folder) => FindProblem(folder, Check);

    /// <param name="check">Why someone else may do anything of the mask (the second argument) to a path; null when nobody can.</param>
    internal static string? FindProblem(string folder, Func<string, int, string?> check)
    {
        var full = Path.TrimEndingDirectorySeparator(Path.GetFullPath(folder));
        if (!Directory.Exists(full))
        {
            return $"{full} does not exist";
        }

        if (IsLink(full))
        {
            return $"{full} is a link or junction";
        }

        for (var above = Path.GetDirectoryName(full); above is not null; above = Path.GetDirectoryName(above))
        {
            if (Directory.Exists(above))
            {
                var isRoot = Path.GetDirectoryName(above) is null;
                if ((!isRoot && IsLink(above) ? $"{above} is a link or junction" : check(above, Replace)) is { } why)
                {
                    return why;
                }
            }
        }

        var todo = new Stack<string>([full]);
        while (todo.TryPop(out var path))
        {
            if (IsLink(path))
            {
                return $"{path} is a link or junction";
            }

            if (check(path, Change) is { } why)
            {
                return why;
            }

            if (Directory.Exists(path))
            {
                foreach (var child in Directory.GetFileSystemEntries(path))
                {
                    todo.Push(child);
                }
            }
        }

        return null;
    }

    static bool IsLink(string path) => File.GetAttributes(path).HasFlag(FileAttributes.ReparsePoint);

    static string? Check(string path, int mask)
    {
        const AccessControlSections sections = AccessControlSections.Owner | AccessControlSections.Access;
        FileSystemSecurity security = Directory.Exists(path) ? new DirectoryInfo(path).GetAccessControl(sections) : new FileInfo(path).GetAccessControl(sections);
        return Judge(path, security, mask);
    }

    /// <summary>The rule itself, on a security descriptor.</summary>
    /// <remarks>In the folder itself, entries for new children count too: files added later would get them. Above it they
    /// do not, and a drive's root cannot be deleted or renamed.</remarks>
    internal static string? Judge(string path, FileSystemSecurity security, int mask = Change)
    {
        var above = mask == Replace;
        if (above && string.Equals(Path.GetPathRoot(path), path, StringComparison.OrdinalIgnoreCase))
        {
            mask &= ~(int)FileSystemRights.Delete;
        }

        if (security.GetOwner(typeof(SecurityIdentifier)) is not SecurityIdentifier owner || !Administrators.Contains(owner.Value))
        {
            return $"{path} is owned by {Name(security.GetOwner(typeof(SecurityIdentifier)))}";
        }

        foreach (FileSystemAccessRule rule in security.GetAccessRules(true, true, typeof(SecurityIdentifier)))
        {
            var sid = rule.IdentityReference.Value;
            if (rule.AccessControlType != AccessControlType.Allow || (above && rule.PropagationFlags.HasFlag(PropagationFlags.InheritOnly))
                || Administrators.Contains(sid) || sid == CreatorOwner)
            {
                continue;
            }

            if (((int)rule.FileSystemRights & mask) != 0)
            {
                return $"{path} can be changed by {Name(rule.IdentityReference)}";
            }
        }

        return null;
    }

    static string Name(IdentityReference? who)
    {
        try
        {
            return who?.Translate(typeof(NTAccount)).Value ?? "nobody";
        }
        catch (Exception ex) when (ex is IdentityNotMappedException or SystemException)
        {
            return who!.Value;
        }
    }
}
