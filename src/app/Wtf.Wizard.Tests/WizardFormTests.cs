using System.Windows.Forms;
using Xunit;

namespace Wtf.Wizard.Tests;

/// <summary>The window itself, off the screen, with a stand-in engine and a stand-in for everything it asks of Windows.</summary>
[Collection(WindowTests.Name)]
public sealed class WizardFormTests
{
    private readonly FakeEngine _engine = new();
    private readonly FakeShell _shell = new();

    /// <summary>Runs a test on a thread of its own with a message loop, as the program does.</summary>
    private void Run(SetupState state, SetupAction? start, Func<WizardForm, Task> test, bool now = false)
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            using var form = new WizardForm(_engine, @"C:\setup", start, _shell, now) { StartPosition = FormStartPosition.Manual, Location = new(-20000, -20000), ShowInTaskbar = false };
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
        Assert.Equal([WizardPage.Action, WizardPage.Local, WizardPage.Options, WizardPage.Dashboards], seen);
        Assert.Empty(_engine.Requests);
        f.Back();
        Assert.Equal(WizardPage.Dashboards, f.CurrentPage);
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

    /// <summary>The engine finds an install to upgrade.</summary>
    private void Finds(string source = "hwinfo", string hwinfo = "healthy", bool elevated = true, string? collector = "signed") => _engine.Answers["state"] = () =>
    {
        System.Text.Json.Nodes.JsonObject? data = null;
        Snapshots.Sample(installed: "remote", source: source, hwinfo: hwinfo, elevated: elevated, collector: collector, change: d => data = d);
        return new SetupResult(true, 0, "", System.Text.Json.JsonSerializer.SerializeToElement(data));
    };

    [Fact]
    public void An_update_upgrades_with_the_recorded_settings_without_a_click()
    {
        Finds();
        Run(Snapshots.Sample(), SetupAction.Upgrade, async f =>
        {
            await f.LoadAsync();
            Assert.Equal(["state", "install"], _engine.Requests.Select(r => r.Operation));
            Assert.True(f.LastResult!.Ok);
            Assert.True(f.ShowsResult);
        }, now: true);
    }

    [Theory]
    [InlineData("", "healthy", true, "signed", WizardPage.Source)]                 // a 1.x install: which sensors?
    [InlineData("hwinfo", "not-running", true, "signed", WizardPage.Hwinfo)]
    [InlineData("hwinfo", "healthy", true, "untrusted", WizardPage.Trust)]
    [InlineData("hwinfo", "healthy", false, "signed", WizardPage.Summary)]         // Windows has to ask first
    internal void An_update_asks_what_is_still_a_question(string source, string hwinfo, bool elevated, string collector, WizardPage page)
    {
        Finds(source, hwinfo, elevated, collector);
        Run(Snapshots.Sample(), SetupAction.Upgrade, async f =>
        {
            await f.LoadAsync();
            Assert.Equal((page, "state"), (f.CurrentPage, Assert.Single(_engine.Requests).Operation));
        }, now: true);
    }

    [Fact]
    public void Setup_opened_for_an_upgrade_waits_for_the_button()
    {
        Finds();
        Run(Snapshots.Sample(), SetupAction.Upgrade, async f =>
        {
            await f.LoadAsync();
            Assert.Equal((WizardPage.Summary, "state"), (f.CurrentPage, Assert.Single(_engine.Requests).Operation));
        });
    }

    [Theory]
    [InlineData(4, "This PC still runs version 1.15.0.", "Try again")]
    [InlineData(1, "The setup files of version 2.0.0 stay on this PC.", "Try again")]
    [InlineData(5, null, null)]
    public void An_update_that_failed_says_what_runs_now_and_how_to_finish(int exitCode, string? says, string? offers)
    {
        Finds();
        _engine.Answers["install"] = () => SetupResult.Failed(exitCode, "It failed.");
        Run(Snapshots.Sample(), SetupAction.Upgrade, async f =>
        {
            await f.LoadAsync();
            var texts = string.Join("\n", All(f).OfType<Label>().Select(l => l.Text));
            Assert.Contains("It failed.", texts);
            Assert.Equal(says is not null, texts.Contains("choose 'Finish the update to 2.0.0...' in the tray's menu"));
            if (says is not null) Assert.Contains(says, texts);
            Assert.Equal(exitCode == 4, texts.Contains("still runs version"));
            Assert.Equal(offers is not null, All(f).OfType<Button>().Any(b => b.Text == "&Try again"));
        }, now: true);
    }

