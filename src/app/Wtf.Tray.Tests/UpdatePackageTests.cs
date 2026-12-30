using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Cryptography.X509Certificates;
using System.Security.Principal;
using System.Text.Json;
using Xunit;

namespace Wtf.Tray.Tests;

/// <summary>What the update asks of a real file: its signature, its signer and what the package says it is. And where it puts its own.</summary>
public sealed class UpdatePackageTests : IDisposable
{
    readonly TemporaryFolder folder = new();

    public void Dispose() => folder.Dispose();

    /// <summary>A program of Microsoft with its signature in the file.</summary>
    static string SignedProgram => Path.Combine(Path.GetDirectoryName(typeof(object).Assembly.Location)!, "coreclr.dll");

    [Fact]
    public void The_publisher_is_the_one_the_installer_asks_for()
    {
        using var json = JsonDocument.Parse(Repository.Read(@"src\dependencies.json"));
        var signature = json.RootElement.GetProperty("collector").GetProperty("signature");
        Assert.Equal(new Publisher(signature.GetProperty("publisher").GetString()!, signature.GetProperty("publisherEku").GetString()!), Publisher.Own);
    }

    [Fact]
    public void Only_the_exact_name_with_the_exact_identity_is_the_publisher()
    {
        var own = new Publisher("Some Publisher", "1.3.6.1.4.1.311.97.1.2.3.4");
        bool Signed(string name, params string[] identities)
        {
            using var c = Certificates.New(name, identities);
            return own.Signed(c);
        }

        Assert.True(Signed(own.Name, own.Identity));
        Assert.True(Signed(own.Name, "1.3.6.1.4.1.311.97.1.0", own.Identity));
        Assert.False(Signed(own.Name));
        Assert.False(Signed(own.Name, "1.3.6.1.4.1.311.97.1.0"));
        Assert.False(Signed(own.Name, own.Identity + ".5"));
        Assert.False(Signed("Some Publisher Inc", own.Identity));
        Assert.False(Signed("some publisher", own.Identity));
        Assert.False(Signed("Else, OU=Some Publisher", own.Identity));
    }

    [Fact]
    public void Only_an_unchanged_signed_file_has_a_signature()
    {
        var signature = PackageSignature.Read(SignedProgram);
        Assert.NotNull(signature);
        using (signature.Signer)
        {
            Assert.Contains("O=Microsoft Corporation", signature.Signer.Subject);
            Assert.Null(signature.Problem);
            Assert.False(Publisher.Own.Signed(signature.Signer));
        }

        var bytes = File.ReadAllBytes(SignedProgram);
        bytes[bytes.Length / 2] ^= 1;
        File.WriteAllBytes(folder["changed.dll"], bytes);
        Assert.Null(PackageSignature.Read(folder["changed.dll"]));
        Assert.Null(PackageSignature.Read(folder.Write("unsigned.msi", "x")));
        Assert.Null(PackageSignature.Read(folder["missing.msi"]));
    }

    [Fact]
    public void A_certificate_from_nowhere_is_not_trusted()
    {
        using var own = Certificates.New(Publisher.Own.Name, Publisher.Own.Identity);
        Assert.NotNull(PackageSignature.FindProblem(own, []));
        Assert.NotNull(PackageSignature.FindProblem(own, [own]));
    }

    [Fact]
    public void Reads_what_a_package_says_it_is()
    {
        Assert.Contains($"UpgradeCode=\"{MsiIdentity.OwnUpgradeCode}\"", Repository.Read(@"msi\Package.wxs"), StringComparison.OrdinalIgnoreCase);
        Packages.Write(folder["a.msi"], ("UpgradeCode", MsiIdentity.OwnUpgradeCode), ("ProductVersion", "2.2.0"));
        Assert.Equal(new MsiIdentity(MsiIdentity.OwnUpgradeCode, "2.2.0"), MsiIdentity.Read(folder["a.msi"]));
        File.Delete(folder["a.msi"]);      // nothing keeps it open
        Packages.Write(folder["b.msi"], ("ProductVersion", "2.2.0"));
        Assert.Throws<Win32Exception>(() => MsiIdentity.Read(folder["b.msi"]));
        Assert.Throws<Win32Exception>(() => MsiIdentity.Read(folder.Write("c.msi", "x")));
    }

