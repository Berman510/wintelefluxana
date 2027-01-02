<#
.SYNOPSIS
Runs scripts/Install-LocalStack.ps1 against doubles, for LocalStack.Tests.ps1: the real script and its real
transaction, folders and permissions, with small ZIPs as the pinned downloads.

.DESCRIPTION
Runs in a process of its own. Scheduled tasks, web requests, waiting and the firewall are functions defined here, which
come before the cmdlets of the same names in every module: no task is registered and nothing is started or contacted.
scripts\PortFilter.psm1, which closes a port on this PC, is replaced by a stand-in in the copy of the installer.
The real commands for tasks and the firewall are functions too, and loading their module would replace the doubles. So
no module loads by itself here, and Confirm-Double checks where each one comes from before every run: without that,
this would register SYSTEM tasks on the PC it runs on. A command the installer starts to use needs a double as well.
Needs an elevated shell. -Root is a folder this makes, below a protected one (the test takes ProgramData); the caller
deletes it.
Writes what happened in each scenario to -ResultPath as JSON.
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The doubles are called from modules, and share their state.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'That is what a double does.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The doubles take what the real commands take.')]
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$ResultPath, [switch]$CheckOnly)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$WarningPreference = 'SilentlyContinue'
Import-Module Microsoft.PowerShell.Management, Microsoft.PowerShell.Utility, Microsoft.PowerShell.Security
$global:PSModuleAutoLoadingPreference = 'None'
if (Get-Module ScheduledTasks, NetSecurity, NetTCPIP, CimCmdlets) { throw 'The commands for tasks or the firewall are loaded already: start this in a process of its own.' }
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem

