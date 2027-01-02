<#
Grafana's HTTP API for the installer: connect (finding the real root behind a proxy), check what the
account may do, read a dashboard's state, publish dashboards, and share one as a public link.

Credentials: a service-account token (Bearer; recommended: revocable, does nothing else) or a user
name and password (Basic, only over https or to this PC). Neither is stored; a connection lives only
in memory. TLS is validated as usual.
#>
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'Wtf.Tui.psm1')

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

function Get-TlsCertificateProblem {
    <#
    Why this PC does not accept the certificate at an https address, in words, or $null: accepted, http, or no TLS there.
    Only for the message after a failed connection: it connects once more, sends no request, and accepts nothing itself.
    #>
    param([Parameter(Mandatory)][string]$Url, [int]$TimeoutSec = 10)
    $u = [uri]$Url
    if ($u.Scheme -ne 'https') { return }
    $seen = @{ Certificate = $null; Errors = [Net.Security.SslPolicyErrors]::None }
    # Called with: sender, certificate, chain, errors.
    $validate = { $seen.Errors = $args[3]; if ($args[1]) { $seen.Certificate = New-Object Security.Cryptography.X509Certificates.X509Certificate2 $args[1] }; $args[3] -eq [Net.Security.SslPolicyErrors]::None }.GetNewClosure()
    $client = New-Object Net.Sockets.TcpClient; $tls = $null
    try {
        if (-not $client.ConnectAsync($u.DnsSafeHost, $u.Port).Wait($TimeoutSec * 1000)) { return }
        $client.ReceiveTimeout = $client.SendTimeout = $TimeoutSec * 1000
        $tls = New-Object Net.Security.SslStream($client.GetStream(), $false, [Net.Security.RemoteCertificateValidationCallback]$validate)
        $tls.AuthenticateAsClient($u.DnsSafeHost)
    } catch { Write-Verbose "TLS to $($u.Authority): $($_.Exception.Message)" } finally { if ($tls) { $tls.Dispose() }; $client.Dispose() }
    if (-not $seen.Certificate -or $seen.Errors -eq [Net.Security.SslPolicyErrors]::None) { return }
    $day = { param($d) $d.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) }
    $now = Get-Date
    if ($seen.Certificate.NotAfter -lt $now) {
        return "its certificate expired on $(& $day $seen.Certificate.NotAfter). Renew it; if it was renewed already, restart what serves it (such as the Grafana add-on in Home Assistant), which may still use the old one"
    }
    if ($seen.Certificate.NotBefore -gt $now) { return "its certificate is only valid from $(& $day $seen.Certificate.NotBefore). Check the date on this PC and on the server" }
    if ($seen.Errors -band [Net.Security.SslPolicyErrors]::RemoteCertificateNameMismatch) { return "its certificate is for another name than $($u.DnsSafeHost). Use the host name the certificate is for" }
    'this PC does not trust its certificate (self-signed, or from a private certificate authority Windows does not know)'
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
    if (-not $Root) {
        $why = Get-TlsCertificateProblem -Url (Protect-Url $Url)
        if ($why) { throw "Grafana at $(Protect-Url $Url) was not used: $why." }
    }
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
    # CanShare (not needed for Ok): may share a dashboard as a public link, for the case display's kiosk link
    # (permission dashboards.public:write: an org Admin, not an Editor; checked with Grafana 13.3).
    # Org, OrgId: the organization the dashboards go to (1 is Grafana's first, usually everyone's "Main Org.").
    $res = [ordered]@{ Ok = $false; Version = $null; Identity = $null; Role = $null; CanWrite = $false; CanShare = $false; DatasourceUid = $null; Org = $null; OrgId = $null
        Problems = New-Object System.Collections.Generic.List[string] }
    # Grafana leaves fields out (no version with hide_version, as a local install with anonymous viewing
    # sets): read every optional one through $prop, which also works under Set-StrictMode.
    $prop = { param($o, [string]$n) if ($null -ne $o -and $o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    $h = Invoke-GrafanaApi $Connection 'api/health'
    if ($h.Status -eq 200 -and $h.Data) { $v = & $prop $h.Data 'version'; if ($v) { $res.Version = "$v" } }

    $u = Invoke-GrafanaApi $Connection 'api/user'
    if ($u.Status -in 401, 403) {
        $res.Problems.Add("Grafana did not accept the $($Connection.Kind) ($(Get-GrafanaErrorText $u)).")
        return [pscustomobject]$res
    }
    if ($u.Status -ne 200) { $res.Problems.Add("Grafana answered $($u.Status) for the signed-in account: $(Get-GrafanaErrorText $u)"); return [pscustomobject]$res }
    $res.Identity = "$(& $prop $u.Data 'login')"
    $og = Invoke-GrafanaApi $Connection 'api/org'
    if ($og.Status -eq 200 -and $og.Data) { $res.Org = "$(& $prop $og.Data 'name')"; $oid = & $prop $og.Data 'id'; if ($null -ne $oid) { $res.OrgId = [int]$oid } }

    # What it may do: Grafana's own permission list (RBAC, Grafana 9+); the org role where that is missing.
    $p = Invoke-GrafanaApi $Connection 'api/access-control/user/permissions'
    if ($p.Status -eq 200 -and $p.Data) {
        $names = @($p.Data.PSObject.Properties.Name)
        # An Editor of a Grafana without folders has no dashboards:write yet: it comes with each folder, and whoever makes
        # one may write in it (13.4.1). wintelefluxana makes its own.
        $res.CanWrite = ($names -contains 'dashboards:create') -and ($names -contains 'dashboards:write' -or $names -contains 'folders:create')
        $res.CanShare = $names -contains 'dashboards.public:write'
        if (-not $res.CanWrite) { $res.Problems.Add("'$($res.Identity)' may not create and change dashboards (needs the Editor role, or dashboards:create with dashboards:write or folders:create).") }
    } else {
        $o = Invoke-GrafanaApi $Connection 'api/user/orgs'
        $org = if ($o.Status -eq 200) { @($o.Data) | Select-Object -First 1 } else { $null }
        $res.Role = if ($org) { "$(& $prop $org 'role')" } else { $null }
        $res.CanWrite = $res.Role -in 'Editor', 'Admin'
        $res.CanShare = $res.Role -eq 'Admin'
        if (-not $res.CanWrite) { $res.Problems.Add("'$($res.Identity)' has the role '$($res.Role)'; creating dashboards needs Editor or Admin.") }
    }

    # The datasource the dashboard opens on: listed in the frontend settings only if this account may use it.
    $f = Invoke-GrafanaApi $Connection 'api/frontend/settings'
    if ($f.Status -eq 200 -and $f.Data -and $f.Data.PSObject.Properties['datasources']) {
        $ds = $f.Data.datasources.PSObject.Properties | Where-Object { $_.Name -eq $Datasource } | Select-Object -First 1
        if ($ds -and "$(& $prop $ds.Value 'type')" -match 'influx') { $res.DatasourceUid = "$(& $prop $ds.Value 'uid')" }
        elseif ($ds) { $res.Problems.Add("The datasource '$Datasource' is $(& $prop $ds.Value 'type'), not InfluxDB.") }
        else { $res.Problems.Add("No InfluxDB datasource named '$Datasource' that '$($res.Identity)' may use (create it, or give its name with -GrafanaDatasource).") }
    } else { $res.Problems.Add("Could not list the datasources '$($res.Identity)' may use: $(Get-GrafanaErrorText $f)") }

    $res.Ok = -not $res.Problems.Count
    [pscustomobject]$res
}

function ConvertTo-SortedJsonObject($Value) {
    # Keys in one order at every level: Grafana returns them sorted, the generator writes its own order.
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $n = [ordered]@{}
        foreach ($p in ($Value.PSObject.Properties | Sort-Object Name -CaseSensitive)) { $n[$p.Name] = ConvertTo-SortedJsonObject $p.Value }
        return [pscustomobject]$n
    }
    if ($Value -is [array]) { return , @(foreach ($x in $Value) { ConvertTo-SortedJsonObject $x }) }
    $Value
}

