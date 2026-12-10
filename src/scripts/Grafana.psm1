<#
Grafana's HTTP API for the installer: connect (finding the real root behind a proxy), check what the
account may do, read a dashboard's state, publish dashboards, and share one as a public link.

Credentials: a service-account token (Bearer; recommended: revocable, does nothing else) or a user
name and password (Basic, only over https or to this PC). Neither is stored; a connection lives only
in memory. TLS is validated as usual.
#>
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')

# The message every wintelefluxana save carries: an edit is a later version without it.
$script:SaveMessagePattern = '^(Imported by )?wintelefluxana\b'

function Invoke-GrafanaHttp {
    # The one place that talks HTTP (tests mock it). Returns @{ Status; Body } without throwing on HTTP errors.
    param([Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Uri, [hashtable]$Headers = @{}, [string]$Body, [int]$TimeoutSec = 20)
    Add-Type -AssemblyName System.Net.Http
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.AllowAutoRedirect = $false
    $client = New-Object System.Net.Http.HttpClient($handler)
    try {
        $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)
        $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::new($Method), $Uri)
        foreach ($k in $Headers.Keys) { [void]$req.Headers.TryAddWithoutValidation($k, [string]$Headers[$k]) }
        if ($null -ne $Body -and $Body -ne '') { $req.Content = New-Object System.Net.Http.StringContent($Body, [Text.Encoding]::UTF8, 'application/json') }
        $resp = $client.SendAsync($req).GetAwaiter().GetResult()
        @{ Status = [int]$resp.StatusCode; Body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult() }
    } finally { $client.Dispose(); $handler.Dispose() }
}

function Invoke-GrafanaApi {
    <# A JSON call through a connection. Returns @{ Status; Data } (Data parsed when it is JSON); never throws on HTTP errors. #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$Path, [string]$Method = 'GET', $Body)
    $json = if ($null -ne $Body) { if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 100 -Compress } } else { $null }
    $r = Invoke-GrafanaHttp -Method $Method -Uri ($Connection.Root + '/' + $Path.TrimStart('/')) -Headers $Connection.Headers -Body $json
    $data = $null
    if ($r.Body) { try { $data = $r.Body | ConvertFrom-Json } catch { $data = $null } }
    @{ Status = $r.Status; Data = $data; Text = "$($r.Body)" }
}

function Get-GrafanaErrorText($Result) {
    if ($Result.Data -and $Result.Data.PSObject.Properties['message']) { return "$($Result.Data.message)".Trim() }
    $t = "$($Result.Text)".Trim(); if ($t.Length -gt 160) { $t = $t.Substring(0, 160) + '...' }
    if ($t) { $t } else { "HTTP $($Result.Status)" }
}

function New-GrafanaConnection {
    <#
    .SYNOPSIS
    A connection to Grafana: its real root (Resolve-GrafanaRoot) and the authorisation header.
    Throws when no Grafana answers, or when a password would cross the network unencrypted.
    #>
    param(
        [Parameter(Mandatory)][string]$Url,
        [securestring]$Token,
        [pscredential]$Credential,
        [string]$Root                       # tests: skip finding the root
    )
    if (-not $Token -and -not $Credential) { throw 'Give a Grafana service-account token or a user name and password.' }
    if (-not $Root) { $Root = Resolve-GrafanaRoot -Url $Url }
    if (-not $Root) { throw "No Grafana answered at $(Protect-Url $Url) (looked for its /api/health, following redirects)." }
    $headers = @{ Accept = 'application/json' }
    if ($Token) {
        $headers.Authorization = 'Bearer ' + (ConvertFrom-SecureStringPlain $Token)
        $kind = 'token'
    } else {
        $u = [uri]$Root
        if ($u.Scheme -ne 'https' -and -not ($u.IsLoopback -or $u.Host -eq 'localhost')) {
            throw "A Grafana password is sent only over https (or to this PC); $($u.GetLeftPart([UriPartial]::Authority)) is http. Use https, or a service-account token."
        }
        $pair = $Credential.UserName + ':' + $Credential.GetNetworkCredential().Password
        $headers.Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pair))
        $kind = 'password'
    }
    [pscustomobject]@{ Root = $Root; Headers = $headers; Kind = $kind; Given = (Protect-Url $Url) }
}

