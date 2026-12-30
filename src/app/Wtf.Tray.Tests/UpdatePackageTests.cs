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

    /// <summary>The shell finds out how to start a program in HKCU\Software\Classes, which any program of the account can write: from a program that runs
    /// as administrator that would hand those rights to it.</summary>
    [Fact]
    public void Setup_is_started_as_exactly_the_checked_file_and_not_through_the_shell()
    {
        var command = LaunchCommand.RunUpgrade(@"C:\a b\app\wintelefluxana.exe", @"C:\a b");
        var start = WindowsUpdateSystem.Direct(command);
        Assert.Equal((false, "", @"C:\a b\app\wintelefluxana.exe", command.Arguments, Environment.SystemDirectory), (start.UseShellExecute, start.Verb, start.FileName, start.Arguments, start.WorkingDirectory));
        Assert.Equal(Environment.SystemDirectory, WindowsUpdateSystem.Direct(command with { WorkingFolder = null }).WorkingDirectory);
        Assert.Throws<ArgumentException>(() => WindowsUpdateSystem.Direct(command with { AsAdministrator = true }));
        Assert.Throws<ArgumentException>(() => WindowsUpdateSystem.Direct(command with { File = "wintelefluxana.exe" }));
        Assert.Throws<ArgumentException>(() => WindowsUpdateSystem.Direct(command with { File = @"\app\wintelefluxana.exe" }));
        Assert.Throws<ArgumentException>(() => WindowsUpdateSystem.Direct(command with { File = "https://example.com" }));
    }

    [Fact]
    public void A_program_that_does_not_start_is_an_error() =>
        Assert.Throws<Win32Exception>(() => new WindowsUpdateSystem().Start(new LaunchCommand(folder["missing.exe"], "")));

    /// <summary>Nothing in the elevated part opens or starts something by the shell, now or after a later change.</summary>
    [Fact]
    public void No_part_that_runs_as_administrator_uses_the_shell()
    {
        foreach (var file in new[] { "Updater", "UpdateEntry", "UpdatePackage", "ReleaseDownload", "WindowsUpdateSystem", "UpdateWindow", "UpdateView" })
        {
            var code = Repository.Read($@"src\app\Wtf.Tray\{file}.cs");
            Assert.DoesNotContain("UseShellExecute = true", code);
            Assert.DoesNotContain("new WindowsPlatform", code);
            Assert.DoesNotContain("OpenLink", code);
            Assert.Equal(System.Text.RegularExpressions.Regex.Count(code, "new ProcessStartInfo"), System.Text.RegularExpressions.Regex.Count(code, "UseShellExecute = false"));
        }
    }

    [Fact]
    public void What_it_starts_gets_nothing_from_the_account_that_loads_code()
    {
        var variables = new Dictionary<string, string?>(StringComparer.OrdinalIgnoreCase)
        {
            ["COR_ENABLE_PROFILING"] = "1", ["COR_PROFILER_PATH"] = @"C:\x.dll", ["CORECLR_PROFILER_PATH_64"] = @"C:\x.dll", ["COMPlus_GCName"] = "x", ["DOTNET_STARTUP_HOOKS"] = @"C:\x.dll",
            ["dotnet_bundle_extract_base_dir"] = @"C:\x", ["PSModulePath"] = @"C:\x", ["TEMP"] = @"C:\x", ["TMP"] = @"C:\x", ["windir"] = @"C:\x", ["ProgramData"] = @"C:\x", ["ProgramFiles"] = @"C:\x",
            ["ComSpec"] = @"C:\x.exe", ["Path"] = @"C:\x", ["LOCALAPPDATA"] = @"C:\Users\x\AppData\Local",
        };
        WindowsUpdateSystem.CleanEnvironment(variables, @"C:\t");
        Assert.DoesNotContain(variables.Keys, k => k.StartsWith("COR", StringComparison.OrdinalIgnoreCase) || k.StartsWith("DOTNET", StringComparison.OrdinalIgnoreCase) || k.StartsWith("COMP", StringComparison.OrdinalIgnoreCase)
            || k.Equals("PSModulePath", StringComparison.OrdinalIgnoreCase));
        Assert.Equal((@"C:\t", @"C:\t", @"C:\Users\x\AppData\Local"), (variables["TEMP"], variables["TMP"], variables["LOCALAPPDATA"]));
        Assert.StartsWith(Environment.SystemDirectory + ";", variables["Path"]);
        Assert.DoesNotContain(variables.Values, v => v!.Contains(@"C:\x", StringComparison.Ordinal));
        // Both starts use it.
        Assert.Equal(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "Temp"), WindowsUpdateSystem.Direct(new LaunchCommand(@"C:\x.exe", "")).Environment["TEMP"]);
        Assert.False(WindowsUpdateSystem.Installer(@"C:\a\x.msi", @"C:\a.log").Environment.ContainsKey("PSModulePath"));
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
        var system = new WindowsUpdateSystem();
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
        var system = new WindowsUpdateSystem();
        Assert.ThrowsAny<Exception>(() => system.CreateStagingFolder(folder.Path));
        Directory.CreateDirectory(folder[@"staging\x"]);
        system.RemoveStagingFolder(folder["staging"]);
        system.RemoveStagingFolder(folder["staging"]);
        Assert.False(Directory.Exists(folder["staging"]));
    }

    [Fact]
    public async Task A_new_file_has_its_permissions_from_the_start_and_replaces_nothing()
    {
        using var me = WindowsIdentity.GetCurrent();
        var security = new FileSecurity();
        security.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
        security.AddAccessRule(new FileSystemAccessRule(me.User!, FileSystemRights.FullControl, AccessControlType.Allow));
        await using (var file = WindowsUpdateSystem.CreateFile(folder["new"], security))
        {
            await file.WriteAsync(new byte[300_000]);
            Assert.Throws<IOException>(() => File.OpenRead(folder["new"]));      // nobody reads it before it is whole
            var rule = Assert.Single(new FileInfo(folder["new"]).GetAccessControl().GetAccessRules(true, true, typeof(SecurityIdentifier)).Cast<FileSystemAccessRule>());
            Assert.Equal(me.User, rule.IdentityReference);
        }

        Assert.Equal(300_000, new FileInfo(folder["new"]).Length);
        Assert.Throws<IOException>(() => WindowsUpdateSystem.CreateFile(folder["new"], security));
    }

    /// <summary>On GitHub's runners only: it needs administrator rights and a folder in Program Files.</summary>
    [Fact]
    public void As_administrator_the_folders_and_files_pass_the_check_of_what_only_administrators_can_change()
    {
        if (!Environment.IsPrivilegedProcess || Environment.GetEnvironmentVariable("GITHUB_ACTIONS") != "true")
        {
            return;
        }

        var root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), $"wtf-test-{Guid.NewGuid():N}");
        Directory.CreateDirectory(root);
        try
        {
            var system = new WindowsUpdateSystem();
            var staging = system.CreateStagingFolder(root);
            system.CreateFile(Path.Combine(staging, "x.msi")).Dispose();
            Assert.Null(PathTrust.FindProblem(staging));
            Assert.Throws<IOException>(() => system.CreateFile(Path.Combine(staging, "x.msi")));
            system.RemoveStagingFolder(staging);
            Assert.False(Directory.Exists(staging));
            var log = system.PrepareLog(Path.Combine(root, "data"));
            File.WriteAllText(log, "x");
            Assert.Equal(log, system.PrepareLog(Path.Combine(root, "data")));      // the next update
            Assert.Null(PathTrust.FindProblem(Path.GetDirectoryName(log)!));
        }
        finally
        {
            Directory.Delete(root, recursive: true);
        }
    }

    [Fact]
    public void Knows_which_folder_a_window_runs_from()
    {
        Assert.False(new WindowsUpdateSystem().IsOpenFrom(folder.Path));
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
