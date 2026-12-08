<#
.SYNOPSIS
Creates the InfluxDB database (or bucket) and the credentials wintelefluxana needs,
on InfluxDB 1.x, 2.x or 3.x. The version is detected automatically.

.DESCRIPTION
InfluxDB 1.x (admin user + password, when authentication is enabled):
  CREATE DATABASE "<db>"
  ALTER RETENTION POLICY "autogen" ON "<db>" DURATION <n>d   (only with -RetentionDays)
  CREATE USER "<telegraf user>" WITH PASSWORD '...'; GRANT WRITE ON "<db>"
  CREATE USER "<grafana user>"  WITH PASSWORD '...'; GRANT READ  ON "<db>"   (only with -GrafanaUser)
  Existing users are left alone unless -ResetPasswords is given; grants are always (re)applied.

InfluxDB 2.x (an operator or all-access token, -Organization):
  creates bucket "<db>" (retention -RetentionDays, 0 = forever), maps database "<db>" to it
  for InfluxQL (DBRP), and creates a WRITE token for Telegraf and a READ token for Grafana.

InfluxDB 3.x (an admin token):
  creates database "<db>" (retention -RetentionDays) and, unless -NoTokens, named tokens for
  Telegraf and Grafana. InfluxDB 3 Core only has admin tokens; on Enterprise you can replace
  them with database-scoped tokens later (influxdb3 create token --permission ...).

New tokens are printed once: copy them somewhere safe. Use -WhatIf to see what would be done.

.EXAMPLE
.\setup-influxdb.ps1 -InfluxUrl http://192.168.1.10:8086 -AdminUser admin -GrafanaUser grafana

.EXAMPLE
.\setup-influxdb.ps1 -InfluxUrl http://influx:8086 -Organization home      # 2.x, prompts for an operator token

.EXAMPLE
.\setup-influxdb.ps1 -InfluxUrl http://influx:8181                         # 3.x, prompts for the admin token
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$InfluxUrl,
    [ValidateSet('auto', '1', '2', '3')][string]$InfluxVersion = 'auto',
    [string]$Database = 'pcmetrics',
    [int]$RetentionDays = 0,
    # 1.x
    [string]$AdminUser,
    [securestring]$AdminPassword,
    [string]$TelegrafUser = 'telegraf',
    [securestring]$TelegrafPassword,
    [string]$GrafanaUser,
    [securestring]$GrafanaPassword,
    [switch]$ResetPasswords,
    # 2.x / 3.x
    [securestring]$AdminToken,
    [string]$Organization,
    [switch]$NoTokens
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'scripts\Influx.psm1') -Force
function Plain([securestring]$s) { if (-not $s) { return '' }; [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)) }
function QId([string]$s) { '"' + ($s -replace '\\', '\\' -replace '"', '\"') + '"' }
function QStr([string]$s) { "'" + ($s -replace '\\', '\\' -replace "'", "\'") + "'" }
function Done([string]$m)   { Write-Host "  ok     : $m" -ForegroundColor Green }
function Exists([string]$m) { Write-Host "  exists : $m" -ForegroundColor Yellow }
$Base = $InfluxUrl.TrimEnd('/')

$ver = Get-InfluxVersion -Url $InfluxUrl
$major = if ($InfluxVersion -ne 'auto') { [int]$InfluxVersion } else { $ver.Major }
if (-not $major) { throw "Could not detect the InfluxDB version at $InfluxUrl ($($ver.Product)). Pass -InfluxVersion 1, 2 or 3." }
Write-Host "InfluxDB $major.x at $InfluxUrl$(if ($ver.Version -and $ver.Version -ne '3.x') { " (version $($ver.Version))" })"

