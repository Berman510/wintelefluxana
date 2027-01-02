using System.Text.Json;
using Xunit;

namespace Wtf.Wizard.Tests;

public class MetricsTests
{
    private static JsonElement Parse(string json) => JsonDocument.Parse(json).RootElement;

    private static readonly string[] Config = ["[[inputs.cpu]]", "  percpu = true", "[[inputs.nvidia_smi]]", "[[inputs.win_perf_counters]]", "    Measurement = \"win_cpu\"", "# [[inputs.mem]]", "[[inputs.execd]]"];

    private static MetricsReport Sample(params string[] off) => MetricsReport.Read(Parse("""
        { "SchemaVersion": 2, "ComputerName": "EXAMPLE-PC", "GeneratedAt": "2027-01-01T10:00:00Z",
          "Readings": [
            { "metricKey": "K1", "component": "gpu", "sensor": "gpu[0]", "reading": "gpu_temperature", "unit": "celsius", "tags": {}, "sourceSensorName": "GPU, Example", "sourceReadingName": "GPU Temperature", "hasValue": true },
            { "metricKey": "K2", "component": "board", "sensor": "board", "reading": "board_voltage", "unit": "volt", "tags": { "rail": "12v" }, "sourceSensorName": "Board", "sourceReadingName": "+12V", "hasValue": false } ],
          "ProcessReadings": [ { "component": "other", "sensor": "other[presentmon]", "reading": "framerate_presented_avg", "unit": "fps" } ] }
        """), new HashSet<string>(off), Config);

    [Fact]
    public void Every_reading_has_the_query_that_finds_it_and_nothing_else()
    {
        var all = Sample().Metrics;
        Assert.Equal("""SELECT mean("value") FROM "wtf_sensor" WHERE "host" = 'EXAMPLE-PC' AND "component" = 'board' AND "sensor" = 'board' AND "reading" = 'board_voltage' AND "unit" = 'volt' AND "rail" = '12v' AND $timeFilter GROUP BY time($__interval) fill(null)""",
            all.Single(m => m.Name == "+12V").Query("EXAMPLE-PC"));
        // Every game: with HWiNFO the sensor tag names the program, so a query with other[presentmon] misses all that run.
        Assert.Equal("""SELECT mean("value") FROM "wtf_sensor" WHERE "host" = 'EXAMPLE-PC' AND "component" = 'other' AND "reading" = 'framerate_presented_avg' AND "unit" = 'fps' AND $timeFilter GROUP BY time($__interval), "process" fill(null)""",
            all.Single(m => m.ByGame).Query("EXAMPLE-PC"));
        Assert.Equal(["cpu", "nvidia_smi", "win_cpu", "wtf_collector_health", "wtf_benchmark", "wtf_benchmark_span"], all.Where(m => m.Field.Length == 0).Select(m => m.Measurement));
        Assert.Equal("SHOW FIELD KEYS FROM \"cpu\"", all.Single(m => m.Measurement == "cpu").Query("EXAMPLE-PC"));
    }

    [Fact]
    public void What_has_no_value_or_is_off_says_so()
    {
        var all = Sample("K1", "presentmon|framerate_presented_avg|fps").Metrics;
        Assert.Equal("no value at the last scan", all.Single(m => m.Name == "+12V").State);
        Assert.Equal("not collected", all.Single(m => m.Name == "GPU Temperature").State);
        Assert.Equal("not collected", all.Single(m => m.ByGame).State);
    }

    [Fact]
    public void The_1x_plugin_has_its_own_measurement_and_quotes_are_escaped()
    {
        var m = MetricsReport.Read(Parse("""{ "SchemaVersion": 1, "ComputerName": "PC", "Readings": [ { "Sensor": "Bob's \\ hub", "Reading": "Fan 1", "Field": "fan", "Unit": "RPM" } ] }"""), new HashSet<string>(), []).Metrics;
        Assert.Equal("""SELECT mean("fan") FROM "hwinfo" WHERE "host" = 'PC' AND "sensorName" = 'Bob\'s \\ hub' AND "readingName" = 'Fan 1' AND $timeFilter GROUP BY time($__interval) fill(null)""", Assert.Single(m, x => x.Field.Length > 0).Query("PC"));
    }

    [Fact]
    public void A_table_keeps_its_columns_and_no_name_is_a_formula()
    {
        var lines = Sample().ToCsv().Split("\r\n");
        Assert.Equal("device,name,measurement,field,tags,unit,state,query", lines[0]);
        Assert.StartsWith("Board,'+12V,wtf_sensor,value,\"component=board, sensor=board, reading=board_voltage, unit=volt, rail=12v\",volt,no value at the last scan,\"SELECT mean(\"\"value\"\")", lines[1]);
        Assert.Contains(lines, l => l.StartsWith("\"GPU, Example\",GPU Temperature,", StringComparison.Ordinal));
    }

