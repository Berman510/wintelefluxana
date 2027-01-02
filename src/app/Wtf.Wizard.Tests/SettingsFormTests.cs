using Wtf.Branding;
using System.Text.Json;
using System.Windows.Forms;
using Xunit;

namespace Wtf.Wizard.Tests;

/// <summary>The settings window itself, off the screen, with a stand-in engine and a stand-in for everything it asks of Windows.</summary>
[Collection(WindowTests.Name)]
public sealed class SettingsFormTests
{
    private readonly FakeEngine _engine = new();
    private readonly FakeShell _shell = new();

    private static SetupState Remote(string source = SetupModel.Hwinfo, string? app = null, string hwinfo = "healthy") =>
        Snapshots.Sample(installed: "remote", source: source, collector: "signed", app: app, hwinfo: hwinfo, grafanaToken: true);

    private static SetupState WithSensors(string source = SetupModel.Hwinfo, bool token = true) => Snapshots.Sample(installed: "remote", source: source, collector: "signed", grafanaToken: token, change: d =>
    {
        d["catalog"] = SampleCatalog.Catalog();
        d["choices"] = SampleCatalog.Off(notCollected: ["not|here", SampleCatalog.Id("gpu0", "GPU Fan1")]);
    });

    private static SetupState Local() => Snapshots.Sample(installed: "local", source: SetupModel.Hwinfo, collector: "signed");