# ====================================================================== 1.x
if ($major -eq 1) {
    if ($AdminUser -and -not $AdminPassword -and -not $WhatIfPreference) { $AdminPassword = Read-Host "InfluxDB admin password for '$AdminUser'" -AsSecureString }
    if (-not $TelegrafPassword -and -not $WhatIfPreference) { $TelegrafPassword = Read-Host "New password for InfluxDB user '$TelegrafUser'" -AsSecureString }
    if ($GrafanaUser -and -not $GrafanaPassword -and -not $WhatIfPreference) { $GrafanaPassword = Read-Host "New password for InfluxDB user '$GrafanaUser'" -AsSecureString }
    $adminHeaders = New-InfluxHeaders -Major 1 -Username $AdminUser -Password (Plain $AdminPassword)

    function Invoke-Admin([string]$stmt, [string]$display = $stmt, [switch]$AllowExists) {
        if (-not $PSCmdlet.ShouldProcess($InfluxUrl, $display)) { return }
        try {
            $null = Invoke-InfluxQL -Url $InfluxUrl -Query $stmt -Headers $adminHeaders -Post -TimeoutSec 15
            Done $display
        } catch {
            if ($AllowExists -and "$_" -match 'already exists') { Exists $display; return 'exists' }
            $e = Get-HttpErrorText $_
            if ($e.Code -eq 401) { throw 'InfluxDB returned 401: authentication is enabled - pass -AdminUser/-AdminPassword of an admin account.' }
            if ($e.Code -eq 403) { throw "InfluxDB returned 403: '$AdminUser' is not an admin." }
            throw "Failed: $display -> $_"
        }
    }

    Invoke-Admin "CREATE DATABASE $(QId $Database)"
    if ($RetentionDays -gt 0) { Invoke-Admin "ALTER RETENTION POLICY ""autogen"" ON $(QId $Database) DURATION $($RetentionDays)d SHARD DURATION 1d" }
    $users = @(@{ Name = $TelegrafUser; Pw = $TelegrafPassword; Grant = 'WRITE' })
    if ($GrafanaUser) { $users += @{ Name = $GrafanaUser; Pw = $GrafanaPassword; Grant = 'READ' } }
    foreach ($u in $users) {
        $pw = Plain $u.Pw
        $res = Invoke-Admin "CREATE USER $(QId $u.Name) WITH PASSWORD $(QStr $pw)" "CREATE USER $(QId $u.Name) WITH PASSWORD '********'" -AllowExists
        if ($res -eq 'exists' -and $ResetPasswords) { Invoke-Admin "SET PASSWORD FOR $(QId $u.Name) = $(QStr $pw)" "SET PASSWORD FOR $(QId $u.Name) = '********'" }
        Invoke-Admin "GRANT $($u.Grant) ON $(QId $Database) TO $(QId $u.Name)"
    }
    Write-Host ''
    Write-Host "Next: .\install.ps1 -InfluxUrl $InfluxUrl -Database $Database -Username $TelegrafUser"
    Write-Host "Grafana datasource: InfluxDB, query language InfluxQL, URL $InfluxUrl, database $Database$(if ($GrafanaUser) { ", user $GrafanaUser" })"
    return
}

# ====================================================================== 2.x / 3.x
if (-not $AdminToken -and -not $WhatIfPreference) {
    $AdminToken = Read-Host $(if ($major -eq 2) { 'InfluxDB 2.x operator or all-access token' } else { 'InfluxDB 3.x admin token' }) -AsSecureString
}
$H = New-InfluxHeaders -Major $major -Token $(if ($AdminToken) { Plain $AdminToken } else { 'whatif' })
function Api([string]$method, [string]$path, $body = $null) {
    $p = @{ Method = $method; Uri = $Base + $path; Headers = $H; TimeoutSec = 15 }
    if ($null -ne $body) { $p.ContentType = 'application/json'; $p.Body = ($body | ConvertTo-Json -Depth 10 -Compress) }
    try { Invoke-RestMethod @p }
    catch {
        $e = Get-HttpErrorText $_
        if ($e.Code -eq 401) { throw "InfluxDB rejected the token (401): $($e.Message)" }
        if ($e.Code -eq 403) { throw "The token is not allowed to do this (403): $($e.Message). Use an operator/all-access (2.x) or admin (3.x) token." }
        throw [Exception]::new("HTTP $($e.Code): $($e.Message)")
    }
}
$newTokens = [ordered]@{}