    [Fact]
    public void An_install_is_read_from_its_files()
    {
        var root = Directory.CreateTempSubdirectory("wtf-metrics-").FullName;
        try
        {
            Assert.Contains("no hardware scan", Assert.Throws<MetricsException>(() => MetricsReport.Load(root)).Message);
            var data = Directory.CreateDirectory(Path.Combine(root, "elsewhere")).FullName;
            File.WriteAllText(Path.Combine(root, "install-manifest.json"), JsonSerializer.Serialize(new { settings = new { dataDir = data } }));
            File.Copy(Path.Combine(Repository.Root, "examples", "sensor-profile-lhm.json"), Path.Combine(data, "hardware-profile.json"));
            File.WriteAllLines(Path.Combine(data, "telegraf.conf"), Config);
            var report = MetricsReport.Load(root);
            Assert.Equal(System.Net.Dns.GetHostName(), report.Host, ignoreCase: true);      // not the example PC's name of the profile
            File.AppendAllText(Path.Combine(data, "telegraf.conf"), "[agent]\n  hostname = \"\"\n");
            Assert.Equal(report.Host, MetricsReport.Load(root).Host);
            File.AppendAllText(Path.Combine(data, "telegraf.conf"), "  hostname = \"Test-Chosen-PC\"\n");
            Assert.Equal("Test-Chosen-PC", MetricsReport.Load(root).Host);
            Assert.True(report.Metrics.Count > 300);
            Assert.Equal(report.Metrics.Count, report.Metrics.Select(m => m.Query("PC") + m.ByGame + m.Measurement).Distinct().Count());
            foreach (var name in (string[])["list.csv", "list.txt"]) { report.Save(Path.Combine(root, name)); Assert.Contains("gpu_temperature", File.ReadAllText(Path.Combine(root, name))); }
            File.WriteAllText(Path.Combine(data, "hardware-profile.json"), "{");
            Assert.Contains("could not be read", Assert.Throws<MetricsException>(() => MetricsReport.Load(root)).Message);
        }
        finally { Directory.Delete(root, recursive: true); }
    }

    [Theory]
    [InlineData(true)]
    [InlineData(true, "--out", "list.csv")]
    [InlineData(false, "--out")]
    [InlineData(false, "--out", "")]
    [InlineData(false, "list.csv")]
    [InlineData(true, "--hand-back", "0123456789abcdef0123456789abcdef", "csv")]
    [InlineData(false, "--hand-back", "0123456789abcdef0123456789abcdef", "C:\\a.csv")]
    [InlineData(false, "--hand-back", "..\\other", "csv")]
    public void Arguments(bool understood, params string[] args)
    {
        var (kind, value, _) = MetricsEntry.Parse(args);
        Assert.Equal(understood, kind != MetricsEntry.Kind.NotUnderstood);
        Assert.True(kind != MetricsEntry.Kind.File || Path.IsPathFullyQualified(value));
    }

    [Fact]
    public async Task The_list_comes_back_whole_through_the_pipe_or_not_at_all()
    {
        static System.IO.Pipes.NamedPipeServerStream Server(string name) => new(MetricsEntry.Pipe(name), System.IO.Pipes.PipeDirection.In, 1, System.IO.Pipes.PipeTransmissionMode.Byte, System.IO.Pipes.PipeOptions.Asynchronous);
        var content = string.Concat(Enumerable.Repeat("12 \u00b0C, line\r\n", 20000));
        var name = Guid.NewGuid().ToString("N");
        using (var pipe = Server(name))
        {
            var sent = Task.Run(() => MetricsEntry.HandBack(name, content));
            Assert.Equal(content, await Task.Run(() => MetricsEntry.Receive(pipe, sent)));
            await sent;
        }
        name = Guid.NewGuid().ToString("N");
        using (var pipe = Server(name))
        {
            var cut = Task.Run(() => { using var c = new System.IO.Pipes.NamedPipeClientStream(".", MetricsEntry.Pipe(name), System.IO.Pipes.PipeDirection.Out); c.Connect(10_000); c.Write("half"u8); });
            Assert.Null(await Task.Run(() => MetricsEntry.Receive(pipe, cut)));
        }
        using (var pipe = Server(Guid.NewGuid().ToString("N"))) Assert.Null(MetricsEntry.Receive(pipe, Task.CompletedTask));
    }

