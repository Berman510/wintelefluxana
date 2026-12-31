<#
.SYNOPSIS
Sends the generated dashboards to Grafana through its HTTP API, without overwriting edits made there.

.DESCRIPTION
Checks first that Grafana answers (behind a proxy such as the Home Assistant add-on, it finds
Grafana's real address), that the credential is accepted, that it may create and change dashboards,
and that it may use the InfluxDB datasource the dashboard opens on. Nothing is sent if a check fails;
the message names what is missing.

Credentials (neither is stored):
  -Token       a service-account token with the Editor role (recommended: revocable, does nothing else;
               Administration > Users and access > Service accounts > Add token)
  -Credential  a Grafana user with the Editor role; sent only over https (or to this PC)

A dashboard edited in Grafana since wintelefluxana last sent it (the panels, not just the time range
or the selected PC) is handled by -DashboardUpdate:
  Ask      ask (the default at a console; without one: Copy)
  Keep     leave the edited dashboard as it is; the new one is not sent
  Copy     send the new one as a separate dashboard ("<title> (wintelefluxana <version>)", uid
           "<uid>-new"), leaving the edited one alone
  Replace  replace it; the edited version stays in Grafana's version history (Dashboard settings >
           Versions)
An unedited dashboard is replaced without asking.

The dashboard picks its InfluxDB datasource through the "InfluxDB" ($ds) dropdown at the top, so no
datasource mapping is needed. It opens on the datasource named -Datasource (default "PC Metrics",
change with New-Dashboard.ps1 -Datasource).

.EXAMPLE
.\import-dashboard.ps1 -GrafanaUrl https://grafana.lan -Token (Read-Host -AsSecureString 'Token')

.EXAMPLE
.\import-dashboard.ps1 -GrafanaUrl https://ha.lan:3000 -Credential (Get-Credential) -DashboardUpdate Copy
#>
[CmdletBinding(DefaultParameterSetName = 'Token')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Token')][Parameter(Mandatory, ParameterSetName = 'Credential')][string]$GrafanaUrl,
    [Parameter(Mandatory, ParameterSetName = 'Token')][securestring]$Token,
    [Parameter(Mandatory, ParameterSetName = 'Credential')][pscredential]$Credential,
    [Parameter(Mandatory, ParameterSetName = 'Connection')]$Connection,   # the installer's, already checked
    [string[]]$DashboardPath,                 # default: dashboard.json and, if there, overview.json, case-display.json and canvas.json, in .\output (from an installed package: C:\ProgramData\wintelefluxana\output)
    [string]$FolderUid,                       # for a new dashboard (default: the PC's folder in the folder 'WTFA', and that one for All PCs; made if missing); one that you moved stays where it is
    [string]$Datasource = 'PC Metrics',
    [ValidateSet('Ask', 'Keep', 'Copy', 'Replace')][string]$DashboardUpdate = 'Ask',
    [string]$ShownFolder                      # install.ps1 and rescan-hardware.ps1 read the files from a protected folder that they delete: where their copies are, for the messages
)
$ErrorActionPreference = 'Stop'
$scripts = Join-Path $PSScriptRoot 'scripts'
Import-Module (Join-Path $scripts 'Wtf.Common.psm1')
Import-Module (Join-Path $scripts 'Grafana.psm1')
Import-Module (Join-Path $scripts 'Wtf.Tui.psm1')

if (-not $DashboardPath) {
    $output = Get-DefaultOutputDirectory -Package (Get-WtfPackage) -ScriptRoot $PSScriptRoot
    $DashboardPath = @(Join-Path $output 'dashboard.json')
    $overview = Join-Path $output 'overview.json'
    if (Test-Path -LiteralPath $overview) { $DashboardPath += $overview }
    $case = Join-Path $output 'case-display.json'
    if (Test-Path -LiteralPath $case) { $DashboardPath += $case }
    $canvas = Join-Path $output 'canvas.json'
    if (Test-Path -LiteralPath $canvas) { $DashboardPath += $canvas }
}
$shown = { param([string]$file) if ($ShownFolder) { Join-Path $ShownFolder (Split-Path -Leaf $file) } else { $file } }
$manual = "Import it by hand instead: in Grafana, Dashboards > New > Import, and upload $(@($DashboardPath | ForEach-Object { & $shown $_ }) -join ' and ')."