if ($major -eq 2) {
    if (-not $Organization) { $Organization = Read-Host 'InfluxDB 2.x organization name' }
    $org = $null
    if ($WhatIfPreference) { $org = @{ id = '<org id>' } }
    else {
        try { $org = (Api GET "/api/v2/orgs?org=$([uri]::EscapeDataString($Organization))").orgs | Select-Object -First 1 }
        catch { if ("$_" -notmatch '^HTTP 404') { throw } }
    }
    if (-not $org) { throw "Organization '$Organization' not found." }

    $bucket = $null
    if (-not $WhatIfPreference) {
        try { $bucket = (Api GET "/api/v2/buckets?orgID=$($org.id)&name=$([uri]::EscapeDataString($Database))").buckets | Select-Object -First 1 }
        catch { if ("$_" -notmatch '^HTTP 404') { throw } }      # 2.x answers 404 for a bucket name that doesn't exist
    }
    if ($bucket) { Exists "bucket '$Database'" }
    elseif ($PSCmdlet.ShouldProcess($InfluxUrl, "create bucket '$Database' (retention $(if ($RetentionDays) { "$RetentionDays days" } else { 'forever' }))")) {
        $rules = @(); if ($RetentionDays -gt 0) { $rules = @(@{ type = 'expire'; everySeconds = $RetentionDays * 86400 }) }
        $bucket = Api POST '/api/v2/buckets' @{ orgID = $org.id; name = $Database; retentionRules = $rules }
        Done "bucket '$Database'"
    }

    if ($bucket) {
        $maps = @((Api GET "/api/v2/dbrps?orgID=$($org.id)&db=$([uri]::EscapeDataString($Database))").content | Where-Object { -not $_.virtual })
        if ($maps) { Exists "InfluxQL mapping for database '$Database'" }
        elseif ($PSCmdlet.ShouldProcess($InfluxUrl, "map database '$Database' to bucket '$Database' for InfluxQL")) {
            $null = Api POST '/api/v2/dbrps' @{ orgID = $org.id; bucketID = $bucket.id; database = $Database; retention_policy = 'autogen'; default = $true }
            Done "InfluxQL mapping: database '$Database' -> bucket '$Database'"
        }
        if (-not $NoTokens) {
            foreach ($t in @(@{ Who = 'telegraf'; Action = 'write' }, @{ Who = 'grafana'; Action = 'read' })) {
                $desc = "wintelefluxana $($t.Who) ($($t.Action) $Database)"
                if ($PSCmdlet.ShouldProcess($InfluxUrl, "create token '$desc'")) {
                    $a = Api POST '/api/v2/authorizations' @{ orgID = $org.id; description = $desc
                        permissions = @(@{ action = $t.Action; resource = @{ type = 'buckets'; id = $bucket.id; orgID = $org.id } }) }
                    $newTokens[$desc] = $a.token; Done "token '$desc'"
                }
            }
        }
    }
} else {
    if ($PSCmdlet.ShouldProcess($InfluxUrl, "create database '$Database'")) {
        $body = @{ db = $Database }; if ($RetentionDays -gt 0) { $body.retention_period = "$($RetentionDays)d" }
        try { $null = Api POST '/api/v3/configure/database' $body; Done "database '$Database'" }
        catch { if ("$_" -match 'HTTP 409') { Exists "database '$Database'" } else { throw } }
    }
    if (-not $NoTokens) {
        Write-Warning 'InfluxDB 3 Core only has admin tokens: these have full access. On Enterprise you can replace them with database-scoped tokens.'
        foreach ($who in 'telegraf', 'grafana') {
            $name = "wintelefluxana-$who"
            if ($PSCmdlet.ShouldProcess($InfluxUrl, "create named admin token '$name'")) {
                try { $a = Api POST '/api/v3/configure/token/named_admin' @{ token_name = $name }; $newTokens[$name] = $a.token; Done "token '$name'" }
                catch { if ("$_" -match 'HTTP 409') { Exists "token '$name' (its value can't be shown again: delete it with 'influxdb3 delete token --token-name $name' to recreate)" } else { throw } }
            }
        }
    }
}

Write-Host ''
if ($newTokens.Count) {
    Write-Host 'New tokens (shown only once - store them now):' -ForegroundColor Cyan
    foreach ($k in $newTokens.Keys) { Write-Host "  $k"; Write-Host "    $($newTokens[$k])" }
    Write-Host ''
}
$orgArg = if ($major -eq 2) { " -Organization $Organization" } else { '' }
Write-Host "Next: .\install.ps1 -InfluxUrl $InfluxUrl -Database $Database$orgArg   (enter the telegraf token when asked)"
Write-Host "Grafana datasource: InfluxDB, query language InfluxQL, URL $InfluxUrl, database $Database,"
Write-Host "  and a custom HTTP header 'Authorization' with value 'Token <grafana token>' (leave user/password empty)."