# ------------------------------------------------------------------ the doubles
$global:D = @{ Tasks = @{}; Filter = 0; PortAsked = 0; Accounts = [ordered]@{}; Databases = New-Object Collections.Generic.List[string]; Fail = ''; Skew = 0; Downloads = New-Object Collections.Generic.List[string]; StagingProblems = New-Object Collections.Generic.List[string]; Root = $Root; Calls = New-Object Collections.Generic.List[string] }
function global:Get-ScheduledTask { [CmdletBinding()] param([string]$TaskName, [string]$TaskPath) if ($global:D.Tasks.ContainsKey($TaskName)) { $global:D.Tasks[$TaskName] } }
function global:New-DoubleTask([string]$Name, [string]$Exe, [string]$User, [string]$State, [string]$Xml) {
    $global:D.Tasks[$Name] = [pscustomobject]@{ TaskName = $Name; TaskPath = '\'; State = $State; Principal = [pscustomobject]@{ UserId = $User }; Actions = @([pscustomobject]@{ Execute = $Exe; Arguments = '' }); Xml = $Xml }
}
function global:Register-ScheduledTask {
    [CmdletBinding()] param([string]$TaskName, $InputObject, [string]$Xml, [switch]$Force)
    $global:D.Calls.Add("register $TaskName")
    if ($global:D.Fail -eq 'grafana-register' -and $TaskName -like '*Grafana' -and -not $Xml) { throw 'injected: the task could not be registered' }
    if ($global:D.Tasks.ContainsKey($TaskName) -and -not $Force) { throw "The task $TaskName already exists" }
    if ($Xml) { $p = $Xml.Split('|'); New-DoubleTask $TaskName $p[1] $p[2] 'Ready' $Xml }
    else { if ($InputObject.User -ne 'S-1-5-18') { throw "registered for $($InputObject.User)" }; $exe = $InputObject.Actions[0].Execute; New-DoubleTask $TaskName $exe 'SYSTEM' 'Ready' "xml|$exe|SYSTEM|$([guid]::NewGuid())" }
}
function global:Unregister-ScheduledTask { [CmdletBinding(SupportsShouldProcess)] param([string]$TaskName) $global:D.Calls.Add("unregister $TaskName"); $global:D.Tasks.Remove($TaskName) }
function global:Export-ScheduledTask { param([string]$TaskName, [string]$TaskPath) $global:D.Tasks[$TaskName].Xml }
function global:Disable-ScheduledTask { param([string]$TaskName) $global:D.Tasks[$TaskName].State = 'Disabled' }
function global:Stop-ScheduledTask { [CmdletBinding()] param([string]$TaskName) $global:D.Calls.Add("stop $TaskName"); if ($global:D.Tasks[$TaskName].State -eq 'Running') { $global:D.Tasks[$TaskName].State = 'Ready' } }
function global:Start-ScheduledTask {
    [CmdletBinding()] param([string]$TaskName)
    # As SYSTEM would: whatever could be changed by others at this moment would run or be read as SYSTEM.
    $global:D.Calls.Add("start $TaskName")
    $part = if ($TaskName -like '*InfluxDB') { 'influxdb' } else { 'grafana' }
    if (-not (Test-Path -LiteralPath $global:D.Tasks[$TaskName].Actions[0].Execute)) { throw "The program of $TaskName is missing" }
    foreach ($p in "program\$part", "data\$part") { foreach ($x in @(Find-ServiceTrustProblem -Path (Join-Path $global:D.Root $p) -Ancestors)) { $global:D.StagingProblems.Add("started with $($x.Path): $($x.Problem)") } }
    $global:D.Tasks[$TaskName].State = 'Running'
    # What the programs write belongs to Administrators: they run as SYSTEM.
    $me = if (Get-Command Set-NewFileOwner -ErrorAction SilentlyContinue) { Set-NewFileOwner }
    foreach ($f in $(if ($part -eq 'influxdb') { 'data\influxdb\meta\meta.db', 'data\influxdb\data\shard.tsm' } else { 'data\grafana\data\grafana.db', 'data\grafana\logs\grafana.log' })) {
        $f = Join-Path $global:D.Root $f
        if (-not (Test-Path -LiteralPath $f)) { [void][IO.Directory]::CreateDirectory((Split-Path -Parent $f)); [IO.File]::WriteAllText($f, 'written while running') }
    }
    if ($me) { $null = Set-NewFileOwner -Sid $me }
}
function global:New-ScheduledTaskAction { param([string]$Execute, [string]$Argument, [string]$WorkingDirectory) [pscustomobject]@{ Execute = $Execute; Arguments = $Argument; WorkingDirectory = $WorkingDirectory } }
function global:New-ScheduledTaskTrigger { param([switch]$AtStartup) 'startup' }
function global:New-ScheduledTaskPrincipal { param([string]$UserId, [string]$LogonType, [string]$RunLevel) $UserId }
function global:New-ScheduledTaskSettingsSet { 'settings' }
function global:New-ScheduledTask { param($Action, $Trigger, $Principal, $Settings, [string]$Description) [pscustomobject]@{ Actions = @($Action); User = $Principal } }
function global:Enable-ScheduledTask { throw 'not in this test' }
function global:New-NetFirewallRule { throw 'not in this test' }
function global:Remove-NetFirewallRule { throw 'not in this test' }
function global:Get-NetFirewallApplicationFilter { throw 'not in this test' }
function global:Stop-Process { throw 'not in this test' }
function global:Get-NetFirewallRule { [CmdletBinding()] param([string]$DisplayName) }
function global:Get-NetTCPConnection {
    # Another program takes InfluxDB's second port after setup has looked at the ports for the first time: it is this process.
    [CmdletBinding()] param([string]$State, [int]$LocalPort)
    if ($global:D.Fail -like 'port-taken*' -and $LocalPort -eq 58088 -and $global:D.PortAsked++) { [pscustomobject]@{ LocalAddress = $(if ($global:D.Fail -eq 'port-taken-elsewhere') { '::1' } else { '0.0.0.0' }); LocalPort = $LocalPort; OwningProcess = $(if ($global:D.Fail -eq 'port-taken-by-system') { 4 } else { $PID }) } }
}
function global:Get-CimInstance { [CmdletBinding()] param([string]$ClassName, [string]$Filter) }       # no processes to stop
function global:Start-Sleep { param([int]$Seconds, [int]$Milliseconds) }
function global:Get-Date { $global:D.Skew += 15; [DateTime]::Now.AddSeconds($global:D.Skew) }
function global:Invoke-RestMethod { throw 'not in this test' }
function global:Invoke-WebRequest {
    [CmdletBinding()] param([string]$Uri, [string]$OutFile, [switch]$UseBasicParsing, [string]$Method, $Headers, $Body, [int]$TimeoutSec, [int]$MaximumRedirection, [string]$ContentType)
    if ($OutFile) {
        $global:D.Downloads.Add((Split-Path -Leaf $OutFile))
        if ($global:D.Fail -eq 'open-data' -and $OutFile -like '*grafana*') { Open-ToUsers (Join-Path $global:D.Root 'data\influxdb\data') }
        $dir = Split-Path -Parent $OutFile
        foreach ($x in @(Find-ServiceTrustProblem -Path $dir -Ancestors)) { $global:D.StagingProblems.Add("downloaded into $($x.Path): $($x.Problem)") }
        Copy-Item -LiteralPath (Join-Path $global:D.Root "zips\$(Split-Path -Leaf $OutFile)") $OutFile
        return
    }
    if ($Uri -like '*/ping' -and $global:D.Fail -eq 'influx-silent') { throw 'injected: no answer' }
    if ($Uri -like '*/api/health' -and $global:D.Fail -eq 'grafana-silent') { throw 'injected: no answer' }
    if ($Body -and "$($Body.q)" -like 'GRANT READ*' -and $global:D.Fail -eq 'influx-grant') { throw 'injected: the account could not be set up' }
    [pscustomobject]@{ StatusCode = 200; Content = $(if ($Uri -like '*/query*') { Get-InfluxAnswer $(if ($Body) { "$($Body.q)" } else { [uri]::UnescapeDataString(($Uri -replace '^.*[?&]q=|&.*$')) }) $Headers } else { '{}' }) }
}
function global:Get-InfluxAnswer([string]$Query, $Headers) {
    # Accounts as InfluxDB has them: without one, it only makes the first administrator, and it does that for anyone.
    $a = $global:D.Accounts
    $user = if ($Headers -and $Headers.Authorization) { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($Headers.Authorization -replace '^Basic '))).Split(':')[0] }
    $first = -not @($a.Values -eq $true).Count -and $Query -like 'CREATE USER * WITH ALL PRIVILEGES'
    if (-not $first -and -not ($user -and $a.Contains($user))) { throw 'injected: (401) Unauthorized' }
    if ($first -and $global:D.Fail -eq 'influx-not-first') { $a['someone'] = $true; throw 'injected: (401) Unauthorized' }
    # Its accounts are not those of the (new) accounts file: the passwords differ.
    if ($global:D.Fail -eq 'influx-other-accounts') { throw 'injected: (401) Unauthorized' }
    if ($first -and $global:D.Fail -eq 'influx-no-answer') { $a['wtf_admin'] = $true; $a['someone'] = $true; throw 'injected: the operation has timed out' }
    $rows = @()
    if ($Query -match '^CREATE USER "([^"]+)"') {
        $a[$Matches[1]] = $first
        if ($first -and $global:D.Fail -eq 'influx-second-admin') { $a['someone'] = $true }
        if ($first -and $global:D.Fail -eq 'influx-own-name') { $a['telegraf'] = $true }
        if ($first -and $global:D.Fail -eq 'influx-second-account') { $a['someone'] = $false }
        if ($first -and $global:D.Fail -eq 'influx-database') { $global:D.Databases.Add('pcmetrics') }
    }
    elseif ($Query -match '^CREATE DATABASE "([^"]+)"') { $global:D.Databases.Add($Matches[1]) }
    elseif ($Query -eq 'SHOW USERS') { $rows = @($a.Keys | ForEach-Object { "[`"$_`",$("$($a[$_])".ToLowerInvariant())]" }) }
    elseif ($Query -eq 'SHOW DATABASES') { $rows = @($global:D.Databases | ForEach-Object { "[`"$_`"]" }) }
    if ($rows.Count) { "{`"results`":[{`"statement_id`":0,`"series`":[{`"columns`":[],`"values`":[$($rows -join ',')]}]}]}" } else { '{"results":[{"statement_id":0}]}' }
}

