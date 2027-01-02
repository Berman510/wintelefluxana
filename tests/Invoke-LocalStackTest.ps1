<#
.SYNOPSIS
Local stack test: really downloads, installs and starts InfluxDB and Grafana (install.ps1 -Local's
part), checks them, and rolls back. For CI runners; needs an elevated shell.

.DESCRIPTION
Everything goes to a throw-away folder in %ProgramData% (the installer refuses to run programs as
SYSTEM from one that is not protected, such as %TEMP%), on other ports (18086, 13000) and with its own
task prefix, so it never touches a real -Local install. Steps:
1. fresh install inside a transaction: InfluxDB answers, the database is created with the
   retention asked for (regression: a fresh InfluxDB has no databases at all, which crashed the
   install), a written point reads back, Grafana is healthy, the admin password works and the
   provisioned datasource reaches InfluxDB;
2. Undo-LocalStack (what install.ps1 does when a later step fails): tasks and folders gone;
3. fresh install again without sign-in (anonymous Viewer, generated admin password), committed
   (Complete-LocalStack), then a second run over it (database exists, programs kept), then an
   upgrade rolled back: the previous task definitions and states (running, disabled) come back,
   then Remove-LocalStack (an install moved to a remote InfluxDB): tasks, processes and program
   folders gone, the data folder kept;
4. teardown.
#>
[CmdletBinding()]
param([switch]$AllowOnThisMachine, [string]$ResultPath)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -and -not $AllowOnThisMachine) { throw 'This test registers scheduled tasks and starts InfluxDB and Grafana. It runs in CI; pass -AllowOnThisMachine to run it here anyway (it uses its own folders, ports and task names).' }
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Run from an elevated shell.' }
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'src\scripts\Wtf.Common.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\Influx.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\LocalStack.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\Grafana.psm1') -Force

$prefix = 'wtf-localtest'
$work = Join-Path $env:ProgramData ('wtf-ls-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$args0 = @{ InstallRoot = (Join-Path $work 'program'); DataRoot = (Join-Path $work 'data'); InfluxPort = 18086; GrafanaPort = 13000
    TaskPrefix = $prefix; RetentionDays = 7; Database = 'pcmetrics' }
$influx = 'http://127.0.0.1:18086'; $grafana = 'http://127.0.0.1:13000'
$pw = 'Lt-' + [guid]::NewGuid().ToString('N').Substring(0, 16)
$tasks = "$prefix InfluxDB", "$prefix Grafana"
foreach ($t in $tasks) { if (Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue) { throw "Task '$t' already exists; not touching it." } }