if (-not $Connection) {
    $Connection = if ($Token) { New-GrafanaConnection -Url $GrafanaUrl -Token $Token } else { New-GrafanaConnection -Url $GrafanaUrl -Credential $Credential }
    $check = Test-GrafanaConnection $Connection -Datasource $Datasource
    if (-not $check.Ok) { throw "Nothing was sent to Grafana: $($check.Problems -join ' ') $manual" }
    Write-Host "Grafana $($check.Version): '$($check.Identity)' may create dashboards and use '$Datasource'" -ForegroundColor Green
}


$version = Get-WtfVersion
$ownFolders = -not $PSBoundParameters.ContainsKey('FolderUid')
if ($ownFolders) { $FolderUid = Initialize-GrafanaFolder $Connection }
$pcFolders = @{}
# Links only where Grafana is at the address given: behind a redirecting proxy (the Home Assistant add-on) the
# found root is for the API; a browser that signs in there breaks the add-on in Home Assistant (docs/installation.md).
$link = { param($uid) if ($Connection.Root -eq "$($Connection.Given)".TrimEnd('/')) { "$($Connection.Root)/d/$uid" } }
foreach ($path in $DashboardPath) {
    $dash = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    $state = Get-GrafanaDashboardState $Connection -Uid $dash.uid
    $place = $FolderUid
    $pc = if ($ownFolders -and $FolderUid) { Get-DashboardHost $dash }
    if ($pc) { if (-not $pcFolders[$pc]) { $pcFolders[$pc] = Initialize-GrafanaPcFolder $Connection -HostName $pc -ParentUid $FolderUid }; $place = $pcFolders[$pc] }
    $folder = Get-DashboardFolderTarget -State $state -Dashboard $dash -FolderUid $place
    $action = 'Replace'
    if ($state.Edited) {
        $action = Select-DashboardUpdate -Title $state.Title -EditedBy $state.LastBy -Version $state.Version -Choice $DashboardUpdate -NewVersion $version
    }
    switch ($action) {
        'Keep' {
            Write-Host "Kept '$($state.Title)' as edited in Grafana; the new dashboard is in $(& $shown $path)" -ForegroundColor Yellow
            [pscustomobject]@{ Uid = $dash.uid; Action = 'Kept'; Url = $null }
        }
        'Copy' {
            $copy = Publish-DashboardCopy $Connection -Dashboard $dash -FolderUid $folder -Version $version
            Write-Host "'$($state.Title)' was edited in Grafana, so it was left alone; the new one is '$($copy.title)'$(if (& $link $copy.uid) { ": $(& $link $copy.uid)" })" -ForegroundColor Yellow
            [pscustomobject]@{ Uid = $copy.uid; Action = 'Copied'; Url = (& $link $copy.uid) }
        }
        default {
            $null = Publish-GrafanaDashboard $Connection -Dashboard $dash -Version $version -FolderUid $folder -Overwrite
            $note = if ($state.Edited) { " (the edited one is version $($state.Version) in its history)" } elseif ($state.Exists) { ' (updated)' } else { '' }
            Write-Host "Sent '$($dash.title)'$note$(if (& $link $dash.uid) { " -> $(& $link $dash.uid)" })" -ForegroundColor Green
            [pscustomobject]@{ Uid = $dash.uid; Action = $(if ($state.Exists) { 'Replaced' } else { 'Created' }); Url = (& $link $dash.uid) }
        }
    }
}
