using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Security.Cryptography.X509Certificates;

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
        var action = new Guid("00AAC56B-CD44-11d0-8CC2-00C04FC295EE");      // WINTRUST_ACTION_GENERIC_VERIFY_V2
        var name = Marshal.StringToHGlobalUni(path);
        var fileInfo = Marshal.AllocHGlobal(Marshal.SizeOf<WINTRUST_FILE_INFO>());
        var data = new WINTRUST_DATA
        {
            cbStruct = (uint)Marshal.SizeOf<WINTRUST_DATA>(),
            dwUIChoice = 2,               // WTD_UI_NONE
            fdwRevocationChecks = 0,      // WTD_REVOKE_NONE
            dwUnionChoice = 1,            // WTD_CHOICE_FILE
            pFile = fileInfo,
            dwStateAction = 1,            // WTD_STATEACTION_VERIFY
            dwProvFlags = 0x1000 | 0x10,  // WTD_CACHE_ONLY_URL_RETRIEVAL, WTD_REVOCATION_CHECK_NONE
        };
        try
        {
            Marshal.StructureToPtr(new WINTRUST_FILE_INFO { cbStruct = (uint)Marshal.SizeOf<WINTRUST_FILE_INFO>(), pcwszFilePath = name }, fileInfo, false);
            if (WinVerifyTrust(-1, ref action, ref data) != 0)
            {
                return null;
            }

            var provider = WTHelperProvDataFromStateData(data.hWVTStateData);
            var signer = provider == 0 ? 0 : WTHelperGetProvSignerFromChain(provider, 0, false, 0);
            var certificate = signer == 0 ? 0 : WTHelperGetProvCertFromChain(signer, 0);
            if (certificate == 0)
            {
                return null;
            }

            // CRYPT_PROVIDER_CERT: its size, then the certificate.
            using var x509 = new X509Certificate2(Marshal.ReadIntPtr(certificate, nint.Size));
            return x509.SubjectName.EnumerateRelativeDistinguishedNames()
                .Where(n => !n.HasMultipleElements && n.GetSingleElementType().Value == "2.5.4.10")
                .Select(n => n.GetSingleElementValue()).FirstOrDefault();
        }
        finally
        {
            data.dwStateAction = 2;       // WTD_STATEACTION_CLOSE
            _ = WinVerifyTrust(-1, ref action, ref data);
            Marshal.FreeHGlobal(fileInfo);
            Marshal.FreeHGlobal(name);
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    struct WINTRUST_FILE_INFO
    {
        public uint cbStruct;
        public nint pcwszFilePath;
        public nint hFile;
        public nint pgKnownSubject;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct WINTRUST_DATA
    {
        public uint cbStruct;
        public nint pPolicyCallbackData;
        public nint pSIPClientData;
        public uint dwUIChoice;
        public uint fdwRevocationChecks;
        public uint dwUnionChoice;
        public nint pFile;
        public uint dwStateAction;
        public nint hWVTStateData;
        public nint pwszURLReference;
        public uint dwProvFlags;
        public uint dwUIContext;
        public nint pSignatureSettings;
    }

    [DllImport("wintrust.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern int WinVerifyTrust(nint window, ref Guid action, ref WINTRUST_DATA data);

    [DllImport("wintrust.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern nint WTHelperProvDataFromStateData(nint state);

    [DllImport("wintrust.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern nint WTHelperGetProvSignerFromChain(nint provider, uint signer, [MarshalAs(UnmanagedType.Bool)] bool counterSigner, uint index);

    [DllImport("wintrust.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern nint WTHelperGetProvCertFromChain(nint signer, uint index);
}
