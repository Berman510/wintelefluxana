# A throw-away InfluxDB and Grafana for the canvas overview's checks (tests/Invoke-CanvasCheck.ps1): the pinned versions
# (dependencies.json), as ordinary programs of the current user on this PC's own address, with everything in one folder that
# is deleted at the end. No service, no task, no administrator. ASCII on purpose (5.1).
$script:Repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1')
Import-Module (Join-Path $script:Repo 'src\scripts\Influx.psm1')
Import-Module (Join-Path $script:Repo 'src\scripts\Grafana.psm1')

function Get-StackProgram {
    <# The folder of a pinned program below -Folder; unpacked from its verified download when it is not there yet. #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Folder)
    $d = Get-WtfDependency $Name
    $target = Join-Path $Folder "$Name-$($d.version)"
    if (-not (Test-Path -LiteralPath $target)) {
        $null = New-Item -ItemType Directory -Force -Path $Folder
        $zip = Join-Path $Folder ([IO.Path]::GetFileName(([uri]$d.url).AbsolutePath)); $new = "$target.new"
        if (-not (Test-Path -LiteralPath $zip)) { Invoke-WebRequest -Uri $d.url -OutFile $zip -UseBasicParsing }
        if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $d.sha256) { throw "$zip is not the pinned $Name $($d.version)." }
        if (Test-Path -LiteralPath $new) { Remove-Item -LiteralPath $new -Recurse -Force }
        Expand-WtfZip -Path $zip -Destination $new
        Rename-Item -LiteralPath $new -NewName (Split-Path -Leaf $target)
    }
    $target
}
function Get-FreePort { $l = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0); $l.Start(); try { $l.LocalEndpoint.Port } finally { $l.Stop() } }

