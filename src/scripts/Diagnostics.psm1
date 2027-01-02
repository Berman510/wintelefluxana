# Export-Diagnostics.ps1's parts: the export schema (what is exported, per privacy mode), the window's resolution,
# the protected store the elevated export works in, bounded downloads from InfluxDB, the CSV transform (DiagnosticsCsv.cs)
# and the final check of the archive against this PC's identifiers and credentials.
Set-StrictMode -Version 2
$ProgressPreference = 'SilentlyContinue'   # module functions do not see the caller's setting (see Wtf.Common.psm1)
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'Influx.psm1')
Import-Module (Join-Path $PSScriptRoot 'FrameCapture.psm1')      # Get-ProtectedFolderProblem: the capture folders' trust check
if (-not ('Wtf.DiagCsv' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'DiagnosticsCsv.cs') }

$script:SchemaVersion = 1
# Limits. A row, byte or series limit cuts a measurement short (said in the manifest and README); the others stop the export.
$script:Limits = [ordered]@{
    MaxWindowHours        = 24
    MaxRowsPerMeasurement = 1000000      # rows as recorded (LIMIT, and again while writing)
    MaxSeries             = 3000         # sensor readings (series) of a measurement in an aggregated export (SLIMIT)
    MaxBytesPerQuery      = 600MB        # what InfluxDB sends for one measurement
    MaxBytesTotal         = 2GB          # what InfluxDB sends for the whole export
    QueryTimeoutSeconds   = 600
    DeadlineMinutes       = 45
    MinFreeBytes          = 3GB          # free on the drive of the protected store, before and during the export
    KeepExports           = 10           # finished ZIPs kept in the protected store
}
function Get-DiagnosticsLimit { [pscustomobject]$script:Limits }

# ---------------------------------------------------------------- the export schema
# Every measurement exported, and per measurement what a shareable export keeps: the tags and text fields named here,
# and every numeric field. Anything else (host, user-written names and notes, event messages and data, GPU UUIDs and
# serial numbers...) is never in a shareable export. A full export keeps every tag and field of these measurements.
# Measurements not listed are not exported. Dense = collected every few seconds: longer windows export mean and max.
# Adapter = the tag whose values name network adapters (2.0's sensor): numbered in a shareable export, and the
# adapters' own names (nicName) are not kept.
$script:Schema = [ordered]@{
    hwinfo               = @{ Tags = 'sensorName', 'sensorInst', 'readingName', 'unit', 'sensorType'; Text = @(); Dense = $true }
    wtf_sensor           = @{ Tags = 'component', 'sensor', 'reading', 'unit', 'source', 'coreIndex', 'thread', 'logicalIndex', 'cstate', 'ccd', 'cpuIndex', 'gpuIndex', 'gpuKind', 'chip', 'fan', 'lane', 'engine', 'instance', 'lhmSensor', 'rail', 'probe', 'header', 'name', 'dimmSlot', 'driveId', 'op', 'addonVendor', 'process', 'hwinfoReading'; Text = @(); Dense = $true; Adapter = 'sensor' }
    wtf_collector_health = @{ Tags = @('source'); Text = @('state') }
    nvidia_smi           = @{ Tags = 'name', 'index', 'arch', 'compute_mode', 'pstate'; Text = 'driver_version', 'cuda_version', 'vbios_version', 'display_active' }
    gpu_pcie_health      = @{ Tags = @('gpu'); Text = @('classification') }
    win_cpu              = @{ Tags = 'instance', 'objectname'; Text = @() }
    cpu                  = @{ Tags = @('cpu'); Text = @() }
    win_system           = @{ Tags = @('objectname'); Text = @() }
    diskio               = @{ Tags = @('name'); Text = @() }
    win_net              = @{ Tags = 'instance', 'objectname'; Text = @() }
    internal_agent       = @{ Tags = 'version', 'go_version', 'wtf_collector'; Text = @() }
    internal_write       = @{ Tags = 'output', 'version', 'wtf_collector'; Text = @() }
    win_eventlog         = @{ Tags = 'Source', 'EventID', 'Level', 'LevelText', 'Channel'; Text = @() }
    wtf_annotation       = @{ Tags = 'category', 'kind'; Text = @() }
    wtf_benchmark        = @{ Tags = 'session', 'status'; Text = 'coverage_source', 'gpu_selection', 'sampled_fps_note', 'telemetry_window' }
    wtf_benchmark_span   = @{ Tags = 'session', 'status'; Text = @() }
    wtf_downtime         = @{ Tags = @('kind'); Text = @() }
    wtf_collection_pause = @{ Tags = @('scope'); Text = @() }
}
function Get-DiagnosticsSchema { $script:Schema }
function Get-DiagnosticsSchemaVersion { $script:SchemaVersion }

function Get-DiagnosticsPlan {
    <#
    The resolution of the sensor readings (hwinfo, wtf_sensor) for a window: up to 15 minutes every sample ('raw'); up to 1 hour the
    mean and max per 10 seconds; up to 6 hours per minute; up to 24 hours per 5 minutes. Longer windows, an end
    before the start, or an end in the future are refused. Returns Start, End (UTC), Resolution, IntervalSeconds.
    #>
    param([Parameter(Mandatory)][datetime]$Start, [Parameter(Mandatory)][datetime]$End, [datetime]$Now = [DateTime]::UtcNow)
    $s = $Start.ToUniversalTime(); $e = $End.ToUniversalTime()
    if ($e -le $s) { throw 'The end of the window must be after its start.' }
    if ($e -gt $Now.ToUniversalTime().AddMinutes(1)) { throw 'The end of the window is in the future.' }
    $span = $e - $s
    if ($span.TotalHours -gt $script:Limits.MaxWindowHours) { throw "The window is $([math]::Round($span.TotalHours, 1)) hours: export at most 24 hours at a time." }
    $iv = if ($span.TotalMinutes -le 15.01) { 0 } elseif ($span.TotalHours -le 1.001) { 10 } elseif ($span.TotalHours -le 6.001) { 60 } else { 300 }
    [pscustomobject]@{ Start = $s; End = $e; IntervalSeconds = $iv; Resolution = $(if ($iv) { "Sensor readings: ${iv}s mean and max" } else { 'raw' }) }
}

