using Wtf.Branding;

namespace Wtf.Wizard;

/// <summary>This PC's metrics: a list to search, the query of the chosen one to copy, and the whole list as a file.</summary>
internal sealed class MetricsForm : Form
{
    public const string Title = "This PC's metrics";

    private static readonly (string Name, int Width)[] Columns = [("Device", 210), ("Name", 200), ("Measurement", 90), ("Reading", 170), ("Unit", 60), ("State", 95)];

    private readonly MetricsReport _report;
    private readonly TableLayoutPanel _top = new() { Dock = DockStyle.Fill, AutoSize = true, ColumnCount = 3, RowCount = 1 };
    private readonly Panel _middle = new() { Dock = DockStyle.Fill }, _under = new() { Dock = DockStyle.Fill };
    private readonly FlowLayoutPanel _buttons = new() { Dock = DockStyle.Fill, AutoSize = true, FlowDirection = FlowDirection.RightToLeft };
    private readonly RowStyle _queryRow = new(SizeType.Absolute);
    private readonly Label _note;
    private int _builtFor;
    private readonly ListView _list = new() { View = View.Details, FullRowSelect = true, HideSelection = false, MultiSelect = false, Dock = DockStyle.Fill, AccessibleName = "Metrics", ShowItemToolTips = true };
    private readonly TextBox _search = new() { PlaceholderText = "Part of a name, a device or a unit", AccessibleName = "Search", Anchor = AnchorStyles.Left | AnchorStyles.Right };
    private readonly TextBox _query = new() { ReadOnly = true, Multiline = true, ScrollBars = ScrollBars.Vertical, Dock = DockStyle.Fill, AccessibleName = "Query for a Grafana panel" };
    private readonly Label _count = new() { AutoSize = true, Anchor = AnchorStyles.Left, UseMnemonic = false };
    private readonly Button _copy = new() { Text = "&Copy query", AutoSize = true };
    private readonly Button _save = new() { Text = "&Save to a file...", AutoSize = true };
    private readonly Button _close = new() { Text = "Close", AutoSize = true, DialogResult = DialogResult.Cancel };

    public MetricsForm(MetricsReport report)
    {
        _report = report;
        Text = Title;
        Font = SystemFonts.MessageBoxFont!;
        Icon = Brand.CreateIcon(32);
        StartPosition = FormStartPosition.CenterParent;
        MinimizeBox = ShowInTaskbar = false;
        ClientSize = Wanted;
        MinimumSize = new Size(480.Px(DeviceDpi), 380.Px(DeviceDpi));
        foreach (var (name, _) in Columns) _list.Columns.Add(name);

        var top = _top;
        top.Controls.Add(new Label { Text = "Sea&rch", AutoSize = true, Anchor = AnchorStyles.Left });
        top.Controls.Add(_search);
        top.Controls.Add(_count);
        top.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize)); top.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100)); top.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        _buttons.Controls.AddRange([_close, _save, _copy]);
        _middle.Controls.Add(_list);
        _under.Controls.Add(_query);
        _note = new Label { Text = "Choose a line for its query (InfluxQL, for a Grafana panel). The list can contain serial numbers of drives: look before you share it.", AutoSize = true, UseMnemonic = false, Dock = DockStyle.Fill };
        var page = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 1 };
        page.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        foreach (var (control, style) in ((Control, RowStyle)[])[(top, new(SizeType.AutoSize)), (_middle, new(SizeType.Percent, 100)), (_note, new(SizeType.AutoSize)), (_under, _queryRow), (_buttons, new(SizeType.AutoSize))])
        {
            page.RowStyles.Add(style);
            page.Controls.Add(control);
        }
        Controls.Add(page);
        CancelButton = _close;
        ApplyMetrics();

        _search.TextChanged += (_, _) => Fill();
        _list.SelectedIndexChanged += (_, _) => Choose();
        _copy.Click += (_, _) => { try { Clipboard.SetText(_query.Text); } catch (System.Runtime.InteropServices.ExternalException) { _query.SelectAll(); _query.Focus(); } };
        _save.Click += (_, _) => SaveAs();
        Fill();
    }

    private Size Wanted => new(860.Px(DeviceDpi), 560.Px(DeviceDpi));

    internal TextBox Search => _search;
    internal ListView List => _list;
    internal string QueryText => _query.Text;
    internal string CountText => _count.Text;

    /// <summary>What Windows Forms does not scale itself, for the screen the window is on.</summary>
    private void ApplyMetrics()
    {
        _builtFor = DeviceDpi;
        int Px(int logical) => logical.Px(DeviceDpi);
        for (var i = 0; i < Columns.Length; i++) _list.Columns[i].Width = Px(Columns[i].Width);
        _queryRow.Height = Px(84);
        _top.Padding = new Padding(Px(8), Px(8), Px(8), Px(2));
        _middle.Padding = new Padding(Px(8), 0, Px(8), 0);
        _under.Padding = new Padding(Px(8), Px(2), Px(8), 0);
        _buttons.Padding = new Padding(Px(5));
        _note.Padding = new Padding(Px(5), Px(6), Px(5), Px(2));
    }

    protected override void OnDpiChanged(DpiChangedEventArgs e)
    {
        base.OnDpiChanged(e);
        ApplyMetrics();
    }

    protected override void OnLoad(EventArgs e)
    {
        if (DeviceDpi != _builtFor)
        {
            ApplyMetrics();
            ClientSize = Wanted;
        }
        var area = Screen.FromControl(this).WorkingArea;
        if (Width > area.Width || Height > area.Height) Bounds = Rectangle.Intersect(area, new Rectangle(area.Location, new Size(Math.Min(Width, area.Width), Math.Min(Height, area.Height))));
        base.OnLoad(e);
    }

    /// <summary>Every word has to be somewhere in the line.</summary>
    private void Fill()
    {
        var words = _search.Text.Split(' ', StringSplitOptions.RemoveEmptyEntries);
        var found = _report.Metrics.Where(m => { var line = $"{m.Device} {m.Name} {m.Measurement} {m.TagText} {m.Unit} {m.State}"; return words.All(w => line.Contains(w, StringComparison.OrdinalIgnoreCase)); }).ToArray();
        _list.BeginUpdate();
        _list.Items.Clear();
        _list.Items.AddRange([.. found.Select(m => new ListViewItem([m.Device, m.Name, m.Measurement, m.Reading, m.Unit, m.State]) { Tag = m, ToolTipText = m.TagText })]);
        _list.EndUpdate();
        _count.Text = found.Length == _report.Metrics.Count ? $"{found.Length} entries" : $"{found.Length} of {_report.Metrics.Count}";
        if (found.Length > 0) _list.Items[0].Selected = true;
        Choose();
    }

    private void Choose()
    {
        _query.Text = _list.SelectedItems.Count > 0 ? ((Metric)_list.SelectedItems[0].Tag!).Query(_report.Host) : "";
        _copy.Enabled = _query.TextLength > 0;
    }

    private void SaveAs()
    {
        using var ask = new SaveFileDialog { Title = "Save this PC's metrics", Filter = "Table for a spreadsheet (*.csv)|*.csv|Text (*.txt)|*.txt", FileName = "wintelefluxana-metrics.csv", AddExtension = true };
        if (ask.ShowDialog(this) != DialogResult.OK) return;
        try { _report.Save(ask.FileName); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { MessageBox.Show(this, $"The file was not saved: {e.Message}", Title, MessageBoxButtons.OK, MessageBoxIcon.Warning); }
    }
}
