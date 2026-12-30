# Shared InfluxDB helpers for wintelefluxana: version detection, auth headers, InfluxQL
# queries and test writes across InfluxDB 1.x, 2.x and 3.x.
#
#   1.x : username/password (HTTP basic auth), /query and /write?db=
#   2.x : API token + organization; data in a bucket. InfluxQL via /query?db=<bucket>
#         (2.x creates the database->bucket (DBRP) mapping automatically for a bucket of that name)
#   3.x : API token; data in a database. InfluxQL via /query?db=<database>

# Connect-WtfInflux uses the manifest/secret helpers and the console check.
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')
$ProgressPreference = 'SilentlyContinue'   # module functions do not see the caller's setting (see Wtf.Common.psm1)
Import-Module (Join-Path $PSScriptRoot 'Wtf.Tui.psm1')

function Get-InfluxVersion {
    <# Returns @{ Major = 1|2|3|0; Version = '...'; Product = '...' }. Major 0 = could not tell. #>
    param([Parameter(Mandatory)][string]$Url, [hashtable]$Headers = @{})
    $uri = $Url.TrimEnd('/') + '/ping'
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Uri $uri -Headers $Headers -TimeoutSec 10
        $v = "$($r.Headers['X-Influxdb-Version'])"; $build = "$($r.Headers['X-Influxdb-Build'])"
        if (-not $v -and $r.Content -match '"version"\s*:\s*"([^"]+)"') { $v = $Matches[1] }
        if ($v -match '^v?(\d+)\.') { return @{ Major = [int]$Matches[1]; Version = $v.TrimStart('v'); Product = $build } }
        return @{ Major = 0; Version = $v; Product = $build }
    } catch {
        $resp = $_.Exception.Response
        if (-not $resp) { throw "Cannot reach InfluxDB at $uri : $($_.Exception.Message)" }
        $code = [int]$resp.StatusCode
        # InfluxDB 3 requires a token even for /ping; it answers 401 with a cluster-uuid header.
        if ($code -eq 401 -and ($resp.Headers['cluster-uuid'] -or "$($_.ErrorDetails.Message)" -match 'not authenticated')) {
            return @{ Major = 3; Version = '3.x'; Product = 'InfluxDB 3 (token required to read the exact version)' }
        }
        if ($code -eq 401) { return @{ Major = 0; Version = ''; Product = '/ping requires authentication' } }
        throw "InfluxDB at $uri answered HTTP $code"
    }
}

