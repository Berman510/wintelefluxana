using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Windows.Forms.Automation;
using System.Windows.Forms.VisualStyles;

namespace Wtf.Wizard;

/// <summary>What a <see cref="ChoiceView"/> says about its list.</summary>
/// <param name="Name">What the list is, for a screen reader.</param>
/// <param name="Things">What is counted: sensors or panels.</param>
/// <param name="Are">What a tick means, after the count: "are collected".</param>
/// <param name="Note">Something to say after an entry's name; null for nothing.</param>
internal sealed record ChoiceWords(string Name, string Things, string Are, Func<CatalogItem, string?> Note);

/// <summary>
/// A <see cref="ChoiceList"/> on the screen: a search, "All" and "None", the tree of boxes, and how many are ticked. With a
/// search, a group's box and the two buttons act on what is shown only, and the buttons say so.
/// </summary>
internal sealed class ChoiceView : TableLayoutPanel
{
    private readonly ChoiceList _list;
    private readonly ChoiceWords _words;
    private readonly Action<Action> _change;
    private readonly Label _count;
    private readonly Button _all, _none;

    /// <param name="change">Makes a change a person asked for, and then has the window follow it (which calls <see cref="Follow"/>).</param>
    public ChoiceView(ChoiceList list, ChoiceWords words, Font font, int dpi, Action<Action> change)
    {
        (_list, _words, _change) = (list, words, change);
        int Px(int logical) => logical.Px(dpi);
        Font = font;
        Anchor = AnchorStyles.Left | AnchorStyles.Right;
        Margin = new Padding(0, Px(3), Px(22), Px(3));      // room on the right for the mark of a problem
        Size = new Size(Px(200), Px(240));
        ColumnCount = 4;
        RowCount = 3;
        ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        RowStyles.Add(new RowStyle(SizeType.AutoSize));
        RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        RowStyles.Add(new RowStyle(SizeType.AutoSize));

        // As wide as the longer of their two texts: they must not move while someone types in the search.
        Button Make(string text, string longer) => new()
        {
            Text = text, UseVisualStyleBackColor = true, UseMnemonic = false, Anchor = AnchorStyles.Right,
            Size = new Size(TextRenderer.MeasureText(longer, font).Width + Px(18), Px(27)), Margin = new Padding(Px(6), 0, 0, Px(4)),
        };
        var caption = new Label { Text = "Searc&h", AutoSize = true, Anchor = AnchorStyles.Left, Margin = new Padding(0, 0, Px(6), Px(4)) };
        Search = new SearchBox
        {
            Text = list.Filter, Width = Px(80), Anchor = AnchorStyles.Left | AnchorStyles.Right, Margin = new Padding(0, 0, 0, Px(4)), MaxLength = 200, PlaceholderText = "Part of a name, a device or a unit",
            AccessibleName = $"Search: {words.Name}", AccessibleDescription = $"Shows only the {words.Things} with these words. It does not change what is ticked.",
        };
        _all = Make("All", "None shown");
        _none = Make("None", "None shown");
        Tree = new ChoiceTree(dpi) { Dock = DockStyle.Fill, Margin = Padding.Empty, AccessibleName = words.Name, AccessibleDescription = "Space ticks or unticks. The box of a group is for all that is shown in it." };
        _count = new Label { AutoSize = true, UseMnemonic = false, ForeColor = SettingsForm.Quiet, Margin = new Padding(0, Px(4), 0, 0), Anchor = AnchorStyles.Left | AnchorStyles.Right, LiveSetting = AutomationLiveSetting.Polite };
        Controls.Add(caption, 0, 0);
        Controls.Add(Search, 1, 0);
        Controls.Add(_all, 2, 0);
        Controls.Add(_none, 3, 0);
        Controls.Add(Tree, 0, 1);
        SetColumnSpan(Tree, 4);
        Controls.Add(_count, 0, 2);
        SetColumnSpan(_count, 4);

        Search.TextChanged += (_, _) => { _list.Filter = Search.Text; Fill(); Follow(); Announce(); };
        Search.Leaving += () => Tree.Focus();
        _all.Click += (_, _) => { _change(() => _list.SetShown(true)); Announce(); };
        _none.Click += (_, _) => { _change(() => _list.SetShown(false)); Announce(); };
        Tree.Toggled += n => _change(() => _list.Toggle(Items(n)));
        // A search opens every group it finds something in; which ones a person opened is kept for after it.
        Tree.AfterExpand += (_, e) => { if (!_list.IsFiltered && e.Node!.Tag is CatalogGroup g) _list.Open.Add(g); };
        Tree.AfterCollapse += (_, e) => { if (!_list.IsFiltered && e.Node!.Tag is CatalogGroup g) _list.Open.Remove(g); };
        Fill();
        Follow();
    }

    public SearchBox Search { get; }
    public ChoiceTree Tree { get; }
    public string CountText => _count.Text;
    public Button AllButton => _all;
    public Button NoneButton => _none;

