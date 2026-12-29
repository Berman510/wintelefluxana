using System.Text.Json;

namespace Wtf.Wizard;

/// <summary>Something that can be on or off: a sensor or a panel of the dashboard.</summary>
/// <param name="Id">What the installer knows it by (docs/sensor-choices.md); compared exactly.</param>
/// <param name="HasValue">Whether the last hardware scan read a value from it.</param>
/// <param name="Sensors">The sensors a panel shows; empty for a sensor, and for a panel that shows something else.</param>
internal sealed record CatalogItem(string Id, string Name, string Unit = "", bool HasValue = true, IReadOnlyList<string>? Sensors = null)
{
    public string Label => Unit.Length > 0 ? $"{Name} ({Unit})" : Name;
}

/// <summary>A device with its sensors, or a section of the dashboard with its panels.</summary>
internal sealed record CatalogGroup(string Title, IReadOnlyList<CatalogItem> Items);

/// <summary>What there is to choose from on this PC, whatever is off: the installer's <c>dashboard-catalog.json</c>.</summary>
internal sealed record ChoiceCatalog(IReadOnlyList<CatalogGroup> Sensors, IReadOnlyList<CatalogGroup> Panels)
{
    /// <summary>Null when there is none, or it is not one this window knows. An entry without an id is left out: nothing could be said about it.</summary>
    public static ChoiceCatalog? Read(JsonElement catalog)
    {
        if (catalog.ValueKind != JsonValueKind.Object || !catalog.TryGetProperty("schemaVersion", out var schema) || schema.ValueKind != JsonValueKind.Number || !schema.TryGetInt32(out var v) || v != 1) return null;
        var devices = new List<(string Title, List<CatalogItem> Items)>();
        var known = new HashSet<string>(StringComparer.Ordinal);
        foreach (var s in Array(catalog, "sensors"))
        {
            if (Text(s, "id") is not { Length: > 0 } id || !known.Add(id)) continue;
            var group = Text(s, "group") is { Length: > 0 } g ? g : "Other";
            var at = devices.FindIndex(d => d.Title == group);
            if (at < 0) { at = devices.Count; devices.Add((group, [])); }
            devices[at].Items.Add(new(id, Text(s, "name") is { Length: > 0 } name ? name : id, Text(s, "unit") ?? "", !s.TryGetProperty("hasValue", out var has) || has.ValueKind != JsonValueKind.False));
        }
        var sections = new List<CatalogGroup>();
        known.Clear();
        foreach (var s in Array(catalog, "sections"))
        {
            var panels = new List<CatalogItem>();
            foreach (var p in Array(s, "panels"))
                if (Text(p, "key") is { Length: > 0 } key && known.Add(key))
                    panels.Add(new(key, Text(p, "title") is { Length: > 0 } title ? title : key, Sensors: [.. Array(p, "sensors").Where(x => x.ValueKind == JsonValueKind.String).Select(x => x.GetString()!)]));
            if (panels.Count > 0) sections.Add(new(Text(s, "title") is { Length: > 0 } t ? t : "Other", panels));
        }
        return known.Count + devices.Count == 0 ? null : new([.. devices.Select(d => new CatalogGroup(d.Title, d.Items))], sections);
    }

    private static IEnumerable<JsonElement> Array(JsonElement o, string name) =>
        o.ValueKind == JsonValueKind.Object && o.TryGetProperty(name, out var a) && a.ValueKind == JsonValueKind.Array ? a.EnumerateArray() : [];

    private static string? Text(JsonElement o, string name) =>
        o.ValueKind == JsonValueKind.Object && o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
}

/// <summary>What is off now, as the installer recorded it.</summary>
internal sealed record ChoiceLists(IReadOnlyList<string> NotCollected, IReadOnlyList<string> HiddenSensors, IReadOnlyList<string> HiddenPanels)
{
    /// <summary>
    /// Null when there are none, or one of the three is not a list of texts. A list that was misread as "nothing is off"
    /// would be sent back like that, and turn everything on again.
    /// </summary>
    public static ChoiceLists? Read(JsonElement choices) =>
        List(choices, "notCollected") is { } c && List(choices, "hiddenSensors") is { } s && List(choices, "hiddenPanels") is { } p ? new(c, s, p) : null;

    private static string[]? List(JsonElement o, string name) =>
        o.ValueKind == JsonValueKind.Object && o.TryGetProperty(name, out var a) && a.ValueKind == JsonValueKind.Array && a.EnumerateArray().All(x => x.ValueKind == JsonValueKind.String)
            ? [.. a.EnumerateArray().Select(x => x.GetString()!)] : null;
}

/// <summary>
/// One list of boxes in groups, without its window: what is ticked, what a search leaves to see, and what is off in the
/// end. An id that is off and not on this PC (now) stays off: the device may come back.
/// </summary>
/// <param name="blocked">Why something cannot be on, whatever its own box says; null when it can. Its own choice is kept meanwhile.</param>
internal sealed class ChoiceList(IReadOnlyList<CatalogGroup> groups, IEnumerable<string> off, Func<CatalogItem, string?>? blocked = null)
{
    private readonly HashSet<string> _before = new(off, StringComparer.Ordinal);
    private readonly HashSet<string> _off = new(off, StringComparer.Ordinal);
    private string _filter = "";
    private (CatalogGroup Group, IReadOnlyList<CatalogItem> Items)[]? _shown;