function Get-DiagnosticsColumn {
    <#
    What one measurement's export holds, from the schema and what InfluxDB has (-Tags, -Fields as name => type):
    Tags, Numeric and Text fields to export, and Anchor (a field selected only so rows come back when nothing
    else may be exported; never written).
    #>
    param([Parameter(Mandatory)][string]$Measurement, [string[]]$Tags = @(), [hashtable]$Fields = @{}, [ValidateSet('Shareable', 'Full')][string]$Mode = 'Shareable')
    $s = $script:Schema[$Measurement]
    if (-not $s) { throw "$Measurement is not in the export schema." }
    $num = @($Fields.Keys | Where-Object { $Fields[$_] -ne 'string' } | Sort-Object)
    if ($Mode -eq 'Full') {
        $tags = @($Tags | Sort-Object); $text = @($Fields.Keys | Where-Object { $Fields[$_] -eq 'string' } | Sort-Object)
    } else {
        $tags = @($s.Tags | Where-Object { $_ -in $Tags }); $text = @($s.Text | Where-Object { $Fields.ContainsKey($_) -and $Fields[$_] -eq 'string' })
    }
    $anchor = $null
    if (-not ($num.Count + $text.Count)) { $anchor = @($Fields.Keys | Sort-Object)[0] }
    [pscustomobject]@{ Tags = $tags; Numeric = $num; Text = $text; Anchor = $anchor }
}

function Test-DiagnosticsAggregated {
    param([Parameter(Mandatory)][string]$Measurement, [Parameter(Mandatory)]$Plan)
    [bool]($Plan.IntervalSeconds -and $script:Schema[$Measurement] -and $script:Schema[$Measurement].ContainsKey('Dense'))
}