    [Fact]
    public void Windows_Installer_is_started_by_its_full_path_quietly_and_without_a_restart()
    {
        var start = WindowsUpdateSystem.Installer(@"C:\a b\x.msi", @"C:\l og\msi.log");
        Assert.Equal((Path.Combine(Environment.SystemDirectory, "msiexec.exe"), false, Environment.SystemDirectory), (start.FileName, start.UseShellExecute, start.WorkingDirectory));
        Assert.Equal(["/i", @"C:\a b\x.msi", "/qn", "/norestart", "/l*v", @"C:\l og\msi.log"], start.ArgumentList);
        Assert.Equal((@"C:\a b", @"C:\a b"), (start.Environment["TEMP"], start.Environment["TMP"]));
    }

    [Fact]
    public void What_the_update_makes_belongs_to_administrators_only()
    {
        foreach (var security in new[] { WindowsUpdateSystem.Protect(new DirectorySecurity()), WindowsUpdateSystem.Protect(new FileSecurity()) })
        {
            Assert.True(security.AreAccessRulesProtected);
            Assert.Equal("S-1-5-32-544", security.GetOwner(typeof(SecurityIdentifier))!.Value);
            Assert.Equal(["S-1-5-18", "S-1-5-32-544"], security.GetAccessRules(true, true, typeof(SecurityIdentifier)).Cast<FileSystemAccessRule>().Select(r => r.IdentityReference.Value).Order());
            Assert.Null(PathTrust.Judge(@"C:\x\y", security));
        }
    }

    /// <summary>A lock file that is there from before does not lock, and one update keeps out another.</summary>
    [Fact]
    public void One_update_has_the_lock()
    {
        using var platform = new WindowsPlatform();
        var system = new WindowsUpdateSystem(platform);
        folder.Write("update.lock", "");
        using (var first = system.TakeLock(folder.Path))
        {
            Assert.NotNull(first);
            Assert.Null(system.TakeLock(folder.Path));
        }

        Assert.False(File.Exists(folder["update.lock"]));
        using var next = system.TakeLock(folder.Path);
        Assert.NotNull(next);
    }

    [Fact]
    public void A_staging_folder_that_others_could_replace_is_not_used()
    {
        // This user's own temporary folder is not one only administrators can change, whoever runs the test. Without administrator rights
        // Windows does not even let it be given to them.
        using var platform = new WindowsPlatform();
        var system = new WindowsUpdateSystem(platform);
        Assert.ThrowsAny<Exception>(() => system.CreateStagingFolder(folder.Path));
        Directory.CreateDirectory(folder[@"staging\x"]);
        system.RemoveStagingFolder(folder["staging"]);
        system.RemoveStagingFolder(folder["staging"]);
        Assert.False(Directory.Exists(folder["staging"]));
    }

    [Fact]
    public void Knows_which_folder_a_window_runs_from()
    {
        using var platform = new WindowsPlatform();
        Assert.False(new WindowsUpdateSystem(platform).IsOpenFrom(folder.Path));
    }
}

/// <summary>Makes a file as Windows Installer's packages are, with properties only. Nothing is installed.</summary>
internal static class Packages
{
    public static void Write(string path, params (string Name, string Value)[] properties)
    {
        Check(MsiOpenDatabaseW(path, 3, out var database));      // MSIDBOPEN_CREATE
        try
        {
            Execute(database, "CREATE TABLE `Property` (`Property` CHAR(72) NOT NULL, `Value` CHAR(0) NOT NULL LOCALIZABLE PRIMARY KEY `Property`)");
            foreach (var (name, value) in properties)
            {
                Execute(database, $"INSERT INTO `Property` (`Property`, `Value`) VALUES ('{name}', '{value}')");
            }

            Check(MsiDatabaseCommit(database));
        }
        finally
        {
            _ = MsiCloseHandle(database);
        }
    }

    static void Execute(uint database, string query)
    {
        Check(MsiDatabaseOpenViewW(database, query, out var view));
        try
        {
            Check(MsiViewExecute(view, 0));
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
    static extern uint MsiOpenDatabaseW(string path, nint mode, out uint database);

    [DllImport("msi.dll", CharSet = CharSet.Unicode)]
    static extern uint MsiDatabaseOpenViewW(uint database, string query, out uint view);

    [DllImport("msi.dll")]
    static extern uint MsiViewExecute(uint view, uint record);

    [DllImport("msi.dll")]
    static extern uint MsiDatabaseCommit(uint database);

    [DllImport("msi.dll")]
    static extern uint MsiCloseHandle(uint handle);
}