    /// <summary>Runs a test on a thread of its own with a message loop, as the program does.</summary>
    private void Run(SetupState? state, Func<SettingsForm, Task> test)
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            using var form = new SettingsForm(_engine, @"C:\setup", _shell) { StartPosition = FormStartPosition.Manual, Location = new(-20000, -20000), ShowInTaskbar = false };
            if (state is not null) form.Use(state);
            form.Shown += async (_, _) =>
            {
                try { await test(form); }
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

    private static T On<T>(SettingsForm f, SettingsTab tab, string name) where T : Control => All(f.Tabs!.TabPages[(int)tab]).OfType<T>().First(c => c.AccessibleName == name);

    private static Button Press(SettingsForm f, string text) => All(f).OfType<Button>().Single(b => b.Text == text);

    [Fact]
    public void Every_setting_is_there_at_once_and_nothing_changed_cannot_be_applied() => Run(Remote(), async f =>
    {
        Assert.Equal(["General", "Sensors", "Dashboard", "Database", "Grafana", "About"], f.Tabs!.TabPages.Cast<TabPage>().Select(p => p.Text));
        Assert.False(f.CanApply);
        Assert.Equal("", f.MessageText);
        Assert.Equal("https://influx.example.lan:8086", On<TextBox>(f, SettingsTab.Database, "Address").Text);
        Assert.Equal("https://grafana.example.lan", On<TextBox>(f, SettingsTab.Grafana, "Address").Text);
        Assert.True(On<CheckBox>(f, SettingsTab.Dashboard, "Case display").Checked);
        Assert.StartsWith("Tall", On<ComboBox>(f, SettingsTab.Dashboard, "Layout of the case display").Text);
        Assert.False(On<CheckBox>(f, SettingsTab.Dashboard, "Phone overview").Checked);
        await f.ApplyAsync(close: false);
        Assert.Empty(_engine.Requests);
        await f.ApplyAsync(close: true);      // OK
        Assert.True(f.IsDisposed);
        Assert.Empty(_engine.Requests);
    });

    [Fact]
    public void Apply_follows_what_is_changed_and_whether_it_can_be_right() => Run(Remote(), async f =>
    {
        var buffer = On<CheckBox>(f, SettingsTab.General, "Keep unsent data on disk");
        buffer.Checked = true;
        Assert.True(f.CanApply);
        Assert.Contains("collecting restarts briefly", f.MessageText);
        buffer.Checked = false;
        Assert.False(f.CanApply);
        var address = On<TextBox>(f, SettingsTab.Database, "Address");
        address.Text = "influx";
        Assert.False(f.CanApply);
        Assert.StartsWith("Database: Enter a full address", f.MessageText);
        Assert.Equal(0, f.Tabs!.SelectedIndex);
        await f.ApplyAsync(close: true);      // OK goes to it
        Assert.Equal((int)SettingsTab.Database, f.Tabs.SelectedIndex);
        Assert.False(f.IsDisposed);
        Assert.Empty(_engine.Requests);
        address.Text = "https://influx.example.lan:8086";
        Assert.False(f.CanApply);
    });

    [Fact]
    public void What_opens_first_is_one_of_the_ticked_dashboards() => Run(Remote(), f =>
    {
        var first = On<ComboBox>(f, SettingsTab.Dashboard, "Opens first");
        Assert.Equal(["Canvas overview", "Full dashboard"], first.Items.Cast<string>());
        On<CheckBox>(f, SettingsTab.Dashboard, "Phone overview").Checked = true;
        Assert.Equal(3, first.Items.Count);
        On<CheckBox>(f, SettingsTab.Dashboard, "Canvas overview").Checked = false;
        Assert.Equal("Full dashboard", first.Text);
        On<CheckBox>(f, SettingsTab.Dashboard, "Phone overview").Checked = On<CheckBox>(f, SettingsTab.Dashboard, "Full dashboard").Checked = false;
        Assert.False(first.Enabled);
        Assert.True(f.CanApply);
        return Task.CompletedTask;
    });

    [Fact]
    public void Applying_sends_only_the_change_and_comes_back_with_the_settings_as_they_are_now()
    {
        _engine.Answers["state"] = () => new(true, 0, "", JsonSerializer.SerializeToElement(new { elevated = true, version = "2.0.0", installed = new { version = "2.0.0", mode = "local" }, settings = new { diskBuffer = true, tray = true } }));
        Run(Remote(), async f =>
        {
            On<CheckBox>(f, SettingsTab.General, "Keep unsent data on disk").Checked = true;
            await f.ApplyAsync(close: false);
            var sent = Assert.Single(_engine.Requests);
            Assert.Equal(("install", "DiskBuffer Upgrade"), (sent.Operation, string.Join(" ", sent.Parameters.Keys)));
            Assert.Equal("The settings are applied", f.CurrentRun!.TitleText);
            Assert.True(f.LastResult!.Ok);
            Assert.False(_shell.Blocked);
            await f.BackAsync();
            Assert.Equal("state", _engine.Requests[^1].Operation);
            Assert.True(On<CheckBox>(f, SettingsTab.General, "Keep unsent data on disk").Checked);
            Assert.False(f.CanApply);
        });
    }

    [Fact]
    public void After_a_failure_that_changed_nothing_what_was_typed_is_still_there() => Run(Remote(), async f =>
    {
        _engine.Answers["install"] = () => SetupResult.Failed(4, "no");
        On<TextBox>(f, SettingsTab.Database, "Password").Text = "S3ntinel-Secret-42";
        await f.ApplyAsync(close: true);
        Assert.Equal(1, All(f).OfType<Button>().Count(b => b.Text == "&Try again"));
        Assert.DoesNotContain("S3ntinel", f.CurrentRun!.LogText());
        await f.BackAsync();
        Assert.Equal("S3ntinel-Secret-42", On<TextBox>(f, SettingsTab.Database, "Password").Text);
        Assert.True(f.CanApply);
        _engine.Answers.Clear();
        await f.ApplyAsync(close: true);
        Assert.Equal("", f.Model!.Edited.Password);
    });

    [Fact]
    public void Saved_secrets_are_not_shown_and_an_empty_field_says_that_it_keeps_them() => Run(Remote(), f =>
    {
        foreach (var box in (TextBox[])[On<TextBox>(f, SettingsTab.Database, "Password"), On<TextBox>(f, SettingsTab.Grafana, "Token")])
        {
            Assert.True(box.UseSystemPasswordChar);
            Assert.Equal(("", "Empty: keep the saved one"), (box.Text, box.PlaceholderText));
            Assert.Equal(box.PlaceholderText, box.AccessibleDescription);
        }
        On<TextBox>(f, SettingsTab.Database, "Address").Text = "https://other.example.lan";
        Assert.DoesNotContain("saved", On<TextBox>(f, SettingsTab.Database, "Password").PlaceholderText);
        return Task.CompletedTask;
    });

    [Fact]
    public void What_does_not_apply_is_off_and_says_why() => Run(Remote(), f =>
    {
        var wire = On<CheckBox>(f, SettingsTab.Sensors, "GPU power connector panels");
        Assert.False(wire.Enabled);
        Assert.Contains("2.0 collector", wire.AccessibleDescription);
        var fps = On<CheckBox>(f, SettingsTab.Sensors, "Gaming panels (FPS, frame times)");
        Assert.Contains("HWiNFO", fps.AccessibleDescription);
        On<ComboBox>(f, SettingsTab.Sensors, "Read them from").SelectedIndex = 1;
        Assert.True(fps.Enabled);
        Assert.True(fps.Checked);
        Assert.Contains("Intel PresentMon", fps.AccessibleDescription);
        On<CheckBox>(f, SettingsTab.Grafana, "Send the dashboard to my Grafana").Checked = false;
        Assert.False(On<TextBox>(f, SettingsTab.Grafana, "Address").Enabled);
        Assert.False(On<ComboBox>(f, SettingsTab.Grafana, "If you edited it").Enabled);
        return Task.CompletedTask;
    });

    [Fact]
    public void An_install_with_its_own_influxdb_has_no_server_to_fill_in() => Run(Local(), f =>
    {
        Assert.DoesNotContain(All(f.Tabs!.TabPages[(int)SettingsTab.Database]), c => c.AccessibleName is "Address" or "Password");
        var days = On<NumericUpDown>(f, SettingsTab.Database, "Days to keep");
        days.Text = "7";      // typed, and the field not left yet
        Assert.True(f.CanApply);
        Assert.Equal(7, f.Model!.Request().Parameters["RetentionDays"]);
        return Task.CompletedTask;
    });

    [Fact]
    public void Opening_grafana_to_the_network_is_confirmed_and_no_means_signing_in() => Run(Local(), async f =>
    {
        On<CheckBox>(f, SettingsTab.Grafana, "Let phones and other PCs on your network open Grafana").Checked = true;
        await f.ApplyAsync(close: false);
        Assert.Single(_shell.Asked);
        Assert.Empty(_engine.Requests);
        Assert.True(On<CheckBox>(f, SettingsTab.Grafana, "Require signing in").Checked);
        await f.ApplyAsync(close: false);
        Assert.Equal("install", Assert.Single(_engine.Requests).Operation);
    });

    [Fact]
    public void Development_builds_are_installed_only_after_a_yes() => Run(Remote(app: "untrusted"), async f =>
    {
        On<CheckBox>(f, SettingsTab.General, "Tray icon").Checked = false;
        await f.ApplyAsync(close: false);
        Assert.Equal("Install development builds?", Assert.Single(_shell.Asked));
        Assert.Empty(_engine.Requests);
        _shell.Yes = true;
        await f.ApplyAsync(close: false);
        Assert.True(Assert.Single(_engine.Requests).Parameters.ContainsKey("AllowUntrustedApp"));
    });

    [Fact]
    public void Another_server_is_looked_at_first_and_its_version_taken_over()
    {
        _engine.Answers["test-influx"] = () => new(true, 0, "InfluxDB 2.7.1 answers", JsonSerializer.SerializeToElement(new { major = 2 }));
        Run(Remote(), async f =>
        {
            On<TextBox>(f, SettingsTab.Database, "Address").Text = "https://other.example.lan";
            On<TextBox>(f, SettingsTab.Database, "Password").Text = "x";
            await f.ApplyAsync(close: false);
            Assert.Equal(["test-influx"], _engine.Requests.Select(r => r.Operation));
            Assert.Contains("This server is InfluxDB 2", f.MessageText);
            On<TextBox>(f, SettingsTab.Database, "Organization").Text = "home";
            On<TextBox>(f, SettingsTab.Database, "API token").Text = "t0ken";
            await f.ApplyAsync(close: false);
            var sent = _engine.Requests[^1];
            Assert.Equal("install", sent.Operation);
            Assert.Equal(["Token"], sent.Secrets.Keys);
        });
    }

    [Fact]
    public void A_refused_grafana_stops_before_the_installer()
    {
        _engine.Answers["test-grafana"] = () => SetupResult.Failed(3, "Grafana refused the token.");
        Run(Remote(), async f =>
        {
            On<TextBox>(f, SettingsTab.Grafana, "Token").Text = "t0ken";
            await f.ApplyAsync(close: false);
            Assert.Equal(["test-grafana"], _engine.Requests.Select(r => r.Operation));
            Assert.Contains("refused", f.MessageText);
            Assert.Equal((int)SettingsTab.Grafana, f.Tabs!.SelectedIndex);
        });
    }

    [Fact]
    public void Testing_a_connection_shows_the_answer_and_makes_room_for_it()
    {
        _engine.Answers["test-influx"] = () => new(true, 0, "InfluxDB 1.8.10 answers at https://influx.example.lan:8086", default);
        Run(Remote(), async f =>
        {
            var group = (SettingsGroup)On<TextBox>(f, SettingsTab.Database, "Address").Parent!.Parent!;
            f.Tabs!.SelectedIndex = (int)SettingsTab.Database;
            var before = group.Height;
            f.Press("TestInflux");
            Label? answer = null;
            for (var i = 0; i < 200 && answer is null; i++) { await Task.Delay(10); answer = All(group).OfType<Label>().FirstOrDefault(l => l.Text.Contains("1.8.10")); }
            Assert.NotNull(answer);
            Assert.True(answer.Visible);
            Assert.True(group.Height > before);
            Assert.False(f.CanApply);
            On<TextBox>(f, SettingsTab.Database, "Address").Text += "/";
            Assert.False(answer.Visible);
        });
    }

    // ---- sensors and panels
    private static ChoiceView View(SettingsForm f, string list) => (ChoiceView)f.Field(list).Parent!;

    private static void Send(Control c, int message, nint wide, nint low = 0)
    {
        var m = Message.Create(c.Handle, message, wide, low);
        if (!c.PreProcessMessage(ref m)) SendMessage(c.Handle, message, wide, low);
    }

    [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "SendMessageW")]
    private static extern nint SendMessage(nint window, int message, nint wide, nint low);