    [Fact]
    public void Administrator_rights_are_asked_for_on_the_first_page() => Run(Snapshots.Sample(elevated: false), null, async f =>
    {
        await f.NextAsync();
        Assert.Equal(SetupAction.Local, _shell.Restarted);
        Assert.Equal(WizardPage.Action, f.CurrentPage);
        Assert.Contains("administrator rights", f.CurrentLayout!.ProblemText);
        Assert.Empty(_engine.Requests);
        _shell.Refuses = "This program is blocked by group policy.";
        await f.NextAsync();
        Assert.Contains("(This program is blocked by group policy)", f.CurrentLayout!.ProblemText);
        _shell.Refuses = null;
        await f.NextAsync();
        Assert.True(f.IsDisposed);
    });

    [Fact]
    public void What_setup_was_started_for_survives_getting_administrator_rights() => Run(Snapshots.Sample(elevated: false, locked: true), SetupAction.Upgrade, async f =>
    {
        Assert.Equal(SetupAction.Manage, f.Model!.Action);
        await f.NextAsync();
        Assert.Equal(SetupAction.Upgrade, _shell.Restarted);
        f.Model.Action = SetupAction.Generate;
        await f.NextAsync();
        Assert.Equal(WizardPage.Influx, f.CurrentPage);
    });

    private static void Server(SetupModel m) { m.InfluxUrl = "https://influx.example.lan:8086"; m.InfluxMajor = 1; m.Password = "made-up"; }

    private void Knows(System.Text.Json.JsonElement pcs) => _engine.Answers["pcs"] = () => new(true, 0, "", pcs);

    [Fact]
    public void A_pc_the_database_knows_is_offered_its_history()
    {
        Knows(Snapshots.SamplePcs());
        Run(Snapshots.Sample(), SetupAction.Remote, async f =>
        {
            Server(f.Model!);
            f.ShowPage(WizardPage.Grafana);
            await f.NextAsync();
            Assert.Equal((WizardPage.Pc, "This PC is known"), (f.CurrentPage, f.CurrentLayout!.Title));
            Assert.Equal("TEST-OLD-PC", f.Model!.PcAnswer);
            await f.NextAsync();
            Assert.Equal(WizardPage.Summary, f.CurrentPage);
            Assert.Contains(("This PC", "continues the history of TEST-OLD-PC"), f.Model.Summary());
            await f.NextAsync();
            Assert.Equal(["pcs", "install"], _engine.Requests.Select(r => r.Operation));
            Assert.Equal("TEST-OLD-PC", _engine.Requests[1].Parameters["ContinuePc"]);
            Assert.False(_engine.Requests[0].Parameters.ContainsKey("ContinuePc"));
        });
    }

    [Fact]
    public void A_pc_the_database_does_not_know_is_not_asked_about()
    {
        Knows(Snapshots.SamplePcs(ask: false));
        Run(Snapshots.Sample(), SetupAction.Remote, async f =>
        {
            Server(f.Model!);
            f.ShowPage(WizardPage.Grafana);
            await f.NextAsync();
            Assert.Equal(WizardPage.Summary, f.CurrentPage);
            Assert.DoesNotContain(f.Model!.Summary(), r => r.Name == "This PC");
            await f.NextAsync();
            Assert.DoesNotContain(_engine.Requests[^1].Parameters.Keys, k => k is "ContinuePc" or "PcName");
        });
    }

    [Fact]
    public void A_name_that_is_taken_asks_for_another_one()
    {
        Knows(Snapshots.SamplePcs(taken: true));
        Run(Snapshots.Sample(), SetupAction.Remote, async f =>
        {
            Server(f.Model!);
            f.ShowPage(WizardPage.Grafana);
            await f.NextAsync();
            Assert.Equal((WizardPage.Pc, SetupModel.PcNew, "GAMING-PC-7f3a"), (f.CurrentPage, f.Model!.PcAnswer, f.Model.PcName));
            f.Model.PcName = "a name";
            await f.NextAsync();
            Assert.Equal(PcLookup.NameProblem, f.CurrentLayout!.ProblemText);
            f.Model.PcName = "TEST-DECK";
            Knows(System.Text.Json.JsonSerializer.SerializeToElement(new { @checked = true, action = "stop" }));
            await f.NextAsync();
            Assert.Contains("already has data of a PC named TEST-DECK", f.CurrentLayout!.ProblemText);
            f.Model.PcName = "GAMING-PC-7f3a";
            Knows(System.Text.Json.JsonSerializer.SerializeToElement(new { @checked = true, action = "register" }));
            await f.NextAsync();
            Assert.Equal(WizardPage.Summary, f.CurrentPage);
            await f.NextAsync();
            Assert.Equal("GAMING-PC-7f3a", _engine.Requests[^1].Parameters["PcName"]);
        });
    }