function ConvertTo-ComparableDashboard {
    # The dashboard as JSON without what changes by merely viewing or re-saving it: id, version, the time
    # range and refresh, and the variables' current selections; keys sorted, so the generated file and
    # Grafana's copy of it compare equal.
    param($Dashboard)
    $d = $Dashboard | ConvertTo-Json -Depth 100 | ConvertFrom-Json
    foreach ($p in 'id', 'version', 'time', 'refresh', 'iteration') { if ($d.PSObject.Properties[$p]) { $d.PSObject.Properties.Remove($p) } }
    if ($d.PSObject.Properties['templating'] -and $d.templating.PSObject.Properties['list']) {
        foreach ($v in @($d.templating.list)) { foreach ($p in 'current', 'options') { if ($v.PSObject.Properties[$p]) { $v.PSObject.Properties.Remove($p) } } }
    }
    ConvertTo-SortedJsonObject $d | ConvertTo-Json -Depth 100 -Compress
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
        OursVersion = $(if ($ours) { [int]$ours.version } else { 0 }); OursMessage = $(if ($ours) { "$($ours.message)" })
        Provisioned = [bool]($meta.PSObject.Properties['provisioned'] -and $meta.provisioned)
        Edited = [bool]$edited
        HistoryKnown = [bool]$last        # false: nothing tells whether it was edited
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

function Get-GrafanaOrgAdvice {
    <#
    One line about where the dashboards go, from Test-GrafanaConnection's Org/OrgId: in Grafana's first
    organization (usually everyone's "Main Org."), the advice to give wintelefluxana an organization of
    its own (docs/installation.md#accounts-wintelefluxana-uses-on-your-servers); $null otherwise.
    #>
    param([Parameter(Mandatory)]$Check)
    if (-not $Check.Org) { return $null }
    if ($Check.OrgId -eq 1) {
        "Dashboards go to the organization '$($Check.Org)', Grafana's first, which other people's dashboards usually share. Recommended: an organization just for wintelefluxana (its own datasource and service account, Admin only there); see docs/installation.md, 'Accounts wintelefluxana uses on your servers'."
    } else { "Dashboards go to the organization '$($Check.Org)'." }
}

function Select-DashboardUpdate {
    <#
    .SYNOPSIS
    What to do with a dashboard edited in Grafana: Keep, Copy or Replace. -Choice other than Ask is returned
    as is; Ask asks at a console and is Copy without one (nothing is lost silently).
    #>
    param([Parameter(Mandatory)][string]$Title, [string]$EditedBy, [int]$Version, [ValidateSet('Ask', 'Keep', 'Copy', 'Replace')][string]$Choice = 'Ask', [string]$NewVersion = (Get-WtfVersion))
    if ($Choice -ne 'Ask') { return $Choice }
    if (-not (Test-TuiAvailable)) { return 'Copy' }
    $who = if ($EditedBy) { " by $EditedBy" } else { '' }
    $ver = if ($Version) { " (version $Version)" } else { '' }
    $i = Read-TuiMenu -Title "'$Title' was edited in Grafana$who$ver. The new one from wintelefluxana ${NewVersion}:" -Default 0 -Options @(
        @{ Label = 'Add it as a separate dashboard'; Description = 'yours stays as it is; compare them, then delete one' },
        @{ Label = 'Keep mine'; Description = 'the new dashboard is not sent (the output folder has it)' },
        @{ Label = 'Replace mine'; Description = "yours stays in Grafana's version history" })
    @('Copy', 'Keep', 'Replace')[$(if ($null -eq $i) { 1 } else { $i })]
}

function Publish-DashboardCopy {
    <# The new dashboard next to an edited one: uid "<uid>-new", title "<title> (wintelefluxana <version>)", replaced by the next copy. #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)]$Dashboard, [string]$FolderUid, [string]$Version = (Get-WtfVersion))
    $copy = $Dashboard | ConvertTo-Json -Depth 100 | ConvertFrom-Json
    $copy.uid = "$($Dashboard.uid)-new"
    $copy.title = "$($Dashboard.title) (wintelefluxana $Version)"
    $null = Publish-GrafanaDashboard $Connection -Dashboard $copy -Version $Version -FolderUid $FolderUid -Overwrite
    $copy
}

function Update-ProvisionedDashboard {
    <#
    .SYNOPSIS
    Puts a new dashboard file where Grafana provisions it from, without losing edits saved in Grafana: Grafana
    reloads a changed file over them. Compares the dashboard in Grafana with the file it was loaded from; when
    they differ, -Choice decides (Select-DashboardUpdate): Keep (file left alone), Copy (the new one sent as
    "<uid>-new" through the API, so it can be deleted in Grafana), Replace. Without -Connection the file is
    replaced as before. Returns the action taken: Created, Replaced, Kept, Copied.
    #>
    param($Connection, [Parameter(Mandatory)][string]$NewFile, [Parameter(Mandatory)][string]$TargetFile,
        [ValidateSet('Ask', 'Keep', 'Copy', 'Replace')][string]$Choice = 'Ask', [string]$Version = (Get-WtfVersion))
    # Not a copy: that would belong to the account that runs this, and the next upgrade of the local stack refuses data that
    # an account could change (Get-StackDataProblem).
    $write = { Write-AtomicBytes -Path $TargetFile -Bytes ([IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $NewFile).ProviderPath)) -Security $(if (Test-WtfElevated) { New-AdminOnlySecurity }) }
    if (-not (Test-Path -LiteralPath $TargetFile)) { & $write; return 'Created' }
    $action = 'Replace'
    if ($Connection) {
        $was = Get-Content -LiteralPath $TargetFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $live = Invoke-GrafanaApi $Connection "api/dashboards/uid/$($was.uid)"
        if ($live.Status -eq 200 -and (ConvertTo-ComparableDashboard $live.Data.dashboard) -ne (ConvertTo-ComparableDashboard $was)) {
            $action = Select-DashboardUpdate -Title "$($live.Data.dashboard.title)" -Version ([int]$live.Data.dashboard.version) -Choice $Choice -NewVersion $Version
        }
    }
    switch ($action) {
        'Keep' { 'Kept' }
        'Copy' { $null = Publish-DashboardCopy $Connection -Dashboard (Get-Content -LiteralPath $NewFile -Raw -Encoding UTF8 | ConvertFrom-Json) -Version $Version; 'Copied' }
        default { & $write; 'Replaced' }
    }
}

function Remove-UnchosenDashboard {
    <#
    .SYNOPSIS
    Takes a dashboard that the install no longer makes out of Grafana, unless someone edited it there.
    With -TargetFile, the one a local Grafana provisions from that file: without the file, Grafana removes it. Without a
    -Connection nobody can tell whether it was edited, so it stays. Else the one with this -Uid.
    Returns Removed, Edited (it stays), NotOurs (without the tag wintelefluxana, or not of the PC -HostName: two long or similar
    names can end up with one uid; it stays), Unknown (it stays) or Absent.
    #>
    param($Connection, [string]$Uid, [string]$HostName, [string]$TargetFile)
    if ($TargetFile) {
        if (-not (Test-Path -LiteralPath $TargetFile)) { return 'Absent' }
        if (-not $Connection) { return 'Unknown' }
        $was = Get-Content -LiteralPath $TargetFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $live = Invoke-GrafanaApi $Connection "api/dashboards/uid/$($was.uid)"
        if ($live.Status -notin 200, 404) { return 'Unknown' }
        if ($live.Status -eq 200 -and (ConvertTo-ComparableDashboard $live.Data.dashboard) -ne (ConvertTo-ComparableDashboard $was)) { return 'Edited' }
        Remove-Item -LiteralPath $TargetFile -Force
        return 'Removed'
    }
    $state = Get-GrafanaDashboardState $Connection -Uid $Uid
    if (-not $state.Exists) { return 'Absent' }
    $d = Invoke-GrafanaApi $Connection "api/dashboards/uid/$Uid"
    if ($d.Status -ne 200) { throw "Reading dashboard '$Uid' failed: $(Get-GrafanaErrorText $d)" }
    if (@($d.Data.dashboard.PSObject.Properties['tags'] | ForEach-Object { $_.Value }) -notcontains 'wintelefluxana' -or "$(Get-DashboardHost $d.Data.dashboard)" -ne $HostName -or -not $HostName) { return 'NotOurs' }
    if (-not $state.HistoryKnown) { return 'Unknown' }
    if ($state.Edited) { return 'Edited' }
    $r = Invoke-GrafanaApi $Connection "api/dashboards/uid/$Uid" -Method DELETE
    if ($r.Status -notin 200, 404) { throw "Grafana did not remove the dashboard '$($state.Title)': $(Get-GrafanaErrorText $r)" }
    'Removed'
}

function Find-GrafanaDashboardKind {
    <#
    .SYNOPSIS
    The first of these -Kinds whose dashboard (-Uids: kind to uid) is in Grafana; '' when none is. $null when Grafana's answer
    does not tell (an error, no permission): then nothing should be changed because of it.
    #>
    param([Parameter(Mandatory)]$Connection, [string[]]$Kinds, [Parameter(Mandatory)][hashtable]$Uids)
    foreach ($kind in $Kinds | Where-Object { $_ } | Select-Object -Unique) {
        $s = (Invoke-GrafanaApi $Connection "api/dashboards/uid/$($Uids[$kind])").Status
        if ($s -eq 200) { return $kind }
        if ($s -ne 404) { return $null }
    }
    ''
}

function New-GrafanaServiceAccountToken {
    <#
    .SYNOPSIS
    A new token for the service account -Name (created with -Role if missing), made through an admin
    connection. For the local Grafana: the install keeps it (admin-only file) to check and send its
    dashboards and share the case display. Returns the token as a SecureString.
    #>
    param([Parameter(Mandatory)]$Connection, [string]$Name = 'wintelefluxana', [ValidateSet('Viewer', 'Editor', 'Admin')][string]$Role = 'Admin')
    $s = Invoke-GrafanaApi $Connection "api/serviceaccounts/search?query=$([uri]::EscapeDataString($Name))"
    if ($s.Status -ne 200) { throw "Could not list Grafana's service accounts: $(Get-GrafanaErrorText $s)" }
    $sa = @($s.Data.serviceAccounts) | Where-Object { $_ -and $_.name -eq $Name } | Select-Object -First 1
    if (-not $sa) {
        $c = Invoke-GrafanaApi $Connection 'api/serviceaccounts' -Method POST -Body @{ name = $Name; role = $Role }
        if ($c.Status -notin 200, 201) { throw "Could not create the Grafana service account '$Name': $(Get-GrafanaErrorText $c)" }
        $sa = $c.Data
    }
    $t = Invoke-GrafanaApi $Connection "api/serviceaccounts/$($sa.id)/tokens" -Method POST -Body @{ name = "$Name-" + [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6) }
    if ($t.Status -ne 200 -or -not $t.Data.key) { throw "Could not create a token for '$Name': $(Get-GrafanaErrorText $t)" }
    $s = New-Object Security.SecureString; foreach ($ch in "$($t.Data.key)".ToCharArray()) { $s.AppendChar($ch) }; $s.MakeReadOnly(); $s
}

# The folder of all of wintelefluxana's dashboards, and the start of the uid of a PC's folder in it.
$script:MainFolder = 'wintelefluxana'; $script:PcFolder = 'wintelefluxana-folder-'
function Initialize-GrafanaFolder {
    <#
    .SYNOPSIS
    The folder wintelefluxana's dashboards go to (title "WTFA"), created when missing, so they do not crowd
    Grafana's dashboard list. It holds All PCs, and a folder for each PC (Initialize-GrafanaPcFolder). Until 2.0.1
    its title was "wintelefluxana", like its uid: that title changes, one of the user's own stays. Returns its uid,
    or $null when it cannot be made (the dashboards then go to Grafana's top level, with a warning).
    #>
    param([Parameter(Mandatory)]$Connection, [string]$Uid = $script:MainFolder, [string]$Title = 'WTFA')
    $g = Invoke-GrafanaApi $Connection "api/folders/$Uid"
    if ($g.Status -eq 200) {
        if ($Uid -ceq $script:MainFolder -and $g.Data.PSObject.Properties['title'] -and "$($g.Data.title)" -ceq 'wintelefluxana') {
            $r = Invoke-GrafanaApi $Connection "api/folders/$Uid" -Method PUT -Body @{ title = $Title; overwrite = $true }
            if ($r.Status -ne 200) { Write-Warning "The Grafana folder 'wintelefluxana' could not be renamed to '$Title' ($(Get-GrafanaErrorText $r)): it keeps its name." }
        }
        return $Uid
    }
    # Missing: 404, or 403 for an Editor (Grafana 13 does not say a folder it may not read is missing). Either way,
    # try to make it; "already exists" (409, 412) means it is there.
    $c = Invoke-GrafanaApi $Connection 'api/folders' -Method POST -Body @{ uid = $Uid; title = $Title }
    if ($c.Status -eq 200 -or $c.Status -in 409, 412 -or "$($c.Text)" -match 'already exists') { return $Uid }
    Write-Warning "Could not create the Grafana folder '$Title' ($(Get-GrafanaErrorText $c)): the dashboards go to the top level."
    $null
}

function Test-CanvasGrafana([string]$Version) {
    <# Whether a Grafana of this version draws the canvas overview right (docs/canvas-dashboard.md): from 11.6 on. 10.4 says "No game running" next to the game's FPS. One that does not tell its version counts as new enough. #>
    -not ("$Version" -match '^(\d+)\.(\d+)' -and [version]"$($Matches[1]).$($Matches[2])" -lt [version]'11.6')
}

function Get-PcFolderUid([Parameter(Mandatory)][string]$HostName) {
    # Folders and dashboards share their uids, at most 40 characters.
    $name = $HostName.ToLowerInvariant(); $h = $name -replace '[^a-z0-9-]', '-'; $room = 40 - $script:PcFolder.Length
    # A name that was cut or changed could be another PC's too: part of its hash tells them apart.
    if ($h -cne $name -or $h.Length -gt $room) {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $hash = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($name))[0..2] | ForEach-Object { $_.ToString('x2') }) } finally { $sha.Dispose() }
        $h = $h.Substring(0, [Math]::Min($room - 7, $h.Length)) + '-' + $hash
    }
    $script:PcFolder + $h
}

