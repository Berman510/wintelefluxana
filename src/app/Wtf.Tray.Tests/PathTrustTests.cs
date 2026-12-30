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

    [Theory]
    [InlineData("GA")]
    [InlineData("GW")]
    public void Refuses_generic_rights_as_an_entry_may_hold_them(string right)
    {
        var s = new DirectorySecurity();
        s.SetSecurityDescriptorSddlForm($"O:BAD:P(A;;FA;;;SY)(A;OICI;{right};;;BU)");
        Assert.StartsWith("x can be changed by ", PathTrust.Judge("x", s));
        s.SetSecurityDescriptorSddlForm("O:BAD:P(A;;FA;;;SY)(A;OICI;GRGX;;;BU)");
        Assert.Null(PathTrust.Judge("x", s));
    }

    [Fact]
    public void Above_the_folder_only_replacing_it_matters()
    {
        // As C:\ has it: anyone may add a folder there.
        Assert.Null(PathTrust.Judge("x", Security(Administrators, (Users, FileSystemRights.AppendData | FileSystemRights.CreateFiles, PropagationFlags.None)), PathTrust.Replace));
        Assert.All([FileSystemRights.Delete, FileSystemRights.DeleteSubdirectoriesAndFiles, FileSystemRights.ChangePermissions, FileSystemRights.TakeOwnership],
            r => Assert.NotNull(PathTrust.Judge("x", Security(Administrators, (Users, r, PropagationFlags.None)), PathTrust.Replace)));
    }

    [Fact]
    public void Entries_for_new_children_count_in_the_folder_but_not_above_it()
    {
        var s = Security(Administrators, (Users, FileSystemRights.Modify, PropagationFlags.InheritOnly));
        Assert.StartsWith("x can be changed by ", PathTrust.Judge("x", s));
        Assert.Null(PathTrust.Judge("x", s, PathTrust.Replace));
    }

    [Fact]
    public void Deleting_a_drives_root_is_no_way_to_replace_what_is_on_it()
    {
        var s = Security(Administrators, (Users, FileSystemRights.Modify, PropagationFlags.None));       // as on a data drive
        Assert.Null(PathTrust.Judge(@"D:\", s, PathTrust.Replace));
        Assert.NotNull(PathTrust.Judge(@"D:\Apps", s, PathTrust.Replace));
        Assert.NotNull(PathTrust.Judge(@"D:\", Security(Administrators, (Users, FileSystemRights.FullControl, PropagationFlags.None)), PathTrust.Replace));
    }

    [Fact]
    public void Looks_at_everything_in_the_folder_and_every_folder_above_it()
    {
        using var d = new TemporaryFolder();
        d.Write(@"setup\install.ps1", "x");
        d.Write(@"setup\scripts\deep\a.psm1", "x");
        var seen = new Dictionary<string, int>();
        Assert.Null(PathTrust.FindProblem(d["setup"], (path, mask) =>
        {
            seen.Add(path, mask);
            return null;
        }));
        string[] inside = [d["setup"], d[@"setup\install.ps1"], d[@"setup\scripts"], d[@"setup\scripts\deep"], d[@"setup\scripts\deep\a.psm1"]];
        Assert.Equal(inside.Order(StringComparer.Ordinal), seen.Where(s => s.Value == PathTrust.Change).Select(s => s.Key).Order(StringComparer.Ordinal));
        var above = new List<string>();
        for (var a = Path.GetDirectoryName(d["setup"]); a is not null; a = Path.GetDirectoryName(a))
        {
            above.Add(a);
        }

        Assert.Equal(above, seen.Where(s => s.Value == PathTrust.Replace).Select(s => s.Key));
        Assert.All(inside.Concat(above), bad => Assert.Equal("why", PathTrust.FindProblem(d["setup"], (path, _) => path == bad ? "why" : null)));
    }

    [Fact]
    public void Refuses_a_junction_in_the_folder_or_on_the_way_to_it_whatever_its_permissions()
    {
        using var d = new TemporaryFolder();
        d.Write(@"setup\scripts\a.ps1", "x");
        d.Write(@"other\b.ps1", "x");
        Junction(d[@"setup\scripts\in"], d["other"]);
        Junction(d["way"], d["setup"]);
        Assert.Equal($"{d[@"setup\scripts\in"]} is a link or junction", PathTrust.FindProblem(d["setup"], (_, _) => null));
        Directory.Delete(d[@"setup\scripts\in"]);
        Assert.Null(PathTrust.FindProblem(d["setup"], (_, _) => null));
        Assert.Equal($"{d["way"]} is a link or junction", PathTrust.FindProblem(d[@"way\scripts"], (_, _) => null));
        Directory.Delete(d["way"]);
    }

    static void Junction(string link, string target)
    {
        using var p = Process.Start(new ProcessStartInfo("cmd.exe", $"/c mklink /J \"{link}\" \"{target}\"") { CreateNoWindow = true, RedirectStandardOutput = true })!;
        p.WaitForExit();
        Assert.Equal(0, p.ExitCode);
    }

    [Fact]
    public void Refuses_the_users_own_folder_a_junction_and_a_missing_one()
    {
        using var d = new TemporaryFolder();
        d.Write(@"setup\install.ps1", "x");
        Assert.NotNull(PathTrust.FindProblem(d["setup"]));
        Assert.Equal($"{d["none"]} does not exist", PathTrust.FindProblem(d["none"]));
        Junction(d["via"], d["setup"]);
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