function Get-DiagnosticsQuery {
    <#
    The InfluxQL for one measurement, this PC and the plan's window, with the columns of Get-DiagnosticsColumn named
    (never SELECT *). -SeriesLimit 0 leaves out SLIMIT (InfluxDB 3 has none: there the byte and row limits bound
    an aggregated query, and the series are still counted). Returns Query, Columns (as written), Rules (per column, for the CSV transform), TagColumns, Aggregated.
    #>
    param([Parameter(Mandatory)][string]$Measurement, [Parameter(Mandatory)][string]$HostName, [Parameter(Mandatory)]$Plan, [Parameter(Mandatory)]$Columns,
        [int]$RowLimit = $script:Limits.MaxRowsPerMeasurement, [int]$SeriesLimit = $script:Limits.MaxSeries)
    if ($Measurement -notmatch '^[A-Za-z0-9_]+$') { throw "Not a measurement name: $Measurement" }
    $q = { param($n) '"' + ($n -replace '\\', '\\' -replace '"', '\"') + '"' }
    $iso = { param([datetime]$d) "'" + $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') + "'" }
    $where = """host"" = $(ConvertTo-InfluxQLString $HostName) AND time >= $(& $iso $Plan.Start) AND time < $(& $iso $Plan.End)"
    $agg = Test-DiagnosticsAggregated -Measurement $Measurement -Plan $Plan
    $cols = New-Object System.Collections.Generic.List[string]; $rules = New-Object System.Collections.Generic.List[string]
    $cols.Add('time'); $rules.Add('time')
    $adapter = if ($script:Schema[$Measurement] -and $script:Schema[$Measurement].ContainsKey('Adapter')) { $script:Schema[$Measurement].Adapter }
    foreach ($t in $Columns.Tags) { $cols.Add($t); $rules.Add($(if ($t -ceq $adapter) { 'adapter' } else { 'text' })) }
    if ($agg) {
        $sel = @(foreach ($f in $Columns.Numeric) { "mean($(& $q $f)) AS $(& $q "mean_$f")"; "max($(& $q $f)) AS $(& $q "max_$f")" })
        if (-not $sel.Count) { throw "$Measurement has no numeric field to aggregate." }
        foreach ($f in $Columns.Numeric) { $cols.Add("mean_$f"); $rules.Add('num') }
        foreach ($f in $Columns.Numeric) { $cols.Add("max_$f"); $rules.Add('num') }
        $group = @("time($($Plan.IntervalSeconds)s)") + @($Columns.Tags | ForEach-Object { & $q $_ })
        $query = "SELECT $($sel -join ', ') FROM ""$Measurement"" WHERE $where GROUP BY $($group -join ', ') fill(none)$(if ($SeriesLimit -gt 0) { " SLIMIT $SeriesLimit" })"
    } else {
        $fields = @($Columns.Numeric) + @($Columns.Text) + @($Columns.Anchor | Where-Object { $_ })
        foreach ($f in $Columns.Numeric) { $cols.Add($f); $rules.Add('num') }
        foreach ($f in $Columns.Text) { $cols.Add($f); $rules.Add('text') }
        $sel = @($fields | ForEach-Object { & $q $_ }) + @($Columns.Tags | ForEach-Object { & $q $_ })
        $query = "SELECT $($sel -join ', ') FROM ""$Measurement"" WHERE $where ORDER BY time ASC LIMIT $RowLimit"
    }
    [pscustomobject]@{ Query = $query; Columns = $cols.ToArray(); Rules = $rules.ToArray(); TagColumns = @($Columns.Tags); Aggregated = $agg }
}

# ---------------------------------------------------------------- the protected store
function Initialize-DiagnosticsStore {
    <#
    <DataRoot>\diagnostics: admin-only (SYSTEM and Administrators), checked like the benchmark capture folders
    (no link on the way, nothing above or inside it changeable by others). work\ holds an export while it runs and
    is emptied at the start of each export (only one runs at a time: call it with the lock held); exports\ keeps the
    newest finished ZIPs; tray\ the tray's outcome records. Returns the paths; throws when the store is not safe.
    #>
    param([string]$DataRoot = (Join-Path $env:ProgramData 'wintelefluxana'))
    if (-not (Test-WtfElevated)) { throw 'Exporting diagnostics needs administrator rights (it reads the collector''s credentials).' }
    $root = Join-Path ([IO.Path]::GetFullPath($DataRoot).TrimEnd('\')) 'diagnostics'
    $p = [ordered]@{ Root = $root; Work = (Join-Path $root 'work'); Exports = (Join-Path $root 'exports'); Tray = (Join-Path $root 'tray') }
    foreach ($d in $p.Values) {
        $why = New-ProtectedInstallDirectory -Path $d
        if ($why) { throw "The diagnostics folder $d is not protected: $why." }
    }
    # What an interrupted export left (closed window, crash, restart): raw data never outlives the next export.
    # First, so that a link left in it cannot block the check below (deleting never follows links).
    foreach ($e in @(Get-ChildItem -LiteralPath $p.Work -Force)) { Remove-SafePath -Path $e.FullName -Under @($p.Work) }
    $why = Get-ProtectedFolderProblem -Path $root
    if ($why) { throw "The diagnostics folder is not protected: $why." }
    foreach ($e in @(Get-ChildItem -LiteralPath $p.Tray -File -Force | Where-Object { $_.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddDays(-1) })) { Remove-SafePath -Path $e.FullName -Under @($p.Tray) }
    [pscustomobject]$p
}

function New-DiagnosticsWorkFolder {
    <# A new, uniquely named admin-only folder under work\ (created, never reused). #>
    param([Parameter(Mandatory)]$Store)
    $d = Join-Path $Store.Work ([guid]::NewGuid().ToString('N'))
    if (Test-Path -LiteralPath $d) { throw "$d already exists." }
    $why = New-ProtectedInstallDirectory -Path $d
    if ($why) { throw "Cannot prepare ${d}: $why" }
    foreach ($s in 'raw', 'out\metrics', 'report') { $why = New-ProtectedInstallDirectory -Path (Join-Path $d $s); if ($why) { throw "Cannot prepare ${d}: $why" } }
    $d
}

function Enter-DiagnosticsLock {
    <# One export at a time on this PC: returns the held mutex, or throws when another export runs. #>
    $created = $false
    $m = New-Object Threading.Mutex($false, 'Global\wintelefluxana-diagnostics-export', [ref]$created)
    $owned = $false
    try { $owned = $m.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) { $m.Dispose(); throw 'Another diagnostics export is running: wait for it to finish.' }
    $m
}

function Get-FreeByte([Parameter(Mandatory)][string]$Path) {
    (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Path)))).AvailableFreeSpace
}

function Publish-DiagnosticsZip {
    <#
    Moves a checked ZIP from the work folder to exports\ under a name not taken yet (a rename on the same drive: a
    ZIP is either complete there or not there), keeps the newest exports, and returns the published path.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Store, [Parameter(Mandatory)][string]$BaseName)
    $dest = Join-Path $Store.Exports "$BaseName.zip"; $i = 2
    while (Test-Path -LiteralPath $dest) { $dest = Join-Path $Store.Exports "$BaseName-$i.zip"; $i++ }
    [IO.File]::Move($Path, $dest)
    $old = @(Get-ChildItem -LiteralPath $Store.Exports -Filter '*.zip' -File | Sort-Object LastWriteTimeUtc -Descending | Select-Object -Skip $script:Limits.KeepExports)
    foreach ($f in $old) { try { Remove-SafePath -Path $f.FullName -Under @($Store.Exports) } catch { Write-Verbose "Could not delete the old export $($f.Name): $_" } }
    $dest
}

# ---------------------------------------------------------------- reading InfluxDB, bounded
function Save-InfluxCsv {
    <#
    Runs one InfluxQL query and streams InfluxDB's CSV answer to -Path (a new file), stopping at -MaxBytes. 1.x and
    2.x: /query with Accept: application/csv (times in ms); 3.x: /api/v3/query_influxql?format=csv. An error (HTTP
    status, an error in a 200 answer, an answer that is not CSV with a time column, or none) is thrown.
    Returns Bytes and ByteLimitReached.
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$Query, [Parameter(Mandatory)][string]$Path,
        [long]$MaxBytes = $script:Limits.MaxBytesPerQuery, [int]$TimeoutSec = $script:Limits.QueryTimeoutSeconds)
    $q = [uri]::EscapeDataString($Query); $db = [uri]::EscapeDataString("$($Connection.Database)")
    $headers = @{}; foreach ($k in $Connection.Headers.Keys) { $headers[$k] = $Connection.Headers[$k] }
    if ($Connection.Major -ge 3) {
        $uri = "$($Connection.Url.TrimEnd('/'))/api/v3/query_influxql?db=$db&q=$q&format=csv"
        if ($headers.ContainsKey('Authorization')) { $headers['Authorization'] = $headers['Authorization'] -replace '^Token ', 'Bearer ' }
    } else {
        $uri = "$($Connection.Url.TrimEnd('/'))/query?db=$db&q=$q&epoch=ms"
    }
    $req = [Net.HttpWebRequest]::Create($uri)
    $req.Method = 'GET'; $req.Accept = $(if ($Connection.Major -ge 3) { 'text/csv' } else { 'application/csv' }); $req.Timeout = $TimeoutSec * 1000; $req.ReadWriteTimeout = 120000
    $req.AllowAutoRedirect = $false      # refused below, as Invoke-InfluxRequest does
    $req.AutomaticDecompression = [Net.DecompressionMethods]'GZip, Deflate'
    foreach ($k in $headers.Keys) { $req.Headers[$k] = $headers[$k] }
    $resp = $null
    try { $resp = $req.GetResponse() }
    catch {
        $e = $_.Exception; while ($e -and $e -isnot [Net.WebException]) { $e = $e.InnerException }
        if (-not $e -or -not $e.Response) { throw "InfluxDB did not answer ($(if ($e) { $e.Status } else { 'no connection' }))." }
        $code = [int]$e.Response.StatusCode
        if ($code -ge 300 -and $code -lt 400) { $location = $e.Response.Headers['Location']; $e.Response.Close(); throw (New-InfluxRedirectError -Uri $uri -Location $location) }
        $body = try { (New-Object IO.StreamReader($e.Response.GetResponseStream())).ReadToEnd() } catch { '' } finally { $e.Response.Close() }
        $msg = try { $j = $body | ConvertFrom-Json; if ($j.PSObject.Properties['error']) { "$($j.error)" } else { '' } } catch { '' }
        if (-not $msg -and $body) { $msg = ($body -replace '\s+', ' ').Trim(); if ($msg.Length -gt 300) { $msg = $msg.Substring(0, 300) } }
        throw "InfluxDB answered HTTP $code$(if ($msg) { ": $msg" })."
    }
    if ([int]$resp.StatusCode -ge 300) { $location = $resp.Headers['Location']; $resp.Close(); throw (New-InfluxRedirectError -Uri $uri -Location $location) }
    $total = 0L; $cut = $false
    try {
        $in = $resp.GetResponseStream()
        $out = New-Object IO.FileStream($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
        try {
            $buf = New-Object byte[] 65536
            while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
                if ($total + $n -gt $MaxBytes) { $out.Write($buf, 0, [int]($MaxBytes - $total)); $total = $MaxBytes; $cut = $true; break }
                $out.Write($buf, 0, $n); $total += $n
            }
        } finally { $out.Dispose() }
    } finally { $resp.Close() }
    # An error can come back with HTTP 200: as JSON, or as a CSV with only an "error" column.
    $fs = [IO.File]::OpenRead($Path)
    try { $sr = New-Object IO.StreamReader($fs); $first = $sr.ReadLine(); $second = $sr.ReadLine() } finally { $fs.Dispose() }
    if ($first -and $first.TrimStart().StartsWith('{')) {
        $err = $null
        try {
            $j = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
            if ($j.PSObject.Properties['error']) { $err = "$($j.error)" }
            elseif ($j.PSObject.Properties['results']) {
                $r0 = @($j.results)[0]
                if ($r0 -and $r0.PSObject.Properties['error']) { $err = "$($r0.error)" }
                elseif ($r0 -and $r0.PSObject.Properties['series'] -and $r0.series) { $err = 'unexpected response (JSON instead of CSV)' }
                else { [IO.File]::WriteAllText($Path, '') }       # no rows
            } else { $err = 'unexpected response' }
        } catch { $err = 'unexpected response' }
        if ($err) { throw "InfluxDB: $err" }
    } elseif ($first -match '(^|,)error$' -and $first -notmatch '(^|,)time(,|$)') { throw "InfluxDB: $second" }
    elseif ($first -and $first -notmatch '(^|,)time(,|$)') { throw 'InfluxDB: unexpected response (no time column).' }
    [pscustomobject]@{ Bytes = $total; ByteLimitReached = $cut }
}

function Get-DiagnosticsFailureKind {
    <# A failure as it may appear in an export: a category, never the text of an error (it can hold addresses). #>
    param([string]$Message)
    switch -Regex ($Message) {
        'did not answer' { 'InfluxDB did not answer' }
        'HTTP (\d{3})' { "InfluxDB answered HTTP $($Matches[1])" }
        'unexpected response' { 'unexpected response from InfluxDB' }
        '^InfluxDB:' { 'InfluxDB reported a query error' }
        default { 'export failed' }
    }
}

function Export-DiagnosticsMeasurement {
    <#
    One measurement to one CSV in the work folder: its columns from InfluxDB and the schema, the bounded download,
    then the CSV transform. Status: ok, empty (no data in the window), truncated (a row, byte or series limit cut it
    short), failed (failure says why), absent (InfluxDB has no such measurement). A privacy problem is never one of
    these: the archive check after it stops the export.
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$Measurement, [Parameter(Mandatory)][string]$HostName, [Parameter(Mandatory)]$Plan,
        [Parameter(Mandatory)][string]$RawDir, [Parameter(Mandatory)][string]$OutDir, [ValidateSet('Shareable', 'Full')][string]$Mode = 'Shareable',
        [string[]]$KnownValues = @(), [long]$MaxBytes = $script:Limits.MaxBytesPerQuery, [int]$RowLimit = $script:Limits.MaxRowsPerMeasurement)
    $o = [ordered]@{ name = $Measurement; status = 'ok'; resolution = 'as recorded'; rows = 0; series = $null; firstTime = $null; lastTime = $null
        rowLimitReached = $false; byteLimitReached = $false; seriesLimitReached = $false; downloadedBytes = 0; failure = $null; detail = $null }
    $raw = Join-Path $RawDir "$Measurement.csv"; $out = Join-Path $OutDir "$Measurement.csv"
    try {
        $fk = Invoke-WtfQuery -Connection $Connection -Query "SHOW FIELD KEYS FROM ""$Measurement"""
        $fields = @{}; foreach ($r in @(ConvertFrom-InfluxSeries $fk)) { $fields["$($r.fieldKey)"] = "$($r.fieldType)" }
        if (-not $fields.Count) { $o.status = 'absent'; return [pscustomobject]$o }
        $tk = Invoke-WtfQuery -Connection $Connection -Query "SHOW TAG KEYS FROM ""$Measurement"""
        $tags = @(ConvertFrom-InfluxSeries $tk | ForEach-Object { "$($_.tagKey)" })
        $cols = Get-DiagnosticsColumn -Measurement $Measurement -Tags $tags -Fields $fields -Mode $Mode
        $q = Get-DiagnosticsQuery -Measurement $Measurement -HostName $HostName -Plan $Plan -Columns $cols -RowLimit $RowLimit -SeriesLimit $(if ($Connection.Major -ge 3) { 0 } else { $script:Limits.MaxSeries })
        if ($q.Aggregated) { $o.resolution = "mean and max per $($Plan.IntervalSeconds) s" }
        $d = Save-InfluxCsv -Connection $Connection -Query $q.Query -Path $raw -MaxBytes $MaxBytes
        $o.downloadedBytes = $d.Bytes; $o.byteLimitReached = $d.ByteLimitReached
        # Rows per series are bounded by the window (at most 360 intervals): the cap only guards against a surprise.
        $limit = if ($q.Aggregated) { [long]$script:Limits.MaxSeries * 400 } else { [long]$RowLimit }
        $t = [Wtf.DiagCsv]::Transform($raw, $out, $q.Columns, $q.Rules, $q.TagColumns, $KnownValues, ($Mode -eq 'Shareable'), $limit, $d.ByteLimitReached)
        $o.rows = $t.Rows; $o.firstTime = $t.FirstTime; $o.lastTime = $t.LastTime
        if ($q.Aggregated) { $o.series = $t.Series; $o.seriesLimitReached = $t.Series -ge $script:Limits.MaxSeries }
        $o.rowLimitReached = $t.RowLimitReached -or (-not $q.Aggregated -and $t.Rows -ge $RowLimit)
        if (-not $t.Rows) { $o.status = 'empty'; [IO.File]::Delete($out) }
        elseif ($o.rowLimitReached -or $o.byteLimitReached -or $o.seriesLimitReached) { $o.status = 'truncated' }
    } catch {
        $o.status = 'failed'; $o.failure = Get-DiagnosticsFailureKind "$($_.Exception.Message)"; $o.detail = "$($_.Exception.Message)"
        if ([IO.File]::Exists($out)) { [IO.File]::Delete($out) }
    } finally {
        if ([IO.File]::Exists($raw)) { [IO.File]::Delete($raw) }
    }
    [pscustomobject]$o
}