function Test-GrafanaConnection {
    <#
    .SYNOPSIS
    What the installer needs from Grafana, checked before anything is changed: the credential works,
    it may create and overwrite dashboards, and it can use the dashboard's InfluxDB datasource.
    Returns Ok, Version, Identity, DatasourceUid, and Problems (each naming what is missing).
    #>
    param([Parameter(Mandatory)]$Connection, [string]$Datasource = 'PC Metrics')
    $res = [ordered]@{ Ok = $false; Version = $null; Identity = $null; Role = $null; CanWrite = $false; DatasourceUid = $null; Problems = New-Object System.Collections.Generic.List[string] }
    $h = Invoke-GrafanaApi $Connection 'api/health'
    if ($h.Status -eq 200 -and $h.Data) { $res.Version = "$($h.Data.version)" }

    $u = Invoke-GrafanaApi $Connection 'api/user'
    if ($u.Status -in 401, 403) {
        $res.Problems.Add("Grafana did not accept the $($Connection.Kind) ($(Get-GrafanaErrorText $u)).")
        return [pscustomobject]$res
    }
    if ($u.Status -ne 200) { $res.Problems.Add("Grafana answered $($u.Status) for the signed-in account: $(Get-GrafanaErrorText $u)"); return [pscustomobject]$res }
    $res.Identity = "$($u.Data.login)"

    # What it may do: Grafana's own permission list (RBAC, Grafana 9+); the org role where that is missing.
    $p = Invoke-GrafanaApi $Connection 'api/access-control/user/permissions'
    if ($p.Status -eq 200 -and $p.Data) {
        $names = @($p.Data.PSObject.Properties.Name)
        $res.CanWrite = ($names -contains 'dashboards:create') -and ($names -contains 'dashboards:write')
        if (-not $res.CanWrite) { $res.Problems.Add("'$($res.Identity)' may not create and change dashboards (needs the Editor role, or dashboards:create and dashboards:write).") }
    } else {
        $o = Invoke-GrafanaApi $Connection 'api/user/orgs'
        $org = if ($o.Status -eq 200) { @($o.Data) | Select-Object -First 1 } else { $null }
        $res.Role = if ($org) { "$($org.role)" } else { $null }
        $res.CanWrite = $res.Role -in 'Editor', 'Admin'
        if (-not $res.CanWrite) { $res.Problems.Add("'$($res.Identity)' has the role '$($res.Role)'; creating dashboards needs Editor or Admin.") }
    }

    # The datasource the dashboard opens on: listed in the frontend settings only if this account may use it.
    $f = Invoke-GrafanaApi $Connection 'api/frontend/settings'
    if ($f.Status -eq 200 -and $f.Data -and $f.Data.PSObject.Properties['datasources']) {
        $ds = $f.Data.datasources.PSObject.Properties | Where-Object { $_.Name -eq $Datasource } | Select-Object -First 1
        if ($ds -and "$($ds.Value.type)" -match 'influx') { $res.DatasourceUid = "$($ds.Value.uid)" }
        elseif ($ds) { $res.Problems.Add("The datasource '$Datasource' is $($ds.Value.type), not InfluxDB.") }
        else { $res.Problems.Add("No InfluxDB datasource named '$Datasource' that '$($res.Identity)' may use (create it, or give its name with -GrafanaDatasource).") }
    } else { $res.Problems.Add("Could not list the datasources '$($res.Identity)' may use: $(Get-GrafanaErrorText $f)") }

    $res.Ok = -not $res.Problems.Count
    [pscustomobject]$res
}

function ConvertTo-ComparableDashboard {
    # The dashboard as JSON without what changes by merely viewing or re-saving it: id, version, the time
    # range and refresh, and the variables' current selections.
    param($Dashboard)
    $d = $Dashboard | ConvertTo-Json -Depth 100 | ConvertFrom-Json
    foreach ($p in 'id', 'version', 'time', 'refresh', 'iteration') { if ($d.PSObject.Properties[$p]) { $d.PSObject.Properties.Remove($p) } }
    if ($d.PSObject.Properties['templating'] -and $d.templating.PSObject.Properties['list']) {
        foreach ($v in @($d.templating.list)) { foreach ($p in 'current', 'options') { if ($v.PSObject.Properties[$p]) { $v.PSObject.Properties.Remove($p) } } }
    }
    $d | ConvertTo-Json -Depth 100 -Compress
}