function Initialize-GrafanaPcFolder {
    <#
    .SYNOPSIS
    The folder of one PC's dashboards, in the WTFA folder and named after the PC; created when missing. Returns its uid.
    Folders in folders need Grafana 11: before that, and when it cannot be made, returns the WTFA folder's uid.
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$HostName, [string]$ParentUid = (Initialize-GrafanaFolder $Connection))
    if (-not $ParentUid) { return $null }
    $uid = Get-PcFolderUid $HostName
    if ((Invoke-GrafanaApi $Connection "api/folders/$uid").Status -eq 200) { return $uid }      # wherever it is now, under whatever name
    $h = Invoke-GrafanaApi $Connection 'api/health'
    if ($h.Status -eq 200 -and $h.Data -and $h.Data.PSObject.Properties['version'] -and "$($h.Data.version)" -match '^(\d+)\.' -and [int]$Matches[1] -lt 11) { return $ParentUid }
    $c = Invoke-GrafanaApi $Connection 'api/folders' -Method POST -Body @{ uid = $uid; title = $HostName; parentUid = $ParentUid }
    if ($c.Status -eq 200) { return $uid }
    # "Already exists" can also mean another folder with this name: only one that can be read is used.
    if ((Invoke-GrafanaApi $Connection "api/folders/$uid").Status -eq 200) { return $uid }
    Write-Warning "Could not create the Grafana folder '$HostName' ($(Get-GrafanaErrorText $c)): its dashboards go to the WTFA folder."
    $ParentUid
}