# ---------------------------------------------------------------- privacy: what identifies this PC, and the final check
function Get-DriveSerialFromSensor {
    <# Drive serial numbers in HWiNFO sensor names ("Drive: <model> (<serial>) [C:]", "S.M.A.R.T.: ..."). #>
    param([string[]]$SensorName = @())
    @($SensorName | Where-Object { $_ -match '^(S\.M\.A\.R\.T\.|Drive): .*\(([^()]{4,64})\)(\s*\[[^\]]*\])?\s*$' } |
        ForEach-Object { if ($_ -match '\(([^()]{4,64})\)(\s*\[[^\]]*\])?\s*$') { $Matches[1] } } | Select-Object -Unique)
}

function Test-DiagnosticsIdentifierValue([string]$Value) {
    # A value worth looking for: 4 characters or more, and not a placeholder that firmware writes instead of a serial number.
    $v = "$Value".Trim()
    $v.Length -ge 4 -and $v -notmatch '^(?i)(to be filled.*|default string|system serial number|chassis serial number|base board serial number|none|n/?a|unknown|not (specified|available|applicable)|o\.?e\.?m\.?|0+|f+|x+|123456789|\{?0{8}-0{4}-0{4}-0{4}-0{12}\}?|ffffffff-ffff-ffff-ffff-ffffffffffff)$'
}

