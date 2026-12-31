using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Security.Cryptography.X509Certificates;

namespace Wtf.Core;

/// <summary>Who signed a file, when Windows finds its Authenticode signature valid: the bytes are the ones that were signed, by a
/// certificate for signing code that leads to a root this account trusts. Whether that signer is the right one is the caller's
/// question.</summary>
[SupportedOSPlatform("windows")]
public sealed class FileSignature : IDisposable
{
    const uint RevocationCheckNone = 0x10, CacheOnlyUrlRetrieval = 0x1000;      // WTD_REVOCATION_CHECK_NONE, WTD_CACHE_ONLY_URL_RETRIEVAL

    FileSignature(X509Certificate2 signer, X509Certificate2Collection issuers) => (Signer, Issuers) = (signer, issuers);

    /// <summary>The certificate the file was signed with.</summary>
    public X509Certificate2 Signer { get; }

    /// <summary>The certificates above it, as Windows found them.</summary>
    public X509Certificate2Collection Issuers { get; }

    /// <summary>Null when the file has no signature, or not a valid one. Whether the certificate was revoked since is not looked up.</summary>
    /// <param name="online">Windows may fetch a missing certificate of an issuer. Otherwise nothing is looked up on the network.</param>
    public static FileSignature? Read(string path, bool online)
    {
        ArgumentNullException.ThrowIfNull(path);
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
            dwProvFlags = online ? RevocationCheckNone : RevocationCheckNone | CacheOnlyUrlRetrieval,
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
            if (signer == 0 || Certificate(signer, 0) is not { } own)
            {
                return null;
            }

            var issuers = new X509Certificate2Collection();
            for (var i = 1u; Certificate(signer, i) is { } issuer; i++)
            {
                issuers.Add(issuer);
            }

            return new FileSignature(own, issuers);
        }
        finally
        {
            data.dwStateAction = 2;       // WTD_STATEACTION_CLOSE
            _ = WinVerifyTrust(-1, ref action, ref data);
            Marshal.FreeHGlobal(fileInfo);
            Marshal.FreeHGlobal(name);
        }
    }

    /// <summary>A copy of a certificate of the signer's chain; null past its end.</summary>
    static X509Certificate2? Certificate(nint signer, uint index)
    {
        // CRYPT_PROVIDER_CERT: its size, then the certificate.
        var certificate = WTHelperGetProvCertFromChain(signer, index);
        return certificate == 0 ? null : new X509Certificate2(Marshal.ReadIntPtr(certificate, nint.Size));
    }

    public void Dispose()
    {
        Signer.Dispose();
        foreach (var issuer in Issuers)
        {
            issuer.Dispose();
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