$results = New-Object Collections.Generic.List[object]
function Test-Step([string]$Name, [scriptblock]$Body) {
    try { $d = & $Body; $ok = $true } catch { $ok = $false; $d = "$_ $($_.ScriptStackTrace)" }
    $results.Add([pscustomobject]@{ Name = $Name; Passed = $ok; Detail = "$d" })
    if (-not $ok -and $env:GITHUB_ACTIONS -eq 'true') { Write-Host "::error title=Local stack $($Name.Replace(':', ' '))::$("$d".Replace('%', '%25').Replace("`r", '').Replace("`n", '%0A'))" }
    Write-Host ("[{0}] {1}{2}" -f $(if ($ok) { '+' } else { '-' }), $Name, $(if ($d) { " - $d" })) -ForegroundColor $(if ($ok) { 'Green' } else { 'Red' })
}
function Assert([bool]$c, [string]$m) { if (-not $c) { throw $m } }
function Install-Stack([switch]$Anonymous, [string]$HomeDashboard) {
    # Sign-in required: the password is given. Anonymous: none given, the installer generates and saves one.
    $tx = @{}
    $a = $args0.Clone(); $a.Transaction = $tx; if ($HomeDashboard) { $a.HomeDashboard = $HomeDashboard }
    if ($Anonymous) { $a.GrafanaAnonymous = $true } else { $a.GrafanaAdminPassword = (ConvertTo-SecureString $pw -AsPlainText -Force) }
    $null = & (Join-Path $repo 'src\scripts\Install-LocalStack.ps1') @a
    $tx.Tx
}
function Test-Stack([switch]$Anonymous) {
    $null = Invoke-WebRequest -UseBasicParsing -Uri "$influx/ping" -TimeoutSec 10
    # Authentication is on: nothing without an account; telegraf reads and writes; grafana only reads.
    $cred = Get-Content (Join-Path $work 'data\influxdb\credentials.json') -Raw | ConvertFrom-Json
    $th = New-InfluxHeaders -Major 1 -Username $cred.telegraf.user -Password $cred.telegraf.password
    $gh = New-InfluxHeaders -Major 1 -Username $cred.grafana.user -Password $cred.grafana.password
    $anon = $null; try { $anon = Invoke-InfluxQL -Url $influx -Database 'pcmetrics' -Query 'SHOW MEASUREMENTS' } catch { Write-Verbose "Refused, as expected: $($_.Exception.Message)" }
    Assert ($null -eq $anon) 'InfluxDB answered a query without signing in'
    $accounts = Invoke-InfluxQL -Url $influx -Query 'SHOW USERS' -Headers (New-InfluxHeaders -Major 1 -Username $cred.admin.user -Password $cred.admin.password)
    $accounts = @($accounts.series[0].values | ForEach-Object { "$($_[0]) $($_[1])" } | Sort-Object) -join ', '
    Assert ($accounts -eq 'grafana False, telegraf False, wtf_admin True') "InfluxDB's accounts (name, administrator): $accounts"
    $rp = Invoke-InfluxQL -Url $influx -Query 'SHOW RETENTION POLICIES ON "pcmetrics"' -Headers $th
    $dur = @($rp.series[0].values | Where-Object { $_[0] -eq 'autogen' } | ForEach-Object { $_[1] })
    Assert ($dur -contains '168h0m0s') "retention is $($dur -join ', '), expected 7 days"
    $stamp = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    Invoke-InfluxWrite -Url $influx -Major 1 -Database 'pcmetrics' -Headers $th -Lines "wtf_localtest,host=ci value=$stamp"
    $back = @(Get-InfluxQLColumn (Invoke-InfluxQL -Url $influx -Database 'pcmetrics' -Headers $gh -Query 'SELECT last("value") FROM "wtf_localtest"') 1)
    Assert ($back.Count -and [double]$back[0] -eq $stamp) "written point not read back with the grafana account ($back)"
    foreach ($q in 'CREATE DATABASE "wtf_probe"', 'DROP MEASUREMENT "wtf_localtest"', 'DELETE FROM "wtf_localtest"') {
        $done = $true; try { $null = Invoke-InfluxQL -Url $influx -Database 'pcmetrics' -Post -Headers $gh -Query $q } catch { $done = $false }
        Assert (-not $done) "the read-only grafana account could run: $q"
    }
    $script:points = [int](@(Get-InfluxQLColumn (Invoke-InfluxQL -Url $influx -Database 'pcmetrics' -Headers $th -Query 'SELECT count("value") FROM "wtf_localtest"') 1)[0])
    $h = Invoke-RestMethod -Uri "$grafana/api/health" -TimeoutSec 10
    Assert ($h.database -eq 'ok') "Grafana health: $($h | ConvertTo-Json -Compress)"
    $adminPw = $pw
    $pwFile = Join-Path $work 'data\grafana\admin-password.txt'
    if ($Anonymous) {
        Assert (Test-Path $pwFile) "no generated admin password in $pwFile"
        $adminPw = ((Get-Content $pwFile | Where-Object { $_ -like 'password: *' }) -replace '^password: ', '').Trim()
        $null = Invoke-RestMethod -Uri "$grafana/api/search" -TimeoutSec 10        # no sign-in
        # Read-only: a viewer may read (datasources are needed to query) but not change anything.
        $code = 0; try { $null = Invoke-WebRequest -UseBasicParsing -Method Post -Uri "$grafana/api/folders" -ContentType 'application/json' -Body '{"title":"anon-test"}' -TimeoutSec 10; $code = 200 } catch { $code = [int]$_.Exception.Response.StatusCode }
        Assert ($code -in 401, 403) "an anonymous visitor could create a folder (HTTP $code); expected read-only"
    } else {
        $code = 0; try { $null = Invoke-WebRequest -UseBasicParsing -Uri "$grafana/api/search" -TimeoutSec 10; $code = 200 } catch { $code = [int]$_.Exception.Response.StatusCode }
        Assert ($code -eq 401) "without signing in /api/search answered $code, expected 401"
    }
    $hdr = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("admin:$adminPw")) }
    $null = Invoke-RestMethod "$grafana/api/user" -Headers $hdr -TimeoutSec 10
    $ds = Invoke-RestMethod "$grafana/api/datasources/uid/wintelefluxana-pc-metrics/health" -Headers $hdr -TimeoutSec 30
    Assert ($ds.status -eq 'OK') "datasource health: $($ds | ConvertTo-Json -Compress)"
    # What a viewer could send through the datasource: InfluxDB must refuse anything that changes data.
    $qh = if ($Anonymous) { @{} } else { $hdr }
    $body = @{ from = 'now-5m'; to = 'now'; queries = @(@{ refId = 'A'; datasource = @{ uid = 'wintelefluxana-pc-metrics'; type = 'influxdb' }; query = 'CREATE DATABASE "wtf_probe"'; rawQuery = $true; resultFormat = 'table' }) } | ConvertTo-Json -Depth 6
    try { $null = Invoke-RestMethod -Method Post -Uri "$grafana/api/ds/query" -Headers $qh -ContentType 'application/json' -Body $body -TimeoutSec 30 } catch { Write-Verbose "refused: $_" }
    $dbs = @(Get-InfluxQLColumn (Invoke-InfluxQL -Url $influx -Query 'SHOW DATABASES' -Headers (New-InfluxHeaders -Major 1 -Username $cred.admin.user -Password $cred.admin.password)))
    Assert ($dbs -notcontains 'wtf_probe') 'a query sent through Grafana created a database'
    Assert ($dbs -contains 'pcmetrics') "database missing (have: $($dbs -join ', '))"
    "InfluxDB auth on, db+retention+write ok, read-only grafana account refused changes, Grafana healthy, datasource $($ds.status), $(if ($Anonymous) { 'anonymous viewing + generated admin password' } else { 'sign-in required' })"
}
function Get-Leftover {
    @(@($tasks | Where-Object { Get-ScheduledTask -TaskName $_ -ErrorAction SilentlyContinue } | ForEach-Object { "task $_" }) +
      @('program\influxdb', 'program\grafana', 'data\influxdb', 'data\grafana' | Where-Object { Test-Path (Join-Path $work $_) } | ForEach-Object { "folder $_" }) +
      @(Get-Process influxd, grafana -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($work, [StringComparison]::OrdinalIgnoreCase) } | ForEach-Object { "process $($_.Name)" }))
}

