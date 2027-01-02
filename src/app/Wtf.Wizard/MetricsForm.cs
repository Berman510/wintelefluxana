using Wtf.Branding;

namespace Wtf.Wizard;

/// <summary>This PC's metrics: a list to search, the query of the chosen one to copy, and the whole list as a file.</summary>
internal sealed class MetricsForm : Form
{
    public const string Title = "This PC's metrics";

    private readonly MetricsReport _report;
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
        int Px(int logical) => logical.Px(DeviceDpi);
        ClientSize = new Size(Px(860), Px(560));
        MinimumSize = new Size(Px(480), Px(380));
        foreach (var (name, width) in ((string, int)[])[("Device", 210), ("Name", 200), ("Measurement", 90), ("Reading", 170), ("Unit", 60), ("State", 95)]) _list.Columns.Add(name, Px(width));

        var top = Row(Px(8));
        top.Controls.Add(new Label { Text = "Sea&rch", AutoSize = true, Anchor = AnchorStyles.Left });
        top.Controls.Add(_search);
        top.Controls.Add(_count);
        top.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize)); top.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100)); top.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        var buttons = new FlowLayoutPanel { Dock = DockStyle.Fill, AutoSize = true, FlowDirection = FlowDirection.RightToLeft, Padding = new Padding(Px(5)) };
        buttons.Controls.AddRange([_close, _save, _copy]);
        var middle = new Panel { Dock = DockStyle.Fill, Padding = new Padding(Px(8), 0, Px(8), 0) }; middle.Controls.Add(_list);
        var query = new Panel { Dock = DockStyle.Fill, Padding = new Padding(Px(8), Px(2), Px(8), 0) }; query.Controls.Add(_query);
        var note = new Label { Text = "Choose a line for its query (InfluxQL, for a Grafana panel). The list can contain serial numbers of drives: look before you share it.", AutoSize = true, UseMnemonic = false, Dock = DockStyle.Fill, Padding = new Padding(Px(5), Px(6), Px(5), Px(2)) };
        var page = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 1 };
        page.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        foreach (var (control, style) in ((Control, RowStyle)[])[(top, new(SizeType.AutoSize)), (middle, new(SizeType.Percent, 100)), (note, new(SizeType.AutoSize)), (query, new(SizeType.Absolute, Px(84))), (buttons, new(SizeType.AutoSize))])
        {
            page.RowStyles.Add(style);
            page.Controls.Add(control);
        }
        Controls.Add(page);
        CancelButton = _close;

        _search.TextChanged += (_, _) => Fill();
        _list.SelectedIndexChanged += (_, _) => Choose();
        _copy.Click += (_, _) => { try { Clipboard.SetText(_query.Text); } catch (System.Runtime.InteropServices.ExternalException) { _query.SelectAll(); _query.Focus(); } };
        _save.Click += (_, _) => SaveAs();
        Fill();
    }

    internal TextBox Search => _search;
    internal ListView List => _list;
    internal string QueryText => _query.Text;
    internal string CountText => _count.Text;

    private static TableLayoutPanel Row(int padding) => new() { Dock = DockStyle.Fill, AutoSize = true, ColumnCount = 3, RowCount = 1, Padding = new Padding(padding, padding, padding, 2) };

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