    /// <summary>What a node stands for: itself, or all that is shown of its group.</summary>
    private static IReadOnlyList<CatalogItem> Items(TreeNode n) => n.Tag is CatalogItem one ? [one] : [.. n.Nodes.Cast<TreeNode>().Select(c => (CatalogItem)c.Tag!)];

    /// <summary>The nodes the search leaves.</summary>
    private void Fill() => Tree.Fill([.. _list.Shown.Select(s =>
    {
        var group = new TreeNode(s.Group.Title, [.. s.Items.Select(i => new TreeNode(i.Label) { Tag = i })]) { Tag = s.Group };
        if (_list.IsFiltered || _list.Open.Contains(s.Group)) group.Expand();
        return group;
    })]);

    /// <summary>Boxes, names and counts as the list is now. Only what differs is drawn again.</summary>
    public void Follow()
    {
        Tree.BeginUpdate();
        try
        {
            foreach (TreeNode group in Tree.Nodes)
            {
                var all = ((CatalogGroup)group.Tag!).Items;
                Tree.Show(group, $"{((CatalogGroup)group.Tag).Title} ({_list.CountOn(all)} of {all.Count})", _list.StateOf(Items(group)), _list.CanChange(Items(group)));
                foreach (TreeNode n in group.Nodes)
                {
                    var item = (CatalogItem)n.Tag!;
                    var why = _list.WhyBlocked(item);
                    var note = why ?? _words.Note(item);
                    Tree.Show(n, note is null ? item.Label : $"{item.Label} - {note}", _list.IsOn(item) ? CheckState.Checked : CheckState.Unchecked, why is null);
                }
            }
        }
        finally { Tree.EndUpdate(); }
        var shown = _list.Shown.Sum(g => g.Items.Count);
        _count.Text = $"{_list.On} of {_list.Total} {_words.Things} {_words.Are}." + (!_list.IsFiltered ? "" : shown == 0 ? " Nothing matches the search." : $" The search shows {shown}; the buttons and the boxes of groups change only those.");
        _all.Text = _list.IsFiltered ? "All shown" : "All";
        _none.Text = _list.IsFiltered ? "None shown" : "None";
        _all.AccessibleDescription = $"Ticks {(_list.IsFiltered ? "what the search shows" : "everything")}";
        _none.AccessibleDescription = $"Unticks {(_list.IsFiltered ? "what the search shows" : "everything")}";
        _all.Enabled = _none.Enabled = shown > 0;
    }

    private void Announce()
    {
        if (_count.IsHandleCreated) _count.AccessibilityObject.RaiseLiveRegionChanged();
    }
}

/// <summary>A search field in a window with an OK button: Enter goes to what was found, Esc first clears the search.</summary>
internal sealed class SearchBox : TextBox
{
    public event Action? Leaving;

    protected override bool ProcessCmdKey(ref Message msg, Keys keyData)
    {
        switch (keyData)
        {
            case Keys.Enter or Keys.Down: Leaving?.Invoke(); return true;
            case Keys.Escape when TextLength > 0: Clear(); return true;
            default: return base.ProcessCmdKey(ref msg, keyData);
        }
    }
}

/// <summary>
/// A tree with a box for every node, which can also be half ticked or greyed out. Windows' own boxes know neither: a click
/// makes a half ticked one vanish. So the pictures are this program's, drawn in Windows' style, and a box changes only through
/// <see cref="Show"/>. The nodes still count as ticked or not for a screen reader.
/// </summary>
internal sealed class ChoiceTree : TreeView
{
    private const int SetImageList = 0x1109, SetItem = 0x113F, StateImages = 2;
    private const int LeftDown = 0x0201, LeftDouble = 0x0203;
    private const int Off = 1, On = 2, Some = 3, Never = 4;      // the pictures; 0 means no box
    private static readonly CheckBoxState[] Drawn = [CheckBoxState.UncheckedNormal, CheckBoxState.UncheckedNormal, CheckBoxState.CheckedNormal, CheckBoxState.MixedNormal, CheckBoxState.UncheckedDisabled];

    private readonly ImageList _boxes;
    private readonly Dictionary<TreeNode, int> _shown = [];
    private bool _own;

    public ChoiceTree(int dpi)
    {
        CheckBoxes = true;
        HideSelection = false;
        ShowLines = false;
        FullRowSelect = true;
        ShowNodeToolTips = true;      // a name that is cut off
        var side = 16.Px(dpi);
        _boxes = new ImageList { ImageSize = new Size(side, side), ColorDepth = ColorDepth.Depth32Bit };
        foreach (var state in Drawn) _boxes.Images.Add(Picture(state, side));
    }

    /// <summary>A person wants to change the box of a node: with the mouse, with Space, or through a screen reader.</summary>
    public event Action<TreeNode>? Toggled;

