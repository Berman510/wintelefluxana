<#
.SYNOPSIS
Exports this PC's metrics for a time window as one ZIP, to analyse elsewhere or share with a vendor.

.DESCRIPTION
The ZIP holds:
  - report.md / report.json / events.csv: the incident report for the window (Get-IncidentReport.ps1):
    findings, Windows events, configuration changes, data coverage;
  - metrics\<measurement>.csv: every measurement this install's dashboard uses (from its dashboard.json),
    plus the markers (configuration changes, benchmarks, pauses, PC off), for this PC only;
  - manifest.json: the window, resolution, row counts and limits reached, and every file's SHA-256;
  - README.txt: how to read it.

HWiNFO readings (hundreds a second) are exported at a resolution that follows the window's length, so an
export stays a size InfluxDB can serve in a few minutes and a mail can carry:
  up to 15 minutes: every sample as collected;
  up to 1 hour: the mean and max of every reading per 10 seconds;
  up to 6 hours: per minute;
  up to 24 hours (the longest): per 5 minutes.
Everything else (collected every 10 seconds or less often), markers and Windows events are exported as
recorded. A measurement exported as recorded stops at -RowLimit rows (said in manifest.json and README.txt).

-Redact (what the tray does by default) replaces this PC's name, the user name, drive serial numbers,
user-profile paths, e-mail and IP addresses and GPU UUIDs in every file, and checks every line before
it is kept: if anything is left, nothing is written.

Reading InfluxDB needs the collector's credentials: run it elevated (the tray asks through UAC), or
pass the connection parameters as for Get-IncidentReport.ps1.

.EXAMPLE
.\scripts\Export-Diagnostics.ps1 -Start (Get-Date).AddMinutes(-30) -End (Get-Date) -Redact
.\scripts\Export-Diagnostics.ps1 -Start '2026-12-08 21:00' -End '2026-12-08 21:20' -OutDir C:\Temp
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][datetime]$Start,
    [Parameter(Mandatory)][datetime]$End,
    [string]$OutDir,                          # default: .\output\diagnostics next to the scripts
    [switch]$Redact,
    [string]$Label,                           # a short name for the file, e.g. 'crash' (letters, digits, - and _)
    [string]$HostName = $env:COMPUTERNAME,
    [string]$DashboardPath,                   # default: .\output\dashboard.json next to the scripts
    [ValidateRange(1000, 5000000)][int]$RowLimit = 1000000,
    [string]$InfluxUrl, [ValidateSet('auto', '1', '2', '3')][string]$InfluxVersion = 'auto', [string]$Database, [string]$Organization,
    [string]$Username, [securestring]$Password, [securestring]$Token
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Influx.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Incident.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Diagnostics.psm1') -Force

$Start = $Start.ToUniversalTime(); $End = $End.ToUniversalTime()
$plan = Get-DiagnosticsPlan -Start $Start -End $End
if ($Label -and $Label -notmatch '^[A-Za-z0-9_-]{1,40}$') { throw '-Label may hold only letters, digits, - and _ (up to 40).' }
$setup = Split-Path -Parent $PSScriptRoot
if (-not $OutDir) { $OutDir = Join-Path $setup 'output\diagnostics' }
if (-not $DashboardPath) { $DashboardPath = Join-Path $setup 'output\dashboard.json' }
$connArgs = @{ InfluxUrl = $InfluxUrl; InfluxVersion = $InfluxVersion; Database = $Database; Organization = $Organization; Username = $Username; Password = $Password; Token = $Token }
$conn = Connect-WtfInflux @connArgs

