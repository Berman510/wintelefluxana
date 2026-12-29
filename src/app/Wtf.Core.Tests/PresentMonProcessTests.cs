using System.Runtime.Versioning;
using Xunit;

namespace Wtf.Core.Tests;

/// <summary>Starting PresentMon: with programs of Windows in its place, so nothing is traced here.</summary>
[SupportedOSPlatform("windows")]
public sealed class PresentMonProcessTests : IDisposable
{
    static readonly string System32 = Environment.SystemDirectory;
    static readonly string Cmd = Path.Combine(System32, "cmd.exe");

    readonly DirectoryInfo dir = Directory.CreateTempSubdirectory("wtf-presentmon-");

    public void Dispose() => dir.Delete(recursive: true);

    [Fact]
    public void Its_arguments_are_its_own_session_and_the_programs_that_are_no_games()
    {
        var line = PresentMonProcess.CommandLine(@"C:\Program Files\w\PresentMon.exe", PresentMonProcess.Arguments());
        Assert.StartsWith("\"C:\\Program Files\\w\\PresentMon.exe\" --output_stdout ", line);
        Assert.Contains("--session_name wintelefluxana_games --stop_existing_session --exclude dwm.exe ", line);
        Assert.Contains("--exclude Battle.net.exe", line);
        Assert.Contains("--exclude \"NVIDIA App.exe\"", line);
        Assert.DoesNotContain("--terminate_existing_session", line);
        Assert.Throws<ArgumentException>(() => PresentMonProcess.CommandLine("x", ["a\" --more"]));
    }

    [Fact]
    public void Reads_what_it_writes_and_its_exit_code()
    {
        using var p = PresentMonProcess.Start(Cmd, ["/d", "/c", "echo out& echo wrong 1>&2& exit 7"]);
        using var output = new StreamReader(p.Output);
        using var messages = new StreamReader(p.Messages);
        Assert.Equal("out", output.ReadToEnd().Trim());
        Assert.Equal("wrong", messages.ReadToEnd().Trim());
        Assert.Equal(7, p.WaitForExit(TimeSpan.FromSeconds(10)));
    }

    [Fact]
    public void Can_start_no_program_itself()
    {
        using var p = PresentMonProcess.Start(Cmd, ["/d", "/c", "where.exe cmd& echo done"]);
        using var output = new StreamReader(p.Output);
        var said = output.ReadToEnd();
        Assert.Contains("done", said);
        Assert.DoesNotContain("cmd.exe", said);
    }

    [Fact]
    public void Has_no_privileges_but_the_one_to_name_other_programs()
    {
        using var p = PresentMonProcess.Start(Path.Combine(System32, "whoami.exe"), ["/priv", "/fo", "csv", "/nh"]);
        using var output = new StreamReader(p.Output);
        var names = output.ReadToEnd().Split('\n', StringSplitOptions.RemoveEmptyEntries).Select(l => l.Split(',')[0].Trim('"', '\r', ' ')).Where(n => n.StartsWith("Se", StringComparison.Ordinal)).ToList();
        Assert.Contains("SeChangeNotifyPrivilege", names);
        Assert.Empty(names.Except(["SeChangeNotifyPrivilege", "SeDebugPrivilege"]));
    }

    [Fact]
    public void Ends_when_it_is_told_to_and_when_it_is_disposed_of()
    {
        var p = PresentMonProcess.Start(Cmd, ["/d", "/c", "for /l %i in (0,0,1) do @rem"]);
        Assert.Null(p.WaitForExit(TimeSpan.FromMilliseconds(200)));
        p.Stop();
        Assert.NotNull(p.WaitForExit(TimeSpan.FromSeconds(10)));
        p.Dispose();
        p.Stop();
        Assert.Equal(0, p.WaitForExit(TimeSpan.Zero));
    }

    [Fact]
    public void There_is_no_session_to_stop_under_a_name_nobody_uses() => Assert.False(PresentMonProcess.StopSession("wtf_test_" + Guid.NewGuid().ToString("N")));

    // ---- which file

    [Theory]
    [InlineData("PresentMon.exe")]
    [InlineData(@"\\server\share\PresentMon.exe")]
    public void Only_a_full_path_on_this_PC(string path) => Assert.Contains("not a full path", PresentMonFile.Problem(path, false));

    [Fact]
    public void Not_a_file_that_is_missing_or_has_another_name_or_no_signature()
    {
        var file = Path.Combine(dir.FullName, "PresentMon.exe");
        Assert.Contains("is missing", PresentMonFile.Problem(file, false));
        File.WriteAllText(file, "MZ");
        Assert.Contains("no valid signature", PresentMonFile.Problem(file, false));
        Assert.Contains("is not PresentMon's console app", PresentMonFile.Problem(Cmd, false));
    }

    /// <summary>Signed, and by somebody else: the dotnet program these tests run with is Microsoft's.</summary>
    [Fact]
    public void Not_one_signed_by_somebody_else()
    {
        var dotnet = Environment.ProcessPath!;
        if (!Path.GetFileName(dotnet).Equals("dotnet.exe", StringComparison.OrdinalIgnoreCase))
        {
            dotnet = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "dotnet", "dotnet.exe");
        }

        var file = Path.Combine(dir.FullName, "PresentMon.exe");
        File.Copy(dotnet, file);
        Assert.Contains("is signed by Microsoft Corporation, not by Intel Corporation", PresentMonFile.Problem(file, false));
        using (var stream = File.OpenWrite(file))      // the same file, changed
        {
            stream.Position = 0x1000;
            stream.Write("changed"u8);
        }

        Assert.Contains("no valid signature", PresentMonFile.Problem(file, false));
    }

    [Fact]
    public void Not_one_that_others_can_change()
    {
        var file = Path.Combine(dir.FullName, "PresentMon.exe");
        File.WriteAllText(file, "MZ");
        Assert.Contains("others than administrators", PresentMonFile.Problem(file, true));
    }
}
