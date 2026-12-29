using Xunit;

namespace Wtf.Wizard.Tests;

public sealed class WizardOptionsTests : IDisposable
{
    private readonly string _root = Directory.CreateTempSubdirectory("wtf-wizard-").FullName;

    public void Dispose() => Directory.Delete(_root, recursive: true);

    private string Setup(string relative)
    {
        var folder = Path.Combine(_root, relative);
        Directory.CreateDirectory(Path.Combine(folder, "scripts"));
        File.WriteAllText(Path.Combine(folder, "install.ps1"), "");
        File.WriteAllText(Path.Combine(folder, "scripts", "Invoke-Setup.ps1"), "");
        return folder;
    }

    [Fact]
    public void Arguments_are_read()
    {
        Assert.Equal(new WizardOptions(), WizardOptions.Parse([]));
        Assert.Equal(new WizardOptions(@"C:\a b", SetupAction.Change), WizardOptions.Parse(["--setup-dir", @"C:\a b", "--start", "change"]));
        Assert.Equal(@"C:\pics", WizardOptions.Parse(["--snapshot", @"C:\pics"])!.SnapshotFolder);
    }

    [Theory]
    [InlineData("--setup-dir")]
    [InlineData("--setup-dir", "relative")]
    [InlineData("--start", "2")]
    [InlineData("--start", "format")]
    [InlineData("--other", "x")]
    [InlineData("install")]
    public void Other_arguments_are_refused(params string[] args)
    {
        Assert.Null(WizardOptions.Parse(args));
        Assert.Equal(2, WizardEntry.Run(args));
    }

    [Fact]
    public void The_setup_folder_is_around_the_program()
    {
        var package = Setup("package");
        Assert.Equal(package, SetupFolder.Find(null, Path.Combine(package, "app") + @"\", null));
        var install = Path.Combine(_root, "install");
        var own = Setup(@"install\setup");
        Assert.Equal(own, SetupFolder.Find(null, Path.Combine(install, "app"), package));
        Assert.Equal(package, SetupFolder.Find(null, Path.Combine(_root, "elsewhere", "app"), package));
        Assert.Null(SetupFolder.Find(null, Path.Combine(_root, "elsewhere", "app"), null));
    }

    [Fact]
    public void A_given_folder_that_is_none_is_not_replaced_by_another() =>
        Assert.Null(SetupFolder.Find(Path.Combine(_root, "nothing"), Path.Combine(Setup("package"), "app"), null));

    [Fact]
    public void Elevating_goes_on_where_it_was_and_carries_no_answer()
    {
        var i = Elevation.StartInfo(@"C:\p\wintelefluxana.exe", @"C:\a b", SetupAction.Remote);
        Assert.Equal(("runas", true), (i.Verb, i.UseShellExecute));
        Assert.Equal(["setup", "--setup-dir", @"C:\a b", "--start", "remote"], i.ArgumentList);
        Assert.Equal(new WizardOptions(@"C:\a b", SetupAction.Remote), WizardOptions.Parse([.. i.ArgumentList.Skip(1)]));
    }

    [Fact]
    public void Why_windows_could_not_start_the_elevated_wizard_is_said()
    {
        // Not elevated here: a program that is not there fails the same way, without a prompt.
        var i = Elevation.StartInfo(Path.Combine(_root, "gone.exe"), _root, SetupAction.Local);
        i.Verb = "";
        Assert.False(string.IsNullOrEmpty(Elevation.Start(i)));
    }
}