function Get-DiagnosticsIdentity {
    <#
    What identifies this PC and this install, collected only to find it in an export (never written): names (PC,
    DNS, user, domain), account SIDs, the profile folder, network and MAC addresses, serial numbers and UUIDs
    (drives, board, BIOS, system, GPUs: from Windows, HWiNFO and nvidia-smi), the servers the collector and Grafana
    use; and the credentials the install holds (InfluxDB, Grafana). Returns Known and Secrets: lists of @{ Kind; Value }.
    #>
    param([Parameter(Mandatory)][string]$HostName, $Connection, [string]$DataRoot = (Join-Path $env:ProgramData 'wintelefluxana'))
    $known = New-Object System.Collections.Generic.List[object]; $secrets = New-Object System.Collections.Generic.List[object]
    $add = { param($list, [string]$kind, $values) foreach ($v in @($values)) { $s = "$v".Trim(); if (Test-DiagnosticsIdentifierValue $s) { $list.Add(@{ Kind = $kind; Value = $s }) } } }
    # Account names that are generic or product names identify nobody, and are words exports legitimately hold.
    $genericAccount = '^(?i)(admin|administrator|root|user|users|guest|default|telegraf|influx|influxdb|grafana|kapacitor|homeassistant|hassio|pcmetrics|metrics|wintelefluxana|reader|writer|readonly|read|write|monitor|monitoring)$'
    $addAccount = { param([string]$kind, [string]$name) if ($name -notmatch $genericAccount) { & $add $known $kind $name } }
    $addServer = { param([string]$kind, [string]$url) try { $h = ([uri]$url).Host.Trim('[', ']'); if ($h -and $h -notmatch '^(?i)(localhost|127\.\d+\.\d+\.\d+|::1|0\.0\.0\.0)$') { & $add $known $kind $h } } catch { Write-Verbose "$_" } }
    & $add $known 'the PC name' @($HostName; Get-WtfOwnName; $env:COMPUTERNAME; [Net.Dns]::GetHostName())
    # A DNS suffix only when it names something (a LAN's "home" or "lan" is in ordinary words too).
    $generic = '^(?i)(home|local|lan|localdomain|domain|internal|intranet|workgroup|corp|home\.arpa)$'
    try { $ip = [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties(); if ($ip.DomainName) { & $add $known 'the PC name' "$($ip.HostName).$($ip.DomainName)"; if ($ip.DomainName -notmatch $generic) { & $add $known 'the domain' $ip.DomainName } } } catch { Write-Verbose "$_" }
    & $addAccount 'a user name' $env:USERNAME
    if ($env:USERDOMAIN -and $env:USERDOMAIN -ne $env:COMPUTERNAME) { & $add $known 'the domain' $env:USERDOMAIN }
    if ($env:USERDNSDOMAIN -notmatch $generic) { & $add $known 'the domain' $env:USERDNSDOMAIN }
    & $add $known 'the profile folder' $env:USERPROFILE
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    & $add $known 'an account SID' $me
    if ($me -match '^(S-1-5-21-\d+-\d+-\d+)-\d+$') { & $add $known 'an account SID' $Matches[1] }
    $mf = try { Read-WtfManifest -Path (Get-WtfManifestPath -DataRoot $DataRoot) } catch { $null }
    if ($mf -and $mf.settings -and $mf.settings.PSObject.Properties['pcId']) { & $add $known 'the PC ID' "$($mf.settings.pcId)" }
    if ($mf -and $mf.settings -and $mf.settings.PSObject.Properties['trayUser'] -and $mf.settings.trayUser) {
        $sid = "$($mf.settings.trayUser)"; & $add $known 'an account SID' $sid
        try { $acct = (New-Object Security.Principal.SecurityIdentifier $sid).Translate([Security.Principal.NTAccount]).Value; & $addAccount 'a user name' ($acct -split '\\')[-1] } catch { Write-Verbose "$_" }
    }
    try {
        foreach ($nic in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ("$($nic.NetworkInterfaceType)" -eq 'Loopback') { continue }
            $mac = $nic.GetPhysicalAddress().ToString()
            if ($mac -match '^[0-9A-F]{12}$' -and $mac -notmatch '^0+$') {
                $pairs = @([regex]::Matches($mac, '..') | ForEach-Object { $_.Value })
                & $add $known 'a MAC address' @(($pairs -join '-'), ($pairs -join ':'))
            }
            foreach ($a in $nic.GetIPProperties().UnicastAddresses) {
                $t = ($a.Address.ToString() -replace '%.*$', '')
                if ($t -notin '127.0.0.1', '::1') { & $add $known 'a network address' $t }
            }
        }
    } catch { Write-Verbose "$_" }
    $cim = { param($class, $prop) @(try { Get-CimInstance $class -ErrorAction Stop | ForEach-Object { $_.$prop } } catch { @() }) }
    & $add $known 'a serial number' (& $cim Win32_DiskDrive SerialNumber)
    & $add $known 'a serial number' (& $cim Win32_BaseBoard SerialNumber)
    & $add $known 'a serial number' (& $cim Win32_BIOS SerialNumber)
    & $add $known 'a serial number' (& $cim Win32_ComputerSystemProduct IdentifyingNumber)
    & $add $known 'a hardware UUID' (& $cim Win32_ComputerSystemProduct UUID)
    $sensors = @()
    try {
        if ($mf -and $mf.paths -and $mf.paths.dataDir) {
            # A 2.0 profile keeps the source's own name (sourceSensorName); HWiNFO's drive names hold serial numbers in both.
            foreach ($pf in 'hardware-profile.json', 'hardware-profile-1.x.json' | ForEach-Object { Join-Path $mf.paths.dataDir $_ }) {
                if (Test-Path -LiteralPath $pf) { $sensors += @((Get-Content -LiteralPath $pf -Raw -Encoding UTF8 | ConvertFrom-Json).Readings | ForEach-Object { "$($_.Sensor)"; if ($_.PSObject.Properties['sourceSensorName']) { "$($_.sourceSensorName)" } }) }
            }
        }
    } catch { Write-Verbose "$_" }
    if ($Connection) {
        $h = ConvertTo-InfluxQLString $HostName
        foreach ($k in 'sensorName', 'sensorNameOrig') {
            try { $sensors += @(ConvertFrom-InfluxSeries (Invoke-WtfQuery -Connection $Connection -Query "SHOW TAG VALUES FROM ""hwinfo"" WITH KEY = ""$k"" WHERE ""host"" = $h") | ForEach-Object { "$($_.value)" }) } catch { Write-Verbose "$_" }
        }
        try { & $add $known 'a GPU UUID' @(ConvertFrom-InfluxSeries (Invoke-WtfQuery -Connection $Connection -Query "SHOW TAG VALUES FROM ""nvidia_smi"" WITH KEY = ""uuid"" WHERE ""host"" = $h") | ForEach-Object { "$($_.value)" }) } catch { Write-Verbose "$_" }
        try { & $add $known 'a serial number' @(ConvertFrom-InfluxSeries (Invoke-WtfQuery -Connection $Connection -Query "SELECT last(""serial"") FROM ""nvidia_smi"" WHERE ""host"" = $h AND time > now() - 30d GROUP BY ""uuid""") | ForEach-Object { "$($_.last)" }) } catch { Write-Verbose "$_" }
        & $addServer 'the InfluxDB server' "$($Connection.Url)"
        # The credentials the connection uses: never in any export.
        $auth = "$($Connection.Headers['Authorization'])"
        if ($auth -match '^Basic (.+)$') {
            $b64 = $Matches[1]
            $pair = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64))
            $i = $pair.IndexOf(':'); if ($i -gt 0) { & $addAccount 'the InfluxDB user name' $pair.Substring(0, $i); & $add $secrets 'the InfluxDB password' $pair.Substring($i + 1) }
            & $add $secrets 'the InfluxDB password' $b64
        } elseif ($auth -match '^(Token|Bearer) (.+)$') { & $add $secrets 'the InfluxDB token' $Matches[2] }
    }
    & $add $known 'a serial number' (Get-DriveSerialFromSensor -SensorName $sensors)
    if ($mf -and $mf.settings) {
        foreach ($k in 'grafanaUrl', 'dashboardLink', 'influxUrl') {
            if ($mf.settings.PSObject.Properties[$k] -and $mf.settings.$k) { & $addServer 'a server address' "$($mf.settings.$k)" }
        }
    }
    foreach ($tf in (Join-Path $DataRoot 'grafana-token.json'), (Join-Path $DataRoot 'grafana\wintelefluxana-token.txt')) {
        try {
            if (Test-Path -LiteralPath $tf) {
                $raw = [IO.File]::ReadAllText($tf).Trim()
                $tok = if ($raw.StartsWith('{')) { $j = $raw | ConvertFrom-Json; @($j.PSObject.Properties | Where-Object { $_.Name -match '(?i)token|key' } | ForEach-Object { "$($_.Value)" }) } else { @($raw) }
                & $add $secrets 'a Grafana token' $tok
            }
        } catch { Write-Verbose "$_" }
    }
    $seen = @{}; $k2 = New-Object System.Collections.Generic.List[object]
    foreach ($k in $known) { $key = $k.Value.ToLowerInvariant(); if (-not $seen.ContainsKey($key)) { $seen[$key] = $true; $k2.Add($k) } }
    [pscustomobject]@{ Known = $k2.ToArray(); Secrets = $secrets.ToArray() }
}