$who = if ($Redact) { 'redacted' } else { $HostName -replace '[^A-Za-z0-9_-]', '_' }
$name = 'wintelefluxana-diagnostics-{0}-{1:yyyyMMdd-HHmm}{2}' -f $who, $Start.ToLocalTime(), $(if ($Label) { "-$Label" })
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$work = Join-Path $OutDir "$name.tmp"
if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
New-Item -ItemType Directory -Path (Join-Path $work 'metrics') | Out-Null
$zip = Join-Path $OutDir "$name.zip"
try {
    # ---- what to redact: names, and drive serials as Windows and HWiNFO each report them
    $words = @()
    if ($Redact) {
        $words = @(Get-DiagnosticsRedactWords -HostName $HostName -Connection $conn -Start $Start -End $End)
    }

    # ---- the incident report for the window (findings, events, changes, coverage)
    Write-Host "Incident report for $($Start.ToLocalTime().ToString('yyyy-MM-dd HH:mm')) - $($End.ToLocalTime().ToString('HH:mm'))..."
    $rep = Join-Path $work 'report'
    $repArgs = @{ Start = $Start.ToLocalTime(); End = $End.ToLocalTime(); HostName = $HostName; OutDir = $rep; Bundle = $true; Redact = [bool]$Redact } + $connArgs
    $reportFailed = $null
    try { & (Join-Path $PSScriptRoot 'Get-IncidentReport.ps1') @repArgs 6>$null | Out-Null }
    catch { $reportFailed = "$($_.Exception.Message)"; Write-Warning "The incident report could not be made: $reportFailed" }
    foreach ($f in @(Get-ChildItem -LiteralPath $rep -File -ErrorAction SilentlyContinue)) {
        $to = switch -Regex ($f.Name) { '-events\.csv$' { 'events.csv' } '\.md$' { 'report.md' } '\.json$' { 'report.json' } default { $null } }
        if ($to) { Move-Item -LiteralPath $f.FullName -Destination (Join-Path $work $to) }
    }
    if (Test-Path -LiteralPath $rep) { Remove-Item -LiteralPath $rep -Recurse -Force }

    # ---- the metrics: every measurement the dashboard uses, for this PC
    $measurements = @(Get-DiagnosticsMeasurement -DashboardPath $DashboardPath)
    $results = New-Object System.Collections.Generic.List[object]
    foreach ($m in $measurements) {
        Write-Host "  $m..."
        $file = Join-Path $work "metrics\$m.csv"
        $results.Add((Export-DiagnosticsMeasurement -Connection $conn -Measurement $m -HostName $HostName -Plan $plan -RowLimit $RowLimit -Path $file -RedactWords $words -Redact:$Redact))
    }

    # ---- README and manifest (with every file's hash), then the ZIP
    $readme = New-DiagnosticsReadme -Plan $plan -Results $results -Redacted:$Redact -ReportFailed $reportFailed -Version (Get-WtfVersion)
    [IO.File]::WriteAllText((Join-Path $work 'README.txt'), $readme, (New-Object Text.UTF8Encoding $false))
    $files = @(Get-ChildItem -LiteralPath $work -Recurse -File | Sort-Object FullName)
    if ($Redact) {
        # The report files are checked by Get-IncidentReport; README and the CSVs line by line as they are written.
        foreach ($f in @($files | Where-Object Name -eq 'README.txt')) {
            $leaks = @(Find-UnredactedText -Text ([IO.File]::ReadAllText($f.FullName)) -Words $words)
            if ($leaks.Count) { throw "Redaction check failed for $($f.Name) ($($leaks -join ', ')); nothing was kept. Please report this as a bug." }
        }
    }
    $manifest = [ordered]@{ product = 'wintelefluxana'; kind = 'diagnostics'; version = (Get-WtfVersion); generated = (Get-Date).ToString('o')
        start = $Start.ToString('o'); end = $End.ToString('o'); resolution = $plan.Resolution; redacted = [bool]$Redact
        host = $(if ($Redact) { '<redacted>' } else { $HostName }); reportFailed = $reportFailed
        measurements = @($results | ForEach-Object { [ordered]@{ name = $_.Measurement; rows = $_.Rows; aggregated = $_.Aggregated; rowLimitReached = $_.RowLimitReached; error = $_.Error } })
        files = @($files | ForEach-Object { [ordered]@{ name = $_.FullName.Substring($work.Length + 1).Replace('\', '/'); bytes = $_.Length; sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant() } }) }
    [IO.File]::WriteAllText((Join-Path $work 'manifest.json'), ($manifest | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding $false))
    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::CreateFromDirectory($work, $zip, [IO.Compression.CompressionLevel]::Optimal, $false)
} catch {
    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue }
    throw
} finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}
$size = (Get-Item -LiteralPath $zip).Length
$limited = @($results | Where-Object RowLimitReached | ForEach-Object Measurement)
$failedM = @($results | Where-Object Error | ForEach-Object Measurement)
Write-Host ''
Write-Host "Written: $zip ($([math]::Round($size / 1MB, 1)) MB)"
if ($limited.Count) { Write-Warning "Row limit reached (first $RowLimit rows kept): $($limited -join ', ')" }
if ($failedM.Count) { Write-Warning "Not exported (query failed): $($failedM -join ', ')" }
[pscustomobject]@{ Path = $zip; Bytes = $size; Resolution = $plan.Resolution; RowLimitReached = $limited; Failed = $failedM; ReportFailed = $reportFailed; Redacted = [bool]$Redact }