function Get-DashboardHost($Dashboard) {
    <# The PC a dashboard belongs to: the fixed value of its variable "host"; $null for one that shows every PC. #>
    if (-not $Dashboard.PSObject.Properties['templating'] -or -not $Dashboard.templating.PSObject.Properties['list']) { return $null }
    $v = $Dashboard.templating.list | Where-Object { $_ -and $_.name -eq 'host' -and $_.type -eq 'constant' } | Select-Object -First 1
    if ($v -and "$($v.query)") { "$($v.query)" }
}

function Get-DashboardFolderTarget {
    <#
    The folder a dashboard is saved to: a new one to -FolderUid; an existing one stays in its folder, except one of
    wintelefluxana's own (tag wintelefluxana) that was sent before there was a better place: from the top level into the
    folder, and from the WTFA folder itself into its PC's. A version after 2.0.1 puts it there at once, so one that such a
    version saved and that is in the WTFA folder was moved there by someone, and stays.
    #>
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)]$Dashboard, [string]$FolderUid)
    if (-not $State.Exists) { return $FolderUid }
    $ours = @($Dashboard.PSObject.Properties['tags'] | ForEach-Object { $_.Value }) -contains 'wintelefluxana'
    if (-not $State.FolderUid -and $ours -and $FolderUid) { return $FolderUid }
    if ($ours -and $State.FolderUid -ceq $script:MainFolder -and "$FolderUid".StartsWith($script:PcFolder, [StringComparison]::Ordinal)) {
        $by = if ($State.PSObject.Properties['OursMessage'] -and "$($State.OursMessage)" -match 'wintelefluxana (\d+\.\d+\.\d+)') { [version]$Matches[1] }
        if (-not $by -or $by -le [version]'2.0.1') { return $FolderUid }
    }
    $State.FolderUid
}