# Generic formats that must not be in a shareable export (besides this PC's own identifiers, which are checked as values).
$script:LeakPatterns = [ordered]@{
    'an e-mail address' = '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}'
    'an IPv6 address'   = '(?i)(?<![0-9a-f:])(?:(?:[0-9a-f]{1,4}:){7}[0-9a-f]{1,4}|(?:[0-9a-f]{1,4}:){1,6}:[0-9a-f]{1,4}|fe80::[0-9a-f:]+)(?![0-9a-f:])'
    'a MAC address'     = '(?i)(?<![0-9a-f])(?:[0-9a-f]{2}[:-]){5}[0-9a-f]{2}(?![0-9a-f])'
    'an account SID'    = 'S-1-5-21-\d+-\d+-\d+'
    'a network path'    = '(?<![A-Za-z0-9:])\\{2,4}[A-Za-z0-9._-]{1,63}\\{1,2}[A-Za-z0-9$_.-]'
    'a profile folder'  = '(?i)[A-Z]:\\{1,2}Users\\{1,2}(?!<user>)[^\\\s"'',]+'
    'a GPU UUID'        = '(?i)\bGPU-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}'
    'a credential'      = '(?i)(\b(bearer|basic)\s+[A-Za-z0-9+/=._-]{16,}|glsa_[A-Za-z0-9_]{8,}|\b(password|passwd|api[_-]?key|secret)\s*[=:]\s*\S)'
}