try {
    $tx = $null
    Test-Step '1. fresh install (transaction)' { $script:tx = Install-Stack; Assert ($null -ne $script:tx) 'no transaction returned'; Test-Stack }
    Test-Step '2. rollback removes everything it created' {
        $e = @(Undo-LocalStack $script:tx); Assert (-not $e.Count) "undo errors: $($e -join '; ')"
        $l = Get-Leftover; Assert (-not $l.Count) "left behind: $($l -join ', ')"; 'nothing left'
    }
    Test-Step '3a. fresh install without sign-in, committed' { $t = Install-Stack -Anonymous; Complete-LocalStack $t; Test-Stack -Anonymous }
    Test-Step '3b. second run over it (database exists, programs kept)' {
        # Unchanged programs are kept, not downloaded and unpacked again (1.6.2): the same files, created once.
        $exes = { @(Get-ChildItem (Join-Path $work 'program') -Recurse -Include 'influxd.exe', 'grafana-server.exe', 'grafana.exe' -ErrorAction SilentlyContinue) }
        $made = @{}; foreach ($f in & $exes) { $made[$f.FullName] = $f.CreationTimeUtc }
        Assert ($made.Count -ge 2) "test setup: found $($made.Count) program files"
        $t = Install-Stack -Anonymous -HomeDashboard 'wintelefluxana-canvas.json'; Complete-LocalStack $t      # as a 2.0 install does
        Assert ((Get-Content (Join-Path $work 'data\grafana\grafana.ini') -Raw) -match 'default_home_dashboard_path = \S*/wintelefluxana-canvas\.json') 'Grafana''s home page is not the Canvas overview'
        $redone = @(& $exes | Where-Object { -not $made.ContainsKey($_.FullName) -or $made[$_.FullName] -ne $_.CreationTimeUtc } | ForEach-Object Name)
        Assert (-not $redone.Count) "reinstalled although unchanged: $($redone -join ', ')"
        $prev = @(Get-ChildItem (Join-Path $work 'program'), (Join-Path $work 'data') -Recurse -Filter '*.previous' -ErrorAction SilentlyContinue)
        Assert (-not $prev.Count) "kept-aside copies left: $($prev.FullName -join ', ')"
        $before = $script:points
        $summary = Test-Stack -Anonymous
        Assert ($script:points -eq $before + 1) "history not kept across the second run ($before points before, $($script:points) after)"
        "$summary; programs kept ($($made.Count) files, not unpacked again)"
    }
    Test-Step '3c+. the install''s Grafana token; a kiosk link without sign-in; edits kept across a dashboard update' {
        $tokenFile = Join-Path $work 'data\grafana\wintelefluxana-token.txt'
        Assert (Test-Path $tokenFile) "no token in $tokenFile"
        $before = Get-Content $tokenFile -Raw
        $t = Install-Stack -Anonymous; Complete-LocalStack $t
        Assert ((Get-Content $tokenFile -Raw) -eq $before) 'a working token was replaced on the next run'
        $c = New-GrafanaConnection -Url $grafana -Root $grafana -Token (ConvertTo-SecureString $before.Trim() -AsPlainText -Force)
        $check = Test-GrafanaConnection $c -Datasource 'PC Metrics'
        Assert $check.Ok "token check: $($check.Problems -join ' ')"
        # Kiosk link: the case display fixed to one PC, opened without any session as a kiosk browser does.
        $case = Join-Path $work 'case-display.json'; $prof = Join-Path $repo 'tests\fixtures\profiles\v1-rtx5090-amd.json'
        & (Join-Path $repo 'src\scripts\New-CaseDisplayDashboard.ps1') -ProfilePath $prof -OutFile $case -Shape Wide 6>$null | Out-Null
        $gpu = (Get-Content $prof -Raw | ConvertFrom-Json).Gpu.Sensor
        $k = Publish-KioskDashboard $c -CaseDisplay $case -HostName 'LS-TEST-PC' -Gpu "$gpu" -DatasourceUid $check.DatasourceUid -Version '0.0.0'
        $tok = ($k.Url -split '/')[-1]
        $page = $null; try { $page = Invoke-WebRequest -UseBasicParsing -Uri $k.Url -TimeoutSec 15 } catch { $page = $null }
        Assert ($page -and $page.StatusCode -eq 200) 'the kiosk page did not open without signing in'
        $model = Invoke-RestMethod "$grafana/api/public/dashboards/$tok" -TimeoutSec 15
        $p = @($model.dashboard.panels | Where-Object { $_.PSObject.Properties['targets'] -and $_.targets }) | Select-Object -First 1
        $q = Invoke-WebRequest -UseBasicParsing -Method Post -Uri "$grafana/api/public/dashboards/$tok/panels/$($p.id)/query" -ContentType 'application/json' -Headers @{ Origin = $grafana } -TimeoutSec 30 `
            -Body '{"intervalMs":10000,"maxDataPoints":100,"timeRange":{"from":"now-15m","to":"now","timezone":"browser"}}'
        Assert ($q.StatusCode -eq 200 -and $q.Content -notmatch '"error"') "kiosk panel query: $($q.StatusCode) $($q.Content)"
        Assert ((Publish-KioskDashboard $c -CaseDisplay $case -HostName 'LS-TEST-PC' -Gpu "$gpu" -DatasourceUid $check.DatasourceUid -Version '0.0.0').Url -eq $k.Url) 'the kiosk link changed on the next run'
        # Provisioned from a file: an edit saved in Grafana survives a new file (Keep), and Replace takes the new one.
        $target = Join-Path $work 'data\grafana\dashboards\wintelefluxana-case.json'
        # The install already provisioned this uid: wait for THIS file (a marker in it), or the edit below races the
        # provisioner's reload of the copy and is overwritten (seen in CI).
        $marker = "test-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        $cj = Get-Content $case -Raw | ConvertFrom-Json; $cj.description = $marker
        [IO.File]::WriteAllText($target, ($cj | ConvertTo-Json -Depth 100), (New-Object Text.UTF8Encoding $false))
        $uid = $cj.uid
        $live = { $r = Invoke-GrafanaApi $c "api/dashboards/uid/$uid"; if ($r.Status -eq 200) { $r.Data.dashboard } }
        $loaded = { $d = & $live; $d -and $d.PSObject.Properties['description'] -and $d.description -eq $marker }
        $deadline = (Get-Date).AddSeconds(90); while (-not (& $loaded) -and (Get-Date) -lt $deadline) { Start-Sleep 3 }
        Assert (& $loaded) 'Grafana did not load the provisioned file within 90 s'
        Start-Sleep 12      # one whole provisioner cycle (10 s) after loading it, before editing
        $x = & $live; $x.panels[0].title = 'Mine'
        $saved = Invoke-GrafanaApi $c 'api/dashboards/db' -Method POST -Body @{ dashboard = $x; overwrite = $true; message = 'my edit' }
        Assert ($saved.Status -eq 200 -and (& $live).panels[0].title -eq 'Mine') "the edit was not saved: $($saved.Status), title '$((& $live).panels[0].title)'"
        $history = { $v = Invoke-GrafanaApi $c "api/dashboards/uid/$uid/versions?limit=6"; (@($v.Data.versions) | ForEach-Object { "v$($_.version) '$($_.message)' by $($_.createdBy) at $($_.created)" }) -join '; ' }
        $newFile = Join-Path $work 'case-new.json'; $n = Get-Content $case -Raw | ConvertFrom-Json; $n.description = 'next version'
        [IO.File]::WriteAllText($newFile, ($n | ConvertTo-Json -Depth 100), (New-Object Text.UTF8Encoding $false))
        $a1 = Update-ProvisionedDashboard -Connection $c -NewFile $newFile -TargetFile $target -Choice Keep -Version '0.0.0'
        Start-Sleep 35      # three provisioner cycles (10 s): with 30 s, Grafana 13.3.2 reloaded the file over the edit here
        Assert ($a1 -eq 'Kept' -and (& $live).panels[0].title -eq 'Mine') "Keep: $a1, title '$((& $live).panels[0].title)'; file written $((Get-Item $target).LastWriteTimeUtc.ToString('o')); versions: $(& $history)"
        $a2 = Update-ProvisionedDashboard -Connection $c -NewFile $newFile -TargetFile $target -Choice Replace -Version '0.0.0'
        $deadline = (Get-Date).AddSeconds(60); while ((& $live).description -ne 'next version' -and (Get-Date) -lt $deadline) { Start-Sleep 3 }
        Assert ($a2 -eq 'Replaced' -and (& $live).description -eq 'next version') "Replace: $a2, description '$((& $live).description)'"
        Remove-Item $target, $newFile, $case -Force
        "token kept across runs and accepted; kiosk link opens and queries without a session, same link on the next run; provisioned edit kept (Keep), replaced (Replace)"
    }
    Test-Step '3c. rollback of an upgrade restores the previous tasks (definition and state)' {
        # Before the "upgrade": the InfluxDB task has a definition of its own, the Grafana task is disabled and stopped.
        $it = $tasks[0]; $gt = $tasks[1]
        $xml = (Export-ScheduledTask -TaskName $it) -replace '<Description>[^<]*</Description>', '<Description>definition before the upgrade</Description>'
        # Registering anew ends the running instance: stop it fully first, then start it and wait until it answers.
        Stop-StackTask $it @($work); Register-ScheduledTask -TaskName $it -Xml $xml -Force | Out-Null; Start-ScheduledTask -TaskName $it
        $up = $false; foreach ($n in 1..60) { try { $null = Invoke-WebRequest "$influx/ping" -UseBasicParsing -TimeoutSec 5; $up = $true; break } catch { Start-Sleep -Seconds 1 } }
        Assert $up 'InfluxDB does not answer before the upgrade (test setup)'
        Stop-StackTask $gt @((Join-Path $work 'program\grafana'), (Join-Path $work 'data\grafana')); Disable-ScheduledTask -TaskName $gt | Out-Null
        $t = Install-Stack -Anonymous
        $seen = "captured before the upgrade: InfluxDB $($t.TaskBefore['Influx'].State), Grafana $($t.TaskBefore['Grafana'].State)"
        Assert ($t.TaskBefore['Influx'].State -eq 'Running' -and $t.TaskBefore['Grafana'].State -eq 'Disabled') "wrong state $seen"
        Assert ((Get-ScheduledTask -TaskName $it).Description -ne 'definition before the upgrade') 'the upgrade did not register the task anew (test is not testing anything)'
        $e = @(Undo-LocalStack $t); Assert (-not $e.Count) "undo errors: $($e -join '; ')"
        $up = $false; foreach ($n in 1..60) { try { $null = Invoke-WebRequest "$influx/ping" -UseBasicParsing -TimeoutSec 5; $up = $true; break } catch { Start-Sleep -Seconds 1 } }
        $i = Get-ScheduledTask -TaskName $it; $g = Get-ScheduledTask -TaskName $gt
        Assert ($i.Description -eq 'definition before the upgrade') "InfluxDB task definition not restored ($($i.Description))"
        Assert ($up -and "$($i.State)" -eq 'Running') "InfluxDB task was running before, is $($i.State), answers: $up ($seen)"
        Assert ("$($g.State)" -eq 'Disabled') "Grafana task was disabled before, is $($g.State)"
        Assert (-not @(Get-Process grafana -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($work, [StringComparison]::OrdinalIgnoreCase) }).Count) 'Grafana runs although its task was stopped and disabled before'
        'definition, running and disabled states restored'
    }
    Test-Step '3d. moving to a remote InfluxDB removes the running stack and keeps its data (Remove-LocalStack)' {
        Enable-ScheduledTask -TaskName $tasks[1] | Out-Null; Start-ScheduledTask -TaskName $tasks[1]
        $prog = Join-Path $work 'program'
        Remove-LocalStack -Tasks $tasks -ProgramFolders @((Join-Path $prog 'influxdb'), (Join-Path $prog 'grafana')) -InstallRoot $prog
        $l = @(Get-Leftover | Where-Object { $_ -notlike 'folder data\*' }); Assert (-not $l.Count) "left behind: $($l -join ', ')"
        Assert (Test-Path (Join-Path $work 'data\influxdb')) 'the InfluxDB data folder was deleted (it must be kept)'
        $up = try { $null = Invoke-WebRequest "$influx/ping" -UseBasicParsing -TimeoutSec 3; $true } catch { $false }
        Assert (-not $up) 'InfluxDB still answers'
        'tasks, processes and program folders gone; data kept'
    }
} finally {
    foreach ($t in $tasks) { try { Stop-StackTask $t @($work); if (Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $t -Confirm:$false } } catch { Write-Warning "teardown $t : $_" } }
    Start-Sleep -Seconds 2
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    Test-Step '4. teardown' { $l = Get-Leftover; Assert (-not $l.Count) "left behind: $($l -join ', ')"; Assert (-not (Test-Path $work)) "$work still exists" }
}
if ($ResultPath) { [IO.File]::WriteAllText([IO.Path]::GetFullPath($ResultPath), (ConvertTo-Json -InputObject ([object[]]$results.ToArray()) -Depth 3), (New-Object Text.UTF8Encoding $false)) }
$failed = @($results | Where-Object { -not $_.Passed })
Write-Host "$($results.Count - $failed.Count)/$($results.Count) steps passed"
exit $(if ($failed.Count) { 1 } else { 0 })