    [Fact]
    public void An_account_that_can_only_write_can_be_given_one_that_reads()
    {
        Knows(Snapshots.SamplePcs(readable: false));
        Run(Snapshots.Sample(), SetupAction.Remote, async f =>
        {
            Server(f.Model!);
            f.ShowPage(WizardPage.Grafana);
            await f.NextAsync();
            Assert.Equal((WizardPage.Pc, Wording.ReadLoginTitle), (f.CurrentPage, f.CurrentLayout!.Title));
            f.Model!.ReadUsername = "reader";
            await f.NextAsync();
            Assert.Contains("cannot read the database either", f.CurrentLayout!.ProblemText);
            Knows(Snapshots.SamplePcs());
            await f.NextAsync();
            Assert.Equal("This PC is known", f.CurrentLayout!.Title);
            Assert.Equal("reader", _engine.Requests[^1].Parameters["ReadUsername"]);
            Knows(Snapshots.SamplePcs(readable: false));
            f.ShowPage(WizardPage.Grafana);
            await f.NextAsync();
            f.Model.ReadUsername = "";
            await f.NextAsync();      // without one: on
            Assert.Equal(WizardPage.Summary, f.CurrentPage);
        });
    }

    [Fact]
    public void A_look_up_that_failed_asks_for_a_name_not_for_another_login()
    {
        Knows(Snapshots.SamplePcs(failed: true));
        Run(Snapshots.Sample(), SetupAction.Remote, async f =>
        {
            Server(f.Model!);
            f.ShowPage(WizardPage.Grafana);
            await f.NextAsync();
            Assert.Equal((WizardPage.Pc, "The database could not be searched"), (f.CurrentPage, f.CurrentLayout!.Title));
            Assert.Equal((SetupModel.PcNew, "GAMING-PC"), (f.Model!.PcAnswer, f.Model.PcName));
            await f.NextAsync();
            Assert.Equal(WizardPage.Summary, f.CurrentPage);
            await f.NextAsync();
            Assert.Equal("GAMING-PC", _engine.Requests[^1].Parameters["PcName"]);      // without it, an install that nobody watches stops
        });
    }

    [Fact]
    public void An_upgrade_that_stops_to_ask_which_pc_this_is_asks_it()
    {
        Finds();
        _engine.Answers["install"] = () => new(false, 2, "The name is taken.", Snapshots.SamplePcs(taken: true));
        Run(Snapshots.Sample(), SetupAction.Upgrade, async f =>
        {
            await f.LoadAsync();
            Assert.Equal((WizardPage.Pc, "The name is taken"), (f.CurrentPage, f.CurrentLayout!.Title));
            _engine.Answers.Remove("install");
            await f.NextAsync();
            await f.NextAsync();
            Assert.Equal(("install", "GAMING-PC-7f3a"), (_engine.Requests[^1].Operation, _engine.Requests[^1].Parameters["PcName"]));
            Assert.True(f.LastResult!.Ok);
        }, now: true);
    }

    [Fact]
    public void Changing_the_settings_opens_their_own_window_and_closes_setup() => Run(Snapshots.Sample(installed: "remote"), null, async f =>
    {
        f.Model!.Action = SetupAction.Change;
        _shell.Refuses = "blocked.";
        await f.NextAsync();
        Assert.Equal(WizardPage.Action, f.CurrentPage);
        Assert.Contains("(blocked)", f.CurrentLayout!.ProblemText);
        _shell.Refuses = null;
        await f.NextAsync();
        Assert.Equal([SetupAction.Change, SetupAction.Change], _shell.Continued);
        Assert.True(f.IsDisposed);
        Assert.Empty(_engine.Requests);
    });

    [Fact]
    public void A_preview_that_cannot_be_shown_is_not_offered()
    {
        static bool Offers(WizardForm f) { f.ShowPage(WizardPage.Summary); return All(f).OfType<Button>().Any(b => b.Text.Contains("&show")); }
        Run(Snapshots.Sample(), SetupAction.Local, f => { Assert.True(Offers(f)); return Task.CompletedTask; });
        Run(Snapshots.Sample(hwinfo: "missing"), SetupAction.Local, f => { Assert.False(Offers(f)); return Task.CompletedTask; });
        Run(Snapshots.Sample(), SetupAction.Generate, f => { Assert.False(Offers(f)); return Task.CompletedTask; });
    }