    public IReadOnlyList<CatalogGroup> Groups { get; } = groups;

    private IEnumerable<CatalogItem> All => Groups.SelectMany(g => g.Items);

    // ---- what is on
    public bool IsOff(string id) => _off.Contains(id);

    /// <summary>Ticked: chosen, and possible.</summary>
    public bool IsOn(CatalogItem item) => WhyBlocked(item) is null && !IsOff(item.Id);

    public string? WhyBlocked(CatalogItem item) => blocked?.Invoke(item);

    public int Total => All.Count();
    public int On => CountOn(All);

    public int CountOn(IEnumerable<CatalogItem> items) => items.Count(IsOn);

    /// <summary>The box for several at once: of those that can be changed, all, none or some are on.</summary>
    public CheckState StateOf(IEnumerable<CatalogItem> items)
    {
        bool on = false, not = false;
        foreach (var i in items.Where(i => WhyBlocked(i) is null)) if (IsOff(i.Id)) not = true; else on = true;
        return on ? not ? CheckState.Indeterminate : CheckState.Checked : CheckState.Unchecked;
    }

    public bool CanChange(IEnumerable<CatalogItem> items) => items.Any(i => WhyBlocked(i) is null);

    // ---- changing it
    /// <summary>What cannot be on now is left as it is.</summary>
    public void Set(IEnumerable<CatalogItem> items, bool on)
    {
        foreach (var i in items.Where(i => WhyBlocked(i) is null)) if (on) _off.Remove(i.Id); else _off.Add(i.Id);
    }

    /// <summary>A click on the box: off when all are on, else all on.</summary>
    public void Toggle(IReadOnlyList<CatalogItem> items) => Set(items, StateOf(items) != CheckState.Checked);

    /// <summary>"All" and "None": what the search leaves out is not touched.</summary>
    public void SetShown(bool on) => Set(Shown.SelectMany(g => g.Items), on);

    // ---- the search
    /// <summary>Words that all have to be in the name, the unit or the group. It only decides what is seen.</summary>
    public string Filter
    {
        get => _filter;
        set { _filter = value; _shown = null; }
    }

    public bool IsFiltered => _filter.Trim().Length > 0;

    /// <summary>The groups the search leaves, each with what it leaves of it.</summary>
    public IReadOnlyList<(CatalogGroup Group, IReadOnlyList<CatalogItem> Items)> Shown
    {
        get
        {
            if (_shown is not null) return _shown;
            var words = _filter.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
            bool Has(CatalogGroup g, CatalogItem i) => words.All(w => i.Label.Contains(w, StringComparison.CurrentCultureIgnoreCase) || g.Title.Contains(w, StringComparison.CurrentCultureIgnoreCase));
            return _shown = [.. Groups.Select(g => (g, (IReadOnlyList<CatalogItem>)(words.Length == 0 ? g.Items : [.. g.Items.Where(i => Has(g, i))]))).Where(x => x.Item2.Count > 0)];
        }
    }

    /// <summary>The groups that are open in the window: kept here, because the window is built again now and then.</summary>
    public HashSet<CatalogGroup> Open { get; } = new(ReferenceEqualityComparer.Instance);

    // ---- what is sent
    public bool Changed => !_off.SetEquals(_before);

    /// <summary>Everything that is off, in the order of the choices file, with what this PC does not have.</summary>
    public string[] Off => [.. _off.Order(StringComparer.Ordinal)];
}

/// <summary>What is collected, and what of it the dashboard shows. A sensor that is not collected cannot be shown.</summary>
internal sealed class ChoiceModel
{
    public ChoiceModel(ChoiceCatalog catalog, ChoiceLists off)
    {
        Collected = new(catalog.Sensors, off.NotCollected);
        ShownSensors = new(catalog.Sensors, off.HiddenSensors, s => Collected.IsOff(s.Id) ? "not collected" : null);
        ShownPanels = new(catalog.Panels, off.HiddenPanels);
    }

    public ChoiceList Collected { get; }
    public ChoiceList ShownSensors { get; }
    public ChoiceList ShownPanels { get; }

    /// <summary>A panel of sensors none of which is collected and shown: the dashboard leaves it out, ticked or not.</summary>
    public bool IsEmpty(CatalogItem panel) => panel.Sensors is { Count: > 0 } s && s.All(id => Collected.IsOff(id) || ShownSensors.IsOff(id));

    /// <summary>The installer refuses it as well: there would be nothing left to collect.</summary>
    public bool CollectsNothing
    {
        get
        {
            // As the installer counts: a sensor that gives no value is nothing to collect, unless none of them does.
            var all = Collected.Groups.SelectMany(g => g.Items).ToList();
            var count = all.Exists(i => i.HasValue) ? all.FindAll(i => i.HasValue) : all;
            return count.Count > 0 && Collected.CountOn(count) == 0;
        }
    }

    /// <summary>The lists that changed, by install.ps1's parameter. An empty one turns everything on.</summary>
    public IEnumerable<(string Parameter, string[] Off)> Changes
    {
        get
        {
            if (Collected.Changed) yield return ("ExcludeSensor", Collected.Off);
            if (ShownSensors.Changed) yield return ("HideSensor", ShownSensors.Off);
            if (ShownPanels.Changed) yield return ("HidePanel", ShownPanels.Off);
        }
    }
}
