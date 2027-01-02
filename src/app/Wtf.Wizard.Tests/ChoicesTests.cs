using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Windows.Forms;
using Xunit;

namespace Wtf.Wizard.Tests;

/// <summary>Which sensors and panels are off: groups, search, counts, and what is sent (docs/sensor-choices.md).</summary>
public sealed class ChoicesTests
{
    private static CatalogItem S(string id, string? name = null, string unit = "") => new(id, name ?? id, unit);

    private static ChoiceList List(params string[] off) => new([new("CPU", [S("c1", "Core 0 Temperature", "°C"), S("c2", "Core 0 Clock", "MHz")]), new("GPU - Example", [S("g1", "Temperature", "°C"), S("g2", "Fan", "RPM"), S("g3", "Power", "W")])], off);

    private static JsonElement Json(string json) => JsonDocument.Parse(json).RootElement;

    // ---- boxes
    [Fact]
    public void Everything_is_on_unless_it_is_listed()
    {
        Assert.Equal((5, 5), (List().On, List().Total));
        var l = List("g2");
        Assert.Equal([CheckState.Checked, CheckState.Indeterminate], l.Groups.Select(g => l.StateOf(g.Items)));
        Assert.Equal(CheckState.Unchecked, List("c1", "c2").StateOf(l.Groups[0].Items));
        Assert.Equal(5, List("G2").On);      // compared exactly
        Assert.False(l.Changed);
    }

    [Fact]
    public void A_groups_box_turns_all_on_and_then_all_off()
    {
        var l = List("g2");
        l.Toggle(l.Groups[1].Items);
        Assert.Empty(l.Off);
        l.Toggle(l.Groups[1].Items);
        Assert.Equal(["g1", "g2", "g3"], l.Off);
        Assert.Equal(2, l.On);
    }

    [Fact]
    public void Turned_back_is_not_changed()
    {
        var l = List("g2");
        l.Toggle([l.Groups[0].Items[0]]);
        Assert.True(l.Changed);
        l.Toggle([l.Groups[0].Items[0]]);
        Assert.False(l.Changed);
    }

    [Fact]
    public void What_this_pc_does_not_have_stays_off_whatever_is_done()
    {
        var l = List("gone|b", "gone|A", "g1");
        l.SetShown(true);
        Assert.Equal(["gone|A", "gone|b"], l.Off);      // in the order of the file: by character, not by language
        l.SetShown(false);
        Assert.Equal(["c1", "c2", "g1", "g2", "g3", "gone|A", "gone|b"], l.Off);
        Assert.Equal((0, 5), (l.On, l.Total));
    }

    // ---- the search
    [Theory]
    [InlineData("", "c1 c2 g1 g2 g3")]
    [InlineData("  ", "c1 c2 g1 g2 g3")]
    [InlineData("temperature", "c1 g1")]
    [InlineData("TEMP gpu", "g1")]
    [InlineData("gpu temp", "g1")]      // the words in any order, in the name or the group
    [InlineData("rpm", "g2")]
    [InlineData("example", "g1 g2 g3")]
    [InlineData("nothing", "")]
    public void A_search_finds_all_its_words(string words, string found)
    {
        var l = List();
        l.Filter = words;
        Assert.Equal(found.Split(' ', StringSplitOptions.RemoveEmptyEntries), l.Shown.SelectMany(g => g.Items).Select(i => i.Id));
        Assert.All(l.Shown, g => Assert.NotEmpty(g.Items));
    }

    [Fact]
    public void A_search_never_changes_what_it_does_not_show()
    {
        var l = List("g3");
        l.Filter = "temperature";
        Assert.False(l.Changed);
        l.SetShown(false);
        Assert.Equal(["c1", "g1", "g3"], l.Off);
        l.Toggle(l.Shown[1].Items);      // the box of the GPU, of which one sensor is shown
        Assert.Equal(["c1", "g3"], l.Off);
        l.SetShown(true);
        Assert.Equal(["g3"], l.Off);
        l.Filter = "";
        Assert.False(l.Changed);
        Assert.Equal(CheckState.Indeterminate, l.StateOf(l.Groups[1].Items));
    }

    // ---- collected and shown
    private static ChoiceModel Model(string[]? off = null, string[]? hidden = null, string[]? panels = null) =>
        new(new(List().Groups, [new("GPU", [new("p1", "Temperatures", Sensors: ["c1", "g1"]), new("p2", "Windows events", Sensors: [])])]), new(off ?? [], hidden ?? [], panels ?? []));

