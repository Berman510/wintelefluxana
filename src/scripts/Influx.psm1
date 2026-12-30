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

function Invoke-InfluxRequest {
    <#
    .SYNOPSIS
    One request to InfluxDB (-Request: the parameters of Invoke-WebRequest); a redirect is refused, naming where it leads.
    PowerShell leaves the Authorization header out of a redirected request, but sends the body along (307, 308), to any
    server: readings, or a statement with a password in it. InfluxDB itself never redirects.
    -Rest: the answer's JSON, parsed, as Invoke-RestMethod gives it (which cannot say that it was redirected).
    #>
    param([Parameter(Mandatory)][hashtable]$Request, [switch]$Rest)
    $r = $null; $errs = $null; $location = $null
    # Windows PowerShell returns a redirect (and writes an error for some); PowerShell 7 throws, as both do for any other failure.
    try { $r = Invoke-WebRequest @Request -UseBasicParsing -MaximumRedirection 0 -ErrorAction SilentlyContinue -ErrorVariable errs }
    catch {
        $resp = $_.Exception.Response
        if (-not $resp -or [int]$resp.StatusCode -lt 300 -or [int]$resp.StatusCode -ge 400) { throw }
        $location = if ($resp.Headers -is [Net.WebHeaderCollection]) { "$($resp.Headers['Location'])" } else { "$($resp.Headers.Location)" }
    }
    if ($r -and [int]$r.StatusCode -ge 300) { $location = "$($r.Headers['Location'])" }
    if ($null -eq $location) {      # no redirect
        if (@($errs).Count) { throw $errs[0] }
        if (-not $Rest) { return $r }
        $text = "$($r.Content)"
        if ($text.Trim()) { try { return $text | ConvertFrom-Json } catch { return $text } }
        return
    }
    throw (New-InfluxRedirectError -Uri "$($Request.Uri)" -Location $location)
}

function New-InfluxRedirectError([Parameter(Mandatory)][uri]$Uri, [string]$Location) {
    # The error for an answer from $Uri that redirects to $Location (may be relative, or missing).
    $to = $null; if ($Location) { $null = [uri]::TryCreate($Uri, $Location, [ref]$to) }
    $where = if ($to) { Get-ServerAddress $to.AbsoluteUri }
    $e = New-Object Exception "InfluxDB's address $(Get-ServerAddress $Uri.AbsoluteUri) leads to another one$(if ($where) { ": $where" }). That is not followed, and nothing was sent there. Give the address InfluxDB itself answers at."
    $e.Data['InfluxRedirect'] = $true
    $e
}