    private static Bitmap Picture(CheckBoxState state, int side)
    {
        var picture = new Bitmap(side, side, PixelFormat.Format32bppArgb);
        using var g = Graphics.FromImage(picture);
        // Drawn at the size Windows has it for this screen, then fitted: the window may be on one with another scaling.
        var size = CheckBoxRenderer.GetGlyphSize(g, state);
        using var box = new Bitmap(size.Width, size.Height, PixelFormat.Format32bppArgb);
        using (var b = Graphics.FromImage(box)) CheckBoxRenderer.DrawCheckBox(b, Point.Empty, state);
        var wide = Math.Min(side, (int)Math.Round(side * 13 / 16.0));
        g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBicubic;
        g.PixelOffsetMode = System.Drawing.Drawing2D.PixelOffsetMode.HighQuality;
        g.DrawImage(box, new Rectangle((side - wide) / 2, (side - wide) / 2, wide, wide));
        return picture;
    }

    /// <summary>Other nodes instead of the ones there are. What was selected stays so, by its tag, when it is still to be seen.</summary>
    public void Fill(TreeNode[] groups)
    {
        var selected = SelectedNode?.Tag;
        BeginUpdate();
        try
        {
            Nodes.Clear();
            _shown.Clear();
            Nodes.AddRange(groups);
            SelectedNode = groups.Concat(groups.Where(g => g.IsExpanded).SelectMany(g => g.Nodes.Cast<TreeNode>())).FirstOrDefault(n => selected is not null && ReferenceEquals(n.Tag, selected)) ?? groups.FirstOrDefault();
            SelectedNode?.EnsureVisible();
        }
        finally { EndUpdate(); }
    }

    /// <summary>What a node says, and its box.</summary>
    /// <param name="possible">Whether the box can be changed; else it is greyed out.</param>
    public void Show(TreeNode node, string text, CheckState state, bool possible)
    {
        if (node.Text != text) node.Text = node.ToolTipText = text;
        var picture = !possible ? Never : state switch { CheckState.Checked => On, CheckState.Indeterminate => Some, _ => Off };
        if (_shown.TryGetValue(node, out var was) && was == picture) return;
        _shown[node] = picture;
        node.ForeColor = possible ? Color.Empty : SystemColors.GrayText;
        _own = true;
        try { node.Checked = picture is On or Some; }
        finally { _own = false; }
        Draw(node, picture);
    }

    /// <summary>What <see cref="Show"/> drew last (tests).</summary>
    public (CheckState State, bool Possible) Shown(TreeNode node) => (_shown[node] switch { On => CheckState.Checked, Some => CheckState.Indeterminate, _ => CheckState.Unchecked }, _shown[node] != Never);

    private void Draw(TreeNode node, int picture)
    {
        if (!IsHandleCreated || node.TreeView != this) return;
        var item = new Item { Mask = 0x18, Handle = node.Handle, State = (uint)picture << 12, StateMask = 0xF000 };      // the handle and the state
        SendMessage(Handle, SetItem, 0, ref item);
    }

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        // The list Windows made for itself is nobody else's to delete.
        if (SendMessage(Handle, SetImageList, StateImages, _boxes.Handle) is var own && own != 0 && own != _boxes.Handle) ImageList_Destroy(own);
        foreach (var (node, picture) in _shown) Draw(node, picture);
    }

    protected override void OnHandleDestroyed(EventArgs e)
    {
        SendMessage(Handle, SetImageList, StateImages, IntPtr.Zero);      // or Windows deletes ours with the tree
        base.OnHandleDestroyed(e);
    }

    /// <summary>A screen reader toggles the node itself: that is asked here first, and answered by the list.</summary>
    protected override void OnBeforeCheck(TreeViewCancelEventArgs e)
    {
        if (_own) return;
        e.Cancel = true;
        if (e.Node is { } n) Ask(n);
    }

    private void Ask(TreeNode node)
    {
        if (_shown.GetValueOrDefault(node, Never) != Never) Toggled?.Invoke(node);
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg is LeftDown or LeftDouble)
        {
            var at = new Point((short)(m.LParam.ToInt64() & 0xFFFF), (short)((m.LParam.ToInt64() >> 16) & 0xFFFF));
            if (HitTest(at) is { Node: { } node, Location: TreeViewHitTestLocations.StateImage })
            {
                Focus();
                SelectedNode = node;
                Ask(node);
                return;
            }
        }
        base.WndProc(ref m);
    }

    protected override bool ProcessCmdKey(ref Message msg, Keys keyData)
    {
        if (keyData != Keys.Space) return base.ProcessCmdKey(ref msg, keyData);
        if (SelectedNode is { } n) Ask(n);
        return true;
    }

    protected override void Dispose(bool disposing)
    {
        base.Dispose(disposing);
        if (disposing) _boxes.Dispose();
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Item
    {
        public uint Mask;
        public IntPtr Handle;
        public uint State, StateMask;
        public IntPtr Text;
        public int TextMax, Image, SelectedImage, Children;
        public IntPtr Param;
    }

    [DllImport("user32.dll", EntryPoint = "SendMessageW")]
    private static extern IntPtr SendMessage(IntPtr window, int message, nint wide, IntPtr low);

    [DllImport("user32.dll", EntryPoint = "SendMessageW")]
    private static extern IntPtr SendMessage(IntPtr window, int message, nint wide, ref Item item);

    [DllImport("comctl32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ImageList_Destroy(IntPtr list);
}