    [Fact]
    public void Two_readings_of_one_name_are_not_mixed()
    {
        static MetricsReport Two(string off) => MetricsReport.Read(Parse("""
            { "SchemaVersion": 2, "Readings": [
                { "metricKey": "A", "component": "gpu", "sensor": "gpu[0]", "reading": "gpu_power", "unit": "watt", "tags": { "rail": "x" }, "sourceReadingName": "first" },
                { "metricKey": "B", "component": "gpu", "sensor": "gpu[0]", "reading": "gpu_power", "unit": "watt", "tags": { "rail": "x", "hwinfoReading": "7" }, "sourceReadingName": "second" },
                { "metricKey": "C", "component": "gpu", "sensor": "gpu[0]", "reading": "gpu_power", "unit": "watt", "tags": { "rail": "y" }, "sourceReadingName": "other rail" } ] }
            """), new HashSet<string> { off }, []);
        string Of(MetricsReport r, string name) => r.Metrics.Single(m => m.Name == name).Query("PC");
        Assert.Contains("\"rail\" = 'x' AND \"hwinfoReading\" = '' AND $timeFilter", Of(Two(""), "first"));
        Assert.Contains("\"hwinfoReading\" = '7'", Of(Two(""), "second"));
        Assert.DoesNotContain("hwinfoReading", Of(Two(""), "other rail"));
        Assert.DoesNotContain("hwinfoReading", Of(Two("B"), "first"));      // InfluxDB 3 finds nothing with a tag that was never written
    }

    [Fact]
    public void Game_readings_that_are_turned_off_say_so()
    {
        var m = MetricsReport.Read(Parse("""{ "SchemaVersion": 2, "PresentMon": { "Enabled": false }, "ProcessReadings": [ { "component": "other", "sensor": "s", "reading": "r", "unit": "fps" } ] }"""), new HashSet<string>(), []).Metrics;
        Assert.Equal("not collected", m.Single(x => x.ByGame).State);
    }

    [Fact]
    public void Of_1x_game_readings_there_is_one_entry_for_every_program()
    {
        var m = MetricsReport.Read(Parse("""
            { "SchemaVersion": 1, "Readings": [ { "Sensor": "PresentMon [dwm.exe]", "Reading": "FPS", "Field": "other", "Unit": "" }, { "Sensor": "PresentMon [a.exe]", "Reading": "FPS", "Field": "other", "Unit": "" } ] }
            """), new HashSet<string>(), []).Metrics;
        Assert.Equal("""SELECT mean("other") FROM "hwinfo" WHERE "host" = 'PC' AND "readingName" = 'FPS' AND "sensorName" =~ /^PresentMon \[/ AND $timeFilter GROUP BY time($__interval), "sensorName" fill(null)""", Assert.Single(m, x => x.ByGame).Query("PC"));
    }

    [Fact]
    public void Every_measurement_of_the_configuration_is_listed()
    {
        string[] config = ["[[inputs.internal]]", "[[inputs.exec]]", "  alias = \"downtime\"", "  alias = \"config-watch\"", "  alias = \"pause-marker\"", "  alias = \"eventlog-backfill\"", "[[processors.starlark]]"];
        var names = MetricsReport.Read(Parse("""{ "SchemaVersion": 2 }"""), new HashSet<string>(), config).Metrics.Select(m => m.Measurement);
        Assert.Equal(["gpu_pcie_health", "internal_agent", "internal_gather", "internal_write", "wtf_annotation", "wtf_benchmark", "wtf_benchmark_span", "wtf_collection_pause", "wtf_collector_health", "wtf_downtime"], names.Order(StringComparer.Ordinal));
    }

    [Theory]
    [InlineData("""{ "SchemaVersion": 2, "Readings": ["x", 1, null], "ProcessReadings": ["y"] }""", true)]
    [InlineData("""{ "SchemaVersion": 2.5, "Readings": [] }""", true)]
    [InlineData("[]", true)]
    [InlineData("""{ "SchemaVersion": 2, "ComputerName": "\ud800" }""", false)]
    public void A_damaged_profile_is_read_as_far_as_possible_or_refused_with_a_message(string profile, bool readable)
    {
        var root = Directory.CreateTempSubdirectory("wtf-metrics-").FullName;
        try
        {
            File.WriteAllText(Path.Combine(Directory.CreateDirectory(Path.Combine(root, "telegraf")).FullName, "hardware-profile.json"), profile);
            if (readable) Assert.All(MetricsReport.Load(root).Metrics, m => Assert.Equal("", m.Field));
            else Assert.Throws<MetricsException>(() => MetricsReport.Load(root));
        }
        finally { Directory.Delete(root, recursive: true); }
    }

    [Fact]
    public void The_window_searches_by_words_and_shows_the_query_of_the_chosen_line()
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            try
            {
                using var f = new MetricsForm(Sample()) { StartPosition = FormStartPosition.Manual, Location = new(-20000, -20000) };
                f.Show();
                Assert.Equal("9 entries", f.CountText);
                f.Search.Text = "VOLT 12v";
                Assert.Equal("1 of 9", f.CountText);
                Assert.Contains("\"rail\" = '12v'", f.QueryText);
                f.Search.Text = "nothing like it";
                Assert.Equal("", f.QueryText);
            }
            catch (Exception e) { failure = e; }
        });
        thread.SetApartmentState(ApartmentState.STA); thread.Start(); thread.Join();
        Assert.Null(failure);
    }
}
