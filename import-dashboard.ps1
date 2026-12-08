<#
.SYNOPSIS
Imports (or overwrites) the generated dashboard into Grafana via its HTTP API.

.DESCRIPTION
Needs a Grafana service-account token with the Editor role
(Administration > Users and access > Service accounts > Add token).
The dashboard picks its InfluxDB datasource through the "InfluxDB" ($ds)
dropdown at the top, so no datasource mapping is needed at import. It opens on
the datasource named "PC Metrics" (change with New-Dashboard.ps1 -Datasource).

.EXAMPLE
.\import-dashboard.ps1 -GrafanaUrl http://grafana.local:3000 -Token (Read-Host -AsSecureString)
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$GrafanaUrl,
    [Parameter(Mandatory)][securestring]$Token,
    [string]$DashboardPath,                   # default: .\output\dashboard.json
    [string]$FolderUid
)
$ErrorActionPreference = 'Stop'
if (-not $DashboardPath) { $DashboardPath = Join-Path $PSScriptRoot 'output\dashboard.json' }
$tok = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($Token))
$dash = Get-Content $DashboardPath -Raw | ConvertFrom-Json
$dash.PSObject.Properties.Remove('id')
$body = [ordered]@{ dashboard = $dash; overwrite = $true; message = 'Imported by wintelefluxana' }
if ($FolderUid) { $body.folderUid = $FolderUid }
$json = $body | ConvertTo-Json -Depth 100
$r = Invoke-RestMethod -Method Post -Uri ($GrafanaUrl.TrimEnd('/') + '/api/dashboards/db') -ContentType 'application/json; charset=utf-8' `
    -Headers @{ Authorization = "Bearer $tok" } -Body ([Text.Encoding]::UTF8.GetBytes($json))
Write-Host "Imported '$($dash.title)' -> $($GrafanaUrl.TrimEnd('/'))$($r.url)" -ForegroundColor Green