function Confirm-Double {
    # Every command the installer has for tasks, the firewall, processes and the web is the one defined in this file.
    $used = @(Get-ChildItem "$src\scripts\Install-LocalStack.ps1", "$src\scripts\LocalStack.psm1", "$src\scripts\Uninstall.psm1" | Select-String -AllMatches -Pattern '\b[A-Z][a-z]+-(ScheduledTask\w*|Net[A-Z]\w+|Cim\w+|Service|Process|WebRequest|RestMethod)\b' | ForEach-Object { $_.Matches } | ForEach-Object Value | Sort-Object -Unique)
    foreach ($n in $used | Where-Object { $_ -notin 'Get-Process', 'Wait-Process' }) {
        $c = Get-Command $n -ErrorAction SilentlyContinue
        if (-not $c -or $c.CommandType -ne 'Function' -or $c.ScriptBlock.File -ne $PSCommandPath) { throw "$n is not the double: stopped before anything real is touched." }
    }
    if ([IO.File]::ReadAllText("$src\scripts\PortFilter.psm1") -cne $standIn -or @(Get-Module PortFilter -All | Where-Object { $_.Path -ne "$src\scripts\PortFilter.psm1" }).Count) { throw 'PortFilter.psm1 is not the stand-in: stopped before anything real is touched.' }
    $used
}

