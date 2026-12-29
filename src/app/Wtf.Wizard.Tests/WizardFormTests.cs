using System.Windows.Forms;
using Xunit;

namespace Wtf.Wizard.Tests;

/// <summary>The window itself, off the screen, with a stand-in engine and a stand-in for everything it asks of Windows.</summary>
public sealed class WizardFormTests
{
    private sealed class FakeEngine : ISetupEngine
    {
        public List<SetupRequest> Requests { get; } = [];
        public Dictionary<string, Func<SetupResult>> Answers { get; } = [];
        public bool Hang { get; set; }

        public async Task<SetupResult> RunAsync(SetupRequest request, Action<LogLine> log, CancellationToken cancel)
        {
            Requests.Add(request);
            await Task.Yield();
            log(new(LogLevel.Info, "==> Preflight"));
            if (Hang)
            {
                try { await Task.Delay(Timeout.Infinite, cancel); } catch (OperationCanceledException) { }
                return SetupResult.Failed(SetupResult.StoppedByUser, "stopped");
            }
            return Answers.TryGetValue(request.Operation, out var a) ? a() : new SetupResult(true, 0, "done", default);
        }
    }

    private sealed class FakeShell : WizardShell
    {
        public List<string> Asked { get; } = [];
        public bool Yes { get; set; }
        public bool Elevates { get; set; }
        public SetupAction? Restarted { get; private set; }
        public bool Blocked { get; private set; }
        public string Copied { get; private set; } = "";

        public override bool RestartElevated(string setupFolder, SetupAction action) { Restarted = action; return Elevates; }
        public override bool Confirm(IWin32Window owner, string heading, string text, string yes, string no) { Asked.Add(heading); return Yes; }
        public override void Open(string target) { }
        public override bool Copy(string text) { Copied = text; return true; }
        public override void BlockShutdown(IntPtr window, bool on) => Blocked = on;
    }

    private readonly FakeEngine _engine = new();
    private readonly FakeShell _shell = new();

