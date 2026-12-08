<#
.SYNOPSIS
Creates the InfluxDB 1.x database and users for wintelefluxana.

.DESCRIPTION
Runs, via the InfluxDB HTTP API:
  CREATE DATABASE "<db>"
  ALTER RETENTION POLICY "autogen" ON "<db>" DURATION <n>d   (only with -RetentionDays)
  CREATE USER "<telegraf user>" WITH PASSWORD '...'; GRANT WRITE ON "<db>"
  CREATE USER "<grafana user>"  WITH PASSWORD '...'; GRANT READ  ON "<db>"   (only with -GrafanaUser)

Needs an InfluxDB admin account when authentication is enabled. Existing users
are left alone unless -ResetPasswords is given; grants are always (re)applied.
Use -WhatIf to print the statements without running them.

InfluxDB 2.x/3.x are not covered: create a bucket + token there, or use the
2.x v1-compatibility API (DBRP mapping + v1 auth) and point install.ps1 at it.

.EXAMPLE
.\setup-influxdb.ps1 -InfluxUrl http://192.168.1.10:8086 -AdminUser admin -GrafanaUser grafana
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$InfluxUrl,
    [string]$AdminUser,
    [securestring]$AdminPassword,
    [string]$Database = 'pcmetrics',
    [string]$TelegrafUser = 'telegraf',
    [securestring]$TelegrafPassword,
    [string]$GrafanaUser,
    [securestring]$GrafanaPassword,
    [int]$RetentionDays = 0,
    [switch]$ResetPasswords
)
$ErrorActionPreference = 'Stop'
function Plain([securestring]$s) { if (-not $s) { return '' }; [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)) }
function QId([string]$s) { '"' + ($s -replace '\\', '\\' -replace '"', '\"') + '"' }
function QStr([string]$s) { "'" + ($s -replace '\\', '\\' -replace "'", "\'") + "'" }

if ($AdminUser -and -not $AdminPassword -and -not $WhatIfPreference) { $AdminPassword = Read-Host "InfluxDB admin password for '$AdminUser'" -AsSecureString }
if (-not $TelegrafPassword -and -not $WhatIfPreference) { $TelegrafPassword = Read-Host "New password for InfluxDB user '$TelegrafUser'" -AsSecureString }
if ($GrafanaUser -and -not $GrafanaPassword -and -not $WhatIfPreference) { $GrafanaPassword = Read-Host "New password for InfluxDB user '$GrafanaUser'" -AsSecureString }

function Invoke-InfluxQL([string]$stmt, [string]$display = $stmt, [switch]$AllowExists) {
    if (-not $PSCmdlet.ShouldProcess($InfluxUrl, $display)) { return }
    $h = @{}
    if ($AdminUser) { $h.Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${AdminUser}:$(Plain $AdminPassword)")) }
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Method Post -Uri ($InfluxUrl.TrimEnd('/') + '/query') -Headers $h -Body @{ q = $stmt } -TimeoutSec 15
        $res = ($r.Content | ConvertFrom-Json).results[0]
        if ($res.error) {
            if ($AllowExists -and $res.error -match 'already exists') { Write-Host "  exists : $display" -ForegroundColor Yellow; return 'exists' }
            throw $res.error
        }
        Write-Host "  ok     : $display" -ForegroundColor Green
    } catch {
        $code = $_.Exception.Response.StatusCode.value__
        if ($code -eq 401) { throw 'InfluxDB returned 401: authentication is enabled - pass -AdminUser/-AdminPassword of an admin account.' }
        if ($code -eq 403) { throw "InfluxDB returned 403: '$AdminUser' is not an admin." }
        throw "Failed: $display -> $_"
    }
}

Write-Host "InfluxDB $InfluxUrl, database '$Database'"
Invoke-InfluxQL "CREATE DATABASE $(QId $Database)"
if ($RetentionDays -gt 0) { Invoke-InfluxQL "ALTER RETENTION POLICY ""autogen"" ON $(QId $Database) DURATION $($RetentionDays)d SHARD DURATION 1d" }

$users = @(@{ Name = $TelegrafUser; Pw = $TelegrafPassword; Grant = 'WRITE' })
if ($GrafanaUser) { $users += @{ Name = $GrafanaUser; Pw = $GrafanaPassword; Grant = 'READ' } }
foreach ($u in $users) {
    $pw = Plain $u.Pw
    $res = Invoke-InfluxQL "CREATE USER $(QId $u.Name) WITH PASSWORD $(QStr $pw)" "CREATE USER $(QId $u.Name) WITH PASSWORD '********'" -AllowExists
    if ($res -eq 'exists' -and $ResetPasswords) { Invoke-InfluxQL "SET PASSWORD FOR $(QId $u.Name) = $(QStr $pw)" "SET PASSWORD FOR $(QId $u.Name) = '********'" }
    Invoke-InfluxQL "GRANT $($u.Grant) ON $(QId $Database) TO $(QId $u.Name)"
}
Write-Host ''
Write-Host "Next: .\install.ps1 -InfluxUrl $InfluxUrl -Database $Database -Username $TelegrafUser"
if ($GrafanaUser) { Write-Host "Grafana datasource: InfluxDB, query language InfluxQL, URL $InfluxUrl, database $Database, user $GrafanaUser" }
