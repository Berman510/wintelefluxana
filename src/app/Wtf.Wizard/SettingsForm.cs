using System.Windows.Forms.Automation;
using Wtf.Branding;

namespace Wtf.Wizard;

/// <summary>
/// The settings window of an install: tabs with every setting at once, and OK, Cancel and Apply. What the settings are and
/// what follows from them is in <see cref="SettingsModel"/>; what each tab shows is in SettingsForm.Tabs.cs. Applying is an
/// installer run with the settings that changed, shown in this window.
/// </summary>
internal sealed partial class SettingsForm : Form
{
    public const string Title = "wintelefluxana settings";
    private static readonly Size Wanted = new(640, 640);

    public static Color Quiet => SystemInformation.HighContrast ? SystemColors.WindowText : Color.FromArgb(0x5a, 0x5f, 0x66);

    private readonly ISetupEngine _engine;
    private readonly WizardShell _shell;
    private readonly string _setupFolder;

    private readonly Panel _main = new() { Dock = DockStyle.Fill, TabIndex = 0 };
    private readonly TableLayoutPanel _footer = new() { Dock = DockStyle.Bottom, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, ColumnCount = 5, TabIndex = 1 };
    private readonly Label _message = new() { AutoSize = true, Anchor = AnchorStyles.Left | AnchorStyles.Right, UseMnemonic = false, LiveSetting = AutomationLiveSetting.Polite };
    private readonly Button _back = new() { Text = "&Back to the settings", Visible = false };
    private readonly Button _ok = new() { Text = "OK" };
    private readonly Button _cancel = new() { Text = "Cancel" };
    private readonly Button _apply = new() { Text = "&Apply" };
    private readonly ErrorProvider _mark = new() { BlinkStyle = ErrorBlinkStyle.NeverBlink };
    private readonly int _builtFor;

    private SettingsModel? _model;
    private TabControl? _tabs;
    private RunView? _run;
    private CancellationTokenSource? _work;
    private bool _installing;
    private bool _asking;

    public SettingsForm(ISetupEngine engine, string setupFolder, WizardShell? shell = null)
    {
        _engine = engine;
        _setupFolder = setupFolder;
        _shell = shell ?? new WizardShell(Title);

        Text = Title;
        Icon = Brand.CreateIcon(32);
        AutoScaleMode = AutoScaleMode.None;      // every measure below is taken for the screen the window is on
        StartPosition = FormStartPosition.CenterScreen;
        MaximizeBox = false;
        Font = SystemFonts.MessageBoxFont ?? DefaultFont;
        _mark.ContainerControl = this;

        _footer.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        _footer.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        for (var i = 0; i < 3; i++) _footer.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        _footer.RowCount = 2;
        _footer.Controls.Add(_message, 0, 0);
        _footer.SetColumnSpan(_message, 5);
        _footer.Controls.Add(_back, 0, 1);
        _footer.Controls.Add(_ok, 2, 1);
        _footer.Controls.Add(_cancel, 3, 1);
        _footer.Controls.Add(_apply, 4, 1);

        _ok.Click += async (_, _) => await ApplyAsync(close: true);
        _apply.Click += async (_, _) => await ApplyAsync(close: false);
        _cancel.Click += (_, _) => Close();
        _back.Click += async (_, _) => await BackAsync();
        CancelButton = _cancel;

        Controls.AddRange([_main, _footer]);
        ApplyMetrics();
        ClientSize = new Size(LogicalToDeviceUnits(Wanted.Width), LogicalToDeviceUnits(Wanted.Height));
        _builtFor = DeviceDpi;
    }

    /// <summary>The result of the last run that changed something, for the program's exit code.</summary>
    public SetupResult? LastResult { get; private set; }

    public SettingsModel? Model => _model;
    public ISetupEngine Engine => _engine;
    public TabControl? Tabs => _tabs;
    public RunView? CurrentRun => _run;
    public string MessageText => _message.Text;
    public bool CanApply => _apply.Enabled;

    private void ApplyMetrics()
    {
        var area = Screen.FromControl(this).WorkingArea;
        MinimumSize = new Size(Math.Min(LogicalToDeviceUnits(480), area.Width), Math.Min(LogicalToDeviceUnits(380), area.Height));
        _main.Padding = new Padding(LogicalToDeviceUnits(8), LogicalToDeviceUnits(8), LogicalToDeviceUnits(8), 0);
        _footer.Padding = new Padding(LogicalToDeviceUnits(10), LogicalToDeviceUnits(6), LogicalToDeviceUnits(8), LogicalToDeviceUnits(8));
        _message.MinimumSize = new Size(0, _message.Font.Height * 2);      // the buttons stay where they are when it says something
        _message.Margin = new Padding(0, 0, 0, LogicalToDeviceUnits(6));
        foreach (var b in (Button[])[_back, _ok, _cancel, _apply])
        {
            b.AutoSize = true;
            b.MinimumSize = new Size(LogicalToDeviceUnits(84), LogicalToDeviceUnits(27));
            b.Margin = new Padding(LogicalToDeviceUnits(b == _back ? 0 : 6), 0, 0, 0);
        }
    }

