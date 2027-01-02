# Synthetic telemetry for tests: line protocol shaped exactly like Telegraf's, generated from a
# hardware profile (every reading gets a plausible value). Clearly fake values, no real host names.
Set-StrictMode -Version 2
Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\scripts\Influx.psm1')

# Loading a fixture means tens of thousands of points, and ConvertTo-LineProtocol takes about a millisecond for each on a
# CI runner. So it writes each series once, with $mark where a value changes; the points are that line with the value and
# the time filled in.
$mark = [long]987654321
function Get-LineStamp([datetime]$Time) {
    <# The end of a line: a space and the time in ns, as ConvertTo-LineProtocol writes it. #>
    " $(($Time.ToUniversalTime().Ticks - 621355968000000000) * 100)"
}

function Get-FixtureKind([string]$Field, [string]$Reading) {
    <# Which of Get-FixtureValue's curves a reading follows. #>
    switch ($Field) {
        'volt' { if ($Reading -match '12V') { return '12v' } else { return 'volt' } }
        { $_ -in 'temp', 'power', 'clock', 'usage', 'fan', 'current' } { return $Field.ToLowerInvariant() }
        default {
            if ($Reading -match 'Framerate') { return 'fps' }
            if ($Reading -match 'Frame Time|Busy|Wait') { return 'frametime' }
            if ($Reading -match 'Load$|Usage') { return 'load' }
            if ($Reading -match 'Recovery Count') { return 'count' }
            if ($Reading -match 'Link Speed') { return 'link' }
            return 'zero'
        }
    }
}
function Get-FixtureValue([string]$Kind, [int]$Step) {
    $wave = [math]::Sin($Step / 6.0)
    switch ($Kind) {
        'temp'      { return [math]::Round(55 + 10 * $wave, 1) }
        'power'     { return [math]::Round(250 + 80 * $wave, 1) }
        'clock'     { return [math]::Round(2400 + 200 * $wave) }
        'usage'     { return [math]::Round(60 + 30 * $wave, 1) }
        '12v'       { return [math]::Round(12.05 + 0.05 * $wave, 3) }
        'volt'      { return [math]::Round(1.0 + 0.05 * $wave, 3) }
        'fan'       { return [math]::Round(1200 + 200 * $wave) }
        'current'   { return [math]::Round(6 + 2 * $wave, 2) }
        'fps'       { return [math]::Round(120 + 20 * $wave, 1) }
        'frametime' { return [math]::Round(8 + 1 * $wave, 2) }
        'load'      { return [math]::Round(40 + 10 * $wave, 1) }
        'count'     { return [double]$Step }
        'link'      { return 32.0 }
        'zero'      { return 0.0 }
        default     { throw "no such kind of fixture value: $Kind" }
    }
}

