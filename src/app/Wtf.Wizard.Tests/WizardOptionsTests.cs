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
        Assert.Equal(new WizardOptions(@"C:\a b", SetupAction.Upgrade, Now: true), WizardOptions.Parse(["--setup-dir", @"C:\a b", "--start", "upgrade", "--now"]));      // what an update starts
        Assert.Equal(@"C:\pics", WizardOptions.Parse(["--snapshot", @"C:\pics"])!.SnapshotFolder);
    }

    [Theory]
    [InlineData("--setup-dir")]
    [InlineData("--setup-dir", "relative")]
    [InlineData("--start", "2")]
    [InlineData("--start", "format")]
    [InlineData("--other", "x")]
    [InlineData("--now")]
    [InlineData("--start", "repair", "--now")]
    [InlineData("--start", "upgrade", "--now", "--now")]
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
    public void The_installed_program_hands_over_to_the_setup_folders_own()
    {
        var setup = Setup(@"install\setup");
        var installed = Path.Combine(_root, "install", "app") + @"\";
        Assert.Null(SetupFolder.Successor(setup, installed));      // it has none
        var own = Path.Combine(setup, "app", "wintelefluxana.exe");
        Directory.CreateDirectory(Path.GetDirectoryName(own)!);
        File.WriteAllText(own, "");
        Assert.Equal(own, SetupFolder.Successor(setup, installed));
        // The one that took over stays, and so does the program of any other setup folder: they never send each other on.
        Assert.Null(SetupFolder.Successor(setup + @"\", Path.GetDirectoryName(own)!.ToUpperInvariant()));
        Assert.Null(SetupFolder.Successor(setup, Path.Combine(Setup("package"), "app")));
    }

    [Theory]
    [InlineData(SetupAction.Change, "settings --setup-dir C:\\a b")]
    [InlineData(SetupAction.Upgrade, "setup --setup-dir C:\\a b --start upgrade")]
    [InlineData(null, "setup --setup-dir C:\\a b")]
    public void Handing_over_keeps_the_rights_and_what_was_asked_for(object? action, string arguments)
    {
        var i = Elevation.Handover(@"C:\p\wintelefluxana.exe", @"C:\a b", (SetupAction?)action);
        Assert.Equal(("", false, Environment.SystemDirectory), (i.Verb, i.UseShellExecute, i.WorkingDirectory));
        Assert.Equal(arguments, string.Join(" ", i.ArgumentList));
        Assert.Equal(new WizardOptions(@"C:\a b", (SetupAction?)action), WizardOptions.Parse([.. i.ArgumentList.Skip(1)], settings: i.ArgumentList[0] == "settings"));
    }

    [Fact]
    public void Changing_an_install_is_the_settings_window()
    {
        Assert.True(WizardOptions.Parse([], settings: true)!.Settings);
        Assert.True(WizardOptions.Parse(["--start", "change"])!.Settings);      // what the tray of an older version starts
        Assert.False(WizardOptions.Parse(["--start", "upgrade"])!.Settings);
        Assert.False(WizardOptions.Parse([])!.Settings);
        Assert.Null(WizardOptions.Parse(["--start", "upgrade"], settings: true));
        Assert.Equal(2, WizardEntry.RunSettings(["--start", "local"]));
    }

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