    [Fact]
    public void Closing_hwinfo_leads_to_letting_setup_change_and_start_it()
    {
        _engine.Answers["state"] = () => new SetupResult(true, 0, "", System.Text.Json.JsonSerializer.SerializeToElement(new { hwinfo = new { state = "not-running", message = "m", canStart = true } }));
        Run(Snapshots.Sample(hwinfo: "shm-disabled"), SetupAction.Local, async f =>
        {
            f.ShowPage(WizardPage.Hwinfo);
            await f.NextAsync();
            Assert.Equal((WizardPage.Hwinfo, HwinfoChoice.Configure), (f.CurrentPage, f.Model!.HwinfoChoice));
            Assert.Null(f.CurrentLayout!.ProblemText);
            f.Model.HwinfoChoice = HwinfoChoice.Myself;
            await f.NextAsync();
            Assert.NotNull(f.CurrentLayout!.ProblemText);
        });
    }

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

    /// <summary>Task Manager and other programs close a window with this message, which Windows Forms tells apart from its own X.</summary>
    [Fact]
    public void Another_program_closing_the_window_asks_too_and_only_once() => Run(Snapshots.Sample(), SetupAction.Local, async f =>
    {
        const int wmClose = 0x10;
        _engine.Hang = true;
        var run = f.ApplyAsync(planOnly: false);
        _shell.WhileAsking = () => SendMessage(f.Handle, wmClose, 0, 0);
        SendMessage(f.Handle, wmClose, 0, 0);
        Assert.Single(_shell.Asked);
        Assert.False(run.IsCompleted);
        _shell.Yes = true;
        SendMessage(f.Handle, wmClose, 0, 0);
        await run;
        Assert.Equal(2, _shell.Asked.Count);
        Assert.True(f.ShowsResult);
    });

    [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "SendMessageW")]
    private static extern nint SendMessage(nint window, int message, nint wide, nint low);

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
    public void Development_builds_are_named_and_not_installed_without_the_tick() => Run(Snapshots.Sample(app: "untrusted", collector: "untrusted"), SetupAction.Local, async f =>
    {
        f.ShowPage(WizardPage.Trust);
        var text = string.Join("\n", All(f).OfType<Label>().Select(l => l.Text));
        Assert.Contains("The app: ", text);
        Assert.Contains("The sensor collector: ", text);
        await f.NextAsync();
        Assert.Equal(WizardPage.Trust, f.CurrentPage);
        Assert.NotNull(f.CurrentLayout!.ProblemText);
        All(f).OfType<ChoiceRow>().Single().Checked = true;
        await f.NextAsync();
        Assert.Equal(WizardPage.Options, f.CurrentPage);
    });

    [Fact]
    public void Another_open_setup_window_is_explained_and_the_install_tried_again() => Run(Snapshots.Sample(), SetupAction.Local, async f =>
    {
        _engine.Answers["install"] = () => new SetupResult(false, 2, "close it", System.Text.Json.JsonSerializer.SerializeToElement(new { reason = "setup-window" }));
        await f.ApplyAsync(planOnly: false);
        Assert.Contains(All(f).OfType<Label>(), l => l.Text == "Close the other setup window first");
        _engine.Answers.Clear();
        All(f).OfType<Button>().Single(b => b.Text == "&Try again").PerformClick();
        for (var i = 0; i < 200 && f.LastResult is not { Ok: true }; i++) await Task.Delay(10);
        Assert.Equal(["install", "install"], _engine.Requests.Select(r => r.Operation));
        Assert.DoesNotContain(All(f).OfType<Button>(), b => b.Text == "&Try again");
    });

    [Theory]
    [InlineData(4, true)]
    [InlineData(5, false)]
    [InlineData(7, false)]
    public void Trying_again_is_offered_when_it_can_help(int exitCode, bool offered) => Run(Snapshots.Sample(), SetupAction.Local, async f =>
    {
        _engine.Answers["install"] = () => SetupResult.Failed(exitCode, "no");
        await f.ApplyAsync(planOnly: false);
        Assert.Equal(offered, All(f).OfType<Button>().Any(b => b.Text == "&Try again"));
    });

    [Fact]
    public void Everything_that_takes_an_answer_has_a_name() => Run(Snapshots.Sample(app: "untrusted", collector: "untrusted", hwinfo: "missing", legacy: true), SetupAction.Remote, f =>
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
            Assert.Equal(58, names.Length);
            Assert.All(Directory.GetFiles(folder), p => Assert.True(new FileInfo(p).Length > 5000));
        }
        finally { Directory.Delete(folder, recursive: true); }
    }
}