    /// <summary>The window moved to a screen with another scaling: every measure again, then the tabs. What was typed is in the model.</summary>
    protected override void OnDpiChanged(DpiChangedEventArgs e)
    {
        base.OnDpiChanged(e);
        ApplyMetrics();
        if (_tabs is not null && _work is null) ShowSettings();
    }

    protected override void OnLoad(EventArgs e)
    {
        if (DeviceDpi != _builtFor)
        {
            ApplyMetrics();
            ClientSize = new Size(LogicalToDeviceUnits(Wanted.Width), LogicalToDeviceUnits(Wanted.Height));
        }
        // Never larger than the screen it opens on.
        var area = Screen.FromControl(this).WorkingArea;
        if (Width > area.Width || Height > area.Height) Bounds = Rectangle.Intersect(area, new Rectangle(area.Location, new Size(Math.Min(Width, area.Width), Math.Min(Height, area.Height))));
        base.OnLoad(e);
    }

    protected override async void OnShown(EventArgs e)
    {
        base.OnShown(e);
        if (_main.Controls.Count == 0) await LoadAsync();
    }

    // ---- looking at this PC
    /// <summary>Reads what is installed, and shows its settings or why there are none to show.</summary>
    public async Task LoadAsync()
    {
        _model = null;
        ShowNotice("Reading the settings", "This takes a few seconds and changes nothing.", busy: true);
        var r = await RunQuietlyAsync(new SetupRequest("state"), "");
        if (r is null) return;
        if (!r.Ok) ShowNotice("The settings could not be read", r.Message.Length > 0 ? r.Message : "This PC could not be read.", ("&Try again", async () => await LoadAsync()));
        else Use(new SetupState(r.Data));
    }

    /// <summary>Shows what the look at a PC found: this one, or a made-up one (snapshots, tests).</summary>
    public void Use(SetupState state)
    {
        _model = null;
        if (state.NeedsAdministrator || (state.Installed is not null && !state.Elevated))
            ShowNotice("The settings are for administrators only", "Windows has to give this window administrator rights, because the settings change what is installed for everyone who uses this PC. Nothing was changed.",
                ("&Ask Windows again", AskForRights));
        else if (state.Conflict is { } conflict) ShowNotice("The settings cannot be changed here", conflict, ("Open &setup", () => OpenSetup(null)));
        else if (state.Installed is null) ShowNotice("wintelefluxana is not installed", "There are no settings to change on this PC yet. Setup installs it.", ("Open &setup", () => OpenSetup(null)));
        else if (state.PackageProblem is { } broken)
            ShowNotice("The setup files are damaged", $"{broken}\n\nThe settings are applied by the installer, and nothing can be installed from these files. Download them again.", ("Open &setup", () => OpenSetup(null)));
        else
        {
            _model = new SettingsModel(state);
            ShowSettings();
        }
    }

    private void AskForRights()
    {
        if (_shell.RestartElevated(_setupFolder, SetupAction.Change) is not { } refused) Close();
        else Say($"Windows did not give administrator rights{(refused.Length > 0 ? $" ({refused.TrimEnd('.')})" : "")}.", problem: true);
    }

    /// <summary>What stays in setup: another kind of install, an upgrade, a repair.</summary>
    private void OpenSetup(SetupAction? start)
    {
        if (_model?.HasChanges == true && !_shell.Confirm(this, "Open setup without applying the changes?", "What you changed in this window is lost.", "Open setup", "Stay here")) return;
        if (_shell.Continue(_setupFolder, start) is not { } why) Close();
        else Say($"Setup could not be started{(why.Length > 0 ? $" ({why.TrimEnd('.')})" : "")}.", problem: true);
    }

    private void ShowNotice(string title, string text, (string Label, Action Click) action) => ShowNotice(title, text, busy: false, action);

    private void ShowNotice(string title, string text, bool busy, (string Label, Action Click)? action = null)
    {
        _run = null;
        var layout = new PageLayout(title, Font, _main.ClientSize.Width, DeviceDpi) { BackColor = Color.Transparent };
        layout.Say(text);
        if (busy) layout.Controls.Add(new ProgressBar { Style = ProgressBarStyle.Marquee, Anchor = AnchorStyles.Left | AnchorStyles.Right, Height = LogicalToDeviceUnits(8), AccessibleName = title });
        var button = action is { } a ? layout.Button(a.Label, a.Click) : null;
        Show(layout);
        Say("");
        SetButtons(back: false, ok: false, cancel: busy ? "Cancel" : "&Close");
        (button ?? _cancel).Focus();
    }

