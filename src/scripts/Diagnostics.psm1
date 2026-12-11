# Export-Diagnostics.ps1's parts: what to export (from the dashboard), at which resolution, the queries, and
# streaming InfluxDB's CSV to a file with redaction checked on every line.
Set-StrictMode -Version 2
$ProgressPreference = 'SilentlyContinue'   # module functions do not see the caller's setting (see Wtf.Common.psm1)

# Markers and Windows events: always exported as recorded (they are sparse, and text).
$script:EventMeasurements = @('win_eventlog', 'wtf_annotation', 'wtf_benchmark', 'wtf_benchmark_span', 'wtf_downtime', 'wtf_collection_pause')
# When no dashboard.json is found: what the dashboard reads on a typical install.
$script:DefaultMeasurements = @('hwinfo', 'nvidia_smi', 'gpu_pcie_health', 'win_cpu', 'cpu', 'win_system', 'diskio', 'win_net', 'internal_agent', 'internal_write')
# HWiNFO readings come every second (hundreds of rows a second): longer windows export their mean and max per interval.
# Everything else is collected every 10 s or less often, and is exported as recorded.
$script:DenseMeasurements = @('hwinfo')
$script:MaxWindow = [TimeSpan]::FromHours(24)

function Get-DiagnosticsPlan {
    <#
    The resolution of the HWiNFO readings for a window: up to 15 minutes every sample ('raw'); up to 1 hour the
    mean and max per 10 seconds; up to 6 hours per minute; up to 24 hours per 5 minutes (each about 30 to 60 MB
    of CSV before compression). Longer windows, an end before the start, or an end in the future are refused.
    Returns Start, End (UTC), Resolution, IntervalSeconds (0 for raw).
    #>
    param([Parameter(Mandatory)][datetime]$Start, [Parameter(Mandatory)][datetime]$End, [datetime]$Now = [DateTime]::UtcNow)
    $s = $Start.ToUniversalTime(); $e = $End.ToUniversalTime()
    if ($e -le $s) { throw 'The end of the window must be after its start.' }
    if ($e -gt $Now.ToUniversalTime().AddMinutes(1)) { throw 'The end of the window is in the future.' }
    $span = $e - $s
    if ($span -gt $script:MaxWindow) { throw "The window is $([math]::Round($span.TotalHours, 1)) hours: export at most 24 hours at a time." }
    $iv = if ($span.TotalMinutes -le 15.01) { 0 } elseif ($span.TotalHours -le 1.001) { 10 } elseif ($span.TotalHours -le 6.001) { 60 } else { 300 }
    [pscustomobject]@{ Start = $s; End = $e; IntervalSeconds = $iv; Resolution = $(if ($iv) { "HWiNFO: ${iv}s mean and max" } else { 'raw' }) }
}

function Get-DiagnosticsMeasurement {
    <# The measurements a dashboard file reads (its panels and markers), plus every marker measurement. #>
    param([string]$DashboardPath)
    $found = @()
    if ($DashboardPath -and (Test-Path -LiteralPath $DashboardPath)) {
        $text = [IO.File]::ReadAllText($DashboardPath)
        $found = @([regex]::Matches($text, 'FROM \\"([A-Za-z0-9_]+)\\"') | ForEach-Object { $_.Groups[1].Value })
    }
    if (-not $found.Count) { $found = $script:DefaultMeasurements }
    @(@($found) + $script:EventMeasurements | Where-Object { $_ -match '^[A-Za-z0-9_]+$' } | Select-Object -Unique | Sort-Object)
}