function Get-GrafanaDashboardState {
    <#
    .SYNOPSIS
    Is the dashboard there, and was it changed in Grafana since wintelefluxana last saved it?
    Edited: the live dashboard differs from the newest version wintelefluxana saved (message
    "wintelefluxana <version>", or version 1, which Grafana records as "Initial save" whatever it was
    sent), ignoring id, version, time range, refresh and variable selections. No such version: edited.
    Without a usable version history (older Grafana), edited when the newest save is not ours.
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$Uid)
    $d = Invoke-GrafanaApi $Connection "api/dashboards/uid/$Uid"
    if ($d.Status -eq 404) { return [pscustomobject]@{ Exists = $false; Edited = $false; Version = 0; Title = $null; FolderUid = $null; LastMessage = $null; LastBy = $null; OursVersion = 0; Provisioned = $false } }
    if ($d.Status -ne 200) { throw "Reading dashboard '$Uid' failed: $(Get-GrafanaErrorText $d)" }
    $meta = $d.Data.meta
    $v = Invoke-GrafanaApi $Connection "api/dashboards/uid/$Uid/versions?limit=100"
    $list = @($(if ($v.Status -eq 200 -and $v.Data -and $v.Data.PSObject.Properties['versions']) { $v.Data.versions } elseif ($v.Status -eq 200) { $v.Data }) |
        Where-Object { $_ -and $_.PSObject.Properties['version'] } | Sort-Object { [int]$_.version } -Descending)
    $last = $list | Select-Object -First 1
    $isOurs = { param($x) [int]$x.version -eq 1 -or "$($x.message)" -match $script:SaveMessagePattern }
    $ours = $list | Where-Object { & $isOurs $_ } | Select-Object -First 1
    $edited = $false; $difference = $null
    if ($last -and -not (& $isOurs $last)) {
        $edited = $true; $difference = "version $($last.version) was saved in Grafana ('$($last.message)'), and the version wintelefluxana sent could not be read"
        if ($ours) {
            $data = if ($ours.PSObject.Properties['data'] -and $ours.data -and $ours.data.PSObject.Properties['panels']) { $ours.data } else {
                $g = Invoke-GrafanaApi $Connection "api/dashboards/uid/$Uid/versions/$($ours.version)"
                if ($g.Status -eq 200 -and $g.Data.PSObject.Properties['data'] -and [int]$g.Data.version -eq [int]$ours.version) { $g.Data.data } else { $null } }
            if ($data) {
                $a = ConvertTo-ComparableDashboard $data; $b = ConvertTo-ComparableDashboard $d.Data.dashboard
                $edited = $a -ne $b
                $difference = if ($edited) {
                    $k = 0; while ($k -lt [Math]::Min($a.Length, $b.Length) -and $a[$k] -eq $b[$k]) { $k++ }
                    $s = [Math]::Max(0, $k - 60)
                    "sent: ...$($a.Substring($s, [Math]::Min(140, $a.Length - $s)))... now: ...$($b.Substring($s, [Math]::Min(140, $b.Length - $s)))..."
                } else { $null }
            }
        }
    }
    [pscustomobject]@{
        Exists = $true; Version = [int]$d.Data.dashboard.version; Title = "$($d.Data.dashboard.title)"
        FolderUid = $(if ($meta.PSObject.Properties['folderUid']) { "$($meta.folderUid)" } else { $null })
        LastMessage = $(if ($last) { "$($last.message)" }); LastBy = $(if ($last) { "$($last.createdBy)" })
        OursVersion = $(if ($ours) { [int]$ours.version } else { 0 })
        Provisioned = [bool]($meta.PSObject.Properties['provisioned'] -and $meta.provisioned)
        Edited = [bool]$edited
        Difference = $difference          # where the live dashboard first differs from what wintelefluxana sent
    }
}

function Publish-GrafanaDashboard {
    <# Saves a dashboard (object or JSON file) with the wintelefluxana message. Returns Grafana's reply (uid, url, version). #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)]$Dashboard, [string]$Version = (Get-WtfVersion), [string]$FolderUid, [switch]$Overwrite)
    $d = if ($Dashboard -is [string]) { Get-Content -LiteralPath $Dashboard -Raw -Encoding UTF8 | ConvertFrom-Json } else { $Dashboard }
    $d = $d | ConvertTo-Json -Depth 100 | ConvertFrom-Json        # a copy: the caller's object is left alone
    if ($d.PSObject.Properties['id']) { $d.PSObject.Properties.Remove('id') }
    if ($d.PSObject.Properties['version']) { $d.PSObject.Properties.Remove('version') }
    $body = [ordered]@{ dashboard = $d; overwrite = [bool]$Overwrite; message = "wintelefluxana $Version" }
    if ($FolderUid) { $body.folderUid = $FolderUid }
    $r = Invoke-GrafanaApi $Connection 'api/dashboards/db' -Method POST -Body $body
    if ($r.Status -ne 200) { throw "Grafana refused the dashboard '$($d.title)': $(Get-GrafanaErrorText $r)" }
    $r.Data
}