function New-FixtureTelemetry {
    <#
    .SYNOPSIS
    Line protocol for -Minutes of data ending now, one point per -StepSeconds, for a host:
    every reading of the profile (hwinfo), plus nvidia_smi, win_system, cpu, internal_* and
    a few win_eventlog events (one GPU driver fault, one WHEA warning).
    #>
    param([Parameter(Mandatory)]$HardwareProfile, [string]$HostName = 'TEST-PC', [int]$Minutes = 10, [int]$StepSeconds = 10, [datetime]$End = (Get-Date))
    $lines = New-Object Collections.Generic.List[string]
    $steps = [int]($Minutes * 60 / $StepSeconds)
    $readings = @($HardwareProfile.Readings | Where-Object { $_.Field -and $_.Field -ne 'none' })
    # Each reading's line up to its value, and the curve the value follows.
    $heads = [string[]]@(foreach ($r in $readings) {
            (ConvertTo-LineProtocol -Measurement 'hwinfo' -Tags ([ordered]@{ host = $HostName; sensorName = $r.Sensor; readingName = $r.Reading; unit = "$($r.Unit)" }) `
                -Fields @{ $r.Field = [double]$mark }) -replace "$mark`$", '' })
    $kinds = [string[]]@(foreach ($r in $readings) { Get-FixtureKind $r.Field $r.Reading })
    $allKinds = @($kinds | Select-Object -Unique)
    # Telegraf's own inputs: a line each, and what a step adds to the changing value (nothing: a constant line).
    $own = @(
        , @((ConvertTo-LineProtocol -Measurement 'nvidia_smi' -Tags ([ordered]@{ host = $HostName; index = '0'; name = 'Test GPU' }) -Fields ([ordered]@{
                        temperature_gpu = 60.0; power_draw = 300.0; power_limit = 575.0; temperature_slow_threshold = 90.0; memory_total = 32607.0
                        pcie_link_gen_current = 5.0; pcie_link_width_current = 16.0 })), 0, 0)
        , @((ConvertTo-LineProtocol -Measurement 'win_system' -Tags @{ host = $HostName } -Fields @{ System_Up_Time = [double]$mark }), 3600, $StepSeconds)
        , @((ConvertTo-LineProtocol -Measurement 'win_cpu' -Tags @{ host = $HostName; instance = '_Total' } -Fields @{ Percent_Processor_Time = 25.0 }), 0, 0)
        , @((ConvertTo-LineProtocol -Measurement 'cpu' -Tags @{ host = $HostName; cpu = 'cpu-total' } -Fields @{ usage_user = 20.0; usage_system = 5.0 }), 0, 0)
        , @((ConvertTo-LineProtocol -Measurement 'internal_agent' -Tags @{ host = $HostName } -Fields @{ metrics_gathered = $mark; metrics_written = $mark; metrics_dropped = [long]0; gather_errors = [long]0 }), 0, 1000)
        # Per-input health: the HWiNFO plugin keeps delivering, no input reports errors.
        , @((ConvertTo-LineProtocol -Measurement 'internal_gather' -Tags ([ordered]@{ host = $HostName; input = 'execd'; alias = 'hwinfo' }) -Fields @{ metrics_gathered = $mark; errors = [long]0 }), 0, 400)
        , @((ConvertTo-LineProtocol -Measurement 'internal_gather' -Tags ([ordered]@{ host = $HostName; input = 'win_perf_counters' }) -Fields @{ metrics_gathered = $mark; errors = [long]0 }), 0, 50)
        , @((ConvertTo-LineProtocol -Measurement 'internal_write' -Tags @{ host = $HostName; output = 'influxdb' } -Fields @{ buffer_size = [long]100; buffer_limit = [long]140000; metrics_dropped = [long]0; write_errors = [long]0 }), 0, 0)
    )
    for ($i = 0; $i -lt $steps; $i++) {
        $stamp = Get-LineStamp $End.AddSeconds(-($steps - $i) * $StepSeconds)
        $text = @{}
        foreach ($k in $allKinds) { $text[$k] = ([double](Get-FixtureValue $k $i)).ToString('R', [Globalization.CultureInfo]::InvariantCulture) + $stamp }
        for ($n = 0; $n -lt $heads.Count; $n++) { $lines.Add($heads[$n] + $text[$kinds[$n]]) }
        foreach ($o in $own) { $lines.Add($o[0].Replace("$mark", "$($o[1] + $i * $o[2])") + $stamp) }
    }
    $mid = $End.AddSeconds(-$Minutes * 30)
    $lines.Add((ConvertTo-LineProtocol -Measurement 'win_eventlog' -Tags ([ordered]@{ host = $HostName; Source = 'nvlddmkm'; EventID = '153'; Level = '2'; LevelText = 'Error'; Channel = 'System' }) `
        -Fields ([ordered]@{ Message = 'The description for Event ID 153 from source nvlddmkm (synthetic test event)'; Data_1 = '\Device\Video3' }) -Timestamp $mid))
    $lines.Add((ConvertTo-LineProtocol -Measurement 'win_eventlog' -Tags ([ordered]@{ host = $HostName; Source = 'Microsoft-Windows-WHEA-Logger'; EventID = '19'; Level = '3'; LevelText = 'Warning'; Channel = 'System' }) `
        -Fields ([ordered]@{ Message = 'A corrected hardware error has occurred (synthetic test event). Reported by component: Processor Core' }) -Timestamp $mid.AddSeconds(5)))
    # An ordinary application error whose message holds personal-looking data (synthetic: a fake
    # user, the host name, a documentation-range IP), to test that -Redact removes it everywhere.
    $lines.Add((ConvertTo-LineProtocol -Measurement 'win_eventlog' -Tags ([ordered]@{ host = $HostName; Source = 'SampleUpdater'; EventID = '1000'; Level = '2'; LevelText = 'Error'; Channel = 'Application' }) `
        -Fields ([ordered]@{ Message = "Update check from $HostName failed: C:\Users\fixtureuser\AppData\Local\SampleUpdater\log.txt, server 192.0.2.10 (synthetic test event)" }) -Timestamp $mid.AddSeconds(10)))
    $lines.ToArray()
}

# ------------------------------------------------------------------ the 2.0 measurement (wtf_sensor)
function New-SensorReading {
    <# One reading as the 2.0 collector's scan lists it (docs/data-model.md). #>
    param([string]$Component, [string]$Sensor, [string]$Reading, [string]$Unit, [Collections.IDictionary]$Tags = @{}, [string]$SensorName = 'Test device', [string]$ReadingName,
        [string]$Source = 'lhm', [bool]$HasValue = $true)
    $t = [ordered]@{}
    foreach ($k in @($Tags.Keys | Sort-Object)) { $t[$k] = "$($Tags[$k])" }
    $key = (@($Component, $Sensor, $Reading, $Unit) + @($t.Keys | ForEach-Object { "$_=$($t[$_])" })) -join '|'
    [pscustomobject][ordered]@{ metricKey = $key; component = $Component; sensor = $Sensor; reading = $Reading; unit = $Unit; source = $Source
        tags = [pscustomobject]$t; sourceSensorName = $SensorName; sourceReadingName = $(if ($ReadingName) { $ReadingName } else { $Reading }); hasValue = $HasValue }
}
function New-SensorFixtureProfile {
    <# Writes the 2.0 hardware profile of a PC with these readings to -Path, made by the module that makes real ones. #>
    param([Parameter(Mandatory)][string]$Path, [object[]]$Readings = @(), [bool]$NvidiaSmi = $false, [string]$ComputerName = 'IT-TEST-PC', [int]$LogicalProcessors = 16)
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\scripts\SensorProfile.psm1')
    $scan = "$Path.scan"
    $doc = [ordered]@{ schemaVersion = 1; kind = 'scan'; generatedUtc = '2026-12-27T12:00:00.0000000+00:00'; readings = [object[]]$Readings }
    [IO.File]::WriteAllText($scan, (ConvertTo-Json -InputObject $doc -Depth 8), (New-Object Text.UTF8Encoding $false))
    try {
        $facts = Get-SensorProfileHostFact -ComputerName $ComputerName -SystemDrive 'C:' -LogicalProcessors $LogicalProcessors -NvidiaSmiAvailable $NvidiaSmi
        Write-SensorProfile -Profile (New-SensorProfile -ScanPath $scan -HostFacts $facts) -Path $Path
    } finally { Remove-Item -LiteralPath $scan }
}
function Get-HwinfoSensorReading {
    <#
    The readings a 2.0 collector with HWiNFO as its source has on the reference PC (examples/transition-map.json holds their
    2.0 identities), with a WireView, a game and a second reading under one name, as HWiNFO can list them.
    #>
    param()
    $repo = Split-Path -Parent $PSScriptRoot
    $map = [IO.File]::ReadAllText((Join-Path $repo 'examples\transition-map.json')) | ConvertFrom-Json
    $seen = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($e in $map.entries) {
        $tags = @{}; foreach ($p in $e.tags.PSObject.Properties) { $tags[$p.Name] = $p.Value }
        $r = New-SensorReading $e.component $e.sensor $e.reading $e.unit $tags $e.sensorName $e.readingName 'hwinfo'
        if ($seen.Add($r.metricKey)) { $r }
        if ($tags.ContainsKey('process')) {      # a game next to dwm.exe
            $tags.process = 'synthetic-game.exe'
            $r = New-SensorReading $e.component 'other[presentmon_synthetic_game_exe]' $e.reading $e.unit $tags 'PresentMon [synthetic-game.exe]' $e.readingName 'hwinfo'
            if ($seen.Add($r.metricKey)) { $r }
        }
    }
    $words = @{ temp = 'temperature'; volt = 'voltage'; usage = 'usage'; current = 'current'; power = 'power' }
    $units = @{ temp = 'celsius'; volt = 'volt'; usage = 'percent'; current = 'ampere'; power = 'watt'; other = 'count' }
    $n = 0
    $wireView = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'fixtures\wireview-pro-ii-readings.json')) | ConvertFrom-Json   # not piped on: 5.1 passes an array as one object
    foreach ($w in $wireView) {
        $name = ($w.Reading.ToLowerInvariant() -replace '[^a-z0-9]+', '_').Trim('_')
        if ($words.ContainsKey($w.Field) -and -not $name.EndsWith($words[$w.Field])) { $name += '_' + $words[$w.Field] }
        $r = New-SensorReading 'other' 'other[thermal_grizzly_wireview_pro_ii]' $name $units[$w.Field] @{} $w.Sensor $w.Reading 'hwinfo'
        $n++
        if (-not $seen.Add($r.metricKey)) { $r = New-SensorReading 'other' 'other[thermal_grizzly_wireview_pro_ii]' $name $units[$w.Field] @{ hwinfoReading = ('{0:x8}' -f (0x8000 + $n)) } $w.Sensor $w.Reading 'hwinfo' }
        $r
    }
}
function Get-HostileSensorReading {
    <# Devices whose names hold what InfluxQL, regular expressions and Grafana's variables give a meaning. #>
    param([string]$Source = 'lhm')
    $odd = 'it''s "a\b" /c.*(d|e)+ $host ${gpu} [[ds]] $timeFilter ^x$'
    New-SensorReading 'addon' "addon[$odd]" "temperature $odd" 'celsius' @{} "Device $odd" "Probe $odd" $Source
    New-SensorReading 'addon' "addon[$odd]" 'plain_temperature' 'celsius' @{ probe = $odd } "Device $odd" 'Plain' $Source
    New-SensorReading 'addon' "addon[$odd]" 'plain_temperature' 'celsius' @{ probe = 'other' } "Device $odd" 'Plain 2' $Source
    New-SensorReading 'board' 'board' 'board_temperature' 'celsius' @{ probe = "probe $odd" } 'Test board' "Probe $odd" $Source
    New-SensorReading 'board' 'board' 'board_voltage' 'volt' @{ rail = "rail $odd" } 'Test board' "Rail $odd" $Source
    New-SensorReading 'board' 'board' 'board_voltage' 'volt' @{ rail = 'vcore' } 'Test board' 'Vcore' $Source
    New-SensorReading 'drive' "drive[$odd]" 'drive_temperature' 'celsius' @{ driveId = $odd } "Drive $odd" 'Temperature' $Source
    New-SensorReading 'network' "nic[$odd]" 'nic_rate' 'bytes_per_second' @{ nicName = $odd; op = 'download' } "Adapter $odd" 'Download' $Source
}

function Read-SensorSelection {
    <#
    Each part of an InfluxQL query that reads wtf_sensor, as an object that says which series its WHERE clause selects:
    Matches(tags), a dictionary of a reading's tags (component, sensor, reading and unit too; "$gpu" is what the GPU
    dropdown is set to), and Matching(list of them), the places in the list of all it selects; with a second argument, that
    is what the GPU dropdown is set to for all of them.
    Where is the clause, Rest the query without it. It throws for a clause it does not understand.
    #>
    param([Parameter(Mandatory)][string]$Query)
    if (-not ('Wtf.Tests.Selection' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Text;
using System.Text.RegularExpressions;
namespace Wtf.Tests
{
    // One part of an InfluxQL query that reads wtf_sensor: its WHERE clause (AND, OR, parentheses, = != =~ !~ on tags),
    // applied to a reading's tags. A tag a series does not have is '' there. Rest: the query without the clause.
    public class Selection
    {
        public string Rest;
        public string Where;
        Func<Dictionary<string, string>, bool> test;
        string s; int p;
        static readonly Dictionary<string, Regex> cache = new Dictionary<string, Regex>();
        static readonly Dictionary<string, List<Selection>> known = new Dictionary<string, List<Selection>>();

        // Read once per query text: the tests ask for the same queries again and again.
        public static List<Selection> Read(string query)
        {
            List<Selection> found;
            lock (known) { if (!known.TryGetValue(query, out found)) known[query] = found = Parse(query); }
            return found;
        }
        static List<Selection> Parse(string query)
        {
            var found = new List<Selection>();
            const string from = "FROM \"wtf_sensor\" WHERE ";
            int at = 0;
            while ((at = query.IndexOf(from, at, StringComparison.Ordinal)) >= 0)
            {
                var x = new Selection { s = query, p = at + from.Length };
                int start = x.p;
                x.test = x.Any();
                x.Where = query.Substring(start, x.p - start);
                x.Rest = query.Substring(0, start) + "..." + query.Substring(x.p);
                string next = query.Substring(x.p);
                if (next.Length > 0 && next[0] != ')' && !next.StartsWith(" GROUP BY ", StringComparison.Ordinal)) throw new FormatException("Not understood: " + next);
                found.Add(x);
                at = x.p;
            }
            return found;
        }
        public bool Matches(Dictionary<string, string> tags) { return test(tags); }
        // The places of the matching ones in a list of tags.
        public int[] Matching(Dictionary<string, string>[] all)
        {
            var hit = new List<int>();
            for (int i = 0; i < all.Length; i++) if (test(all[i])) hit.Add(i);
            return hit.ToArray();
        }
        // The same, with the GPU dropdown set to this one for all of them.
        public int[] Matching(Dictionary<string, string>[] all, string gpu)
        {
            foreach (var tags in all) tags["$gpu"] = gpu;
            return Matching(all);
        }

        bool Take(string text)
        {
            if (string.CompareOrdinal(s, p, text, 0, text.Length) != 0) return false;
            p += text.Length; return true;
        }
        Func<Dictionary<string, string>, bool> Any()
        {
            var a = All();
            while (Take(" OR ")) { var x = a; var y = All(); a = t => x(t) || y(t); }
            return a;
        }
        Func<Dictionary<string, string>, bool> All()
        {
            var a = One();
            while (Take(" AND ")) { var x = a; var y = One(); a = t => x(t) && y(t); }
            return a;
        }
        Func<Dictionary<string, string>, bool> One()
        {
            if (Take("$timeFilter")) return t => true;
            if (Take("(")) { var a = Any(); if (!Take(")")) throw new FormatException("No ) at " + s.Substring(p)); return a; }
            if (!Take("\"")) throw new FormatException("No condition at " + s.Substring(p));
            int end = s.IndexOf('"', p);
            string key = s.Substring(p, end - p); p = end + 1;
            string op = null;
            foreach (string o in new[] { " =~ ", " !~ ", " != ", " = " }) if (op == null && Take(o)) op = o.Trim();
            if (op == null) throw new FormatException("No operator at " + s.Substring(p));
            char quote = s[p++];
            if (quote != (op.EndsWith("~", StringComparison.Ordinal) ? '/' : '\'')) throw new FormatException("Not the right value for " + op + " at " + s.Substring(p));
            var v = new StringBuilder();
            while (s[p] != quote)
            {
                if (s[p] == '\\' && (quote == '\'' || s[p + 1] == '/')) p++;
                else if (s[p] == '\\') v.Append(s[p++]);
                v.Append(s[p++]);
            }
            p++;
            string value = v.ToString();
            if (key == "host") return t => true;
            if (quote == '\'')
            {
                bool same = op == "=";
                return t => (Tag(t, key) == value.Replace("${gpu}", Tag(t, "$gpu"))) == same;
            }
            Regex r;
            lock (cache) { if (!cache.TryGetValue(value, out r)) cache[value] = r = new Regex(value, RegexOptions.CultureInvariant); }
            bool yes = op == "=~";
            return t => r.IsMatch(Tag(t, key)) == yes;
        }
        static string Tag(Dictionary<string, string> t, string key) { string v; return t.TryGetValue(key, out v) ? v : ""; }
    }
}
'@
    }
    [Wtf.Tests.Selection]::Read($Query)
}
function Read-SensorQuery {
    <#
    What each part of an InfluxQL query that reads wtf_sensor selects: its filters (tag, operator, value) and its GROUP BY
    tags. Test-SensorQueryMatch applies the filters to a reading, so a test can say which readings a query covers.
    #>
    param([Parameter(Mandatory)][string]$Query)
    # Read once per query text: the tests ask for the same queries again and again.
    if (-not $script:Queries.ContainsKey($Query)) { $script:Queries[$Query] = @(ConvertFrom-SensorQuery $Query) }
    $script:Queries[$Query]
}
$script:Queries = New-Object 'Collections.Generic.Dictionary[string,object[]]' ([StringComparer]::Ordinal)
function ConvertFrom-SensorQuery([string]$Query) {
    $value = '''(?:[^''\\]|\\.)*''|/(?:[^/\\]|\\.)*/'
    foreach ($m in [regex]::Matches($Query, "SELECT (?<select>(?:(?!SELECT ).)*?) FROM ""wtf_sensor"" WHERE (?<where>(?:$value|[^'/)]|\)(?= AND| GROUP BY|$))*?)(?: GROUP BY (?<by>[^()]*(?:\([^()]*\)[^()]*)*)(?=\)|$)|(?=\)(?! AND| GROUP BY|$)|$))")) {
        $filters = @(foreach ($f in [regex]::Matches($m.Groups['where'].Value, "(?:^| )""(?<key>\w+)"" (?<op>=~|!~|=|!=) (?<value>$value)")) {
            $text = $f.Groups['value'].Value.Substring(1, $f.Groups['value'].Length - 2)
            if ($f.Groups['op'].Value -notin '=~', '!~') { $text = $text -replace '\\(.)', '$1' }
            [pscustomobject]@{ Key = $f.Groups['key'].Value; Op = $f.Groups['op'].Value; Value = $text }
        })
        [pscustomobject]@{ Select = $m.Groups['select'].Value; Where = $m.Groups['where'].Value; Filters = $filters
            GroupBy = @([regex]::Matches($m.Groups['by'].Value, '"(\w+)"') | ForEach-Object { $_.Groups[1].Value }) }
    }
}
function Get-SensorTag($Reading, [string]$Key) {
    if ($Key -cin 'component', 'sensor', 'reading', 'unit', 'source') { return "$($Reading.$Key)" }
    $p = @($Reading.tags.PSObject.Properties | Where-Object { $_.Name -ceq $Key })
    if ($p.Count) { "$($p[0].Value)" } else { '' }
}
function Get-SensorTagTable($Reading) {
    <# The tags InfluxDB has for a reading, component, sensor, reading and unit too: what Read-SensorSelection's objects match. #>
    $tags = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    foreach ($k in 'component', 'sensor', 'reading', 'unit', 'source') { $tags[$k] = "$($Reading.$k)" }
    foreach ($p in $Reading.tags.PSObject.Properties) { $tags[$p.Name] = "$($p.Value)" }
    , $tags
}
function Test-SensorQueryMatch($Part, $Reading, [string]$Gpu = '0') {
    # A dashboard with hidden sensors has conditions with OR (Get-HiddenFilter): the list of filters is not enough.
    if ($Part.Where.Contains(' OR ')) {
        $tags = Get-SensorTagTable $Reading
        $tags['$gpu'] = $Gpu
        return @(Read-SensorSelection "FROM ""wtf_sensor"" WHERE $($Part.Where)")[0].Matches($tags)
    }
    foreach ($f in $Part.Filters) {
        if ($f.Key -ceq 'host') { continue }
        $have = Get-SensorTag $Reading $f.Key
        $ok = switch ($f.Op) {
            '=' { $have -ceq $f.Value.Replace('${gpu}', $Gpu) }
            '!=' { $have -cne $f.Value.Replace('${gpu}', $Gpu) }
            '=~' { [regex]::IsMatch($have, $f.Value) }
            '!~' { -not [regex]::IsMatch($have, $f.Value) }
        }
        if (-not $ok) { return $false }
    }
    $true
}
function New-SensorFixtureTelemetry {
    <#
    .SYNOPSIS
    Line protocol of a PC with the 2.0 collector, and no hwinfo measurement: every reading with a value (wtf_sensor, one
    constant per reading: -Base plus its position), wtf_collector_health, and what Telegraf itself collects.
    #>
    param([Parameter(Mandatory)][object[]]$Readings, [string]$HostName = 'IT-TEST-PC', [double]$Base = 1000, [int]$Minutes = 10, [int]$StepSeconds = 10, [datetime]$End = (Get-Date))
    $lines = New-Object Collections.Generic.List[string]
    $steps = [int]($Minutes * 60 / $StepSeconds)
    # The lines every step repeats, without their time.
    $same = [string[]]@(
        for ($n = 0; $n -lt $Readings.Count; $n++) {
            $r = $Readings[$n]
            if (-not $r.hasValue) { continue }
            $tags = [ordered]@{ host = $HostName; component = $r.component; sensor = $r.sensor; reading = $r.reading; unit = $r.unit; source = $r.source }
            foreach ($p in $r.tags.PSObject.Properties) { $tags[$p.Name] = "$($p.Value)" }
            ConvertTo-LineProtocol -Measurement 'wtf_sensor' -Tags $tags -Fields @{ value = [double]($Base + $n) }
        }
        ConvertTo-LineProtocol -Measurement 'wtf_collector_health' -Tags @{ host = $HostName; source = $Readings[0].source } -Fields @{
            readings = [long]$Readings.Count; written = [long]$Readings.Count; errors = [long]0; poll_ms = [long]300; state = 'ok' }
        foreach ($nic in 'Test Ethernet') {
            ConvertTo-LineProtocol -Measurement 'win_net' -Tags @{ host = $HostName; instance = $nic } -Fields @{ Bytes_Received_persec = 1000000.0; Bytes_Sent_persec = 100000.0
                Packets_Received_Errors = 0.0; Packets_Outbound_Errors = 0.0; Packets_Received_Discarded = 0.0; Packets_Outbound_Discarded = 0.0; Current_Bandwidth = 1000000000.0 }
        })
    for ($i = 0; $i -lt $steps; $i++) {
        $ts = $End.AddSeconds(-($steps - 1 - $i) * $StepSeconds); $stamp = Get-LineStamp $ts
        foreach ($line in $same) { $lines.Add($line + $stamp) }
        $lines.Add((ConvertTo-LineProtocol -Measurement 'diskio' -Tags @{ host = $HostName; name = 'C:' } -Fields @{ read_bytes = [long](1000000 * $i); write_bytes = [long](500000 * $i) } -Timestamp $ts))
    }
    # A setting changed and a benchmark, for the tables of changes and sessions.
    $lines.Add((ConvertTo-LineProtocol -Measurement 'wtf_annotation' -Tags ([ordered]@{ host = $HostName; category = 'gpu-driver'; kind = 'detected' }) -Fields ([ordered]@{ title = 'GPU 0 driver changed'; text = 'synthetic' }) -Timestamp $End.AddMinutes(-$Minutes / 2)))
    $lines.Add((ConvertTo-LineProtocol -Measurement 'wtf_benchmark' -Tags ([ordered]@{ host = $HostName; benchmark = 'IT bench'; session = 'it-20'; status = 'completed' }) -Fields ([ordered]@{ text = 'Benchmark completed: IT bench'; gpu_temp_max_c = 70.0 }) -Timestamp $End.AddMinutes(-1)))
    $lines.ToArray()
    # Telegraf's own inputs, as for a 1.x PC: a profile without readings gives those lines only.
    New-FixtureTelemetry -HardwareProfile ([pscustomobject]@{ Readings = @() }) -HostName $HostName -Minutes $Minutes -StepSeconds $StepSeconds -End $End
}

function Get-FreeTcpPort {
    $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0); $l.Start(); $p = $l.LocalEndpoint.Port; $l.Stop(); $p
}

Export-ModuleMember -Function New-FixtureTelemetry, Get-LineStamp, Get-FreeTcpPort, New-SensorReading, New-SensorFixtureProfile, Get-HwinfoSensorReading, Get-HostileSensorReading,
    Read-SensorSelection, Read-SensorQuery, Get-SensorTag, Get-SensorTagTable, Test-SensorQueryMatch, New-SensorFixtureTelemetry