function Test-DiagnosticsArchive {
    <#
    The final check of a finished ZIP, before anything else sees it. Every mode: only the expected entry names, and
    none of the install's credentials anywhere. Shareable: also none of this PC's identifiers (Get-DiagnosticsIdentity:
    exact values, not patterns) and none of the generic formats above, in any entry or entry name. Throws (a privacy
    failure: nothing is published) or returns the number of entries checked.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Identity, [ValidateSet('Shareable', 'Full')][string]$Mode = 'Shareable')
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $known = @(); $knownKinds = @(); $pat = @(); $patKinds = @()
    if ($Mode -eq 'Shareable') {
        foreach ($k in $Identity.Known) { $known += $k.Value; $knownKinds += $k.Kind }
        foreach ($k in $script:LeakPatterns.Keys) { $pat += $script:LeakPatterns[$k]; $patKinds += $k }
    }
    $sec = @($Identity.Secrets | ForEach-Object { $_.Value }); $secKinds = @($Identity.Secrets | ForEach-Object { $_.Kind })
    $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $n = 0
        foreach ($e in $zip.Entries) {
            if ($e.FullName -notmatch '^(README\.txt|manifest\.json|report\.md|report\.json|events\.csv|metrics/[a-z_]+\.csv)$') { throw 'Privacy check failed: an unexpected file in the export.' }
            $hit = [Wtf.DiagCsv]::FindLeak((New-Object IO.StringReader $e.FullName), $sec, $secKinds, $known, $knownKinds, $pat, $patKinds)
            if ($hit) { throw "Privacy check failed: $hit of a file name." }
            $r = New-Object IO.StreamReader($e.Open(), (New-Object Text.UTF8Encoding $false))
            try { $hit = [Wtf.DiagCsv]::FindLeak($r, $sec, $secKinds, $known, $knownKinds, $pat, $patKinds) } finally { $r.Dispose() }
            if ($hit) { throw "Privacy check failed: $hit of $($e.FullName)." }
            $n++
        }
        $n
    } finally { $zip.Dispose() }
}