    [Fact]
    public void A_sensor_that_is_not_collected_cannot_be_shown_and_keeps_its_own_choice()
    {
        var m = Model(off: ["g1"], hidden: ["g2"]);
        var gpu = m.ShownSensors.Groups[1].Items;
        Assert.Equal(["not collected", null, null], gpu.Select(m.ShownSensors.WhyBlocked));
        Assert.Equal([false, false, true], gpu.Select(m.ShownSensors.IsOn));
        Assert.Equal(3, m.ShownSensors.On);
        m.ShownSensors.Toggle([gpu[0]]);
        m.ShownSensors.SetShown(false);
        Assert.Equal(["c1", "c2", "g2", "g3"], m.ShownSensors.Off);      // not g1: nobody could see what became of it
        m.ShownSensors.SetShown(true);
        Assert.Equal(CheckState.Checked, m.ShownSensors.StateOf(gpu));      // all that can be
        m.Collected.SetShown(true);
        Assert.Equal(5, m.ShownSensors.On);
        m.Collected.Set(gpu, false);
        Assert.Equal((CheckState.Unchecked, false), (m.ShownSensors.StateOf(gpu), m.ShownSensors.CanChange(gpu)));
    }

    [Fact]
    public void A_panel_is_empty_when_none_of_its_sensors_is_left()
    {
        var m = Model(off: ["c1"]);
        var (temperatures, events) = (m.ShownPanels.Groups[0].Items[0], m.ShownPanels.Groups[0].Items[1]);
        Assert.False(m.IsEmpty(temperatures));
        m.ShownSensors.Set([m.ShownSensors.Groups[1].Items[0]], false);
        Assert.True(m.IsEmpty(temperatures));
        Assert.False(m.IsEmpty(events));      // it shows no sensors at all
    }

    [Fact]
    public void Only_changed_lists_are_sent()
    {
        var m = Model(off: ["x"], hidden: ["g2"], panels: ["p1"]);
        Assert.Empty(m.Changes);
        m.ShownPanels.SetShown(true);
        var one = Assert.Single(m.Changes);
        Assert.Equal("HidePanel", one.Parameter);
        Assert.Empty(one.Off);
        m.Collected.Toggle([m.Collected.Groups[0].Items[0]]);
        m.ShownSensors.Toggle([m.ShownSensors.Groups[1].Items[2]]);
        Assert.Equal(["ExcludeSensor c1 x", "HideSensor g2 g3", "HidePanel "], m.Changes.Select(c => $"{c.Parameter} {string.Join(" ", c.Off)}"));
    }

    // ---- reading them
    [Fact]
    public void Reads_the_catalog_of_the_contract()
    {
        var c = ChoiceCatalog.Read(Json("""
            { "schemaVersion": 1,
              "sensors": [ { "id": "a", "group": "GPU 0", "name": "GPU Temperature", "unit": "°C", "hasValue": true }, { "id": "b", "group": "CPU", "name": "Clock", "unit": "", "hasValue": false },
                           { "id": "c", "group": "GPU 0", "name": "Fan", "unit": "RPM" }, { "id": "a", "group": "Twice" }, { "group": "No id" } ],
              "sections": [ { "title": "GPU", "panels": [ { "key": "p301", "title": "GPU temperatures", "sensors": ["a"] }, { "key": "p301" } ] }, { "title": "Empty", "panels": [] } ] }
            """))!;
        Assert.Equal(["GPU 0: GPU Temperature (°C), Fan (RPM)", "CPU: Clock"], c.Sensors.Select(g => $"{g.Title}: {string.Join(", ", g.Items.Select(i => i.Label))}"));
        Assert.Equal([true, true, false], c.Sensors.SelectMany(g => g.Items).Select(i => i.HasValue));
        Assert.Equal("p301", Assert.Single(Assert.Single(c.Panels).Items).Id);
        foreach (var no in (string[])["null", "{}", """{ "schemaVersion": 2, "sensors": [ { "id": "a" } ] }""", """{ "schemaVersion": 1, "sensors": [], "sections": [] }""", "[]"]) Assert.Null(ChoiceCatalog.Read(Json(no)));
    }

