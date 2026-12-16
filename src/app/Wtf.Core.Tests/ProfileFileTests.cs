using System.Diagnostics;
using System.Runtime.Versioning;
using System.Security.AccessControl;
using Xunit;

namespace Wtf.Core.Tests;

/// <summary>The collector's profile write (--profile-out), which runs as SYSTEM under the service.</summary>
[SupportedOSPlatform("windows")]
public sealed class ProfileFileTests : IDisposable
{
    readonly DirectoryInfo dir = Directory.CreateTempSubdirectory("wtf-profilefile-");

    public void Dispose()
    {
        foreach (var f in dir.EnumerateFiles("*", SearchOption.AllDirectories))
        {
            f.Attributes = FileAttributes.Normal;
        }

        foreach (var d in dir.EnumerateDirectories())
        {
            if (d.Attributes.HasFlag(FileAttributes.ReparsePoint))
            {
                d.Delete();   // the junction only, not its target
            }
        }

        dir.Delete(recursive: true);
    }

    string PathOf(string name) => Path.Combine(dir.FullName, name);

    [Fact]
    public void The_profile_is_replaced_whole_and_no_temporary_file_is_left()
    {
        var path = PathOf("collector-profile.json");
        ProfileFile.Write(path, "one", requireProtectedFolder: false);
        ProfileFile.Write(path, "two", requireProtectedFolder: false);
        Assert.Equal("two", File.ReadAllText(path));
        Assert.Equal(["collector-profile.json"], dir.EnumerateFiles().Select(f => f.Name));
    }

    [Fact]
    public void The_old_predictable_temporary_name_is_not_used()
    {
        // Before, the collector wrote <profile>.tmp: a file (or link) planted under that name was
        // written through. That name is now never opened.
        var path = PathOf("collector-profile.json");
        File.WriteAllText(path + ".tmp", "planted");
        ProfileFile.Write(path, "new", requireProtectedFolder: false);
        Assert.Equal("planted", File.ReadAllText(path + ".tmp"));
        Assert.Equal("new", File.ReadAllText(path));
    }

    [Fact]
    public void Temporary_files_a_crashed_run_left_are_removed_by_the_next_write()
    {
        var path = PathOf("collector-profile.json");
        File.WriteAllText(PathOf(".collector-profile.json.0123456789abcdef.wtf-tmp"), "half");
        ProfileFile.Write(path, "whole", requireProtectedFolder: false);
        Assert.Equal(["collector-profile.json"], dir.EnumerateFiles().Select(f => f.Name));
    }

    [Fact]
    public void A_failed_write_keeps_the_previous_profile()
    {
        var path = PathOf("collector-profile.json");
        ProfileFile.Write(path, "good", requireProtectedFolder: false);
        File.SetAttributes(path, FileAttributes.ReadOnly);   // the replace fails
        Assert.ThrowsAny<Exception>(() => ProfileFile.Write(path, "new", requireProtectedFolder: false));
        Assert.Equal("good", File.ReadAllText(path));
        Assert.Equal(["collector-profile.json"], dir.EnumerateFiles().Select(f => f.Name));
    }

    [Fact]
    public void A_relative_path_is_refused()
    {
        Assert.Throws<IOException>(() => ProfileFile.Write("collector-profile.json", "x", requireProtectedFolder: false));
    }

    [Fact]
    public void A_junction_in_the_path_is_refused()
    {
        var target = Directory.CreateDirectory(PathOf("elsewhere"));
        var link = PathOf("link");
        using (var p = Process.Start(new ProcessStartInfo("cmd.exe", ["/c", "mklink", "/J", link, target.FullName]) { UseShellExecute = false, RedirectStandardOutput = true })!)
        {
            p.WaitForExit();
            Assert.Equal(0, p.ExitCode);
        }

        var ex = Assert.Throws<IOException>(() => ProfileFile.Write(Path.Combine(link, "collector-profile.json"), "x", requireProtectedFolder: false));
        Assert.Contains("link or junction", ex.Message, StringComparison.Ordinal);
        Assert.Empty(target.EnumerateFiles());
    }

    [Fact]
    public void A_privileged_collector_does_not_write_into_a_folder_others_can_change()
    {
        // A user's temp folder: owned by that user (on CI an administrator user, still not the
        // Administrators group), so a privileged collector refuses it.
        var path = PathOf("collector-profile.json");
        var ex = Assert.Throws<IOException>(() => ProfileFile.Write(path, "x", requireProtectedFolder: true));
        Assert.Contains("not administrators-only", ex.Message, StringComparison.Ordinal);
        Assert.False(File.Exists(path));
    }

    [Theory]
    [InlineData("O:BAG:SYD:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)", null)]
    [InlineData("O:SYG:SYD:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FR;;;BU)", null)]          // users may read
    [InlineData("O:BAG:SYD:PAI(A;OICI;FA;;;SY)(A;OICI;0x1200a9;;;WD)", null)]                    // read and execute only
    [InlineData("O:BAG:SYD:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BU)", "may change it")]
    [InlineData("O:BAG:SYD:PAI(A;OICI;FA;;;SY)(A;OICI;0x2;;;AU)", "may change it")]              // create files
    [InlineData("O:BAG:SYD:PAI(A;OICI;FA;;;SY)(A;OICI;0x40;;;BU)", "may change it")]             // delete children
    [InlineData("O:BAG:SYD:PAI(A;OICI;FA;;;SY)(A;OICI;GW;;;BU)", "may change it")]               // generic write
    [InlineData("O:BUG:SYD:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)", "owned by")]
    public void An_administrators_only_folder_is_told_apart(string sddl, string? problem)
    {
        var security = new DirectorySecurity();
        security.SetSecurityDescriptorSddlForm(sddl);
        var found = ProfileFile.FolderProblem(security);
        if (problem is null)
        {
            Assert.Null(found);
        }
        else
        {
            Assert.Contains(problem, found, StringComparison.Ordinal);
        }
    }
}
