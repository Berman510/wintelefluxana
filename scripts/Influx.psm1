# Shared InfluxDB helpers for wintelefluxana: version detection, auth headers, InfluxQL
# queries and test writes across InfluxDB 1.x, 2.x and 3.x.
#
#   1.x : username/password (HTTP basic auth), /query and /write?db=
#   2.x : API token + organization; data in a bucket. InfluxQL via /query?db=<bucket>
#         (2.x creates the database->bucket (DBRP) mapping automatically for a bucket of that name)
#   3.x : API token; data in a database. InfluxQL via /query?db=<database>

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
    $null = Invoke-WebRequest -UseBasicParsing -Method Post -Uri ($Url.TrimEnd('/') + $path) -Headers $Headers -Body $Lines -TimeoutSec 15
}

function Get-HttpErrorText($err) {
    <# Status code + server message from a failed Invoke-WebRequest. #>
    $code = if ($err.Exception.Response) { [int]$err.Exception.Response.StatusCode } else { 0 }
    $msg = "$($err.ErrorDetails.Message)"
    try { $j = $msg | ConvertFrom-Json; if ($j.message) { $msg = $j.message } elseif ($j.error) { $msg = $j.error } } catch { Write-Verbose 'Error body is not JSON; using it as is.' }
    @{ Code = $code; Message = $(if ($msg) { $msg } else { $err.Exception.Message }) }
}

Export-ModuleMember -Function Get-InfluxVersion, New-InfluxHeaders, Invoke-InfluxQL, Invoke-InfluxWrite, Get-HttpErrorText