function ConvertTo-FixedDashboard {
    <#
    .SYNOPSIS
    A copy of a dashboard with its variables written in and removed (public dashboards do not support
    variables). -Values: name -> value; ${name:regex} gets the value regex-escaped, $name / ${name} as is.
    Throws when a variable is left that has no value.
    #>
    param([Parameter(Mandatory)]$Dashboard, [Parameter(Mandatory)][hashtable]$Values, [string]$Uid, [string]$Title)
    $json = $Dashboard | ConvertTo-Json -Depth 100
    foreach ($k in $Values.Keys) {
        $v = "$($Values[$k])"
        # As Grafana's ${x:regex} format escapes (InfluxDB's Go regexp rejects .NET's "\ " and "\#"); doubled for JSON.
        $rx = ([regex]::Replace($v, '[\\^$.|?*+()\[\]{}/]', { param($m) '\' + $m.Value })).Replace('\', '\\')
        $json = $json.Replace('${' + $k + ':regex}', $rx).Replace('${' + $k + '}', $v.Replace('\', '\\').Replace('"', '\"'))
        $json = [regex]::Replace($json, '\$' + [regex]::Escape($k) + '(?![A-Za-z0-9_])', $v.Replace('\', '\\').Replace('"', '\"').Replace('$', '$$'))
    }
    $d = $json | ConvertFrom-Json
    if ($d.PSObject.Properties['templating']) { $d.templating = [pscustomobject]@{ list = @() } }
    $left = [regex]::Matches(($d | ConvertTo-Json -Depth 100), '\$\{([A-Za-z_][A-Za-z0-9_]*)|\$([A-Za-z_][A-Za-z0-9_]*)') |
        ForEach-Object { if ($_.Groups[1].Success) { $_.Groups[1].Value } else { $_.Groups[2].Value } } |
        Where-Object { $_ -notmatch '^(timeFilter|__\w+|interval|time)$' } | Select-Object -Unique
    if ($left) { throw "No value for the dashboard variable(s): $(@($left) -join ', ')." }
    if ($d.PSObject.Properties['id']) { $d.PSObject.Properties.Remove('id') }
    if ($Uid) { $d.uid = $Uid }
    if ($Title) { $d.title = $Title }
    $d
}

function Set-GrafanaPublicDashboard {
    <#
    .SYNOPSIS
    Shares a dashboard as a public link (no sign-in; Grafana 10+ "public" / "shared" dashboards), or
    returns the link it already has. Returns AccessToken and Url (from the connection's root).
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$Uid)
    $g = Invoke-GrafanaApi $Connection "api/dashboards/uid/$Uid/public-dashboards"
    $pd = if ($g.Status -eq 200 -and $g.Data -and $g.Data.PSObject.Properties['accessToken'] -and $g.Data.accessToken) { $g.Data } else { $null }
    if ($pd -and -not $pd.isEnabled) {
        $u = Invoke-GrafanaApi $Connection "api/dashboards/uid/$Uid/public-dashboards/$($pd.uid)" -Method PATCH -Body @{ isEnabled = $true }
        if ($u.Status -ne 200) { throw "Could not turn the public link of '$Uid' on: $(Get-GrafanaErrorText $u)" }
    }
    if (-not $pd) {
        $c = Invoke-GrafanaApi $Connection "api/dashboards/uid/$Uid/public-dashboards" -Method POST -Body @{ isEnabled = $true; share = 'public' }
        if ($c.Status -ne 200) {
            $why = Get-GrafanaErrorText $c
            if ($c.Status -in 403, 404) { $why += ' (public dashboards may be turned off on this Grafana, or the account lacks the permission to share)' }
            throw "Could not share '$Uid' as a public link: $why"
        }
        $pd = $c.Data
    }
    [pscustomobject]@{ AccessToken = "$($pd.accessToken)"; Url = "$($Connection.Root)/public-dashboards/$($pd.accessToken)" }
}

Export-ModuleMember -Function Invoke-GrafanaApi, ConvertTo-ComparableDashboard, New-GrafanaConnection, Test-GrafanaConnection, Get-GrafanaDashboardState, Publish-GrafanaDashboard, ConvertTo-FixedDashboard, Set-GrafanaPublicDashboard