    [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "PostMessageW")]
    private static extern bool PostMessage(nint window, int message, nint wide, nint low);

    private static void Space(ChoiceTree t) => Send(t, 0x0100, (nint)Keys.Space);

    /// <summary>A click on the box of a node, or on its name.</summary>
    private static void Click(ChoiceTree t, TreeNode n, bool box, int message = 0x0201)
    {
        n.EnsureVisible();
        var (y, x) = (n.Bounds.Top + n.Bounds.Height / 2, box ? Enumerable.Range(0, n.Bounds.Left + 1).Reverse().First(x => t.HitTest(x, n.Bounds.Top + n.Bounds.Height / 2).Location == TreeViewHitTestLocations.StateImage) : n.Bounds.Left + 4);
        // Windows waits for the button to come up again after a click on a name: that has to be in the queue already.
        PostMessage(t.Handle, 0x0202, 0, (y << 16) | x);
        Send(t, message, 1, (y << 16) | x);
        Application.DoEvents();
    }

    /// <summary>The picture Windows has for a node's box: 1 off, 2 on, 3 some, 4 greyed out.</summary>
    private static int Box(ChoiceTree t, TreeNode n) => (int)(SendMessage(t.Handle, 0x1127, n.Handle, 0xF000) >> 12);

    [Fact]
    public void Ticking_sensors_with_the_mouse_and_the_keyboard_sends_the_new_list() => Run(WithSensors(), async f =>
    {
        f.Tabs!.SelectedIndex = (int)SettingsTab.Sensors;
        var tree = View(f, "Choices").Tree;
        var (cpu, gpu) = (tree.Nodes[0], tree.Nodes[1]);
        Assert.Equal((2, 3), (Box(tree, cpu), Box(tree, gpu)));
        Assert.EndsWith("(78 of 79)", gpu.Text);
        Assert.False(f.CanApply);

        Click(tree, cpu, box: false);
        Assert.False(f.CanApply);      // the name only selects
        cpu.Expand();
        Click(tree, cpu.Nodes[1], box: true);
        Assert.Equal((1, 3), (Box(tree, cpu.Nodes[1]), Box(tree, cpu)));
        Assert.True(f.CanApply);
        Click(tree, cpu.Nodes[1], box: true, message: 0x0203);      // a fast second click is one more click
        Assert.Equal((2, 2), (Box(tree, cpu.Nodes[1]), Box(tree, cpu)));
        Assert.False(f.CanApply);

        tree.SelectedNode = gpu;
        Space(tree);      // some: all of them
        Assert.Equal((2, 2), (Box(tree, gpu), Box(tree, gpu.Nodes[7])));
        Assert.EndsWith("(79 of 79)", gpu.Text);
        Space(tree);
        Assert.Equal((1, 1), (Box(tree, gpu), Box(tree, gpu.Nodes[7])));
        Space(tree);
        await f.ApplyAsync(close: false);
        var sent = Assert.Single(_engine.Requests).Parameters;
        Assert.Equal(["ExcludeSensor", "Upgrade"], sent.Keys);
        Assert.Equal(["not|here"], (string[])sent["ExcludeSensor"]);
    });

    [Fact]
    public void A_screen_reader_hears_the_boxes_and_can_press_them() => Run(WithSensors(), f =>
    {
        f.Tabs!.SelectedIndex = (int)SettingsTab.Sensors;
        var tree = View(f, "Choices").Tree;
        AccessibleObject At(int i) => tree.AccessibilityObject.GetChild(i)!;
        // What UI Automation asks a node for; .NET has no public name for it.
        object? Call(int i, string member, System.Reflection.BindingFlags kind) => typeof(AccessibleObject).InvokeMember(member, kind | System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic, null, At(i), null);
        string Ticked(int i) => Call(i, "ToggleState", System.Reflection.BindingFlags.GetProperty)!.ToString()!;
        // Half ticked is only in the name: .NET knows on and off for a node.
        Assert.Contains("78 of 79", At(1).Name);
        Assert.EndsWith("On", Ticked(0));
        Call(0, "Toggle", System.Reflection.BindingFlags.InvokeMethod);
        Assert.Equal(1, Box(tree, tree.Nodes[0]));
        Assert.EndsWith("Off", Ticked(0));
        Assert.Contains("(0 of ", At(0).Name);
        Assert.True(f.CanApply);
        return Task.CompletedTask;
    });

    [Fact]
    public void A_search_shows_less_and_its_buttons_change_only_that() => Run(WithSensors(), f =>
    {
        f.Tabs!.SelectedIndex = (int)SettingsTab.Sensors;
        var view = View(f, "Choices");
        var total = f.Model!.Choices!.Collected.Total;
        view.Search.Text = "hot spot";
        Assert.False(f.CanApply);
        Assert.Equal((2, "All shown", "None shown"), (view.Tree.Nodes.Count, view.AllButton.Text, view.NoneButton.Text));
        Assert.All(view.Tree.Nodes.Cast<TreeNode>(), n => Assert.True(n.IsExpanded));
        view.NoneButton.PerformClick();
        Assert.Contains($"{total - 3} of {total} sensors are collected. The search shows 2;", view.CountText);
        Assert.Equal(3, f.Model.Choices.Collected.Off.Length - 1);      // the two, the fan from before, and one that is not here

        view.Search.Focus();
        Send(view.Search, 0x0100, (nint)Keys.Enter);      // to what was found, and not OK
        Assert.False(f.IsDisposed);
        Assert.Empty(_engine.Requests);
        Send(view.Search, 0x0100, (nint)Keys.Escape);      // clears the search, and does not close the window
        Assert.False(f.IsDisposed);
        Assert.Equal(("", "All"), (view.Search.Text, view.AllButton.Text));
        Assert.All(view.Tree.Nodes.Cast<TreeNode>(), n => Assert.False(n.IsExpanded));
        view.Search.Text = "no such sensor";
        Assert.False(view.AllButton.Enabled);
        Assert.Contains("Nothing matches", view.CountText);
        return Task.CompletedTask;
    });

    [Fact]
    public void With_no_sensor_left_apply_is_off_and_ok_goes_to_the_list() => Run(WithSensors(), async f =>
    {
        f.Tabs!.SelectedIndex = (int)SettingsTab.Sensors;      // a button that is not on the screen cannot be pressed
        View(f, "Choices").NoneButton.PerformClick();
        f.Tabs.SelectedIndex = (int)SettingsTab.General;
        Assert.False(f.CanApply);
        Assert.StartsWith("Sensors: No sensor is ticked", f.MessageText);
        await f.ApplyAsync(close: true);
        Assert.Equal((int)SettingsTab.Sensors, f.Tabs!.SelectedIndex);
        Assert.Empty(_engine.Requests);
    });

    [Fact]
    public void What_is_not_collected_is_greyed_out_on_the_dashboard_tab() => Run(WithSensors(token: false), f =>
    {
        f.Tabs!.SelectedIndex = (int)SettingsTab.Dashboard;
        Assert.True(View(f, "HiddenPanels").Visible);
        ((RadioButton)f.Field("ShowSensors")).Checked = true;
        var view = View(f, "HiddenSensors");
        Assert.Equal((true, false), (view.Visible, View(f, "HiddenPanels").Visible));
        var fan = view.Tree.Nodes[1].Nodes[7];
        view.Tree.Nodes[1].Expand();
        Assert.Equal(4, Box(view.Tree, fan));
        Assert.EndsWith(" - not collected", fan.Text);
        Click(view.Tree, fan, box: true);
        Assert.False(f.CanApply);
        Assert.Contains(All(f.Tabs.SelectedTab!).OfType<Label>(), l => l.Visible && l.Text.Contains("import the changed dashboards"));
        f.Tabs.SelectedIndex = (int)SettingsTab.Sensors;
        View(f, "Choices").AllButton.PerformClick();
        f.Tabs.SelectedIndex = (int)SettingsTab.Dashboard;
        Assert.Equal(2, Box(view.Tree, fan));
        Assert.DoesNotContain("not collected", fan.Text);
        return Task.CompletedTask;
    });

    [Fact]
    public void Boxes_search_and_open_groups_survive_another_scaling() => Run(WithSensors(), f =>
    {
        f.Tabs!.SelectedIndex = (int)SettingsTab.Sensors;
        View(f, "Choices").Tree.Nodes[0].Expand();
        View(f, "Choices").Tree.SelectedNode = View(f, "Choices").Tree.Nodes[0].Nodes[2];
        Space(View(f, "Choices").Tree);
        ((ChoiceView)f.Field("HiddenPanels").Parent!).Search.Text = "gpu";
        Snapshots.ChangeDpi(f, f.DeviceDpi == 144 ? 96 : 144);
        var tree = View(f, "Choices").Tree;
        Assert.True(tree.Nodes[0].IsExpanded);
        Assert.Equal((3, 1), (Box(tree, tree.Nodes[0]), Box(tree, tree.Nodes[0].Nodes[2])));
        Assert.Equal("gpu", View(f, "HiddenPanels").Search.Text);
        Assert.True(f.CanApply);
        return Task.CompletedTask;
    });

    /// <summary>Generous limits, for a busy machine: what they catch is work that grows with the square of the sensors.</summary>
    [Fact]
    public void Hundreds_of_sensors_stay_quick() => Run(WithSensors(), f =>
    {
        f.Tabs!.SelectedIndex = (int)SettingsTab.Sensors;
        var view = View(f, "Choices");
        view.Tree.ExpandAll();
        long Took(int times, Action<int> work) { var clock = System.Diagnostics.Stopwatch.StartNew(); for (var i = 0; i < times; i++) work(i); return clock.ElapsedMilliseconds / times; }
        var tick = Took(20, _ => Space(view.Tree));
        var type = Took(10, i => view.Search.Text = i % 2 == 0 ? "core" : "c");
        view.Search.Text = "";
        var all = Took(10, i => (i % 2 == 0 ? view.NoneButton : view.AllButton).PerformClick());
        var build = Took(3, _ => f.ShowSettings());
        Assert.True(tick < 300 && type < 700 && all < 1500 && build < 4000, $"tick {tick} ms, type {type} ms, all {all} ms, build {build} ms");
        Console.WriteLine($"tick {tick} ms, type {type} ms, all {all} ms, build {build} ms");
        return Task.CompletedTask;
    });

    [Fact]
    public void What_opens_first_is_a_choice_and_only_with_the_2_0_collector()
    {
        Run(Remote(), f =>
        {
            f.Tabs!.SelectedIndex = (int)SettingsTab.Dashboard;
            var open = On<ComboBox>(f, SettingsTab.Dashboard, "Opens first");
            Assert.True(open.Visible);
            Assert.StartsWith("Canvas overview", open.Text);
            open.SelectedIndex = 1;
            Assert.True(f.CanApply);
            return Task.CompletedTask;
        });
        Run(Remote(source: ""), f =>
        {
            f.Tabs!.SelectedIndex = (int)SettingsTab.Dashboard;
            Assert.False(On<ComboBox>(f, SettingsTab.Dashboard, "Opens first").Enabled);
            Assert.False(On<CheckBox>(f, SettingsTab.Dashboard, "Canvas overview").Visible);
            return Task.CompletedTask;
        });
    }

    [Fact]
    public void Without_a_list_of_sensors_both_tabs_say_why() => Run(Remote(source: ""), f =>
    {
        foreach (var tab in (SettingsTab[])[SettingsTab.Sensors, SettingsTab.Dashboard])
        {
            Assert.Contains(All(f.Tabs!.TabPages[(int)tab]).OfType<Label>(), l => l.Text.Contains("needs the 2.0 collector"));
            Assert.Empty(All(f.Tabs.TabPages[(int)tab]).OfType<TreeView>());
        }
        On<ComboBox>(f, SettingsTab.Sensors, "Read them from").SelectedIndex = 1;
        Assert.Contains(All(f.Tabs!.TabPages[(int)SettingsTab.Dashboard]).OfType<Label>(), l => l.Text.Contains("not listed yet"));
        return Task.CompletedTask;
    });

    [Fact]
    public void The_tray_starts_with_windows_or_not() => Run(Snapshots.Sample(installed: "remote", source: SetupModel.Hwinfo, collector: "signed", change: d => d["trayStartup"] = "disabled"), async f =>
    {
        var box = On<CheckBox>(f, SettingsTab.General, "Start with Windows");
        Assert.Equal((false, true), (box.Checked, box.Enabled));
        Assert.Contains("Task Manager", box.AccessibleDescription);
        On<CheckBox>(f, SettingsTab.General, "Tray icon").Checked = false;
        Assert.False(box.Enabled);
        On<CheckBox>(f, SettingsTab.General, "Tray icon").Checked = true;
        Assert.False(f.CanApply);
        box.Checked = true;
        await f.ApplyAsync(close: false);
        Assert.Equal(true, Assert.Single(_engine.Requests).Parameters["TrayStartup"]);
    });

    [Fact]
    public void About_links_to_the_website() => Run(Remote(), f =>
    {
        var l = On<LinkLabel>(f, SettingsTab.About, "Website (wtfa.bermanoc.net)");
        typeof(LinkLabel).GetMethod("OnLinkClicked", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic)!.Invoke(l, [new LinkLabelLinkClickedEventArgs(l.Links[0])]);
        Assert.Equal("https://wtfa.bermanoc.net/", _shell.Opened);
        return Task.CompletedTask;
    });

    // ---- without settings to show
    [Fact]
    public void Without_administrator_rights_it_says_so_and_asks_windows_again() => Run(Snapshots.Sample(elevated: false, locked: true), f =>
    {
        var text = string.Join("\n", All(f).OfType<Label>().Select(l => l.Text));
        Assert.Contains("administrators only", text);
        Assert.DoesNotContain("denied", text, StringComparison.OrdinalIgnoreCase);
        Assert.Null(f.Tabs);
        Press(f, "&Ask Windows again").PerformClick();
        Assert.Equal(SetupAction.Change, _shell.Restarted);
        Assert.Contains("did not give", f.MessageText);
        _shell.Refuses = null;
        Press(f, "&Ask Windows again").PerformClick();
        Assert.True(f.IsDisposed);
        return Task.CompletedTask;
    });

    [Fact]
    public void Nothing_to_change_leads_to_setup()
    {
        foreach (var state in (SetupState[])[Snapshots.Sample(), Snapshots.Sample(installed: "remote", app: "damaged"), Snapshots.Sample(conflict: "newer")])
            Run(state, f =>
            {
                Assert.Null(f.Tabs);
                _shell.Refuses = null;
                Press(f, "Open &setup").PerformClick();
                Assert.True(f.IsDisposed);
                return Task.CompletedTask;
            });
        Assert.Equal([null, null, null], _shell.Continued);
    }

    [Fact]
    public void The_pc_is_read_first()
    {
        _engine.Answers["state"] = () => SetupResult.Failed(1, "cannot read");
        Run(null, async f =>
        {
            for (var i = 0; i < 200 && !All(f).OfType<Button>().Any(b => b.Text == "&Try again"); i++) await Task.Delay(10);
            Assert.Contains(All(f).OfType<Label>(), l => l.Text == "The settings could not be read");
            Assert.Equal("state", Assert.Single(_engine.Requests).Operation);
        });
    }

    [Fact]
    public void Leaving_for_setup_with_changes_asks_first() => Run(Remote(), f =>
    {
        _shell.Refuses = null;
        On<CheckBox>(f, SettingsTab.General, "Keep unsent data on disk").Checked = true;
        var click = typeof(LinkLabel).GetMethod("OnLinkClicked", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic)!;
        void Leave() { var l = On<LinkLabel>(f, SettingsTab.Database, "Install InfluxDB and Grafana on this PC instead (opens setup)..."); click.Invoke(l, [new LinkLabelLinkClickedEventArgs(l.Links[0])]); }
        Leave();
        Assert.Single(_shell.Asked);
        Assert.Empty(_shell.Continued);
        Assert.False(f.IsDisposed);
        _shell.Yes = true;
        Leave();
        Assert.Equal([SetupAction.Local], _shell.Continued);
        Assert.True(f.IsDisposed);
        return Task.CompletedTask;
    });

    // ---- the window
    [Fact]
    public void Closing_while_it_applies_asks_first() => Run(Remote(), async f =>
    {
        _engine.Hang = true;
        On<CheckBox>(f, SettingsTab.General, "Keep unsent data on disk").Checked = true;
        var run = f.ApplyAsync(close: true);
        f.Close();
        Assert.False(f.IsDisposed);
        Assert.False(run.IsCompleted);
        Assert.True(_shell.Blocked);
        _shell.Yes = true;
        f.Close();
        await run;
        Assert.Equal(SetupResult.StoppedByUser, f.LastResult!.ExitCode);
        Assert.False(_shell.Blocked);
    });

    private void Knows(JsonElement pcs) => _engine.Answers["pcs"] = () => new(true, 0, "The database was looked at.", pcs);

    [Fact]
    public void Another_pcs_history_goes_on_here()
    {
        Knows(Snapshots.SamplePcs(ask: false));
        Run(Remote(), async f =>
        {
            Assert.Contains("GAMING-PC", All(f.Tabs!.TabPages[(int)SettingsTab.Database]).OfType<Label>().Select(l => l.Text));
            f.Press("ContinuePc");
            while (f.Model!.Edited.Pcs is null) await Task.Delay(10);
            Assert.Equal(("pcs", "Upgrade"), (_engine.Requests[^1].Operation, string.Join(" ", _engine.Requests[^1].Parameters.Keys)));
            var box = On<ComboBox>(f, SettingsTab.Database, "From now on");
            Assert.Equal(4, box.Items.Count);
            Assert.Equal("as it is", box.Text);
            Assert.False(f.CanApply);      // looking changes nothing
            box.SelectedIndex = 1;
            Assert.True(f.CanApply);
            await f.ApplyAsync(close: false);
            Assert.Equal(("install", "ContinuePc Upgrade"), (_engine.Requests[^1].Operation, string.Join(" ", _engine.Requests[^1].Parameters.Keys)));
            Assert.Equal("TEST-OLD-PC", _engine.Requests[^1].Parameters["ContinuePc"]);
        });
    }

    [Fact]
    public void A_name_of_its_own_is_checked_before_it_is_applied() => Run(Remote(), async f =>
    {
        f.Model!.Edited.UsePcs(Snapshots.SamplePcs(ask: false), choose: true);
        f.ShowSettings();
        On<ComboBox>(f, SettingsTab.Database, "From now on").SelectedIndex = 3;
        var name = On<TextBox>(f, SettingsTab.Database, "Its name");
        Assert.Equal("GAMING-PC-7f3a", name.Text);
        name.Text = "two words";
        Assert.False(f.CanApply);
        Assert.StartsWith("Database: Use letters", f.MessageText);
        name.Text = "TEST-DECK";
        _engine.Answers["pcs"] = () => new(true, 0, "", JsonSerializer.SerializeToElement(new { @checked = true, action = "stop" }));
        await f.ApplyAsync(close: false);
        Assert.Equal("TEST-DECK", Assert.Single(_engine.Requests).Parameters["PcName"]);
        Assert.Contains("already has data of a PC named TEST-DECK", f.MessageText);
        _engine.Answers["pcs"] = () => new(true, 0, "", JsonSerializer.SerializeToElement(new { @checked = true, action = "register" }));
        name.Text = "TEST-NEW-PC";
        await f.ApplyAsync(close: false);
        Assert.Equal(("install", "TEST-NEW-PC"), (_engine.Requests[^1].Operation, _engine.Requests[^1].Parameters["PcName"]));
    });

    [Fact]
    public void An_account_that_can_only_write_is_asked_for_one_that_can_read()
    {
        Knows(Snapshots.SamplePcs(readable: false));
        Run(Remote(), async f =>
        {
            f.Press("ContinuePc");
            while (f.Model!.Edited.Pcs is null) await Task.Delay(10);
            f.Model.Edited.ReadUsername = "reader";
            f.Model.Edited.ReadPassword = "S3ntinel";
            Assert.False(f.CanApply);      // a login to look with is no change
            Knows(Snapshots.SamplePcs(ask: false, others: false));
            f.Press("ContinuePc");
            while (!f.Model.Edited.Pcs.Checked) await Task.Delay(10);
            Assert.Equal(("reader", "S3ntinel"), (_engine.Requests[^1].Parameters["ReadUsername"], _engine.Requests[^1].Secrets["ReadPassword"]));
            Assert.Contains("The database knows no other PC.", All(f.Tabs!).OfType<Label>().Select(l => l.Text));
        });
    }

    [Fact]
    public void An_install_that_stopped_to_ask_which_pc_this_is_goes_to_that_question()
    {
        _engine.Answers["install"] = () => new(false, 2, "The name is taken.", Snapshots.SamplePcs(taken: true));
        Run(Remote(), async f =>
        {
            On<CheckBox>(f, SettingsTab.General, "Keep unsent data on disk").Checked = true;
            await f.ApplyAsync(close: false);
            Assert.Null(f.CurrentRun);
            Assert.Equal((int)SettingsTab.Database, f.Tabs!.SelectedIndex);
            Assert.StartsWith("Database: The name is taken. Choose which PC this is", f.MessageText);
            Assert.Equal(["as it is", "Continue GAMING-PC (last seen now, AMD Ryzen 7 5800X; Radeon RX 6800, Windows)", "Use a name of its own"], On<ComboBox>(f, SettingsTab.Database, "From now on").Items.Cast<string>());
            Assert.True(f.CanApply);      // what was changed is still there
        });
    }

    [Fact]
    public void Everything_that_takes_an_answer_has_a_name()
    {
        foreach (var state in (SetupState[])[Remote(hwinfo: "missing"), Local(), WithSensors()])
            Run(state, f =>
            {
                foreach (var c in All(f.Tabs!).Where(c => c is TreeView or RadioButton or CheckBox or ComboBox or NumericUpDown || (c is TextBox && c.Parent is not NumericUpDown)))
                    Assert.False(string.IsNullOrWhiteSpace(c.AccessibleName), $"{c.GetType().Name} '{c.Text}'");
                return Task.CompletedTask;
            });
    }

    [Theory]
    [InlineData(96)]
    [InlineData(144)]
    [InlineData(192)]
    public void Typing_survives_another_scaling_and_everything_stays_inside(int dpi) => Run(WithSensors(), f =>
    {
        On<TextBox>(f, SettingsTab.Database, "Database").Text = "games";
        Snapshots.ChangeDpi(f, dpi);
        Assert.Equal("games", On<TextBox>(f, SettingsTab.Database, "Database").Text);
        Assert.True(f.CanApply);
        foreach (TabPage page in f.Tabs!.TabPages)
        {
            f.Tabs.SelectedTab = page;
            Assert.False(page.HorizontalScroll.Visible, page.Text);
            foreach (var g in All(page).OfType<SettingsGroup>().Where(g => g.Visible))
            {
                Assert.InRange(g.Right, 0, page.ClientSize.Width);
                foreach (var c in All(g).Where(c => c.Visible && c.Parent is TableLayoutPanel)) Assert.True(c.Right <= c.Parent!.Width && c.Bottom <= c.Parent.Height, $"{page.Text}: {c.Text} {c.Bounds} in {c.Parent.Bounds} in {g.Bounds}, wants {c.Parent.GetPreferredSize(new(c.Parent.Width, 0))}, page {page.ClientSize}");
            }
        }
        return Task.CompletedTask;
    });

    [Fact]
    public void It_fits_on_a_small_screen()
    {
        // 1366x768 at 100 %, less the taskbar.
        Run(Remote(), f => { Assert.True(f.Width * 96 / f.DeviceDpi <= 1366 && f.Height * 96 / f.DeviceDpi <= 720, f.Size.ToString()); return Task.CompletedTask; });
    }

    [Fact]
    public void Every_tab_can_be_drawn()
    {
        var folder = Directory.CreateTempSubdirectory("wtf-settings-").FullName;
        try
        {
            var thread = new Thread(() => Assert.Equal(0, WizardEntry.RunSettings(["--snapshot", folder])));
            thread.SetApartmentState(ApartmentState.STA);
            thread.Start();
            Assert.True(thread.Join(TimeSpan.FromMinutes(2)));
            Assert.Equal(58, Directory.GetFiles(folder, "*.png").Length);
            Assert.All(Directory.GetFiles(folder), p => Assert.True(new FileInfo(p).Length > 5000));
        }
        finally { Directory.Delete(folder, recursive: true); }
    }

    [Fact]
    public void A_picture_with_nothing_in_the_window_is_empty()
    {
        using var picture = new Bitmap(120, 90);
        var client = new Rectangle(10, 30, 100, 50);
        using (var g = Graphics.FromImage(picture))
        {
            g.Clear(Color.Black);
            g.FillRectangle(Brushes.White, 0, 0, 120, 30);      // a title bar alone does not count
            Assert.True(WindowPicture.IsEmpty(picture, client));
            g.FillRectangle(Brushes.White, 40, 50, 12, 6);
        }
        Assert.False(WindowPicture.IsEmpty(picture, client));
        Assert.True(WindowPicture.IsEmpty(picture, new Rectangle(500, 500, 10, 10)));
    }

    // ---- one window
    [Fact]
    public void A_second_one_brings_the_first_to_the_front()
    {
        var name = $@"Local\wtf-test-{Guid.NewGuid():N}";
        var shown = 0;
        SettingsInstance? Take(bool elevated, Func<bool> show) => OnThread(() => SettingsInstance.Take(elevated, name, TimeSpan.FromMilliseconds(250), show));
        using (var first = SettingsInstance.Take(true, name, TimeSpan.Zero, () => throw new InvalidOperationException("nothing is open")))
        {
            Assert.NotNull(first);
            Assert.Null(Take(true, () => ++shown > 0));
            Assert.Equal(1, shown);
            Assert.NotNull(Take(true, () => false));      // held, but there is no window to be seen
        }
        Assert.NotNull(Take(true, () => throw new InvalidOperationException("nothing is open")));
        // Without administrator rights nothing is held, so the one Windows starts with them finds it free.
        Assert.Null(Take(false, () => true));
        Assert.NotNull(Take(false, () => false));
    }

    private static T OnThread<T>(Func<T> work)
    {
        T result = default!;
        Exception? failure = null;
        var t = new Thread(() => { try { result = work(); (result as IDisposable)?.Dispose(); } catch (Exception e) { failure = e; } });
        t.Start();
        t.Join();
        return failure is null ? result : throw new Xunit.Sdk.XunitException(failure.ToString());
    }
}