    /// <summary>Runs a test on a thread of its own with a message loop, as the program does.</summary>
    private void Run(SetupState state, SetupAction? start, Func<WizardForm, Task> test)
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            using var form = new WizardForm(_engine, @"C:\setup", start, _shell) { StartPosition = FormStartPosition.Manual, Location = new(-20000, -20000), ShowInTaskbar = false };
            form.UseSample(state);
            form.Shown += async (_, _) =>
            {
                try { form.ShowPage(form.Model!.Action == start ? form.Model.Pages()[1] : WizardPage.Action); await test(form); }
                catch (Exception e) { failure = e; }
                finally { Application.ExitThread(); }
            };
            Application.Run(form);
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        Assert.True(thread.Join(TimeSpan.FromSeconds(60)), "The window did not finish.");
        if (failure is not null) throw new Xunit.Sdk.XunitException(failure.ToString());
    }

    private static IEnumerable<Control> All(Control c) => c.Controls.Cast<Control>().SelectMany(x => All(x).Prepend(x));

    private static T Named<T>(Control root, string name) where T : Control => All(root).OfType<T>().First(c => c.AccessibleName == name);

    [Fact]
    public void Next_asks_every_question_and_installs_from_the_summary() => Run(Snapshots.Sample(), null, async f =>
    {
        var seen = new List<WizardPage>();
        while (f.CurrentPage != WizardPage.Summary) { seen.Add(f.CurrentPage); await f.NextAsync(); }
        Assert.Equal([WizardPage.Action, WizardPage.Local, WizardPage.Options, WizardPage.CaseDisplay], seen);
        Assert.Empty(_engine.Requests);
        f.Back();
        Assert.Equal(WizardPage.CaseDisplay, f.CurrentPage);
        await f.NextAsync();
        await f.NextAsync();
        Assert.Equal("install", Assert.Single(_engine.Requests).Operation);
        Assert.True(f.ShowsResult);
        Assert.True(f.LastResult!.Ok);
        Assert.False(_shell.Blocked);
    });

    [Fact]
    public void The_pc_is_read_first()
    {
        _engine.Answers["state"] = () => SetupResult.Failed(1, "cannot read");
        Run(Snapshots.Sample(), null, async f =>
        {
            await f.LoadAsync();
            Assert.Equal("Setup cannot start", f.CurrentLayout!.Title);
            Assert.Equal("state", Assert.Single(_engine.Requests).Operation);
        });
    }

    [Fact]
    public void Administrator_rights_are_asked_for_on_the_first_page() => Run(Snapshots.Sample(elevated: false), null, async f =>
    {
        await f.NextAsync();
        Assert.Equal(SetupAction.Local, _shell.Restarted);
        Assert.Equal(WizardPage.Action, f.CurrentPage);
        Assert.Contains("administrator rights", f.CurrentLayout!.ProblemText);
        Assert.Empty(_engine.Requests);
    });

    [Fact]
    public void A_wrong_answer_is_said_and_gets_the_keyboard() => Run(Snapshots.Sample(), SetupAction.Local, async f =>
    {
        f.Model!.RetentionDays = "x";
        await f.NextAsync();
        Assert.Equal(WizardPage.Local, f.CurrentPage);
        Assert.NotNull(f.CurrentLayout!.ProblemText);
        Assert.Same(Named<TextBox>(f, "Days of history to keep"), f.ActiveControl);
    });

    [Fact]
    public void Opening_grafana_to_the_network_is_confirmed_and_no_means_signing_in() => Run(Snapshots.Sample(), SetupAction.Local, async f =>
    {
        f.Model!.GrafanaLan = true;
        await f.NextAsync();
        Assert.Single(_shell.Asked);
        Assert.False(f.Model.GrafanaAnonymous);
        Assert.Equal(WizardPage.Local, f.CurrentPage);
        f.Model.GrafanaAnonymous = _shell.Yes = true;
        await f.NextAsync();
        Assert.Equal(WizardPage.Options, f.CurrentPage);
        Assert.True(f.Model.GrafanaAnonymous);
    });

    [Fact]
    public void An_unknown_influxdb_is_asked_about_only_when_it_does_not_answer()
    {
        _engine.Answers["test-influx"] = () => SetupResult.Failed(3, "No answer");
        Run(Snapshots.Sample(), SetupAction.Remote, async f =>
        {
            f.Model!.InfluxUrl = "https://influx.example.lan:8086";
            await f.NextAsync();
            Assert.Equal(WizardPage.Influx, f.CurrentPage);
            Assert.Contains("No answer", f.CurrentLayout!.ProblemText);
            Named<RadioButton>(f, "InfluxDB 2.x").Checked = true;
            await f.NextAsync();
            Assert.Equal((WizardPage.Account, 2), (f.CurrentPage, f.Model.InfluxMajor));
        });
    }

    [Fact]
    public void A_refused_grafana_sign_in_stops_before_the_install()
    {
        _engine.Answers["test-grafana"] = () => SetupResult.Failed(3, "Grafana refused the token.");
        Run(Snapshots.Sample(), SetupAction.Remote, async f =>
        {
            f.Model!.InfluxMajor = 1;
            f.Model.SendDashboard = true;
            f.Model.GrafanaUrl = "https://grafana.example.lan";
            f.Model.GrafanaToken = "t0ken";
            f.ShowPage(WizardPage.Grafana);
            await f.NextAsync();
            Assert.Equal(WizardPage.Grafana, f.CurrentPage);
            Assert.Contains("refused", f.CurrentLayout!.ProblemText);
        });
    }

    [Fact]
    public void Setup_does_not_go_on_without_hwinfo()
    {
        var found = "shm-disabled";
        _engine.Answers["state"] = () => new SetupResult(true, 0, "", System.Text.Json.JsonSerializer.SerializeToElement(new { hwinfo = new { state = found, message = "m" } }));
        Run(Snapshots.Sample(hwinfo: "shm-disabled"), SetupAction.Local, async f =>
        {
            f.ShowPage(WizardPage.Hwinfo);
            await f.NextAsync();
            Assert.Equal(WizardPage.Hwinfo, f.CurrentPage);
            Assert.NotNull(f.CurrentLayout!.ProblemText);
            found = "healthy";
            await f.NextAsync();
            Assert.Equal(WizardPage.Options, f.CurrentPage);
        });
    }

    [Fact]
    public void A_preview_changes_nothing_and_can_go_on_to_the_install() => Run(Snapshots.Sample(), SetupAction.Local, async f =>
    {
        f.ShowPage(WizardPage.Summary);
        await f.ApplyAsync(planOnly: true);
        Assert.Null(f.LastResult);
        await f.NextAsync();
        Assert.Equal(["plan", "install"], _engine.Requests.Select(r => r.Operation));
    });

    [Fact]
    public void Closing_during_an_install_asks_first() => Run(Snapshots.Sample(), SetupAction.Local, async f =>
    {
        _engine.Hang = true;
        var run = f.ApplyAsync(planOnly: false);
        f.Close();
        Assert.False(f.IsDisposed);
        Assert.False(run.IsCompleted);
        Assert.True(_shell.Blocked);
        Assert.Single(_shell.Asked);
        _shell.Yes = true;
        f.Close();
        await run;
        Assert.True(f.ShowsResult);
        Assert.Equal(SetupResult.StoppedByUser, f.LastResult!.ExitCode);
        Assert.False(_shell.Blocked);
    });

    [Fact]
    public void Stopping_a_preview_goes_back_without_a_question() => Run(Snapshots.Sample(), SetupAction.Local, async f =>
    {
        _engine.Hang = true;
        var run = f.ApplyAsync(planOnly: true);
        f.Cancel();
        await run;
        Assert.Empty(_shell.Asked);
        Assert.False(f.IsDisposed);
        f.Back();
        Assert.Equal(WizardPage.Summary, f.CurrentPage);
    });

    [Fact]
    public void Secrets_are_kept_for_another_try_and_forgotten_after_success() => Run(Snapshots.Sample(), SetupAction.Local, async f =>
    {
        f.Model!.GrafanaAnonymous = false;
        f.Model.AdminPassword = f.Model.AdminPasswordAgain = "S3ntinel-Secret-42";
        _engine.Answers["install"] = () => SetupResult.Failed(4, "no");
        await f.ApplyAsync(planOnly: false);
        Assert.NotEqual("", f.Model.AdminPassword);
        _engine.Answers.Clear();
        await f.ApplyAsync(planOnly: false);
        Assert.Equal("", f.Model.AdminPassword + f.Model.AdminPasswordAgain);
        All(f).OfType<Button>().First(b => b.Text == "&Copy the log").PerformClick();
        Assert.Contains("==> Preflight", _shell.Copied);
        Assert.DoesNotContain("S3ntinel", _shell.Copied);
    });

    [Fact]
    public void Everything_that_takes_an_answer_has_a_name() => Run(Snapshots.Sample(collector: "untrusted", hwinfo: "missing", legacy: true), SetupAction.Remote, f =>
    {
        f.Model!.InfluxMajor = 1;
        f.Model.SendDashboard = true;
        f.Model.GrafanaUsesToken = false;
        foreach (var page in f.Model.Pages())
        {
            f.ShowPage(page);
            foreach (var c in All(f).Where(c => c is TextBox or RadioButton or CheckBox)) Assert.False(string.IsNullOrWhiteSpace(c.AccessibleName), $"{page}: {c.GetType().Name}");
            foreach (var card in All(f).OfType<ChoiceRow>()) Assert.Equal(card.Title, card.AccessibilityObject.Name);
        }
        f.ShowPage(WizardPage.Grafana);
        Assert.True(Named<TextBox>(f, "Password").UseSystemPasswordChar);
        return Task.CompletedTask;
    });

    [Fact]
    public void Arrow_keys_choose_an_option() => Run(Snapshots.Sample(), null, f =>
    {
        var group = All(f).OfType<ChoiceGroup>().Single();
        group.Rows[0].FocusBox();
        var press = typeof(ChoiceGroup).GetMethod("ProcessDialogKey", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic)!;
        Assert.Equal(true, press.Invoke(group, [Keys.Down]));
        Assert.Equal(SetupAction.Remote, f.Model!.Action);
        Assert.Single(group.Rows, r => r.Checked);
        press.Invoke(group, [Keys.Up]);
        press.Invoke(group, [Keys.Up]);
        Assert.Equal(SetupAction.Generate, f.Model.Action);
        return Task.CompletedTask;
    });

    [Fact]
    public void Every_page_can_be_drawn()
    {
        var folder = Directory.CreateTempSubdirectory("wtf-pages-").FullName;
        try
        {
            var thread = new Thread(() => Assert.Equal(0, WizardEntry.Run(["--snapshot", folder])));
            thread.SetApartmentState(ApartmentState.STA);
            thread.Start();
            Assert.True(thread.Join(TimeSpan.FromMinutes(2)));
            var names = Directory.GetFiles(folder, "*.png").Select(Path.GetFileNameWithoutExtension).ToArray();
            Assert.Equal(49, names.Length);
            Assert.All(Directory.GetFiles(folder), p => Assert.True(new FileInfo(p).Length > 5000));
        }
        finally { Directory.Delete(folder, recursive: true); }
    }
}
