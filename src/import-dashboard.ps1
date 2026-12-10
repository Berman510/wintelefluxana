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
    [string[]]$DashboardPath,                 # default: .\output\dashboard.json and, if there, .\output\case-display.json
    [string]$FolderUid,                       # for a new dashboard; an existing one stays in its folder
    [string]$Datasource = 'PC Metrics',
    [ValidateSet('Ask', 'Keep', 'Copy', 'Replace')][string]$DashboardUpdate = 'Ask'
)
$ErrorActionPreference = 'Stop'
$scripts = Join-Path $PSScriptRoot 'scripts'
Import-Module (Join-Path $scripts 'Wtf.Common.psm1')
Import-Module (Join-Path $scripts 'Grafana.psm1')
Import-Module (Join-Path $scripts 'Wtf.Tui.psm1')

if (-not $DashboardPath) {
    $DashboardPath = @(Join-Path $PSScriptRoot 'output\dashboard.json')
    $case = Join-Path $PSScriptRoot 'output\case-display.json'
    if (Test-Path -LiteralPath $case) { $DashboardPath += $case }
}
$manual = "Import it by hand instead: in Grafana, Dashboards > New > Import, and upload $($DashboardPath -join ' and ')."

if (-not $Connection) {
    $Connection = if ($Token) { New-GrafanaConnection -Url $GrafanaUrl -Token $Token } else { New-GrafanaConnection -Url $GrafanaUrl -Credential $Credential }
    $check = Test-GrafanaConnection $Connection -Datasource $Datasource
    if (-not $check.Ok) { throw "Nothing was sent to Grafana: $($check.Problems -join ' ') $manual" }
    Write-Host "Grafana $($check.Version): '$($check.Identity)' may create dashboards and use '$Datasource'" -ForegroundColor Green
}
if ($DashboardUpdate -eq 'Ask' -and -not (Test-TuiAvailable)) { $DashboardUpdate = 'Copy' }

$version = Get-WtfVersion
# Links only where Grafana is at the address given: behind a redirecting proxy (the Home Assistant add-on) the
# found root is for the API; a browser that signs in there breaks the add-on in Home Assistant (docs/installation.md).
$link = { param($uid) if ($Connection.Root -eq "$($Connection.Given)".TrimEnd('/')) { "$($Connection.Root)/d/$uid" } }
foreach ($path in $DashboardPath) {
    $dash = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    $state = Get-GrafanaDashboardState $Connection -Uid $dash.uid
    $folder = if ($state.Exists) { $state.FolderUid } else { $FolderUid }
    $action = 'Replace'
    if ($state.Edited) {
        $action = $DashboardUpdate
        if ($action -eq 'Ask') {
            $who = if ($state.LastBy) { " by $($state.LastBy)" } else { '' }
            $i = Read-TuiMenu -Title "'$($state.Title)' was edited in Grafana$who (version $($state.Version)). The new one from wintelefluxana ${version}:" -Default 0 -Options @(
                @{ Label = 'Add it as a separate dashboard'; Description = 'yours stays as it is; compare them, then delete one' },
                @{ Label = 'Keep mine'; Description = 'the new dashboard is not sent (output folder has it)' },
                @{ Label = 'Replace mine'; Description = "yours stays in Grafana's version history (version $($state.Version))" })
            $action = @('Copy', 'Keep', 'Replace')[$(if ($null -eq $i) { 1 } else { $i })]
        }
    }
    switch ($action) {
        'Keep' {
            Write-Host "Kept '$($state.Title)' as edited in Grafana; the new dashboard is in $path" -ForegroundColor Yellow
            [pscustomobject]@{ Uid = $dash.uid; Action = 'Kept'; Url = $null }
        }
        'Copy' {
            $copy = $dash | ConvertTo-Json -Depth 100 | ConvertFrom-Json
            $copy.uid = "$($dash.uid)-new"
            $copy.title = "$($dash.title) (wintelefluxana $version)"
            $null = Publish-GrafanaDashboard $Connection -Dashboard $copy -Version $version -FolderUid $folder -Overwrite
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
