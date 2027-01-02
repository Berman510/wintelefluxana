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
        Assert.Equal(["cpu", "nvidia_smi", "win_cpu", "wtf_collector_health"], all.Where(m => m.Field.Length == 0).Select(m => m.Measurement));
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
        Assert.Equal("""SELECT mean("fan") FROM "hwinfo" WHERE "host" = 'PC' AND "sensorName" = 'Bob\'s \\ hub' AND "readingName" = 'Fan 1' AND $timeFilter GROUP BY time($__interval) fill(null)""", Assert.Single(m).Query("PC"));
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
    public void Arguments(bool understood, params string[] args)
    {
        Assert.Equal(understood, MetricsEntry.TryParse(args, out var file));
        Assert.True(file is null || Path.IsPathFullyQualified(file));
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
                Assert.Equal("7 entries", f.CountText);
                f.Search.Text = "VOLT 12v";
                Assert.Equal("1 of 7", f.CountText);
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