function Move-GrafanaHistoryDashboard {
    <#
    .SYNOPSIS
    Puts the 1.x dashboard that a PC keeps after its upgrade to 2.0 into the PC's folder, next to the 2.0 one, with
    "1.x" in its title if that is still the one it was made with. Nothing else in it changes, and edits are kept.
    One the user moved elsewhere stays. Returns $true when it moved.
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$Uid, [Parameter(Mandatory)][string]$FolderUid, [string]$Version = (Get-WtfVersion))
    $state = Get-GrafanaDashboardState $Connection -Uid $Uid
    if (-not $state.Exists) { return $false }
    $dash = (Invoke-GrafanaApi $Connection "api/dashboards/uid/$Uid").Data.dashboard
    $to = Get-DashboardFolderTarget -State $state -Dashboard $dash -FolderUid $FolderUid
    if (-not $to -or $to -ceq $state.FolderUid) { return $false }
    if ("$($dash.title)" -cmatch '^Gaming PC Health & Performance(: .+)?$') { $dash.title = "PC Health & Performance 1.x$($Matches[1])" }
    # An edited dashboard must still count as edited afterwards (Get-GrafanaDashboardState goes by the message).
    $message = if ($state.Edited) { 'Moved to the folder of its PC' } else { "wintelefluxana ${Version}: moved to the folder of its PC" }
    $r = Invoke-GrafanaApi $Connection 'api/dashboards/db' -Method POST -Body ([ordered]@{ dashboard = $dash; overwrite = $true; message = $message; folderUid = $to })
    if ($r.Status -ne 200) { throw "Could not move the dashboard '$($dash.title)': $(Get-GrafanaErrorText $r)" }
    $true
}