    // ---- the settings
    public void ShowSettings(string? focus = null)
    {
        _run = null;
        var selected = _tabs?.SelectedIndex ?? 0;
        var keyboard = focus ?? FocusedField();
        _mark.Clear();
        BuildTabs();
        Show(_tabs!);
        _tabs!.SelectedIndex = selected;
        SetButtons(back: false, ok: true, cancel: "Cancel");
        Sync();
        if (keyboard is not null) FocusField(keyboard); else _tabs.Focus();
    }

    /// <summary>Everything that follows from the settings, after one of them changed.</summary>
    private void Sync()
    {
        if (_syncing || _model is null || _tabs is null) return;
        _syncing = true;
        SuspendLayout();
        try
        {
            foreach (var follow in _follow) follow();
            var changes = _model.HasChanges;
            var problem = _model.Problem;
            _apply.Enabled = changes && problem is null && _work is null;
            _mark.Clear();
            if (problem is { } p && _fields.TryGetValue(p.Problem.Field, out var at)) _mark.SetError(at.Control, p.Problem.Message);
            Say(problem is { } q ? $"{TabTitle(q.Tab)}: {q.Problem.Message}" : changes ? _model.ApplyNote : "", problem is not null);
        }
        finally
        {
            ResumeLayout(true);
            _syncing = false;
        }
        foreach (var g in _groups) g.Fit();
        FitChoices();
    }

    // ---- applying
    /// <summary>OK and Apply: what changed goes to the installer, after the checks setup makes at the same point.</summary>
    /// <param name="close">OK: without changes the window closes.</param>
    public async Task ApplyAsync(bool close)
    {
        if (_model is not { } m || _work is not null || _run is not null) return;
        if (!m.HasChanges) { if (close) Close(); return; }
        if (m.Problem is { } p) { FocusField(p.Problem.Field); return; }

        if (m.ServerChanged)
        {
            // Not finding it is no reason to stop here: the installer writes to it before it changes anything.
            var found = await RunQuietlyAsync(m.Edited.InfluxTest(), "Looking for the server...");
            if (found is null) return;
            var other = m.FoundInflux(found);
            Sync();
            if (other && m.Problem is { } then)
            {
                FocusField(then.Problem.Field);
                Say($"This server is InfluxDB {m.Edited.InfluxMajor}. {then.Problem.Message}", problem: true);
                return;
            }
        }
        if (m.GrafanaChanged)
        {
            var g = await RunQuietlyAsync(m.Edited.GrafanaTest(), "Checking Grafana...");
            if (g is null) return;
            ShowGrafanaTest(g);
            if (!g.Ok) { FocusField(nameof(SetupModel.GrafanaUrl)); Say($"Grafana: {g.Message} Nothing was changed.", problem: true); return; }
        }
        if (m.Edited.PcAnswer == SetupModel.PcNew)
        {
            var name = m.Edited.PcName.Trim();
            var there = await RunQuietlyAsync(m.PcRequest(name), LookingForPcs);
            if (there is null) return;
            if (PcLookup.From(there.Data) is { Action: "stop" }) { FocusField(nameof(SetupModel.PcName)); Say($"{TabTitle(SettingsTab.Database)}: {Wording.NameTaken(name)}", problem: true); return; }
        }
        if (m.NewlyOpensGrafana && !_shell.ConfirmOpenGrafana(this))
        {
            m.Edited.GrafanaAnonymous = false;
            ShowSettings(nameof(SetupModel.GrafanaAnonymous));
            return;
        }
        var trust = m.Edited.UntrustedParts;
        if (trust != Untrusted.None && !_shell.Confirm(this, "Install development builds?",
            $"Applying installs programs from this setup folder that are not a release of wintelefluxana, and nobody signed them:\n\n{Wording.UntrustedList(trust)}\n\nOnly if you built them yourself or trust where they came from.",
            "Install them", "Do not install")) return;

        await RunAsync(m, m.Request(trustPackages: trust != Untrusted.None));
    }