function Get-DiagnosticsQuery {
    <# The InfluxQL for one measurement, this PC and the plan's window: raw (with a row limit) or mean and max per interval. #>
    param([Parameter(Mandatory)][string]$Measurement, [Parameter(Mandatory)][string]$HostName, [Parameter(Mandatory)]$Plan, [int]$RowLimit = 1000000, [switch]$Raw)
    if ($Measurement -notmatch '^[A-Za-z0-9_]+$') { throw "Not a measurement name: $Measurement" }
    $iso = { param([datetime]$d) "'" + $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') + "'" }
    $where = """host"" = $(ConvertTo-InfluxQLString $HostName) AND time >= $(& $iso $Plan.Start) AND time < $(& $iso $Plan.End)"
    if ($Raw -or -not (Test-DiagnosticsAggregated -Measurement $Measurement -Plan $Plan)) {
        return "SELECT * FROM ""$Measurement"" WHERE $where ORDER BY time ASC LIMIT $RowLimit"
    }
    "SELECT mean(*), max(*) FROM ""$Measurement"" WHERE $where GROUP BY time($($Plan.IntervalSeconds)s), * fill(none)"
}

function Test-DiagnosticsAggregated {
    param([Parameter(Mandatory)][string]$Measurement, [Parameter(Mandatory)]$Plan)
    [bool]($Plan.IntervalSeconds -and $Measurement -in $script:DenseMeasurements)
}

function Save-InfluxCsv {
    <#
    Runs one InfluxQL query and saves InfluxDB's CSV answer to -Path, without parsing it (a raw export can be
    hundreds of thousands of rows). 1.x and 2.x: /query with Accept: application/csv (times in milliseconds);
    3.x: /api/v3/query_influxql?format=csv. A query error is thrown.
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$Query, [Parameter(Mandatory)][string]$Path, [int]$TimeoutSec = 600)
    $q = [uri]::EscapeDataString($Query); $db = [uri]::EscapeDataString("$($Connection.Database)")
    $headers = @{}; foreach ($k in $Connection.Headers.Keys) { $headers[$k] = $Connection.Headers[$k] }
    if ($Connection.Major -ge 3) {
        $uri = "$($Connection.Url.TrimEnd('/'))/api/v3/query_influxql?db=$db&q=$q&format=csv"
        if ($headers.ContainsKey('Authorization')) { $headers['Authorization'] = $headers['Authorization'] -replace '^Token ', 'Bearer ' }
    } else {
        $uri = "$($Connection.Url.TrimEnd('/'))/query?db=$db&q=$q&epoch=ms"
        $headers['Accept'] = 'application/csv'
    }
    Invoke-WebRequest -UseBasicParsing -Uri $uri -Headers $headers -OutFile $Path -TimeoutSec $TimeoutSec
    # An error can come back as JSON, or as a CSV with only an "error" column.
    $fs = [IO.File]::OpenRead($Path)
    try { $sr = New-Object IO.StreamReader($fs); $first = $sr.ReadLine(); $second = $sr.ReadLine() } finally { $fs.Dispose() }
    if ($first -and $first.TrimStart().StartsWith('{')) {
        $j = $null
        $err = try { $j = [IO.File]::ReadAllText($Path) | ConvertFrom-Json; @($j.results)[0].error } catch { $null }
        if (-not $err -and $j -and $j.PSObject.Properties['error']) { $err = $j.error }
        if ($err) { throw "$err" }
        Set-Content -LiteralPath $Path -Value '' -NoNewline       # a JSON answer with no rows
    } elseif ($first -match '(^|,)error$' -and $first -notmatch '(^|,)time(,|$)') { throw "$second" }
}

function Copy-DiagnosticsCsv {
    <#
    Copies a CSV line by line to -Destination, redacting each line (Protect-IncidentText) and checking it
    (Find-UnredactedText) when -Redact is given: a leak throws, and the caller keeps nothing. Returns the
    number of records (a quoted value may span lines), the header not counted.
    #>
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination, [string[]]$Words = @(), [switch]$Redact)
    $utf8 = New-Object Text.UTF8Encoding $false
    $r = New-Object IO.StreamReader($Source, $utf8)
    $w = New-Object IO.StreamWriter($Destination, $false, $utf8)
    $w.NewLine = "`n"                                   # as InfluxDB sends it
    $records = 0; $inQuote = $false; $n = 0
    # The rules as .NET regexes, used directly: a cmdlet call per line would take minutes for a raw hwinfo export.
    $rd = if ($Redact) { New-IncidentRedactor -Words $Words } else { $null }
    try {
        while ($null -ne ($line = $r.ReadLine())) {
            $n++
            if ($Redact) {
                foreach ($x in $rd.Replace) { $line = $x.R.Replace($line, $x.With) }
                $leaks = @(foreach ($x in $rd.Leaks) { if ($x.R.IsMatch($line)) { $x.N } })
                if ($leaks.Count) { throw "Redaction check failed in $(Split-Path -Leaf $Destination), line $n ($($leaks -join ', ')); nothing was kept. Please report this as a bug." }
            }
            $w.WriteLine($line)
            if (([regex]::Matches($line, '"').Count % 2) -eq 1) { $inQuote = -not $inQuote }
            if (-not $inQuote) { $records++ }
        }
    } finally { $r.Dispose(); $w.Dispose() }
    [math]::Max(0, $records - 1)
}

function Export-DiagnosticsMeasurement {
    <#
    One measurement to one CSV. An aggregated query that InfluxDB refuses (e.g. mean(*) on a version that
    lacks it) is retried raw, within the row limit. Returns Measurement, Rows, Aggregated, RowLimitReached,
    Error; on an error the file is not kept.
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$Measurement, [Parameter(Mandatory)][string]$HostName, [Parameter(Mandatory)]$Plan,
        [int]$RowLimit = 1000000, [Parameter(Mandatory)][string]$Path, [string[]]$RedactWords = @(), [switch]$Redact)
    $tmp = "$Path.download"
    $agg = Test-DiagnosticsAggregated -Measurement $Measurement -Plan $Plan
    $out = [ordered]@{ Measurement = $Measurement; Rows = 0; Aggregated = $agg; RowLimitReached = $false; Error = $null }
    try {
        try { Save-InfluxCsv -Connection $Connection -Query (Get-DiagnosticsQuery -Measurement $Measurement -HostName $HostName -Plan $Plan -RowLimit $RowLimit) -Path $tmp }
        catch {
            if (-not $agg) { throw }
            Write-Verbose "Aggregated export of $Measurement failed ($_): exporting it raw"
            $out.Aggregated = $false
            Save-InfluxCsv -Connection $Connection -Query (Get-DiagnosticsQuery -Measurement $Measurement -HostName $HostName -Plan $Plan -RowLimit $RowLimit -Raw) -Path $tmp
        }
        $out.Rows = Copy-DiagnosticsCsv -Source $tmp -Destination $Path -Words $RedactWords -Redact:$Redact
        $out.RowLimitReached = (-not $out.Aggregated) -and $out.Rows -ge $RowLimit
        if (-not $out.Rows) { Remove-Item -LiteralPath $Path -Force }       # no data for it in the window
    } catch {
        if ("$_" -like 'Redaction check failed*') { throw }
        $out.Error = "$(Get-HttpErrorText $_)"
        if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
    }
    [pscustomobject]$out
}

function Get-DriveSerialFromSensor {
    <# Drive serial numbers in HWiNFO sensor names ("Drive: <model> (<serial>) [C:]", "S.M.A.R.T.: ..."). #>
    param([string[]]$SensorName = @())
    @($SensorName | Where-Object { $_ -match '^(S\.M\.A\.R\.T\.|Drive): .*\(([^()]{4,40})\)( \[[^\]]*\])?$' } |
        ForEach-Object { if ($_ -match '\(([^()]{4,40})\)( \[[^\]]*\])?$') { $Matches[1] } } | Select-Object -Unique)
}

function Get-DiagnosticsRedactWords {
    <#
    The words to redact: the PC and user names, and drive serial numbers as Windows reports them and as HWiNFO
    names them (in the install's hardware profile, and in the sensor names stored for this PC).
    #>
    param([Parameter(Mandatory)][string]$HostName, $Connection, [datetime]$Start, [datetime]$End)
    $sensors = @()
    try {
        $m = Read-WtfManifest
        if ($m -and $m.paths -and $m.paths.dataDir) {
            $pf = Join-Path $m.paths.dataDir 'hardware-profile.json'
            if (Test-Path -LiteralPath $pf) { $sensors += @((Get-Content -LiteralPath $pf -Raw -Encoding UTF8 | ConvertFrom-Json).Readings | ForEach-Object { "$($_.Sensor)" }) }
        }
    } catch { Write-Verbose "No hardware profile to take drive serials from: $_" }
    if ($Connection) {
        try {
            $r = Invoke-WtfQuery -Connection $Connection -Query "SHOW TAG VALUES FROM ""hwinfo"" WITH KEY = ""sensorName"" WHERE ""host"" = $(ConvertTo-InfluxQLString $HostName)"
            if ($r -and $r.PSObject.Properties['series'] -and $r.series) { $sensors += @(Get-InfluxQLColumn -Result $r -Column 1) }
        } catch { Write-Verbose "Sensor names not readable: $_" }
    }
    $wmi = @(try { Get-CimInstance Win32_DiskDrive -ErrorAction Stop | ForEach-Object { "$($_.SerialNumber)".Trim(' ', '.', '_') } } catch { @() })
    # Names from 3 characters (Protect-IncidentText ignores shorter ones); serials from 4, as anything shorter is no serial.
    $names = @($HostName, $env:COMPUTERNAME, $env:USERNAME | Where-Object { $_ -and $_.Length -ge 3 })
    $serials = @(@($wmi) + @(Get-DriveSerialFromSensor -SensorName $sensors) | Where-Object { $_ -and $_.Length -ge 4 })
    @($names + $serials | Select-Object -Unique)
}

function New-DiagnosticsReadme {
    param([Parameter(Mandatory)]$Plan, $Results = @(), [switch]$Redacted, [string]$ReportFailed, [string]$Version)
    $l = New-Object System.Collections.Generic.List[string]
    $l.Add("wintelefluxana diagnostics export ($Version)")
    $l.Add('')
    $l.Add("Window: $($Plan.Start.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')) to $($Plan.End.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')) local time")
    $l.Add("        $($Plan.Start.ToString('yyyy-MM-ddTHH:mm:ssZ')) to $($Plan.End.ToString('yyyy-MM-ddTHH:mm:ssZ')) UTC")
    $l.Add("Resolution: $(if ($Plan.IntervalSeconds) { "HWiNFO readings: the mean and the max per $($Plan.IntervalSeconds) seconds (columns mean_<field>, max_<field>, tags in the tags column); everything else as recorded" } else { 'every sample as collected' })")
    $l.Add("Redacted: $(if ($Redacted) { 'yes: the PC and user names, drive serial numbers, user-profile paths, e-mail and IP addresses and GPU UUIDs are replaced' } else { 'no' })")
    $l.Add('')
    $l.Add('Files')
    $l.Add('  report.md, report.json  The incident report for the window: findings (evidence and what it is consistent with),')
    $l.Add('                          Windows events, configuration changes, data coverage.')
    $l.Add('  events.csv              The Windows events in the window (GPU driver faults, WHEA errors, crashes, restarts).')
    $l.Add('  metrics\<name>.csv      Each measurement this PC''s dashboard uses, as InfluxDB returned it: one row per')
    $l.Add('                          sample (or per interval), tags (sensorName, readingName, instance...) and fields.')
    $l.Add('                          time: milliseconds since 1970-01-01 UTC (InfluxDB 1.x and 2.x) or an RFC 3339 time (3.x).')
    $l.Add('                          hwinfo: one row per HWiNFO reading; the value is in the column of its kind')
    $l.Add('                          (temp, power, volt, current, clock, usage, fan, other).')
    $l.Add('  manifest.json           The window, row counts, limits reached, and the SHA-256 of every file.')
    if ($ReportFailed) { $l.Add(''); $l.Add("The incident report could not be made: $ReportFailed") }
    $limited = @($Results | Where-Object RowLimitReached | ForEach-Object Measurement)
    $failed = @($Results | Where-Object Error | ForEach-Object { "$($_.Measurement) ($($_.Error))" })
    $empty = @($Results | Where-Object { -not $_.Error -and -not $_.Rows } | ForEach-Object Measurement)
    if ($limited.Count) { $l.Add(''); $l.Add("Row limit reached (the first rows are kept): $($limited -join ', '). Export a shorter window for all of it.") }
    if ($failed.Count) { $l.Add(''); $l.Add("Not exported (the query failed): $($failed -join '; ')") }
    if ($empty.Count) { $l.Add(''); $l.Add("No data in the window: $($empty -join ', ')") }
    ($l -join "`r`n") + "`r`n"
}

Export-ModuleMember -Function Get-DiagnosticsPlan, Get-DiagnosticsMeasurement, Get-DiagnosticsQuery, Test-DiagnosticsAggregated, Save-InfluxCsv,
    Copy-DiagnosticsCsv, Export-DiagnosticsMeasurement, Get-DriveSerialFromSensor, Get-DiagnosticsRedactWords, New-DiagnosticsReadme
