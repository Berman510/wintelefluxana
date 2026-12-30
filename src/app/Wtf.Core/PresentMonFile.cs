using System.Runtime.Versioning;

namespace Wtf.Core;

/// <summary>Whether a file may be started as the collector's frame capture. The collector runs as SYSTEM, so only Intel's own,
/// signed PresentMon, in a folder that nobody but an administrator can change, may be.</summary>
[SupportedOSPlatform("windows")]
public static class PresentMonFile
{
    const string Publisher = "Intel Corporation";

    /// <summary>The console app has about 1 MB. Intel's PresentMon application, which is something else, is far larger.</summary>
    const long MaxBytes = 16 * 1024 * 1024;

    /// <summary>Why it may not be started; null when it may.</summary>
    /// <param name="path">The file.</param>
    /// <param name="requireProtectedFolder">Its folder, and those above it, must be administrators-only (the collector running privileged).</param>
    public static string? Problem(string path, bool requireProtectedFolder)
    {
        ArgumentNullException.ThrowIfNull(path);
        if (!Path.IsPathFullyQualified(path) || path.StartsWith(@"\\", StringComparison.Ordinal))
        {
            return $"'{path}' is not a full path on this PC";
        }

        var full = Path.GetFullPath(path);
        var file = new FileInfo(full);
        if (!file.Exists)
        {
            return $"{full} is missing";
        }

        if (ProfileFile.ReparsePointIn(full) is { } link)
        {
            return $"{link} is a link or junction";
        }

        if (!file.Name.Equals("PresentMon.exe", StringComparison.OrdinalIgnoreCase) || file.Length > MaxBytes)
        {
            return $"{full} is not PresentMon's console app";
        }

        if (requireProtectedFolder)
        {
            var folder = file.DirectoryName!;
            if (ProfileFile.FolderProblem(folder) is { } problem)
            {
                return $"{folder} can be changed by others than administrators ({problem})";
            }

            if (ProfileFile.FileProblem(full) is { } own)
            {
                return $"{full} can be changed by others than administrators ({own})";
            }

            for (var above = Path.GetDirectoryName(folder); !string.IsNullOrEmpty(above); above = Path.GetDirectoryName(above))
            {
                if (ProfileFile.AncestorProblem(above) is { } ancestor)
                {
                    return $"{above} can be replaced by others than administrators ({ancestor})";
                }
            }
        }

        return Signer(full) is not { } signer ? $"{full} has no valid signature"
            : signer.Equals(Publisher, StringComparison.Ordinal) ? null
            : $"{full} is signed by {signer}, not by {Publisher}";
    }

    /// <summary>The organization of the certificate that a file's valid Authenticode signature was made with; null without one.
    /// Nothing is looked up on the network (a gather must not depend on it): a certificate revoked since is not noticed.</summary>
    internal static string? Signer(string path)
    {
        using var signature = FileSignature.Read(path, online: false);
        return signature?.Signer.SubjectName.EnumerateRelativeDistinguishedNames()
            .Where(n => !n.HasMultipleElements && n.GetSingleElementType().Value == "2.5.4.10")
            .Select(n => n.GetSingleElementValue()).FirstOrDefault();
    }
}