function New-DiagnosticsReadme {
    param([Parameter(Mandatory)]$Plan, $Results = @(), [ValidateSet('Shareable', 'Full')][string]$Mode = 'Shareable', [string]$ReportFailed, [string]$Version)
    $l = New-Object System.Collections.Generic.List[string]
    $l.Add("wintelefluxana diagnostics export ($Version), export schema $script:SchemaVersion")
    $l.Add('')
    $l.Add("Window: $($Plan.Start.ToString('yyyy-MM-ddTHH:mm:ssZ')) to $($Plan.End.ToString('yyyy-MM-ddTHH:mm:ssZ')) (UTC). All times in the CSV files are UTC.")
    $l.Add("Resolution: $(if ($Plan.IntervalSeconds) { "sensor readings (hwinfo, wtf_sensor): the mean and the max per $($Plan.IntervalSeconds) seconds (columns mean_<field>, max_<field>); everything else as recorded" } else { 'every sample as collected' })")
    if ($Mode -eq 'Shareable') {
        $l.Add('Privacy: SHAREABLE. Kept: hardware telemetry (sensor and reading names, GPU model, driver versions, counters),')
        $l.Add('  Windows event sources, IDs and levels, marker kinds and times, game process names in the PresentMon readings.')
        $l.Add('  Left out: the PC, user and domain names, event messages and data, notes and annotation text, benchmark names,')
        $l.Add('  2.0 network adapter names (the adapters are numbered), GPU UUIDs and serial numbers, drive serial numbers')
        $l.Add('  (also inside HWiNFO drive names). The finished file was')
        $l.Add('  checked for this PC''s names, accounts, addresses and serial numbers and the install''s credentials before it')
        $l.Add('  was saved. The report''s times are this PC''s local time.')
    } else {
        $l.Add('Privacy: FULL. Everything recorded for this PC in the window, including its name, event messages, notes and')
        $l.Add('  serial numbers: for your own analysis. Do not post it publicly. (It was checked for the install''s credentials only.)')
    }
    $l.Add('')
    $l.Add('Files')
    $l.Add('  report.md, report.json  The incident report for the window: findings (evidence and what it is consistent with),')
    $l.Add('                          Windows events, configuration changes, data coverage.')
    $l.Add('  events.csv              The Windows events in the window (GPU driver faults, WHEA errors, crashes, restarts).')
    $l.Add('  metrics\<name>.csv      One file per measurement, columns as in manifest.json: time (UTC), then tags, then fields.')
    $l.Add('                          hwinfo: one row per HWiNFO reading; the value is in the column of its kind')
    $l.Add('                          (temp, power, volt, current, clock, usage, fan, other).')
    $l.Add('                          wtf_sensor: one row per sensor reading (2.0): value, with component, sensor, reading,')
    $l.Add('                          unit and the tags that tell instances apart. wtf_collector_health: each gather of the collector.')
    $l.Add('                          A text value that starts with = + - or @ and is not a number has a leading apostrophe,')
    $l.Add('                          so a spreadsheet does not run it as a formula.')
    $l.Add('  manifest.json           Per measurement: status, resolution, rows, first and last time, limits reached; the')
    $l.Add('                          SHA-256 of every file.')
    if ($ReportFailed) { $l.Add(''); $l.Add("The incident report could not be made: $ReportFailed") }
    $cut = @($Results | Where-Object { $_.status -eq 'truncated' } | ForEach-Object { "$($_.name) (up to $($_.lastTime))" })
    $failed = @($Results | Where-Object { $_.status -eq 'failed' } | ForEach-Object { "$($_.name) ($($_.failure))" })
    $empty = @($Results | Where-Object { $_.status -in 'empty', 'absent' } | ForEach-Object { $_.name })
    if ($cut.Count) { $l.Add(''); $l.Add("CUT SHORT by a limit (not complete evidence for the window): $($cut -join ', '). Export a shorter window for all of it.") }
    if ($failed.Count) { $l.Add(''); $l.Add("Not exported (the query failed): $($failed -join '; ')") }
    if ($empty.Count) { $l.Add(''); $l.Add("No data in the window: $($empty -join ', ')") }
    ($l -join "`r`n") + "`r`n"
}

Export-ModuleMember -Function Get-DiagnosticsLimit, Get-DiagnosticsSchema, Get-DiagnosticsSchemaVersion, Get-DiagnosticsPlan, Get-DiagnosticsColumn,
    Test-DiagnosticsAggregated, Get-DiagnosticsQuery, Initialize-DiagnosticsStore, New-DiagnosticsWorkFolder, Enter-DiagnosticsLock, Get-FreeByte,
    Publish-DiagnosticsZip, Save-InfluxCsv, Get-DiagnosticsFailureKind, Export-DiagnosticsMeasurement, Get-DriveSerialFromSensor,
    Test-DiagnosticsIdentifierValue, Get-DiagnosticsIdentity, Test-DiagnosticsArchive, New-DiagnosticsReadme
