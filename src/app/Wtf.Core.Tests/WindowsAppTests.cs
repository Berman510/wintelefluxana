using System.Text.RegularExpressions;
using Xunit;

namespace Wtf.Core.Tests;

/// <summary>Source checks for the WinForms apps (the test project cannot load them: it targets
/// plain net10.0).</summary>
public class WindowsAppTests
{
    public static TheoryData<string> WinFormsApps() => new(
        Directory.GetFiles(ReferenceData.RepoPath("src", "app"), "*.csproj", SearchOption.AllDirectories)
            .Where(p => !p.Contains($"{Path.DirectorySeparatorChar}obj{Path.DirectorySeparatorChar}", StringComparison.Ordinal))
            .Where(p => File.ReadAllText(p).Contains("<UseWindowsForms>true</UseWindowsForms>", StringComparison.Ordinal))
            .Where(p => File.ReadAllText(p).Contains("<OutputType>WinExe</OutputType>", StringComparison.Ordinal))
            .Select(p => Path.GetFileName(Path.GetDirectoryName(p)!)));

    [Theory]
    [MemberData(nameof(WinFormsApps))]
    public void Every_winforms_entry_point_runs_in_a_single_threaded_apartment(string project)
    {
        // Without [STAThread] WinForms runs on an MTA thread: clipboard, common dialogs and drag and
        // drop (COM) fail. The wizard's Main had none.
        var program = File.ReadAllText(Path.Combine(ReferenceData.RepoPath("src", "app"), project, "Program.cs"));
        Assert.Matches(new Regex(@"\[STAThread\]\s*(?:(?:private|public|internal)\s+)?static\s+(?:void|int)\s+Main\b"), program);
    }
}