# ------------------------------------------------------------------ a small copy of the installer, with small programs
Import-Module (Join-Path $Repo 'src\scripts\Wtf.Common.psm1') -Force
$why = New-ProtectedInstallDirectory -Path $Root; if ($why) { throw $why }
$src = Join-Path $Root 'pkg\src'
[void][IO.Directory]::CreateDirectory("$src\scripts"); [void][IO.Directory]::CreateDirectory("$Root\zips")
Copy-Item (Join-Path $Repo 'src\scripts\*.ps*1') "$src\scripts"
Copy-Item (Join-Path $Repo 'src\VERSION') $src
Add-Content "$src\scripts\Grafana.psm1" "`r`nfunction Invoke-GrafanaHttp { @{ Status = 503; Body = '' } }"      # it does not use Invoke-WebRequest
$standIn = @'
function Get-PortFilter { if ($global:D.Fail -eq 'filter-refused') { throw 'injected: Access is denied' }; $global:D.Filter }
function Set-PortFilter { param([int]$Port) if ($global:D.Filter -eq $Port) { return $false }; $global:D.Calls.Add("close $Port"); $global:D.Filter = $Port; $true }
function Remove-PortFilter { $was = $global:D.Filter; if ($was) { $global:D.Calls.Add('open again'); $global:D.Filter = 0 }; [bool]$was }
function Test-LocalPort { param([int]$Port) $global:D.Fail -eq 'still-answers' -or $global:D.Filter -ne $Port }
'@
[IO.File]::WriteAllText("$src\scripts\PortFilter.psm1", $standIn)
$sha = @{}
foreach ($v in '1.0', '2.0') {
    foreach ($z in @{ Name = "influxdb-$v.zip"; Files = "influxdb-$v/influxd.exe", "influxdb-$v/influx.exe" }, @{ Name = "grafana-$v.zip"; Files = "grafana-$v/bin/grafana.exe", "grafana-$v/public/app.js", "grafana-$v/data/plugins-bundled/influxdb/plugin.json" }) {
        $fs = [IO.File]::Open("$Root\zips\$($z.Name)", 'Create'); $a = New-Object IO.Compression.ZipArchive($fs, [IO.Compression.ZipArchiveMode]::Create)
        foreach ($n in $z.Files) { $w = New-Object IO.StreamWriter($a.CreateEntry($n).Open()); $w.Write("$n of $v"); $w.Dispose() }
        $a.Dispose(); $fs.Dispose()
        $sha[$z.Name] = (Get-FileHash -LiteralPath "$Root\zips\$($z.Name)" -Algorithm SHA256).Hash
    }
}
function Set-Pinned([string]$Version, [switch]$WrongGrafana) {
    $dep = @{}
    foreach ($n in 'influxdb', 'grafana') {
        $h = $sha["$n-$Version.zip"]; if ($WrongGrafana -and $n -eq 'grafana') { $h = '0' * 64 }
        $dep[$n] = @{ version = $Version; url = "http://127.0.0.1/$n-$Version.zip"; sha256 = $h; archive = 'zip'; executable = $(if ($n -eq 'grafana') { 'bin/grafana.exe' } else { 'influxd.exe' }); signature = @{ required = $false } }
    }
    [IO.File]::WriteAllText("$src\dependencies.json", (@{ dependencies = $dep } | ConvertTo-Json -Depth 5))
}
Import-Module "$src\scripts\Wtf.Common.psm1" -Force
# New files belong to the account that runs this: the harder case, and how it is without UAC or from Git Bash.
Import-Module "$src\scripts\LocalStack.psm1" -Force
Import-Module "$src\scripts\Grafana.psm1" -Force
if (Get-Command Set-NewFileOwner -ErrorAction SilentlyContinue) { $null = Set-NewFileOwner -Sid ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value) }
if ($CheckOnly) { Import-Module "$src\scripts\Influx.psm1", "$src\scripts\Grafana.psm1" -Force; Confirm-Double; return }
$prog = Join-Path $Root 'program'; $data = Join-Path $Root 'data'
$password = New-Object Security.SecureString; foreach ($c in 'only-for-this-test'.ToCharArray()) { $password.AppendChar($c) }

