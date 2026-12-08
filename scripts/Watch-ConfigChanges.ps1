<#
.SYNOPSIS
Detects configuration changes (GPU driver, BIOS, Windows build, GPU power limit, memory, HAGS,
power plan, hardware, tool versions) and records each one as a marker on the dashboards.

.DESCRIPTION
Compares the current configuration with the state saved on the previous run. The first run only
records the baseline. Each change becomes a "wtf_annotation" point (kind=detected) with the old and
new value: a blue marker on every graph and a row in the "Configuration changes" table.

The installer runs this from the Telegraf service every 10 minutes (-LineProtocol: points are
printed for Telegraf to send). It can also be run by hand, in which case it writes to InfluxDB
directly using the installed settings.

.EXAMPLE
.\scripts\Watch-ConfigChanges.ps1                 # check now, write changes to InfluxDB
.\scripts\Watch-ConfigChanges.ps1 -Show           # print the current snapshot, change nothing
#>
[CmdletBinding()]
param(
    [string]$StatePath,                 # default: ProgramData\wintelefluxana\config-state.json (elevated) or LocalAppData
    [switch]$LineProtocol,              # print line protocol (Telegraf inputs.exec) instead of writing to InfluxDB
    [switch]$Show,
    [string]$TelegrafExe,
    [string]$InfluxUrl, [string]$Database, [string]$Username, [securestring]$Password, [securestring]$Token
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'ConfigSnapshot.psm1') -Force
if (-not $StatePath) {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $root = if ($isAdmin) { Join-Path $env:ProgramData 'wintelefluxana' } else { Join-Path $env:LOCALAPPDATA 'wintelefluxana' }
    $StatePath = Join-Path $root 'config-state.json'
}
$snap = Get-ConfigSnapshot -TelegrafExe $TelegrafExe
if ($Show) {
    $snap.Keys | ForEach-Object { [pscustomobject]@{ Category = $snap[$_].Category; Item = $snap[$_].Label; Value = $snap[$_].Value } } | Format-Table -AutoSize
    return
}

$old = $null
if (Test-Path -LiteralPath $StatePath) {
    try { $old = (Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json).snapshot }
    catch { Write-Warning "Ignoring unreadable state file $StatePath ($_); recording a new baseline." }
}
$changes = @(if ($old) { Compare-ConfigSnapshot -Old $old -New $snap })

# Line protocol without the Influx module, so the Telegraf-run copy needs only this file and ConfigSnapshot.psm1.
function Format-Lp([string]$tagCategory, [string]$title, [string]$text) {
    $t = { param($s) ($s -replace '[\r\n]+', ' ') -replace '([,= ])', '\$1' }
    $f = { param($s) '"' + ($s.Replace('\', '\\').Replace('"', '\"')) + '"' }
    "wtf_annotation,category=$(& $t $tagCategory),kind=detected text=$(& $f $text),title=$(& $f $title)"
}
$lines = foreach ($c in $changes) {
    $title = switch ($c.Kind) { 'added' { "$($c.Label): $($c.New)" } 'removed' { "$($c.Label) removed" } default { "$($c.Label) changed" } }
    $text = switch ($c.Kind) { 'added' { "Now: $($c.New)" } 'removed' { "Was: $($c.Old)" } default { "$($c.Old) -> $($c.New)" } }
    Format-Lp $c.Category $title $text
}

if ($lines) {
    if ($LineProtocol) { $lines | ForEach-Object { [Console]::Out.WriteLine($_) } }
    else {
        Import-Module (Join-Path $PSScriptRoot 'Influx.psm1') -Force
        $conn = Connect-WtfInflux -InfluxUrl $InfluxUrl -Database $Database -Username $Username -Password $Password -Token $Token
        $hostTag = 'host=' + ($env:COMPUTERNAME -replace '([,= ])', '\$1')
        Write-WtfPoint -Connection $conn -Lines @($lines | ForEach-Object { $_ -replace '^wtf_annotation,', "wtf_annotation,$hostTag," })
        foreach ($c in $changes) { Write-Host "Recorded: $($c.Label): $($c.Old) -> $($c.New)" }
    }
}
# Save the new state only after the changes were handed over, so a failed write is retried next time.
$dir = Split-Path -Parent $StatePath
if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
$state = [ordered]@{ schemaVersion = 1; savedAt = [DateTime]::UtcNow.ToString('o'); snapshot = $snap }
# Atomic replace (temp file + File.Replace), so a crash never leaves a half-written state that would
# report every item as changed. Only this script and ConfigSnapshot.psm1 ship to the service folder, hence inline.
$tmpState = "$StatePath.tmp"
[IO.File]::WriteAllText($tmpState, ($state | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding $false))
if (Test-Path -LiteralPath $StatePath) { [IO.File]::Replace($tmpState, $StatePath, [NullString]::Value) } else { [IO.File]::Move($tmpState, $StatePath) }
if (-not $old -and -not $LineProtocol) { Write-Host "Baseline recorded in $StatePath ($($snap.Count) items). Changes are reported from the next run on." }