    /// <summary>A list that is misread as empty would be sent back as "nothing is off".</summary>
    [Theory]
    [InlineData("""{ "notCollected": [], "hiddenSensors": ["b"], "hiddenPanels": [] }""", true)]
    [InlineData("""{ "notCollected": "a", "hiddenSensors": [], "hiddenPanels": [] }""", false)]
    [InlineData("""{ "notCollected": null, "hiddenSensors": [], "hiddenPanels": [] }""", false)]
    [InlineData("""{ "notCollected": [1], "hiddenSensors": [], "hiddenPanels": [] }""", false)]
    [InlineData("""{ "hiddenSensors": [], "hiddenPanels": [] }""", false)]
    [InlineData("null", false)]
    public void Choices_are_read_whole_or_not_at_all(string json, bool read) => Assert.Equal(read, ChoiceLists.Read(Json(json)) is not null);

    // ---- in the settings
    private static SettingsModel Settings(string source = SetupModel.Hwinfo, bool catalog = true, bool token = true, JsonObject? off = null, Action<JsonObject>? pc = null) =>
        new(Snapshots.Sample(installed: "remote", source: source, collector: "signed", grafanaToken: token, change: d =>
        {
            if (catalog) { d["catalog"] = SampleCatalog.Catalog(); d["choices"] = off ?? SampleCatalog.Off(); }
            pc?.Invoke(d);
        }));

    [Fact]
    public void They_go_to_the_installer_like_every_other_setting()
    {
        var m = Settings(off: SampleCatalog.Off(notCollected: ["not|here"]));
        Assert.False(m.HasChanges);
        m.Choices!.Collected.Toggle([m.Choices.Collected.Groups[0].Items[0]]);
        Assert.True(m.HasChanges);
        Assert.Null(m.Problem);
        var r = m.Request();
        Assert.Equal(("install", "ExcludeSensor Upgrade"), (r.Operation, string.Join(" ", r.Parameters.Keys)));
        Assert.Equal(["cpu|cpu package power", "not|here"], (string[])r.Parameters["ExcludeSensor"]);
        m.Choices.Collected.Toggle([m.Choices.Collected.Groups[0].Items[0]]);
        Assert.False(m.HasChanges);
    }

    [Fact]
    public void A_request_carries_lists_also_empty_ones()
    {
        var r = new SetupRequest("install") { Parameters = { ["ExcludeSensor"] = (string[])["gpu|temp \"1\"|°C", "b"], ["HidePanel"] = System.Array.Empty<string>() } };
        var p = Json(Encoding.UTF8.GetString(r.ToUtf8Json())).GetProperty("parameters");
        Assert.Equal(["gpu|temp \"1\"|°C", "b"], p.GetProperty("ExcludeSensor").EnumerateArray().Select(x => x.GetString()));
        Assert.Equal((JsonValueKind.Array, 0), (p.GetProperty("HidePanel").ValueKind, p.GetProperty("HidePanel").GetArrayLength()));
    }

    [Fact]
    public void Nothing_left_to_collect_cannot_be_applied()
    {
        var m = Settings();
        m.Choices!.Collected.SetShown(false);
        Assert.Equal((SettingsTab.Sensors, nameof(SettingsModel.Choices)), (m.Problem!.Value.Tab, m.Problem.Value.Problem.Field));
        m.Choices.Collected.Toggle([m.Choices.Collected.Groups[^1].Items[0]]);
        Assert.Null(m.Problem);
        m.Choices.ShownPanels.SetShown(false);      // an empty dashboard is a choice
        Assert.Null(m.Problem);
    }

    [Fact]
    public void Without_a_list_it_says_why()
    {
        Assert.Contains("2.0 collector", Settings(source: "").WhyNoChoices);
        Assert.Null(Settings(source: "").Choices);      // also when the script gave a list
        var m = Settings(catalog: false);
        Assert.Null(m.Choices);
        Assert.Contains("next upgrade", m.WhyNoChoices);
        Assert.Contains("next upgrade", Settings(pc: d => d["choices"] = null).WhyNoChoices);
        var to2 = Settings(source: "", catalog: false);
        to2.Edited.Source = SetupModel.Hwinfo;
        Assert.Contains("next upgrade", to2.WhyNoChoices);
        Assert.Equal("", Settings().WhyNoChoices);
    }