function Get-Snapshot {
    # Every folder and file of the two roots with its content and who else could change it, and every task with its definition and state.
    $o = New-Object Collections.Generic.List[string]
    foreach ($r in $prog, $data) {
        if (-not (Test-Path -LiteralPath $r)) { continue }
        foreach ($e in @(Get-Item -LiteralPath $r -Force) + @(Get-ChildItem -LiteralPath $r -Recurse -Force)) {
            $o.Add("$($e.FullName.Substring($Root.Length)) | $(if (-not $e.PSIsContainer) { [IO.File]::ReadAllText($e.FullName) }) | $(Test-AdminOnlyAcl -Path $e.FullName -Explain)")
        }
    }
    foreach ($t in $global:D.Tasks.Values) { $o.Add("task $($t.TaskName) $($t.State) $($t.Xml)") }
    $o.Add("closed port $($global:D.Filter)")
    [string[]]@($o | Sort-Object)
}
function Reset-Install {
    foreach ($r in $prog, $data) { if (Test-Path -LiteralPath $r) { Remove-SafePath -Path $r -Under @($Root) } }
    $global:D.Tasks = @{}; $global:D.Filter = 0; $global:D.Fail = ''; $global:D.Accounts.Clear(); $global:D.Databases.Clear()
}
function Invoke-Install([string]$Fail = '', [switch]$Force, [int]$InfluxPort = 58086) {
    $null = Confirm-Double
    $global:D.Fail = $Fail; $global:D.PortAsked = 0; $global:D.Downloads.Clear(); $global:D.StagingProblems.Clear(); $global:D.Calls.Clear()
    $err = $null; $done = $null; $said = New-Object Collections.Generic.List[string]; $global:WarningPreference = 'Continue'
    try { & "$src\scripts\Install-LocalStack.ps1" -InstallRoot $prog -DataRoot $data -TaskPrefix 'wtf-double' -InfluxPort $InfluxPort -GrafanaPort 58300 -GrafanaAdminPassword $password -Force:$Force 6>$null 3>&1 | ForEach-Object { if ($_ -is [Management.Automation.WarningRecord]) { $said.Add("$_") } else { $done = $_ } } }
    catch { $err = "$($_.Exception.Message)" }
    $global:D.Fail = ''; $global:WarningPreference = 'SilentlyContinue'
    [ordered]@{ Error = $err; PortWarnings = [string[]]@($said | Where-Object { $_ -like 'Port *' }); Closed = $global:D.Filter; Recorded = $(if ($done) { $done.PortFilter }); Downloads = [string[]]$global:D.Downloads.ToArray(); Unsafe = [string[]]$global:D.StagingProblems.ToArray(); Calls = [string[]]$global:D.Calls.ToArray()
        Leftovers = [string[]]@(Get-ChildItem -LiteralPath $prog, $data -Recurse -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^stack-|\.previous$' } | ForEach-Object FullName) }
}
function global:Open-ToUsers([string]$Path) {
    $acl = Get-Acl -LiteralPath $Path
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545'), 'Modify', 'Allow'))); Set-Acl -LiteralPath $Path -AclObject $acl
}
$results = [ordered]@{}
function Add-Scenario([string]$Name, [scriptblock]$Body) {
    Reset-Install; Set-Pinned '1.0'
    $results[$Name] = try { & $Body } catch { [ordered]@{ Harness = "$_ $($_.ScriptStackTrace)" } }
}

# ------------------------------------------------------------------ what works
Add-Scenario 'fresh' {
    $r = Invoke-Install
    $r.Tasks = [string[]]@($global:D.Tasks.Values | ForEach-Object { "$($_.TaskName) $($_.State)" } | Sort-Object)
    $r.Accounts = [string[]]@($global:D.Accounts.Keys | ForEach-Object { "$_ $($global:D.Accounts[$_])" }); $r.Databases = [string[]]$global:D.Databases.ToArray()
    $r.Marker = Test-Path -LiteralPath "$data\influxdb\accounts-not-checked.txt"
    $r.PasswordLeft = [IO.File]::ReadAllText("$data\grafana\grafana.ini").Contains('only-for-this-test')
    $r.Again = Invoke-Install
    $r
}
Add-Scenario 'upgrade' { $null = Invoke-Install; Set-Pinned '2.0'; $r = Invoke-Install; $r.Program = [IO.File]::ReadAllText("$prog\grafana\public\app.js"); $r }
Add-Scenario 'changed file' {
    $null = Invoke-Install; $f = "$prog\grafana\public\app.js"; $was = [IO.File]::ReadAllText($f)
    [IO.File]::WriteAllText($f, $was.ToUpper())       # as long as before, permissions unchanged
    $r = Invoke-Install; $r.Same = [IO.File]::ReadAllText($f) -ceq $was; $r
}
Add-Scenario 'open program' { $null = Invoke-Install; Open-ToUsers "$prog\influxdb\influx.exe"; Invoke-Install }
Add-Scenario 'install of 2.0.0' {
    $null = Invoke-Install
    foreach ($n in 'influxdb', 'grafana') { Remove-Item "$prog\$n\wintelefluxana-files.txt" -ErrorAction SilentlyContinue; [IO.File]::WriteAllText("$prog\$n\wintelefluxana-version.txt", "1.0 $($sha["$n-1.0.zip"])") }
    $r = Invoke-Install; $r.Again = Invoke-Install; $r
}
Add-Scenario 'killed between the renames' { $null = Invoke-Install; [IO.Directory]::Move("$prog\grafana", "$prog\grafana.previous"); [void][IO.Directory]::CreateDirectory("$prog\stack-0123456789ab"); Set-Pinned '2.0'; Invoke-Install }
Add-Scenario 'files made by the installer' {
    # New files belong to the account here (above), and yet all of this has to pass the check of the next upgrade.
    $r = Invoke-Install; $new = Join-Path $Root 'new.json'; $target = "$data\grafana\dashboards\pc.json"
    $r.Written = [string[]]@(foreach ($t in 'one', 'two') { [IO.File]::WriteAllText($new, "{`"title`":`"$t`"}"); Update-ProvisionedDashboard -NewFile $new -TargetFile $target -Choice Replace })
    $r.NewOwner = (Get-Acl -LiteralPath $new).GetOwner([Security.Principal.SecurityIdentifier]).Value
    $r.Problem = Get-StackDataProblem -DataRoot $data; $r.Again = Invoke-Install; $r
}
function Set-Theirs([string]$Path) { $null = icacls $Path /setowner "*$([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)" /T /C /Q }
Add-Scenario 'the way on' {
    # An install that belongs to the administrator who made it: refused, then the commands of the message, then the upgrade.
    $null = Invoke-Install; [IO.File]::WriteAllText("$data\influxdb\data\shard.tsm", 'history'); $was = [IO.File]::ReadAllText("$data\influxdb\credentials.json")
    foreach ($d in 'influxdb', 'grafana') { Set-Theirs "$data\$d" }; Open-ToUsers "$data\grafana\data"
    Set-Pinned '2.0'; $said = New-Object Collections.Generic.List[string]
    for ($i = 0; $i -lt 3; $i++) {
        $r = Invoke-Install; if (-not $r.Error) { break }
        $said.Add($r.Error); $cmds = [regex]::Matches($r.Error, 'icacls "[^"]+" /(setowner|reset|inheritance)[^;]*?(?=;|\. \()')
        if (-not $cmds.Count -or $cmds.Count % 3) { throw "Not three commands for each folder in: $($r.Error)" }
        foreach ($c in $cmds) { $null = & ([scriptblock]::Create($c.Value)) }
    }
    $r.Said = [string[]]$said.ToArray(); $r.Kept = [IO.File]::ReadAllText("$data\influxdb\data\shard.tsm") -eq 'history' -and [IO.File]::ReadAllText("$data\influxdb\credentials.json") -ceq $was; $r
}
Add-Scenario 'data opened during the install' { $null = Invoke-Install; Set-Pinned '2.0'; $r = Invoke-Install -Fail 'open-data'; $r.States = [string[]]@($global:D.Tasks.Values | ForEach-Object { $_.State }); $r }
# ------------------------------------------------------------------ the check of the first accounts, over data that stays after a rollback
function New-DataWithoutAccount { $null = Invoke-Install; $global:D.Accounts.Clear(); [IO.File]::Delete("$data\influxdb\credentials.json") }
function Get-AccountState { [string[]]@($global:D.Accounts.Keys | ForEach-Object { "$_ $($global:D.Accounts[$_])" }) }
$marker = "$data\influxdb\accounts-not-checked.txt"
Add-Scenario 'second administrator over old data' {
    New-DataWithoutAccount
    $r = Invoke-Install -Fail 'influx-second-admin'; $r.Accounts = Get-AccountState; $r.MarkerProblem = $(if (Test-Path -LiteralPath $marker) { Test-AdminOnlyAcl -Path $marker -Explain } else { "missing" })
    $r.Again = Invoke-Install
    $global:D.Accounts.Remove('someone'); $r.Cleared = Invoke-Install; $r.Marker = Test-Path -LiteralPath $marker
    $global:D.Accounts['mine'] = $true; $r.OwnAdmin = Invoke-Install; $r
}
Add-Scenario 'an unfinished first run' {
    # Ended between the first account and its check, with a database somebody else made: a new InfluxDB has none.
    $null = Invoke-Install; [IO.File]::WriteAllText($marker, 'new'); $null = icacls $marker /setowner '*S-1-5-32-544' /Q
    $r = Invoke-Install; $global:D.Databases.Clear(); $r.Again = Invoke-Install; $r.Marker = Test-Path -LiteralPath $marker; $r
}
Add-Scenario 'accounts file restored' {
    # InfluxDB has accounts, one of them its owner's, and the file is gone for one run: nothing was made, so nothing is checked later.
    $null = Invoke-Install; $global:D.Accounts['mine'] = $true; $f = "$data\influxdb\credentials.json"; $was = [IO.File]::ReadAllText($f)
    [IO.File]::Delete($f); $r = Invoke-Install -Fail 'influx-other-accounts'; $r.Marker = Test-Path -LiteralPath $marker
    Write-RestrictedFile -Path $f -Content $was; $r.Again = Invoke-Install; $r
}
Add-Scenario 'no answer to the first account' { New-DataWithoutAccount; $r = Invoke-Install -Fail 'influx-no-answer'; $r.Again = Invoke-Install; $r }
# ------------------------------------------------------------------ the port InfluxDB uses for backup and restore
Add-Scenario 'port of an earlier version' { $null = Invoke-Install; $global:D.Filter = 0; Set-Pinned '2.0'; Invoke-Install }
Add-Scenario 'another port' { $null = Invoke-Install; $r = Invoke-Install -InfluxPort 58096; $r.Back = Invoke-Install -Fail 'grafana-silent'; $r }
foreach ($f in 'filter-refused', 'still-answers', 'port-taken', 'port-taken-elsewhere', 'port-taken-by-system') { Add-Scenario $f { Invoke-Install -Fail $f } }
Add-Scenario 'port taken later' { $null = Invoke-Install; Invoke-Install -Fail 'port-taken' }
# ------------------------------------------------------------------ what is refused, with everything left as it was
function Invoke-Refused([scriptblock]$Change) {
    & $Change; $before = Get-Snapshot
    $r = Invoke-Install; $r.Difference = [string[]]@(Compare-Object $before (Get-Snapshot) | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" }); $r
}
Add-Scenario 'planted accounts' { Invoke-Refused { New-RestrictedDirectory $data | Out-Null; [void][IO.Directory]::CreateDirectory("$data\influxdb"); [IO.File]::WriteAllText("$data\influxdb\credentials.json", '{'); Open-ToUsers "$data\influxdb" } }
Add-Scenario 'planted data root' { Invoke-Refused { [void][IO.Directory]::CreateDirectory("$data\grafana"); [IO.File]::WriteAllText("$data\grafana\admin-password.txt", 'password: x'); Open-ToUsers $data } }
foreach ($f in 'influxdb', 'influxdb\credentials.json', 'influxdb\influxdb.conf', 'influxdb\meta\meta.db', 'grafana\grafana.ini', 'grafana\data\grafana.db', 'grafana\logs\grafana.log', 'grafana\provisioning\dashboards\wintelefluxana.yaml', 'grafana\plugins') {
    Add-Scenario "open: $f" { Invoke-Refused { $null = Invoke-Install; Open-ToUsers "$data\$f" } }
    Add-Scenario "theirs: $f" { Invoke-Refused { $null = Invoke-Install; Set-Theirs "$data\$f" } }
}
Add-Scenario 'open data root' { Invoke-Refused { $null = Invoke-Install; Open-ToUsers $data } }
Add-Scenario 'passed down' {
    # The plugin belongs to Administrators: only what it inherits shows that others could have changed it.
    Invoke-Refused {
        $null = Invoke-Install; Remove-SafePath -Path "$data\grafana\plugins" -Under @($Root); [void][IO.Directory]::CreateDirectory("$data\grafana\plugins\mine"); [IO.File]::WriteAllText("$data\grafana\plugins\mine\gpx.exe", 'x')
        Open-ToUsers "$data\grafana"; $null = icacls "$data\grafana" /setowner '*S-1-5-32-544' /T /C /Q
    }
}
Add-Scenario 'readable accounts' { Invoke-Refused { $null = Invoke-Install; $null = icacls "$data\influxdb\credentials.json" /grant '*S-1-5-32-545:R' } }
Add-Scenario 'linked plugins' {
    Invoke-Refused { $null = Invoke-Install; Remove-Item "$data\grafana\plugins" -Recurse; [void][IO.Directory]::CreateDirectory("$Root\elsewhere"); $null = cmd /c mklink /J "$data\grafana\plugins" "$Root\elsewhere"; Open-ToUsers "$data\grafana\logs" }
}
Add-Scenario 'second name' { Invoke-Refused { $null = Invoke-Install; Write-RestrictedFile -Path "$Root\other.db" -Content 'x'; Remove-Item "$data\grafana\data\grafana.db"; $null = cmd /c mklink /H "$data\grafana\data\grafana.db" "$Root\other.db" } }
foreach ($c in @{ Name = 'accounts with another user name'; Old = '"telegraf"'; New = '"wtf_admin"' }, @{ Name = 'accounts with more than a password'; Old = '"password":  "'; New = '"password":  "a\u0027; DROP DATABASE x --' }) {
    Add-Scenario $c.Name {
        Invoke-Refused {
            $null = Invoke-Install; $f = "$data\influxdb\credentials.json"
            $t = [IO.File]::ReadAllText($f) -replace '"password":\s+"', '"password":  "' -replace '"user":\s+', '"user":  '
            $t = if ($c.Old -eq '"telegraf"') { $t.Replace('"user":  "telegraf"', '"user":  ' + $c.New) } else { $t.Replace($c.Old, $c.New) }
            Write-RestrictedFile -Path $f -Content $t
        }
    }
}
Add-Scenario 'foreign program folder' { Invoke-Refused { New-RestrictedDirectory "$prog\grafana" | Out-Null; [IO.File]::WriteAllText("$prog\grafana\notes.txt", 'mine') } }
Add-Scenario 'task of another account' { Invoke-Refused { $null = Invoke-Install; New-DoubleTask 'wtf-double InfluxDB' "$prog\influxdb\influxd.exe" 'S-1-5-21-1-2-3-1001' 'Running' 'xml|theirs' } }
Add-Scenario 'task of another program' { Invoke-Refused { New-DoubleTask 'wtf-double Grafana' 'C:\Tools\grafana.exe' 'SYSTEM' 'Running' 'xml|theirs' } }
# ------------------------------------------------------------------ rollback: a failure at each step, on a new PC, over an install, and over data an uninstall kept
foreach ($start in 'nothing', 'an install', 'an install without a closed port', 'kept data') {
    foreach ($fail in 'grafana-download', 'grafana-in-use', 'influx-silent', 'influx-grant', 'influx-not-first', 'influx-second-admin', 'influx-own-name', 'influx-second-account', 'influx-database', 'grafana-register', 'grafana-silent') {
        if ($fail -eq 'grafana-in-use' -and $start -ne 'an install') { continue }
        if ($start -like '*without*' -and $fail -notin 'influx-silent', 'grafana-silent') { continue }
        if ($fail -in 'influx-not-first', 'influx-second-admin', 'influx-own-name', 'influx-second-account', 'influx-database' -and $start -ne 'nothing') { continue }
        Add-Scenario "rollback: $fail over $start" {
            if ($start -ne 'nothing') { $null = Invoke-Install }
            if ($start -like '*without*') { $global:D.Filter = 0 }
            if ($start -eq 'an install') { $global:D.Tasks['wtf-double Grafana'].State = 'Disabled' }
            if ($start -eq 'kept data') { Remove-SafePath -Path $prog -Under @($Root); $global:D.Tasks = @{}; $global:D.Filter = 0; foreach ($d in 'data', 'logs') { Remove-SafePath -Path "$data\grafana\$d" -Under @($Root) } }
            Set-Pinned '2.0' -WrongGrafana:($fail -eq 'grafana-download')
            $before = Get-Snapshot
            $open = if ($fail -eq 'grafana-in-use') { [IO.File]::Open("$prog\grafana\public\app.js", 'Open', 'Read', 'Read') }
            try { $r = Invoke-Install -Fail $fail } finally { if ($open) { $open.Dispose() } }
            $r.Difference = [string[]]@(Compare-Object @($before) @(Get-Snapshot) | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" })
            $r
        }
    }
}
Reset-Install
[IO.File]::WriteAllText($ResultPath, ($results | ConvertTo-Json -Depth 6))
