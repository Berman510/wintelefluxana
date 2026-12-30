using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;
using System.Text.RegularExpressions;
using Wtf.Core;

namespace Wtf.Tray;

/// <summary>A valid signature on a package.</summary>
/// <param name="Problem">Why this PC does not trust the certificate all the same; null when it does.</param>
internal sealed record PackageSignature(X509Certificate2 Signer, string? Problem = null)
{
    const string CodeSigning = "1.3.6.1.5.5.7.3.3";

    /// <summary>Null without a valid signature.</summary>
    public static PackageSignature? Read(string file)
    {
        using var signature = FileSignature.Read(file, online: true);
        return signature is null ? null : new(new X509Certificate2(signature.Signer), FindProblem(signature.Signer, signature.Issuers));
    }

    /// <summary>Windows takes a signature as valid when this account trusts the root of its certificate, and any program of the account
    /// can add a root for that account. So the root must be one the PC trusts, which only administrators can add. It is also asked whether the
    /// certificate was revoked. No answer to that is no problem: many networks do not let the question through.</summary>
    internal static string? FindProblem(X509Certificate2 signer, X509Certificate2Collection issuers)
    {
        using var chain = new X509Chain(useMachineContext: true);
        chain.ChainPolicy.ExtraStore.AddRange(issuers);
        chain.ChainPolicy.ApplicationPolicy.Add(new(CodeSigning));
        chain.ChainPolicy.RevocationMode = X509RevocationMode.Online;
        chain.ChainPolicy.RevocationFlag = X509RevocationFlag.ExcludeRoot;
        chain.ChainPolicy.UrlRetrievalTimeout = TimeSpan.FromSeconds(15);
        // The certificates live three days. Whether it was valid when it signed is what the signature's timestamp showed.
        const X509ChainStatusFlags accepted = X509ChainStatusFlags.NotTimeValid | X509ChainStatusFlags.RevocationStatusUnknown | X509ChainStatusFlags.OfflineRevocation;
        chain.Build(signer);
        try
        {
            return chain.ChainStatus.FirstOrDefault(s => (s.Status & ~accepted) != 0) is { Status: not X509ChainStatusFlags.NoError } bad ? bad.StatusInformation.Trim().TrimEnd('.') : null;
        }
        finally
        {
            foreach (var e in chain.ChainElements)
            {
                e.Certificate.Dispose();
            }
        }
    }
}

/// <summary>Who signs wintelefluxana, by the rule of the installer (Test-CollectorSigner in Wtf.Common.psm1): the exact name, and the ID
/// that Azure Artifact Signing puts in the certificates of this project's certificate profile and in no other.</summary>
internal sealed record Publisher(string Name, string Identity)
{
    const string CommonName = "2.5.4.3", Organization = "2.5.4.10";

    /// <summary>From dependencies.json (<c>collector.signature</c>) as it was when this program was built.</summary>
    public static Publisher Own { get; } = ReadOwn();

    static Publisher ReadOwn()
    {
        using var file = typeof(Publisher).Assembly.GetManifestResourceStream("dependencies.json")!;
        using var json = JsonDocument.Parse(file);
        var signature = json.RootElement.GetProperty("collector").GetProperty("signature");
        var own = new Publisher(JsonText.Text(signature, "publisher"), JsonText.Text(signature, "publisherEku"));
        // Not 1.3.6.1.4.1.311.97.1.0, which every certificate of Artifact Signing has.
        return own.Name.Length > 0 && Regex.IsMatch(own.Identity, @"^1\.3\.6\.1\.4\.1\.311\.97(\.[0-9]+){4}\z") ? own
            : throw new InvalidOperationException("dependencies.json names no valid signing identity.");
    }

    public bool Signed(X509Certificate2 certificate) =>
        certificate.SubjectName.EnumerateRelativeDistinguishedNames()
            .Any(n => !n.HasMultipleElements && n.GetSingleElementType().Value is CommonName or Organization && string.Equals(n.GetSingleElementValue(), Name, StringComparison.Ordinal))
        && certificate.Extensions.OfType<X509EnhancedKeyUsageExtension>().Any(x => x.EnhancedKeyUsages.Cast<System.Security.Cryptography.Oid>().Any(o => o.Value == Identity));
}

/// <summary>What a Windows Installer package says it is.</summary>
internal sealed record MsiIdentity(string UpgradeCode, string ProductVersion)
{
    /// <summary>What all packages of wintelefluxana have in common, and no other product has (msi/Package.wxs).</summary>
    public const string OwnUpgradeCode = "{F2930C99-528F-490B-9EB3-02D05D1E95F7}";

    /// <summary>Reads the file. Nothing of it is run.</summary>
    /// <exception cref="Win32Exception">It is not a Windows Installer package.</exception>
    public static MsiIdentity Read(string file)
    {
        Check(MsiOpenDatabaseW(file, 0, out var database));      // MSIDBOPEN_READONLY
        try
        {
            return new(Property(database, "UpgradeCode"), Property(database, "ProductVersion"));
        }
        finally
        {
            _ = MsiCloseHandle(database);
        }
    }

    static string Property(uint database, string name)
    {
        Check(MsiDatabaseOpenViewW(database, $"SELECT `Value` FROM `Property` WHERE `Property` = '{name}'", out var view));
        try
        {
            Check(MsiViewExecute(view, 0));
            Check(MsiViewFetch(view, out var record));
            try
            {
                var text = new char[256];
                var length = text.Length;
                Check(MsiRecordGetStringW(record, 1, text, ref length));
                return new string(text, 0, length);
            }
            finally
            {
                _ = MsiCloseHandle(record);
            }
        }
        finally
        {
            _ = MsiCloseHandle(view);
        }
    }

    static void Check(uint error)
    {
        if (error != 0)
        {
            throw new Win32Exception((int)error);
        }
    }

    [DllImport("msi.dll", CharSet = CharSet.Unicode)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern uint MsiOpenDatabaseW(string path, nint mode, out uint database);

    [DllImport("msi.dll", CharSet = CharSet.Unicode)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern uint MsiDatabaseOpenViewW(uint database, string query, out uint view);

    [DllImport("msi.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern uint MsiViewExecute(uint view, uint record);

    [DllImport("msi.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern uint MsiViewFetch(uint view, out uint record);

    [DllImport("msi.dll", CharSet = CharSet.Unicode)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern uint MsiRecordGetStringW(uint record, uint field, [Out] char[] value, ref int length);

    [DllImport("msi.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern uint MsiCloseHandle(uint handle);
}