    private async Task RunAsync(SettingsModel m, SetupRequest request)
    {
        var run = new RunView(planOnly: false, SetupAction.Change, WizardForm.OwnInstallers(m.Edited, planOnly: false), Font, _main.ClientSize, DeviceDpi);
        _run = run;
        Show(run);
        run.Start();
        Say("");
        SetButtons(back: false, ok: false, cancel: "&Stop");
        run.FocusLog();

        _installing = true;
        _shell.BlockShutdown(Handle, true);
        SetupResult result;
        using (var work = _work = new CancellationTokenSource())
        {
            try { result = await _engine.RunAsync(request, run.Add, work.Token); }
            catch (Exception e) when (e is IOException or InvalidOperationException) { result = SetupResult.Failed(SetupResult.NoResult, e.Message); }
            finally { _work = null; }
        }
        _installing = false;
        LastResult = result;
        if (result.Ok) m.Edited.ForgetSecrets();
        if (IsDisposed) return;
        _shell.BlockShutdown(Handle, false);

        // The installer stopped before it changed anything, because only a person can say which PC this is.
        if (result.ExitCode == 2 && m.Edited.UsePcs(result.Data) && m.Edited.Pcs!.Question is { } q)
        {
            m.Edited.PcAnswer = SetupModel.PcAsIs;
            ShowSettings(nameof(SetupModel.PcAnswer));
            Say($"{TabTitle(SettingsTab.Database)}: {q.Title.TrimEnd('.')}. Choose which PC this is, then apply again. Nothing was changed.", problem: true);
            return;
        }

        // The same settings once more; the passwords are still here. Not when the PC is in a state only a person can sort out.
        run.Finish(result, _shell, !result.Ok && result.ExitCode is not (5 or 6 or 7) ? async () => await RunAsync(m, request) : null);
        SetButtons(back: true, ok: false, cancel: "&Close");
        _cancel.Focus();
    }

    /// <summary>From how a run ended back to the settings: what was typed when nothing was changed, else as they are recorded now.</summary>
    public async Task BackAsync()
    {
        if (_run?.Result is not { } result || _work is not null) return;
        if (_model is not null && !result.Ok && result.ExitCode is 2 or 3 or 4 or 6 or 7) ShowSettings(); else await LoadAsync();
    }

    // ---- running the engine
    /// <summary>A request that only looks. Null when the window was closed meanwhile.</summary>
    private async Task<SetupResult?> RunQuietlyAsync(SetupRequest request, string status)
    {
        using var work = _work = new CancellationTokenSource();
        var keyboard = FocusedField();
        if (status.Length > 0) Say(status);
        UseWaitCursor = true;
        _ok.Enabled = _apply.Enabled = false;
        if (_tabs is not null) _tabs.Enabled = false;
        try
        {
            var r = await _engine.RunAsync(request, _ => { }, work.Token);
            return IsDisposed || work.IsCancellationRequested ? null : r;
        }
        catch (Exception e) when (e is IOException or InvalidOperationException) { return IsDisposed ? null : SetupResult.Failed(SetupResult.NoResult, e.Message); }
        finally
        {
            _work = null;
            if (!IsDisposed)
            {
                UseWaitCursor = false;
                _ok.Enabled = true;
                if (_tabs is not null) { _tabs.Enabled = true; if (keyboard is not null) FocusField(keyboard); }
                Sync();
            }
        }
    }

    // ---- closing
    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        base.OnFormClosing(e);
        if (!_installing) { _work?.Cancel(); return; }
        e.Cancel = true;
        // Windows shows the reason on its own screen, and the person decides there. And one question at a time.
        if (e.CloseReason == CloseReason.WindowsShutDown || _asking) return;
        _asking = true;
        var stop = _shell.ConfirmStop(this);
        _asking = false;
        if (stop) _work?.Cancel();      // the page then says that it was stopped
    }

    protected override void OnFormClosed(FormClosedEventArgs e)
    {
        _model?.Edited.ForgetSecrets();
        base.OnFormClosed(e);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) _mark.Dispose();
        base.Dispose(disposing);
    }

    // ---- the frame
    private void Show(Control content)
    {
        _main.SuspendLayout();
        var old = _main.Controls.Cast<Control>().Where(c => c != content).ToArray();
        _main.Controls.Clear();
        _main.Controls.Add(content);
        if (content != _tabs) _tabs = null;
        foreach (var c in old) c.Dispose();
        _main.ResumeLayout(true);
    }

    private void SetButtons(bool back, bool ok, string cancel)
    {
        _back.Visible = back;
        _ok.Visible = _apply.Visible = ok;
        _cancel.Text = cancel;
        AcceptButton = ok ? _ok : null;
    }

    private void Say(string text, bool problem = false)
    {
        _message.ForeColor = problem ? Theme.Problem : SystemColors.ControlText;
        if (_message.Text == text) return;
        _message.Text = text;
        if (text.Length > 0 && IsHandleCreated) _message.AccessibilityObject.RaiseLiveRegionChanged();
    }
}