function Start-CanvasStack {
    <# -Programs: where the unpacked programs are kept between runs. -Folder: this run's data. -SubPath: Grafana below a path, as behind a proxy. #>
    param([Parameter(Mandatory)][string]$Programs, [Parameter(Mandatory)][string]$Folder, [string]$SubPath = '')
    $influxd = @(Get-ChildItem (Get-StackProgram 'influxdb' $Programs) -Recurse -Filter influxd.exe)[0].FullName
    $grafana = @(Get-ChildItem (Get-StackProgram 'grafana' $Programs) -Recurse -Filter grafana.exe)[0].FullName
    $null = New-Item -ItemType Directory -Force -Path $Folder
    $gh = Split-Path -Parent (Split-Path -Parent $grafana)
    # Of the plugins that come with Grafana only these two: starting all sixteen takes long.
    $bundled = New-Item -ItemType Directory -Force -Path (Join-Path $Folder 'plugins-bundled')
    foreach ($n in 'influxdb', 'canvas') { $from = Join-Path $gh "data\plugins-bundled\$n"; if (Test-Path -LiteralPath $from) { Copy-Item -LiteralPath $from -Destination $bundled -Recurse } }
    $ip = Get-FreePort; $rpc = Get-FreePort; $gp = Get-FreePort
    $s = [pscustomobject]@{ Folder = $Folder; InfluxUrl = "http://127.0.0.1:$ip"; GrafanaUrl = "http://127.0.0.1:$gp$SubPath"; Database = 'pcmetrics'; Processes = @(); Connection = $null }
    $path = { param($Leaf) (Join-Path $Folder $Leaf).Replace('\', '/') }
    $conf = Join-Path $Folder 'influxdb.conf'
    [IO.File]::WriteAllText($conf, @"
reporting-disabled = true
bind-address = "127.0.0.1:$rpc"
[meta]
  dir = "$(& $path 'influx/meta')"
[data]
  dir = "$(& $path 'influx/data')"
  wal-dir = "$(& $path 'influx/wal')"
[http]
  bind-address = "127.0.0.1:$ip"
  log-enabled = true
  access-log-path = "$(& $path 'influx-access.log')"
[monitor]
  store-enabled = false
"@)
    $password = [guid]::NewGuid().ToString('N')
    $ini = Join-Path $Folder 'grafana.ini'
    [IO.File]::WriteAllText($ini, @"
[server]
http_addr = 127.0.0.1
http_port = $gp
root_url = $($s.GrafanaUrl)/
serve_from_sub_path = $("$([bool]$SubPath)".ToLowerInvariant())
[paths]
data = $(& $path 'grafana')
logs = $(& $path 'grafana/log')
plugins = $(& $path 'grafana/plugins')
bundled_plugins = $(& $path 'plugins-bundled')
[security]
admin_password = $password
disable_gravatar = true
[auth.anonymous]
enabled = true
org_role = Viewer
[analytics]
reporting_enabled = false
check_for_updates = false
check_for_plugin_updates = false
[news]
news_feed_enabled = false
[plugins]
preinstall_disabled = true
plugin_admin_enabled = false
[log]
level = warn
"@)
    $start = { param($Exe, $Arguments, $Name) Start-Process -FilePath $Exe -ArgumentList $Arguments -WindowStyle Hidden -PassThru -WorkingDirectory $Folder -RedirectStandardOutput (Join-Path $Folder "$Name.out") -RedirectStandardError (Join-Path $Folder "$Name.err") }
    $s.Processes += & $start $influxd "-config `"$conf`"" 'influxd'
    $s.Processes += & $start $grafana "server --homepath `"$gh`" --config `"$ini`"" 'grafana'
    try {
        $until = [DateTime]::UtcNow.AddSeconds(90); $why = ''; $up = $false
        while (-not $up) {
            if ([DateTime]::UtcNow -gt $until -or @($s.Processes | Where-Object HasExited).Count) { throw "The test servers did not start ($why); see $Folder." }
            Start-Sleep -Milliseconds 500
            try { $null = Invoke-InfluxQL -Url $s.InfluxUrl -Query "CREATE DATABASE $($s.Database)" -Post -TimeoutSec 3; $up = (Invoke-WebRequest -UseBasicParsing -Uri "$($s.GrafanaUrl)/api/health" -TimeoutSec 3).StatusCode -eq 200 } catch { $why = "$_" }
        }
        $s.Connection = New-GrafanaConnection -Url $s.GrafanaUrl -Root $s.GrafanaUrl -Credential (New-Object pscredential 'admin', (ConvertTo-SecureString $password -AsPlainText -Force))
        # GET, as the installer sets it: the longest query has to fit an address. (The first start of a new Grafana makes its database: some seconds.) The second data source has nobody at its address: what a dashboard shows when the data source does not answer.
        foreach ($d in @('PC Metrics', 'wtf', $s.InfluxUrl, $true), @('Dead', 'dead', "http://127.0.0.1:$(Get-FreePort)", $false)) {
            $r = Invoke-GrafanaApi $s.Connection 'api/datasources' -Method POST -Body @{ name = $d[0]; uid = $d[1]; type = 'influxdb'; access = 'proxy'; url = $d[2]; isDefault = $d[3]; jsonData = @{ dbName = $s.Database; httpMode = 'GET'; version = 'InfluxQL' } }
            if ($r.Status -ne 200) { throw "The test data source was not made: $(Get-GrafanaErrorText $r)" }
        }
    } catch { Stop-CanvasStack $s; throw }
    $s
}
function Stop-CanvasStack {
    <# Ends the two programs it started, and the plugin programs Grafana started. -Remove: and deletes the run's folder. #>
    param([Parameter(Mandatory)]$Stack, [switch]$Remove)
    $ids = @($Stack.Processes | ForEach-Object Id)
    $children = @(Get-CimInstance Win32_Process -Filter "Name LIKE 'gpx[_]%'" | Where-Object { $ids -contains $_.ParentProcessId } | ForEach-Object { Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue })
    foreach ($p in @($Stack.Processes) + $children) { if (-not $p.HasExited) { Stop-Process -InputObject $p -Force -ErrorAction SilentlyContinue; $null = $p.WaitForExit(10000) } }
    if (-not $Remove) { return }
    for ($i = 0; $i -lt 20 -and (Test-Path -LiteralPath $Stack.Folder); $i++) { Start-Sleep -Milliseconds 250; Remove-Item -LiteralPath $Stack.Folder -Recurse -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $Stack.Folder) { Write-Warning "The test servers' folder is still in use: $($Stack.Folder)" }
}
function Invoke-StackQuery {
    <# Runs a panel's queries as the browser would, through Grafana, for a time range: refId -> its frames (or its error). #>
    param([Parameter(Mandatory)]$Stack, [Parameter(Mandatory)][object[]]$Target, [Parameter(Mandatory)][long]$From, [Parameter(Mandatory)][long]$To, [Collections.IDictionary]$Variable = @{}, [string]$Datasource = 'wtf')
    $queries = @(foreach ($t in $Target) {
        $q = $t.query.Replace('${__from}', "$From").Replace('${__to}', "$To")
        foreach ($k in $Variable.Keys) { $q = $q.Replace('${' + $k + '}', $Variable[$k]).Replace('$' + $k, $Variable[$k]) }
        @{ refId = $t.refId; datasource = @{ type = 'influxdb'; uid = $Datasource }; rawQuery = $true; resultFormat = $t.resultFormat; query = $q; alias = "$($t.alias)"; intervalMs = 10000; maxDataPoints = 1000 }
    })
    $r = Invoke-GrafanaApi $Stack.Connection 'api/ds/query' -Method POST -Body @{ from = "$From"; to = "$To"; queries = $queries }
    $out = [ordered]@{}
    foreach ($t in $Target) { $out[$t.refId] = if ($r.Data) { $r.Data.results.($t.refId) } }
    $out
}
Export-ModuleMember -Function Start-CanvasStack, Stop-CanvasStack, Invoke-StackQuery
