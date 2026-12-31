<#
.SYNOPSIS
Exports this PC's metrics for a time window as one ZIP, to analyse elsewhere or share with a vendor.

.DESCRIPTION
Runs elevated (reading InfluxDB needs the collector's credentials). Everything is collected, written and checked
in an admin-only folder, %ProgramData%\wintelefluxana\diagnostics, and only a finished, checked ZIP is published
there (in exports\; the newest 10 are kept). -OutDir copies it to a folder of your choice as well.

The ZIP holds, for this PC only (export schema 1, see docs/tray.md#exporting-diagnostics):
  - report.md / report.json / events.csv: the incident report for the window;
  - metrics\<measurement>.csv: the measurements in the schema, time in UTC, then tags, then fields;
  - manifest.json: privacy mode, the window, per measurement its status (ok, empty, truncated, failed), resolution,
    rows, first and last time and limits reached, and every file's SHA-256;
  - README.txt: how to read it, and what was cut short or left out.

-Privacy Shareable (the default) exports only the schema's allowed columns: hardware telemetry, event sources and
IDs, marker kinds. No PC, user or domain names, no event messages, notes or benchmark names, no serial numbers or
UUIDs. The finished ZIP is then checked for this PC's actual names, accounts, addresses, serial numbers and the
install's credentials (values collected from Windows, HWiNFO, nvidia-smi and the install, not patterns) and for
generic formats (e-mail, IPv6, MAC, SIDs, network paths, profile folders, tokens): any hit fails the export and
nothing is published. -Privacy Full exports every tag and field of the schema's measurements, for your own analysis;
it is checked for the install's credentials only.

Sensor readings (1.x hwinfo, 2.0 wtf_sensor) follow the window's length: every sample up to 15 minutes; mean and max
per 10 s up to 1 hour, per minute up to 6 hours, per 5 minutes up to 24 hours. Limits (Get-DiagnosticsLimit): 1 million
rows per measurement, 3000 sensor series per measurement, 600 MB per query and 2 GB in all from InfluxDB, 10 minutes per query, 45 minutes in all, 3 GB
free disk. A measurement cut short by a limit is marked truncated, with the time it reaches.

.EXAMPLE
.\scripts\Export-Diagnostics.ps1 -Start (Get-Date).AddMinutes(-30) -End (Get-Date)
.\scripts\Export-Diagnostics.ps1 -Start '2026-12-08 21:00' -End '2026-12-08 21:20' -Privacy Full -OutDir C:\Temp
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][datetime]$Start,
    [Parameter(Mandatory)][datetime]$End,
    [ValidateSet('Shareable', 'Full')][string]$Privacy = 'Shareable',
    [string]$OutDir,                          # also copy the finished ZIP here
    [ValidatePattern('^[a-z0-9-]{1,20}$')][string]$Label = 'custom',
    [string]$HostName,                        # the host tag (case counts); default: this PC, as Telegraf names it
    [string]$DataRoot = (Join-Path $env:ProgramData 'wintelefluxana'),
    [ValidateRange(100, 5000000)][int]$RowLimit = 1000000,
    [string]$InfluxUrl, [ValidateSet('auto', '1', '2', '3')][string]$InfluxVersion = 'auto', [string]$Database, [string]$Organization,
    [string]$Username, [securestring]$Password, [securestring]$Token
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Influx.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Diagnostics.psm1') -Force
if (-not $HostName) { $HostName = Get-WtfHostName }

$plan = Get-DiagnosticsPlan -Start $Start -End $End
$limits = Get-DiagnosticsLimit
$deadline = [DateTime]::UtcNow.AddMinutes($limits.DeadlineMinutes)
$lock = Enter-DiagnosticsLock
$work = $null
try {
    $store = Initialize-DiagnosticsStore -DataRoot $DataRoot
    if ((Get-FreeByte $store.Root) -lt $limits.MinFreeBytes) { throw "Less than $([math]::Round($limits.MinFreeBytes / 1GB)) GB free on the drive of $($store.Root): free some space first." }
    $work = New-DiagnosticsWorkFolder -Store $store
    $connArgs = @{ InfluxUrl = $InfluxUrl; InfluxVersion = $InfluxVersion; Database = $Database; Organization = $Organization; Username = $Username; Password = $Password; Token = $Token; DataRoot = $DataRoot }
    $conn = Connect-WtfInflux @connArgs
    $identity = Get-DiagnosticsIdentity -HostName $HostName -Connection $conn -DataRoot $DataRoot
    $knownValues = @($identity.Known | ForEach-Object { $_.Value })
    $out = Join-Path $work 'out'

    # ---- the incident report for the window (findings, events, changes, coverage), written in the work folder
    Write-Host "Incident report for $($plan.Start.ToLocalTime().ToString('yyyy-MM-dd HH:mm')) - $($plan.End.ToLocalTime().ToString('HH:mm'))..."
    $rep = Join-Path $work 'report'
    $repArgs = @{ Start = $plan.Start.ToLocalTime(); End = $plan.End.ToLocalTime(); HostName = $HostName; OutDir = $rep; Bundle = $true } + $connArgs
    $repArgs.Remove('DataRoot')
    if ($Privacy -eq 'Shareable') { $repArgs.Redact = $true; $repArgs.OmitFreeText = $true; $repArgs.RedactWords = [Wtf.DiagCsv]::WithNormalForms($knownValues) }
    $reportFailed = $null
    try { & (Join-Path $PSScriptRoot 'Get-IncidentReport.ps1') @repArgs 6>$null | Out-Null }
    catch {
        # A privacy failure is never a partial success: nothing is published.
        if ("$($_.Exception.Message)" -like 'Redaction check failed*') { throw "Privacy check failed in the incident report: $($_.Exception.Message)" }
        $reportFailed = 'the report could not be made'
        Write-Warning "The incident report could not be made: $($_.Exception.Message)"
    }
    foreach ($f in @(Get-ChildItem -LiteralPath $rep -File)) {
        $to = switch -Regex ($f.Name) { '-events\.csv$' { 'events.csv' } '\.md$' { 'report.md' } '\.json$' { 'report.json' } default { $null } }
        if ($to) { [IO.File]::Move($f.FullName, (Join-Path $out $to)) }
    }

    # ---- the metrics: every measurement in the schema, for this PC, bounded
    $results = New-Object System.Collections.Generic.List[object]
    $downloaded = 0L
    foreach ($m in (Get-DiagnosticsSchema).Keys) {
        if ([DateTime]::UtcNow -gt $deadline) { throw "The export took longer than $($limits.DeadlineMinutes) minutes: export a shorter window." }
        if ((Get-FreeByte $store.Root) -lt 1GB) { throw "Less than 1 GB free on the drive of $($store.Root): the export stopped." }
        $left = [math]::Min([long]$limits.MaxBytesPerQuery, [long]$limits.MaxBytesTotal - $downloaded)
        if ($left -le 0) { throw "InfluxDB sent more than $([math]::Round($limits.MaxBytesTotal / 1GB)) GB for this window: export a shorter window." }
        Write-Host "  $m..."
        $r = Export-DiagnosticsMeasurement -Connection $conn -Measurement $m -HostName $HostName -Plan $plan -RawDir (Join-Path $work 'raw') -OutDir (Join-Path $out 'metrics') `
            -Mode $Privacy -KnownValues $knownValues -MaxBytes $left -RowLimit $RowLimit
        $downloaded += $r.downloadedBytes
        if ($r.status -eq 'failed') { Write-Warning "$m not exported: $($r.detail)" }
        $results.Add($r)
    }

    # ---- README, manifest (with every file's hash), the ZIP, its check, and publishing
    $utf8 = New-Object Text.UTF8Encoding $false
    [IO.File]::WriteAllText((Join-Path $out 'README.txt'), (New-DiagnosticsReadme -Plan $plan -Results $results -Mode $Privacy -ReportFailed $reportFailed -Version (Get-WtfVersion)), $utf8)
    $files = @(Get-ChildItem -LiteralPath $out -Recurse -File | Sort-Object FullName)
    $manifest = [ordered]@{
        product = 'wintelefluxana'; kind = 'diagnostics'; schemaVersion = (Get-DiagnosticsSchemaVersion); version = (Get-WtfVersion)
        generatedUtc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'); privacy = $Privacy.ToLowerInvariant()
        startUtc = $plan.Start.ToString('yyyy-MM-ddTHH:mm:ssZ'); endUtc = $plan.End.ToString('yyyy-MM-ddTHH:mm:ssZ'); hwinfoResolution = $plan.Resolution
        limits = [ordered]@{ rowsPerMeasurement = $RowLimit; hwinfoSeries = $limits.MaxSeries; bytesPerQuery = $limits.MaxBytesPerQuery; bytesTotal = $limits.MaxBytesTotal }
        reportFailed = $reportFailed
        measurements = @($results | ForEach-Object { $x = [ordered]@{}; foreach ($k in 'name', 'status', 'resolution', 'rows', 'series', 'firstTime', 'lastTime', 'rowLimitReached', 'byteLimitReached', 'seriesLimitReached', 'failure') { $x[$k] = $_.$k }; $x })
        files = @($files | ForEach-Object { [ordered]@{ name = $_.FullName.Substring($out.Length + 1).Replace('\', '/'); bytes = $_.Length; sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant() } })
    }
    [IO.File]::WriteAllText((Join-Path $out 'manifest.json'), ($manifest | ConvertTo-Json -Depth 5), $utf8)
    $zip = Join-Path $work 'export.zip'
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    # Entry by entry, named with '/' (CreateFromDirectory in Windows PowerShell writes '\', which other tools misread).
    $archive = [IO.Compression.ZipFile]::Open($zip, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($f in @(Get-ChildItem -LiteralPath $out -Recurse -File | Sort-Object FullName)) {
            [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $f.FullName, $f.FullName.Substring($out.Length + 1).Replace('\', '/'), [IO.Compression.CompressionLevel]::Optimal)
        }
    } finally { $archive.Dispose() }
    # The archive as a whole, as it will be shared: entry names, every file, the manifest; nothing is published if it fails.
    $entries = Test-DiagnosticsArchive -Path $zip -Identity $identity -Mode $Privacy
    if ($entries -ne $files.Count + 1) { throw "The ZIP holds $entries files, expected $($files.Count + 1)." }
    $base = 'wintelefluxana-diagnostics-{0}-{1:yyyyMMdd-HHmm}-{2}' -f $Privacy.ToLowerInvariant(), $plan.Start.ToLocalTime(), $Label
    $published = Publish-DiagnosticsZip -Path $zip -Store $store -BaseName $base
} finally {
    if ($work -and (Test-Path -LiteralPath $work)) { try { Remove-SafePath -Path $work -Under @($store.Work) } catch { Write-Warning "The work folder $work is left; the next export removes it." } }
    $lock.ReleaseMutex(); $lock.Dispose()
}
$size = (Get-Item -LiteralPath $published).Length
$sha = (Get-FileHash -LiteralPath $published -Algorithm SHA256).Hash.ToLowerInvariant()
$copied = $null
if ($OutDir) {
    # Copied as a new file only (never over an existing one), not through a link or junction.
    if (Find-ReparsePointInPath -Path $OutDir) { throw "$OutDir is reached through a link or junction; the export is in $published." }
    [void][IO.Directory]::CreateDirectory($OutDir)
    $copied = Join-Path $OutDir (Split-Path -Leaf $published)
    $src = [IO.File]::OpenRead($published)
    try { $dst = New-Object IO.FileStream($copied, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write); try { $src.CopyTo($dst) } finally { $dst.Dispose() } } finally { $src.Dispose() }
}
$cut = @($results | Where-Object status -eq 'truncated' | ForEach-Object name)
$failedM = @($results | Where-Object status -eq 'failed' | ForEach-Object name)
Write-Host ''
Write-Host "Written: $published ($([math]::Round($size / 1MB, 1)) MB, $($Privacy.ToLowerInvariant()))"
if ($copied) { Write-Host "Copied to: $copied" }
if ($cut.Count) { Write-Warning "Cut short by a limit: $($cut -join ', ') (see README.txt)" }
if ($failedM.Count) { Write-Warning "Not exported (query failed): $($failedM -join ', ')" }
[pscustomobject]@{ Path = $published; Copy = $copied; Bytes = $size; Sha256 = $sha; Privacy = $Privacy; Resolution = $plan.Resolution
    Truncated = $cut; Failed = $failedM; ReportFailed = $reportFailed; Measurements = $results.ToArray() }