    [Fact]
    public void Without_a_grafana_to_send_to_the_file_has_to_be_imported()
    {
        Assert.Null(Settings().ImportNote);
        Assert.Contains("import the changed dashboards", Settings(token: false).ImportNote);
    }

    // ---- starting with Windows
    [Theory]
    [InlineData("on", true, true)]
    [InlineData("off", false, false)]
    [InlineData("disabled", true, false)]      // recorded as on, turned off in Task Manager
    [InlineData("off", null, false)]      // the old task, turned off
    [InlineData(null, null, true)]
    [InlineData(null, false, false)]
    public void The_box_shows_whether_the_tray_starts_with_windows(string? state, bool? recorded, bool ticked)
    {
        var m = Settings(pc: d => { d["trayStartup"] = state; if (recorded is { } r) d["settings"]!["trayStartup"] = r; });
        Assert.Equal(ticked, m.Edited.TrayStartup);
        Assert.False(m.HasChanges);
        Assert.Equal(state == "disabled", m.StartupNote.Contains("Task Manager"));
        m.Edited.TrayStartup = !ticked;
        Assert.Equal(["TrayStartup", "Upgrade"], m.Request().Parameters.Keys);
        Assert.Equal(!ticked, m.Request().Parameters["TrayStartup"]);
        Assert.DoesNotContain("Task Manager", ticked ? "" : m.StartupNote);
    }

    [Theory]
    [InlineData("off", true, false)]      // the entry was deleted: the installer would write it again
    [InlineData("off", null, false)]
    [InlineData("on", false, true)]
    [InlineData("on", true, null)]      // the installer does what the window shows by itself
    [InlineData("off", false, null)]
    [InlineData("disabled", true, null)]      // Task Manager's is respected without a word
    public void Applying_something_else_never_changes_what_the_box_shows(string state, bool? recorded, bool? sent)
    {
        var m = Settings(pc: d => { d["trayStartup"] = state; if (recorded is { } r) d["settings"]!["trayStartup"] = r; });
        Assert.False(m.HasChanges);
        m.Edited.DiskBuffer = !m.Edited.DiskBuffer;
        Assert.Equal(sent, m.Request().Parameters.TryGetValue("TrayStartup", out var v) ? (bool)v : null);
    }

    [Fact]
    public void Sensors_that_give_no_value_are_nothing_to_collect()
    {
        static ChoiceModel Model(params bool[] values) => new(new([new("CPU", [.. values.Select((v, i) => new CatalogItem($"s{i}", $"S{i}", "", v))])], []), new([], [], []));
        var some = Model(true, false);
        some.Collected.Set([some.Collected.Groups[0].Items[0]], on: false);
        Assert.True(some.CollectsNothing);      // as the installer, which would refuse it
        some.Collected.Set([some.Collected.Groups[0].Items[0]], on: true);
        Assert.False(some.CollectsNothing);
        var none = Model(false, false);
        Assert.False(none.CollectsNothing);
        none.Collected.SetShown(false);
        Assert.True(none.CollectsNothing);
    }

    [Fact]
    public void Without_the_tray_there_is_nothing_to_start()
    {
        var m = Settings(pc: d => d["trayStartup"] = "on");
        m.Edited.SetTray(false);
        Assert.Equal(["Tray", "Upgrade"], m.Request().Parameters.Keys);
        Assert.NotNull(m.WhyNot(nameof(SetupModel.TrayStartup)));
        Assert.False(Wording.Option(nameof(SetupModel.TrayStartup), m.Edited).Get(m.Edited));
        // A tray that is added starts with Windows, whatever was recorded without it.
        var added = Settings(pc: d => { d["trayStartup"] = "off"; d["settings"]!["tray"] = false; d["settings"]!["trayStartup"] = false; });
        Assert.False(added.HasChanges);
        added.Edited.SetTray(true);
        Assert.Equal((true, true), (added.Request().Parameters["Tray"], added.Request().Parameters["TrayStartup"]));
    }

    [Fact]
    public void Setup_does_not_ask_about_it_and_does_not_send_it()
    {
        var m = new SetupModel(Snapshots.Sample(collector: "signed"), SetupAction.Local);
        Assert.DoesNotContain(Wording.Options(m), o => o.Key == nameof(SetupModel.TrayStartup));
        Assert.False(m.Build(planOnly: false).Parameters.ContainsKey("TrayStartup"));
    }
}