function New-InfluxHeaders {
    <# Auth headers: basic auth for 1.x (when a username is given), "Token" for 2.x/3.x. #>
    # The header itself must carry the plain secret; callers keep it as SecureString until here.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', '')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingUsernameAndPasswordParams', '')]
    param([int]$Major, [string]$Username, [string]$Password, [string]$Token)
    if ($Major -ge 2) {
        if (-not $Token) { throw "InfluxDB $Major.x needs an API token (-Token)." }
        return @{ Authorization = "Token $Token" }
    }
    if ($Username) { return @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${Username}:$Password")) } }
    @{}
}

function Invoke-InfluxQL {
    <# Runs one InfluxQL statement against /query and returns results[0]; throws on errors. #>
    param([Parameter(Mandatory)][string]$Url, [string]$Database, [Parameter(Mandatory)][string]$Query, [hashtable]$Headers = @{}, [switch]$Post, [int]$TimeoutSec = 60)
    $uri = $Url.TrimEnd('/') + '/query'
    if ($Post) {
        $body = @{ q = $Query }; if ($Database) { $body.db = $Database }
        $r = Invoke-WebRequest -UseBasicParsing -Method Post -Uri $uri -Headers $Headers -Body $body -TimeoutSec $TimeoutSec
    } else {
        $qs = "?q=$([uri]::EscapeDataString($Query))"; if ($Database) { $qs += "&db=$([uri]::EscapeDataString($Database))" }
        $r = Invoke-WebRequest -UseBasicParsing -Uri ($uri + $qs) -Headers $Headers -TimeoutSec $TimeoutSec
    }
    $res = ($r.Content | ConvertFrom-Json).results[0]
    if ($res.error) { throw $res.error }
    $res
}

function Get-InfluxQLColumn {
    <# One column of the first series of an Invoke-InfluxQL result; nothing when the result has no series (e.g. SHOW DATABASES on a fresh server). #>
    param($Result, [int]$Column = 0)
    if ($null -eq $Result -or -not $Result.PSObject.Properties['series'] -or -not $Result.series) { return }
    $s = @($Result.series)[0]
    if (-not $s.PSObject.Properties['values'] -or -not $s.values) { return }
    foreach ($row in $s.values) { $row[$Column] }
}

function Invoke-InfluxWrite {
    <# Writes line protocol the same way Telegraf will for this version (v1 /write or v2 /api/v2/write). #>
    param([Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][int]$Major, [Parameter(Mandatory)][string]$Database,
          [string]$Organization, [Parameter(Mandatory)][string]$Lines, [hashtable]$Headers = @{})
    $db = [uri]::EscapeDataString($Database)
    $path = switch ($Major) {
        2       { "/api/v2/write?org=$([uri]::EscapeDataString($Organization))&bucket=$db&precision=ns" }
        3       { "/api/v2/write?bucket=$db&precision=ns" }
        default { "/write?db=$db" }
    }
    # Send bytes: Windows PowerShell 5.1 would otherwise encode a string body as ISO-8859-1.
    $null = Invoke-WebRequest -UseBasicParsing -Method Post -Uri ($Url.TrimEnd('/') + $path) -Headers $Headers -ContentType 'text/plain; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($Lines)) -TimeoutSec 15
}

function Get-HttpErrorText($err) {
    <# Status code + server message from a failed Invoke-WebRequest. #>
    $code = if ($err.Exception.Response) { [int]$err.Exception.Response.StatusCode } else { 0 }
    $msg = "$($err.ErrorDetails.Message)"
    try { $j = $msg | ConvertFrom-Json; if ($j.message) { $msg = $j.message } elseif ($j.error) { $msg = $j.error } } catch { Write-Verbose 'Error body is not JSON; using it as is.' }
    @{ Code = $code; Message = $(if ($msg) { $msg } else { $err.Exception.Message }) }
}

function ConvertTo-InfluxQLString {
    <# Quotes a value as an InfluxQL string literal: 'it''s' -> 'it\'s'. #>
    param([AllowEmptyString()][string]$Value)
    "'" + $Value.Replace('\', '\\').Replace("'", "\'") + "'"
}

function ConvertTo-LineProtocol {
    <#
    .SYNOPSIS
    One line of InfluxDB line protocol. Tags and fields are escaped as the protocol requires;
    empty tag values are left out (InfluxDB rejects them). Integers get the "i" suffix, booleans
    become true/false, strings are quoted. Timestamp: DateTime (UTC is used) or omitted (= server time).
    #>
    param([Parameter(Mandatory)][string]$Measurement, [System.Collections.IDictionary]$Tags = @{},
          [Parameter(Mandatory)][System.Collections.IDictionary]$Fields, $Timestamp)
    $escM = { param($s) ($s -replace '([, ])', '\$1') }
    $escK = { param($s) ($s -replace '([,= ])', '\$1') }
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append((& $escM $Measurement))
    foreach ($k in ($Tags.Keys | Sort-Object)) {
        $v = "$($Tags[$k])"; if ($v -eq '') { continue }
        $v = $v -replace "[\r\n]+", ' '
        [void]$sb.Append(',').Append((& $escK $k)).Append('=').Append((& $escK $v))
    }
    $parts = foreach ($k in ($Fields.Keys | Sort-Object)) {
        $v = $Fields[$k]
        if ($null -eq $v) { continue }
        $val = if ($v -is [bool]) { if ($v) { 'true' } else { 'false' } }
               elseif ($v -is [int] -or $v -is [long] -or $v -is [int16] -or $v -is [byte]) { "$($v)i" }
               elseif ($v -is [double] -or $v -is [single] -or $v -is [decimal]) {
                   if ([double]::IsNaN([double]$v) -or [double]::IsInfinity([double]$v)) { continue }
                   ([double]$v).ToString('R', [Globalization.CultureInfo]::InvariantCulture) }
               else { '"' + ("$v".Replace('\', '\\').Replace('"', '\"')) + '"' }
        (& $escK $k) + '=' + $val
    }
    if (-not @($parts).Count) { throw "Line protocol for $Measurement needs at least one field." }
    [void]$sb.Append(' ').Append((@($parts) -join ','))
    if ($null -ne $Timestamp) {
        $utc = ([datetime]$Timestamp).ToUniversalTime()
        $ns = ($utc.Ticks - 621355968000000000) * 100     # ticks since 1970-01-01 UTC, in ns
        [void]$sb.Append(' ').Append($ns)
    }
    $sb.ToString()
}

function Connect-WtfInflux {
    <#
    .SYNOPSIS
    Resolves how to reach the InfluxDB this PC reports to. Anything not passed comes from the install
    manifest; the credential from the installed telegraf.conf (needs an elevated shell), else a prompt
    when someone is at the console. Returns @{ Url; Major; Database; Organization; Headers; Host }.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingUsernameAndPasswordParams', '')]
    param([string]$InfluxUrl, [ValidateSet('auto', '1', '2', '3')][string]$InfluxVersion = 'auto', [string]$Database, [string]$Organization,
          [string]$Username, [securestring]$Password, [securestring]$Token, [string]$DataRoot = (Join-Path $env:ProgramData 'wintelefluxana'))
    $m = $null
    try { $m = Read-WtfManifest -Path (Get-WtfManifestPath -DataRoot $DataRoot) } catch { Write-Verbose "No readable install manifest: $_" }
    $s = if ($m) { $m.settings } else { $null }
    if (-not $InfluxUrl) {
        if ($s -and $s.influxUrl) { $InfluxUrl = $s.influxUrl }
        elseif ($m -and $m.mode -eq 'local') { $InfluxUrl = 'http://127.0.0.1:8086' }
        else { throw 'Pass -InfluxUrl (no wintelefluxana install found on this PC to take it from).' }
    }
    $InfluxUrl = Protect-Url $InfluxUrl
    if (-not $Database) { $Database = if ($s -and $s.database) { $s.database } else { 'pcmetrics' } }
    if (-not $Organization -and $s -and $s.organization) { $Organization = $s.organization }
    $major = 0
    if ($InfluxVersion -ne 'auto') { $major = [int]$InfluxVersion }
    elseif ($s -and "$($s.influxVersion)" -match '^[123]$') { $major = [int]$s.influxVersion }
    else { $major = (Get-InfluxVersion -Url $InfluxUrl).Major; if (-not $major) { throw "Could not detect the InfluxDB version at $InfluxUrl; pass -InfluxVersion." } }
    $plainPw = ''; $plainTk = ''
    if ($Password) { $plainPw = ConvertFrom-SecureStringPlain $Password }
    if ($Token) { $plainTk = ConvertFrom-SecureStringPlain $Token }
    if (-not $plainPw -and -not $plainTk -and $m -and $m.paths -and $m.paths.dataDir) {
        $conf = Join-Path $m.paths.dataDir 'telegraf.conf'
        try { $sec = Get-TelegrafSecret -ConfigPath $conf; if ($sec) { if ($sec.Kind -eq 'token') { $plainTk = $sec.Value } else { $plainPw = $sec.Value } } }
        catch { Write-Verbose "Cannot read $conf (run elevated to re-use the installed credential): $_" }
    }
    if ($major -eq 1 -and -not $Username -and $s -and $s.username -and ($plainPw -or $Password)) { $Username = $s.username }
    $local = $InfluxUrl -match '^https?://(127\.0\.0\.1|localhost)[:/]'
    if ($major -ge 2 -and -not $plainTk) {
        if (-not (Test-TuiAvailable)) { throw 'Pass -Token (or run elevated to re-use the installed token).' }
        $plainTk = ConvertFrom-SecureStringPlain (Read-Host "InfluxDB $major.x token" -AsSecureString)
    }
    if ($major -eq 1 -and -not $plainPw -and -not $local) {
        if (-not $Username -and $s) { $Username = $s.username }
        if ($Username) {
            if (-not (Test-TuiAvailable)) { throw "Pass -Password for '$Username' (or run elevated to re-use the installed password)." }
            $plainPw = ConvertFrom-SecureStringPlain (Read-Host "InfluxDB password for '$Username'" -AsSecureString)
        }
    }
    if ($major -eq 1 -and -not $plainPw -and $local -and $s -and $s.username) {
        # -Local since 1.1.0: InfluxDB has authentication on; the account is in files only administrators can read.
        throw "The local InfluxDB needs signing in. Run this from an elevated PowerShell (the installed credential is readable by administrators only), or pass -Username and -Password."
    }
    $h = if ($major -ge 2) { New-InfluxHeaders -Major $major -Token $plainTk } else { New-InfluxHeaders -Major 1 -Username $Username -Password $plainPw }
    [pscustomobject]@{ Url = $InfluxUrl; Major = $major; Database = $Database; Organization = $Organization; Headers = $h; Host = $env:COMPUTERNAME }
}

function Invoke-WtfQuery {
    <# InfluxQL against a Connect-WtfInflux connection; returns results[0]. -Post for a statement that changes something (DELETE). #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$Query, [switch]$Post)
    Invoke-InfluxQL -Url $Connection.Url -Database $Connection.Database -Query $Query -Headers $Connection.Headers -Post:$Post
}

function Write-WtfPoint {
    <# Writes line protocol through a Connect-WtfInflux connection. #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string[]]$Lines)
    Invoke-InfluxWrite -Url $Connection.Url -Major $Connection.Major -Database $Connection.Database -Organization $Connection.Organization `
        -Headers $Connection.Headers -Lines ($Lines -join "`n")
}

function ConvertFrom-InfluxSeries {
    <# Flattens an InfluxQL result into objects: one per row, with the series' tags as properties. #>
    param($Result)
    foreach ($s in @($Result.series)) {
        if (-not $s) { continue }
        foreach ($row in @($s.values)) {
            $o = [ordered]@{}
            if ($s.tags) { foreach ($p in $s.tags.PSObject.Properties) { $o[$p.Name] = $p.Value } }
            for ($i = 0; $i -lt $s.columns.Count; $i++) { $o[$s.columns[$i]] = $row[$i] }
            [pscustomobject]$o
        }
    }
}

Export-ModuleMember -Function Get-InfluxVersion, New-InfluxHeaders, Invoke-InfluxQL, Get-InfluxQLColumn, Invoke-InfluxWrite, Get-HttpErrorText,
    ConvertTo-InfluxQLString, ConvertTo-LineProtocol, Connect-WtfInflux, Invoke-WtfQuery, Write-WtfPoint, ConvertFrom-InfluxSeries