function Set-GrafanaDashboardReplaced {
    <#
    .SYNOPSIS
    Marks the shared dashboard of earlier versions (one for every PC) as replaced by the per-PC dashboards:
    only its title changes, so it is kept with any edits made to it. It stays in its folder; at the top level,
    it moves to -FolderUid. Returns $true when it was renamed now, $false when it is missing or already marked.
    #>
    param([Parameter(Mandatory)]$Connection, [string]$Uid = 'wintelefluxana-gaming', [string]$Version = (Get-WtfVersion), [string]$FolderUid)
    $mark = ' (replaced by one dashboard per PC: see All PCs)'
    $d = Invoke-GrafanaApi $Connection "api/dashboards/uid/$Uid"
    if ($d.Status -ne 200 -or -not $d.Data.dashboard) { return $false }
    $dash = $d.Data.dashboard
    $folder = if ($d.Data.meta -and $d.Data.meta.PSObject.Properties['folderUid']) { "$($d.Data.meta.folderUid)" } else { $null }
    $marked = "$($dash.title)".EndsWith($mark)
    if ($marked -and ($folder -or -not $FolderUid)) { return $false }
    if (-not $marked) { $dash.title = "$($dash.title)$mark" }
    if (-not $folder) { $folder = $FolderUid }
    $body = [ordered]@{ dashboard = $dash; overwrite = $true; message = "wintelefluxana ${Version}: replaced by one dashboard per PC" }
    if ($folder) { $body.folderUid = $folder }
    $r = Invoke-GrafanaApi $Connection 'api/dashboards/db' -Method POST -Body $body
    if ($r.Status -ne 200) { throw "Could not mark the shared dashboard '$Uid' as replaced: $(Get-GrafanaErrorText $r)" }
    -not $marked
}