function Get-InfluxVersion {
    <# Returns @{ Major = 1|2|3|0; Version = '...'; Product = '...' }. Major 0 = could not tell. #>
    param([Parameter(Mandatory)][string]$Url, [hashtable]$Headers = @{})
    $uri = $Url.TrimEnd('/') + '/ping'
    try {
        $r = Invoke-InfluxRequest @{ Uri = $uri; Headers = $Headers; TimeoutSec = 10 }
        $v = "$($r.Headers['X-Influxdb-Version'])"; $build = "$($r.Headers['X-Influxdb-Build'])"
        if (-not $v -and $r.Content -match '"version"\s*:\s*"([^"]+)"') { $v = $Matches[1] }
        if ($v -match '^v?(\d+)\.') { return @{ Major = [int]$Matches[1]; Version = $v.TrimStart('v'); Product = $build } }
        return @{ Major = 0; Version = $v; Product = $build }
    } catch {
        if ($_.Exception.Data['InfluxRedirect']) { throw }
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
        $r = Invoke-InfluxRequest @{ Method = 'Post'; Uri = $uri; Headers = $Headers; Body = $body; TimeoutSec = $TimeoutSec }
    } else {
        $qs = "?q=$([uri]::EscapeDataString($Query))"; if ($Database) { $qs += "&db=$([uri]::EscapeDataString($Database))" }
        $r = Invoke-InfluxRequest @{ Uri = $uri + $qs; Headers = $Headers; TimeoutSec = $TimeoutSec }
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
    $null = Invoke-InfluxRequest @{ Method = 'Post'; Uri = $Url.TrimEnd('/') + $path; Headers = $Headers; ContentType = 'text/plain; charset=utf-8'; Body = [Text.Encoding]::UTF8.GetBytes($Lines); TimeoutSec = 15 }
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

function Get-LineProtocolNameProblem {
    <#
    Why line protocol cannot carry this measurement name, tag or key unchanged, or nothing. The same rule as
    Wtf.Core.LineProtocol's: a control character (a line break ends the line, and what follows is another point; Telegraf
    and InfluxDB 3 take no tab either), half a character (it would be stored as another one), or a backslash at the end
    (it escapes the separator after it).
    #>
    param([AllowEmptyString()][string]$Value)
    if ($Value -match '\p{Cc}') { 'it has a line break or another control character (U+{0:X4})' -f [int]$Matches[0][0] }
    elseif ($Value.EndsWith('\')) { 'it ends in a backslash' }
    elseif ($Value -match '[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]') { 'it is not valid Unicode' }
}

function ConvertTo-LineProtocol {
    <#
    .SYNOPSIS
    One line of InfluxDB line protocol. What is written parses back unchanged, or nothing is written.

    .DESCRIPTION
    The same policy as the collector's writer (Wtf.Core.LineProtocol, docs/data-model.md):
    - A measurement name, tag or key that line protocol cannot carry unchanged is refused with the reason, not altered:
      altered, two things could be stored as one (Get-LineProtocolNameProblem).
    - Text fields keep everything, line breaks too: InfluxDB 1, 2 and 3 and Telegraf read a quoted line break as text.
    - Empty tags are left out (InfluxDB rejects them), and so are fields without a value: null, NaN, infinity.
      Without any field left it is an error.
    - Integers get the "i" suffix, booleans become true/false, texts are quoted. An integer beyond 64 bits with a sign is
      refused: InfluxDB 1 has no other.
    Timestamp: DateTime (UTC is used), DateTimeOffset, or omitted (= server time).
    #>
    param([Parameter(Mandatory)][string]$Measurement, [System.Collections.IDictionary]$Tags = @{},
          [Parameter(Mandatory)][System.Collections.IDictionary]$Fields, $Timestamp)
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $odd = '[\p{Cc}\uD800-\uDFFF]|\\\z'      # worth a closer look: this runs for every part of every line
    $name = { param([string]$What, [string]$s, [string]$Escape)
        $why = if (-not $s) { 'it is empty' } elseif ($s -match $odd) { Get-LineProtocolNameProblem $s }
        if ($why) { throw "Line protocol for $($Measurement -replace '\p{Cc}+', ' ') cannot carry ${What}: $why. It is not written." }
        $s -replace $Escape, '\$1' }
    $sb = New-Object Text.StringBuilder
    if ($Measurement.StartsWith('#')) { throw "Line protocol cannot carry the measurement name '$Measurement': a line that starts with # is a comment. It is not written." }
    [void]$sb.Append((& $name 'the measurement name' $Measurement '([, ])'))
    foreach ($k in ($Tags.Keys | Sort-Object)) {
        $v = "$($Tags[$k])"; if ($v -eq '') { continue }
        [void]$sb.Append(',').Append((& $name 'a tag key' $k '([,= ])')).Append('=').Append((& $name "the tag $k" $v '([,= ])'))
    }
    $parts = foreach ($k in ($Fields.Keys | Sort-Object)) {
        $v = $Fields[$k]
        if ($null -eq $v) { continue }
        $val = if ($v -is [bool]) { if ($v) { 'true' } else { 'false' } }
               elseif ($v -is [int] -or $v -is [long] -or $v -is [int16] -or $v -is [byte] -or $v -is [uint32] -or $v -is [uint64] -or $v -is [uint16] -or $v -is [sbyte] -or $v -is [bigint]) {
                   if ($v -gt [long]::MaxValue -or $v -lt [long]::MinValue) { throw "Line protocol for $Measurement cannot carry the field ${k}: $v is beyond a 64-bit integer. It is not written." }
                   $v.ToString($inv) + 'i' }
               elseif ($v -is [double] -or $v -is [single] -or $v -is [decimal]) {
                   if ([double]::IsNaN([double]$v) -or [double]::IsInfinity([double]$v)) { continue }
                   ([double]$v).ToString('R', $inv) }
               else { '"' + ("$v".Replace('\', '\\').Replace('"', '\"')) + '"' }
        (& $name 'a field key' $k '([,= ])') + '=' + $val
    }
    if (-not @($parts).Count) { throw "Line protocol for $Measurement needs at least one field." }
    [void]$sb.Append(' ').Append((@($parts) -join ','))
    if ($null -ne $Timestamp) {
        $utc = if ($Timestamp -is [DateTimeOffset]) { $Timestamp.UtcDateTime } else { ([datetime]$Timestamp).ToUniversalTime() }
        $ticks = $utc.Ticks - 621355968000000000     # since 1970-01-01 UTC
        # Nanoseconds are a 64-bit integer: 1677-09-21 to 2262-04-11.
        if ([math]::Abs($ticks) -gt 92233720368547758) { throw "Line protocol for $Measurement cannot carry the time $($utc.ToString('o', $inv)). It is not written." }
        [void]$sb.Append(' ').Append(($ticks * 100).ToString($inv))
    }
    $sb.ToString()
}

function Get-InfluxCredentialProblem {
    <#
    .SYNOPSIS
    Why the password or token of an installed telegraf.conf (-Stored: Get-TelegrafSecret) must not go to this server, as a
    sentence; nothing when it was given for it: the same address (Test-SameServer), InfluxDB version, and user (1.x) or
    organization (2.x). A user or organization that is not given, or not in the config, is not compared.
    -AnyServer: the person said to use it all the same; only the kind (password or token) still has to fit.
    #>
    param([Parameter(Mandatory)]$Stored, [Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][int]$Major, [string]$Username, [string]$Organization, [switch]$AnyServer)
    $it = "The installed InfluxDB $($Stored.Kind)"
    if (($Stored.Kind -eq 'token') -ne ($Major -ge 2)) { return "$it was not sent: InfluxDB $Major.x takes a $(if ($Major -ge 2) { 'token' } else { 'user name and password' })." }
    if ($AnyServer) { return }
    $here = Get-ServerAddress $Url
    $servers = @($Stored.Urls | ForEach-Object { Get-ServerAddress $_ } | Where-Object { $_ })
    if (-not $servers.Count) { return "$it was not sent to ${here}: the installed config does not say which server it is for." }
    if ($servers -cnotcontains $here) { return "$it is for $($servers -join ' and '), so it was not sent to $here." }
    if ($Stored.Major -and $Stored.Major -ne $Major) { return "$it is for InfluxDB $($Stored.Major).x, so it was not sent to InfluxDB $Major.x at $here." }
    if ($Major -eq 1 -and $Username -and $Stored.Username -and $Stored.Username -cne $Username) { return "$it is for the user '$($Stored.Username)', so it was not sent for '$Username'." }
    if ($Major -eq 2 -and $Organization -and $Stored.Organization -and $Stored.Organization -cne $Organization) { return "$it is for the organization '$($Stored.Organization)', so it was not sent for '$Organization'." }
}

function Connect-WtfInflux {
    <#
    .SYNOPSIS
    Resolves how to reach the InfluxDB this PC reports to. Anything not passed comes from the install
    manifest; the credential from the installed telegraf.conf (needs an elevated shell; only for the server,
    version and account it was given for: Get-InfluxCredentialProblem), else a prompt when someone is at the
    console. An empty -Password means a server without signing in.
    Returns @{ Url; Major; Database; Organization; Headers; Host }.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingUsernameAndPasswordParams', '')]
    param([string]$InfluxUrl, [ValidateSet('auto', '1', '2', '3')][string]$InfluxVersion = 'auto', [string]$Database, [string]$Organization,
          [string]$Username, [securestring]$Password, [securestring]$Token, [string]$DataRoot = (Join-Path $env:ProgramData 'wintelefluxana'))
    $m = $null
    try { $m = Read-WtfManifest -Path (Get-WtfManifestPath -DataRoot $DataRoot) } catch { Write-Verbose "No readable install manifest: $_" }
    $s = if ($m) { $m.settings } else { $null }
    $installedUrl = if ($s -and $s.influxUrl) { $s.influxUrl } elseif ($m -and $m.mode -eq 'local') { 'http://127.0.0.1:8086' } else { '' }
    if (-not $InfluxUrl) {
        if ($installedUrl) { $InfluxUrl = $installedUrl }
        else { throw 'Pass -InfluxUrl (no wintelefluxana install found on this PC to take it from).' }
    }
    $InfluxUrl = Protect-Url $InfluxUrl
    if (-not $Database) { $Database = if ($s -and $s.database) { $s.database } else { 'pcmetrics' } }
    if (-not $Organization -and $s -and $s.organization) { $Organization = $s.organization }
    $major = 0
    if ($InfluxVersion -ne 'auto') { $major = [int]$InfluxVersion }
    elseif ($s -and "$($s.influxVersion)" -match '^[123]$' -and (Test-SameServer $InfluxUrl $installedUrl)) { $major = [int]$s.influxVersion }
    else { $major = (Get-InfluxVersion -Url $InfluxUrl).Major; if (-not $major) { throw "Could not detect the InfluxDB version at $InfluxUrl; pass -InfluxVersion." } }
    $plainPw = ''; $plainTk = ''
    if ($Password) { $plainPw = ConvertFrom-SecureStringPlain $Password }
    if ($Token) { $plainTk = ConvertFrom-SecureStringPlain $Token }
    $sec = $null; $notSent = ''
    if (-not $Password -and -not $Token -and $m -and $m.paths -and $m.paths.dataDir) {
        $conf = Join-Path $m.paths.dataDir 'telegraf.conf'
        try { $sec = Get-TelegrafSecret -ConfigPath $conf -AllowEmpty }
        catch { Write-Verbose "Cannot read $conf (run elevated to re-use the installed credential): $_" }
    }
    if ($sec) {
        $notSent = Get-InfluxCredentialProblem -Stored $sec -Url $InfluxUrl -Major $major -Username $Username -Organization $Organization
        if (-not $sec.Value -and $notSent) { $notSent = ''; $sec = $null }      # there is none that could be sent
        elseif ($notSent) { $sec = $null }
        elseif ($sec.Kind -eq 'token') { $plainTk = $sec.Value }
        else { $plainPw = $sec.Value; if (-not $Username) { $Username = $sec.Username } }
    }
    $settled = $Password -or $sec      # also an empty password: a server without signing in
    if ($major -eq 1 -and -not $Username -and $s -and $s.username -and ($plainPw -or $Password)) { $Username = $s.username }
    $local = $InfluxUrl -match '^https?://(127\.0\.0\.1|localhost)[:/]'
    if ($major -ge 2 -and -not $plainTk) {
        if (-not (Test-TuiAvailable)) { throw $(if ($notSent) { "$notSent Pass -Token for this server." } else { 'Pass -Token (or run elevated to re-use the installed token).' }) }
        $plainTk = ConvertFrom-SecureStringPlain (Read-Host "$("$notSent InfluxDB $major.x token".Trim())" -AsSecureString)
    }
    if ($major -eq 1 -and -not $plainPw -and -not $settled -and ($notSent -or -not $local)) {
        if (-not $Username -and $s) { $Username = $s.username }
        if ($Username) {
            if (-not (Test-TuiAvailable)) { throw $(if ($notSent) { "$notSent Pass -Username and -Password for this server." } else { "Pass -Password for '$Username' (or run elevated to re-use the installed password)." }) }
            $plainPw = ConvertFrom-SecureStringPlain (Read-Host "$("$notSent InfluxDB password for '$Username'".Trim())" -AsSecureString)
        } elseif ($notSent) { throw "$notSent Pass -Username and -Password for this server." }
    }
    elseif ($major -eq 1 -and -not $plainPw -and -not $settled -and $local -and $s -and $s.username) {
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

Export-ModuleMember -Function New-InfluxRedirectError, Invoke-InfluxRequest, Get-InfluxCredentialProblem, Get-InfluxVersion, New-InfluxHeaders, Invoke-InfluxQL, Get-InfluxQLColumn, Invoke-InfluxWrite, Get-HttpErrorText,
    ConvertTo-InfluxQLString, ConvertTo-LineProtocol, Get-LineProtocolNameProblem, Connect-WtfInflux, Invoke-WtfQuery, Write-WtfPoint, ConvertFrom-InfluxSeries
