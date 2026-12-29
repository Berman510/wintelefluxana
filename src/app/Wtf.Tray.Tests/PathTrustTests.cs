using System.Diagnostics;
using System.Security.AccessControl;
using System.Security.Principal;
using Xunit;

namespace Wtf.Tray.Tests;

public class PathTrustTests
{
    const string Administrators = "S-1-5-32-544", System = "S-1-5-18", Users = "S-1-5-32-545", CreatorOwner = "S-1-3-0";

    static DirectorySecurity Security(string owner, params (string Sid, FileSystemRights Rights, PropagationFlags Flags)[] rules)
    {
        var s = new DirectorySecurity();
        s.SetAccessRuleProtection(true, false);
        s.SetOwner(new SecurityIdentifier(owner));
        foreach (var (sid, rights, flags) in rules)
        {
            s.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(sid), rights, InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, flags, AccessControlType.Allow));
        }

        return s;
    }

    [Fact]
    public void Accepts_what_only_administrators_can_change() => Assert.Null(PathTrust.Judge("x", Security(Administrators,
        (System, FileSystemRights.FullControl, PropagationFlags.None), (Administrators, FileSystemRights.FullControl, PropagationFlags.None),
        (Users, FileSystemRights.ReadAndExecute, PropagationFlags.None), (CreatorOwner, FileSystemRights.FullControl, PropagationFlags.InheritOnly))));

    [Theory]
    [InlineData(FileSystemRights.WriteData)]
    [InlineData(FileSystemRights.AppendData)]
    [InlineData(FileSystemRights.Delete)]
    [InlineData(FileSystemRights.DeleteSubdirectoriesAndFiles)]
    [InlineData(FileSystemRights.ChangePermissions)]
    [InlineData(FileSystemRights.TakeOwnership)]
    [InlineData(FileSystemRights.WriteAttributes)]
    [InlineData(FileSystemRights.Modify)]
    public void Refuses_what_a_user_can_change(FileSystemRights rights) =>
        Assert.StartsWith("x can be changed by ", PathTrust.Judge("x", Security(Administrators, (Users, rights, PropagationFlags.None))));

    [Fact]
    public void Refuses_an_owner_who_is_no_administrator()
    {
        using var me = WindowsIdentity.GetCurrent();
        Assert.StartsWith("x is owned by ", PathTrust.Judge("x", Security(me.User!.Value, (Administrators, FileSystemRights.FullControl, PropagationFlags.None))));
    }

    [Fact]
    public void Refuses_the_users_own_folder_a_junction_and_a_missing_one()
    {
        using var d = new TemporaryFolder();
        d.Write(@"setup\install.ps1", "x");
        Assert.NotNull(PathTrust.FindProblem(d["setup"]));
        Assert.Equal($"{d["none"]} does not exist", PathTrust.FindProblem(d["none"]));
        using (var p = Process.Start(new ProcessStartInfo("cmd.exe", $"/c mklink /J \"{d["via"]}\" \"{d["setup"]}\"") { CreateNoWindow = true, RedirectStandardOutput = true })!)
        {
            p.WaitForExit();
        }

        Assert.EndsWith("is a link or junction", PathTrust.FindProblem(d["via"]));
        Directory.Delete(d["via"]);
    }

    [Fact]
    public void Agrees_with_the_scripts_about_folders_of_Windows()
    {
        // Folders every Windows PC has, some with files a user may change; read only.
        var windows = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
        string[] folders = [Path.Combine(windows, @"System32\WindowsPowerShell\v1.0\Modules\Defender"), Path.Combine(windows, "Temp"), Path.GetTempPath()];
        var scripts = Repository.TrayModule("@(foreach ($f in $env:WTF_TEST_0 -split ';') { \"$(Find-TrayPathProblem -Path $f)\" })", string.Join(';', folders)).EnumerateArray().Select(e => e.GetString());
        Assert.Equal(scripts, folders.Select(f => PathTrust.FindProblem(f) ?? ""));
    }
}