function Move-GrafanaHomeDashboard {
    <#
    .SYNOPSIS
    When the organization's home dashboard is one of -From (the shared dashboard of earlier versions, replaced
    by the per-PC dashboards, and the 1.x All PCs overview, which does not read 2.0 PCs), makes -To (the All
    PCs overview of this version) the home instead. Grafana keeps the home as a uid
    (homeDashboardUID, Grafana 9+) and, in older versions, as a numeric id (homeDashboardId): either is
    recognized. Changing it needs the organization's Admin role.
    Returns 'Moved', 'NotAllowed' (it is an old one, but this account may not change it), or $null (the
    home is another dashboard, or the preferences cannot be read).
    #>
    param([Parameter(Mandatory)]$Connection, [string[]]$From = @('wintelefluxana-gaming', 'wintelefluxana-overview'), [string]$To = 'wintelefluxana-overview2')
    $p = Invoke-GrafanaApi $Connection 'api/org/preferences'
    if ($p.Status -ne 200 -or -not $p.Data) { return $null }
    $uid = if ($p.Data.PSObject.Properties['homeDashboardUID']) { "$($p.Data.homeDashboardUID)" } else { '' }
    $isOld = $uid -in $From
    if (-not $uid -and $p.Data.PSObject.Properties['homeDashboardId'] -and [int64]$p.Data.homeDashboardId -gt 0) {
        foreach ($f in $From) {
            $d = Invoke-GrafanaApi $Connection "api/dashboards/uid/$f"
            if ($d.Status -eq 200 -and $d.Data.dashboard -and [int64]$d.Data.dashboard.id -eq [int64]$p.Data.homeDashboardId) { $isOld = $true; break }
        }
    }
    if (-not $isOld) { return $null }
    # PATCH changes only the home; where a Grafana has no PATCH, PUT the preferences as read with the new home.
    $r = Invoke-GrafanaApi $Connection 'api/org/preferences' -Method PATCH -Body @{ homeDashboardUID = $To }
    if ($r.Status -in 404, 405) {
        $body = [ordered]@{}; foreach ($pr in $p.Data.PSObject.Properties) { if ($pr.Name -ne 'homeDashboardId') { $body[$pr.Name] = $pr.Value } }
        $body.homeDashboardUID = $To
        $r = Invoke-GrafanaApi $Connection 'api/org/preferences' -Method PUT -Body $body
    }
    if ($r.Status -eq 200) { return 'Moved' }
    if ($r.Status -in 401, 403) { return 'NotAllowed' }
    throw "Could not change the organization's home dashboard: $(Get-GrafanaErrorText $r)"
}

function Get-KioskDashboardUid([Parameter(Mandatory)][string]$HostName) {
    # One kiosk dashboard per PC (several PCs can share a Grafana); Grafana uids are at most 40 characters.
    $h = ($HostName.ToLowerInvariant() -replace '[^a-z0-9-]', '-')
    'wintelefluxana-kiosk-' + $h.Substring(0, [Math]::Min(19, $h.Length))
}

function Publish-KioskDashboard {
    <#
    .SYNOPSIS
    The case display fixed to one PC (host, GPU and datasource written in: public dashboards do not support
    variables), saved as its own dashboard and shared as a public link: a kiosk screen opens it without
    signing in, and nothing else in Grafana becomes visible. Returns Uid and Url.
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)]$CaseDisplay, [Parameter(Mandatory)][string]$HostName,
        [string]$Gpu, [Parameter(Mandatory)][string]$DatasourceUid, [string]$Version = (Get-WtfVersion), [string]$FolderUid)
    $case = if ($CaseDisplay -is [string]) { Get-Content -LiteralPath $CaseDisplay -Raw -Encoding UTF8 | ConvertFrom-Json } else { $CaseDisplay }
    $uid = Get-KioskDashboardUid $HostName
    $values = @{ host = $HostName; ds = $DatasourceUid }
    if ($Gpu) {
        # The variable holds "dGPU [#0]"; the profile's GPU sensor is "dGPU [#0]: <model>".
        # A 2.0 profile's is "gpu[0]", and the 2.0 dashboards' variable holds the index.
        if ($Gpu -cnotmatch '^gpu\[(\d+)\]\z' -and $Gpu -notmatch '^((?:d|i)?GPU \[#\d+\])') {
            throw "Not a GPU sensor name: '$Gpu' (expected such as 'dGPU [#0]: <model>' or 'gpu[0]')."
        }
        $values.gpu = $Matches[1]
    }
    $name = "$($case.title)"; if ($name.EndsWith(": $HostName")) { $name = $name.Substring(0, $name.Length - $HostName.Length - 2) }      # a 2.0 PC's own already names it
    $fixed = ConvertTo-FixedDashboard $case -Values $values -Uid $uid -Title "$name (kiosk): $HostName"
    $folder = Get-DashboardFolderTarget -State (Get-GrafanaDashboardState $Connection -Uid $uid) -Dashboard $fixed -FolderUid $FolderUid
    $null = Publish-GrafanaDashboard $Connection -Dashboard $fixed -Version $Version -FolderUid $folder -Overwrite
    $p = Set-GrafanaPublicDashboard $Connection -Uid $uid
    [pscustomobject]@{ Uid = $uid; Url = $p.Url }
}

function Remove-KioskDashboard {
    <#
    .SYNOPSIS
    Ends the public link of a PC's case display and removes the copy it shows. First the link: it must not outlive anything here.
    The copy is this PC's own and made anew by every install, so edits do not keep it. Throws when the link may still work: also for one of another server,
    or of an organization that this account does not see (its dashboard is "not found", and the link goes on working).
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$HostName, [Parameter(Mandatory)][string]$Link)
    if ($Link -notmatch '^(.+)/public-dashboards/([A-Za-z0-9-]+)\z') { throw 'the recorded link is not one of a public dashboard' }
    $server, $token = $Matches[1], $Matches[2]
    if (-not (Test-SameServer $server $Connection.Root)) { throw 'the link is on another Grafana than the one of this run' }
    Remove-KioskCopy -Connection $Connection -HostName $HostName
    $left = Invoke-GrafanaApi $Connection "api/public/dashboards/$token"
    if ($left.Status -ne 404) { throw "the link is not known to have ended (Grafana answers $($left.Status)); it may be in another organization" }
}

function Remove-KioskCopy {
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$HostName)
    $uid = Get-KioskDashboardUid $HostName
    $g = Invoke-GrafanaApi $Connection "api/dashboards/uid/$uid"
    if ($g.Status -eq 404) { return }
    if ($g.Status -ne 200) { throw "Reading the kiosk copy failed: $(Get-GrafanaErrorText $g)" }
    if ("$($g.Data.dashboard.title)" -notlike "*(kiosk): $HostName") { throw "the dashboard '$uid' is not this PC's kiosk copy" }
    $p = Invoke-GrafanaApi $Connection "api/dashboards/uid/$uid/public-dashboards"
    if ($p.Status -eq 200 -and $p.Data -and $p.Data.PSObject.Properties['uid'] -and $p.Data.uid) {
        $r = Invoke-GrafanaApi $Connection "api/dashboards/uid/$uid/public-dashboards/$($p.Data.uid)" -Method DELETE
        if ($r.Status -notin 200, 404) { throw "Grafana did not end the public link: $(Get-GrafanaErrorText $r)" }
    } elseif ($p.Status -notin 200, 404) { throw "Reading the public link failed: $(Get-GrafanaErrorText $p)" }
    $r = Invoke-GrafanaApi $Connection "api/dashboards/uid/$uid" -Method DELETE
    if ($r.Status -notin 200, 404) { throw "Grafana did not remove the kiosk copy: $(Get-GrafanaErrorText $r)" }
}

Export-ModuleMember -Function Find-GrafanaDashboardKind, Test-CanvasGrafana, Remove-KioskDashboard, Remove-UnchosenDashboard, Get-PcFolderUid, Initialize-GrafanaPcFolder, Get-DashboardHost, Move-GrafanaHistoryDashboard, Get-DashboardFolderTarget, Move-GrafanaHomeDashboard, Initialize-GrafanaFolder, Set-GrafanaDashboardReplaced, Invoke-GrafanaApi, ConvertTo-ComparableDashboard, New-GrafanaConnection, Test-GrafanaConnection, Get-GrafanaOrgAdvice, Get-GrafanaDashboardState, Publish-GrafanaDashboard, ConvertTo-FixedDashboard, Set-GrafanaPublicDashboard, Select-DashboardUpdate, Publish-DashboardCopy, Update-ProvisionedDashboard, New-GrafanaServiceAccountToken, Get-KioskDashboardUid, Publish-KioskDashboard
