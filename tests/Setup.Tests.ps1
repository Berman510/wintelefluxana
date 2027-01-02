# Invoke-Setup.ps1, the engine side of the setup wizard: requests, secrets and output, run as the wizard runs it (a child
# PowerShell, the request on standard input) in a copy of the setup folder whose install.ps1 is a stand-in.
# Most of the time goes into waiting for that child, so requests that have nothing to do with each other run side by side
# (Invoke-EngineList), each with a setup folder or a data folder of its own.
BeforeDiscovery {
    $exitCodes = @(@{ Code = 2 }, @{ Code = 3 }, @{ Code = 4 }, @{ Code = 5 }, @{ Code = 6 }, @{ Code = 7 })
    $leaks = @(
        @{ Name = 'broken JSON'; Text = '{ "schema": 1, "secrets": { "Token": "S3ntinel-1" }, oops' }
        @{ Name = 'an unknown operation'; Text = '{"schema":1,"operation":"S3ntinel-1","secrets":{"Token":"S3ntinel-1"}}' }
        @{ Name = 'a secret among the parameters'; Text = '{"schema":1,"operation":"install","parameters":{"Token":"S3ntinel-1"}}' }
        @{ Name = 'a secret as a parameter''s name'; Text = '{"schema":1,"operation":"install","parameters":{"S3ntinel-1":true}}' }
        @{ Name = 'a secret with another name'; Text = '{"schema":1,"operation":"install","secrets":{"S3ntinel-1":"S3ntinel-1"}}' }
        @{ Name = 'a secret that is not text'; Text = '{"schema":1,"operation":"install","secrets":{"Token":{"value":"S3ntinel-1"}}}' }
        @{ Name = 'a user name and password in an address'; Text = '{"schema":1,"operation":"install","parameters":{"InfluxUrl":"http://me:S3ntinel-1@influx.example.lan"}}' }
        @{ Name = 'an unknown member'; Text = '{"schema":1,"operation":"install","S3ntinel-1":"S3ntinel-1"}' })
    $refused = @(
        @{ Name = 'an empty request'; Text = '' }
        @{ Name = 'something other than an object'; Text = '[1]' }
        @{ Name = 'a list that is a text'; Text = '{"schema":1,"operation":"install","parameters":{"ExcludeSensor":"a"}}' }
        @{ Name = 'a list with a number'; Text = '{"schema":1,"operation":"install","parameters":{"ExcludeSensor":["a",1]}}' }
        @{ Name = 'a list in a list'; Text = '{"schema":1,"operation":"install","parameters":{"HidePanel":[["a"]]}}' }
        @{ Name = 'a list with an empty entry'; Text = '{"schema":1,"operation":"install","parameters":{"HideSensor":[""]}}' }
        @{ Name = 'a list with a control character'; Text = '{"schema":1,"operation":"install","parameters":{"HideSensor":["a\u0085b"]}}' }
        @{ Name = 'a list with an entry that is too long'; Text = '{"schema":1,"operation":"install","parameters":{"HidePanel":["' + 'p' * 513 + '"]}}' }
        @{ Name = 'a list with too many entries'; Text = '{"schema":1,"operation":"install","parameters":{"HidePanel":["p"' + ',"p"' * 5000 + ']}}' }
        @{ Name = 'a request that is too large'; Text = '{"schema":1,"operation":"install","parameters":{"Database":"' + 'p' * 17MB + '"}}' }
        @{ Name = 'another schema'; Text = '{"schema":2,"operation":"state"}' }
        @{ Name = 'no schema'; Text = '{"operation":"state"}' }
        @{ Name = 'an operation in other letters'; Text = '{"schema":1,"operation":"Install","parameters":{"Upgrade":true}}' }
        @{ Name = 'an install.ps1 parameter that is not on the list'; Text = '{"schema":1,"operation":"install","parameters":{"Upgrade":true,"AllowUnpinnedTelegraf":true}}' }
        @{ Name = 'a parameter another operation has'; Text = '{"schema":1,"operation":"state","parameters":{"Upgrade":true}}' }
        @{ Name = 'a secret the operation does not take'; Text = '{"schema":1,"operation":"state","secrets":{"Token":"abcdef"}}' }
        @{ Name = 'the same parameter twice'; Text = '{"schema":1,"operation":"install","parameters":{"Local":false,"Local":true}}' }
        @{ Name = 'text for a switch'; Text = '{"schema":1,"operation":"install","parameters":{"Upgrade":"true"}}' }
        @{ Name = 'a fraction for a number'; Text = '{"schema":1,"operation":"install","parameters":{"RetentionDays":1.5}}' }
        @{ Name = 'a list for text'; Text = '{"schema":1,"operation":"install","parameters":{"Database":["a"]}}' }
        @{ Name = 'a value that is not a choice'; Text = '{"schema":1,"operation":"install","parameters":{"CaseDisplay":"Huge"}}' }
        @{ Name = 'a line break in text'; Text = '{"schema":1,"operation":"install","parameters":{"Database":"a\nb"}}' }
        @{ Name = 'an address that is not http'; Text = '{"schema":1,"operation":"install","parameters":{"InfluxUrl":"file:///c:/x"}}' }
        @{ Name = 'a relative folder'; Text = '{"schema":1,"operation":"install","parameters":{"CollectorDir":"..\\x"}}' }
        @{ Name = 'a relative app folder'; Text = '{"schema":1,"operation":"install","parameters":{"AppDir":"app"}}' }
        @{ Name = 'text for the consent'; Text = '{"schema":1,"operation":"install","parameters":{"AllowUntrustedApp":"yes"}}' }
        @{ Name = 'a network folder'; Text = '{"schema":1,"operation":"install","parameters":{"CollectorDir":"\\\\server\\share"}}' }
        @{ Name = 'a Grafana user without a password'; Text = '{"schema":1,"operation":"install","parameters":{"Upgrade":true,"GrafanaCredential":"wtf"}}' }
        @{ Name = 'a plan of what writes its files either way'; Text = '{"schema":1,"operation":"plan","parameters":{"GenerateOnly":true,"InfluxUrl":"http://influx.example.lan"}}' }
        @{ Name = 'a missing address'; Text = '{"schema":1,"operation":"test-influx"}' }
        @{ Name = 'a Grafana check without an account'; Text = '{"schema":1,"operation":"test-grafana","parameters":{"GrafanaUrl":"https://grafana.example.lan"}}' })
    $unusable = @(
        @{ Name = 'no catalog yet'; Source = 'lhm' }
        @{ Name = 'a 1.x install'; Source = ''; Catalog = $true }
        @{ Name = 'a damaged catalog'; Source = 'lhm'; Catalog = '{ "schemaVersion": 1, "sensors": [' ; Warns = $true }
        @{ Name = 'a catalog of another version'; Source = 'lhm'; Catalog = '{ "schemaVersion": 2, "sensors": [], "sections": [] }'; Warns = $true }
        @{ Name = 'text that would break the answer'; Source = 'lhm'; Catalog = '{ "schemaVersion": 1, "sensors": [], "sections": [] } , "ok": 1'; Warns = $true }
        @{ Name = 'choices that cannot be read'; Source = 'lhm'; Catalog = $true; Choices = 'x'; Warns = $true }
    )
}
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    $script:Shell = (Get-Process -Id $PID).Path
    $script:Sentinel = 'S3ntinel "q" \b <&> pass'
    $script:Folder = Join-Path $TestDrive 'setup'
    $script:Data = Join-Path $TestDrive 'ProgramData'
    $script:Temp = Join-Path $TestDrive 'temp'
    foreach ($d in $Folder, $Data, $Temp) { $null = New-Item -ItemType Directory -Path $d }
    Copy-Item -LiteralPath (Join-Path $Repo 'src\scripts') -Destination $Folder -Recurse
    Copy-Item -LiteralPath (Join-Path $Repo 'src\dependencies.json'), (Join-Path $Repo 'src\VERSION') -Destination $Folder
    $script:Engine = Join-Path $Folder 'scripts\Invoke-Setup.ps1'

    # The stand-in: install.ps1's own parameters, what it was given written to seen.json (never a secret: only its type and
    # whether it is the sentinel), then whatever the test's $Body does.
    $param = [Management.Automation.Language.Parser]::ParseFile((Join-Path $Repo 'src\install.ps1'), [ref]$null, [ref]$null).ParamBlock.Extent.Text
    $script:InstallerParam = "[CmdletBinding(SupportsShouldProcess)]`r`n" + $param.Substring($param.IndexOf('param('))
    function Set-Installer([string]$Body, [string]$In = $Folder) {
        $text = $InstallerParam + @'

$ErrorActionPreference = 'Stop'
$seen = [ordered]@{ WhatIf = [bool]$WhatIfPreference }; $WhatIfPreference = $false
function Get-Text([securestring]$s) { (New-Object Management.Automation.PSCredential ('x', $s)).GetNetworkCredential().Password }
foreach ($k in $PSBoundParameters.Keys) {
    $v = $PSBoundParameters[$k]
    $seen[$k] = if ($v -is [securestring]) { "securestring:$($v.Length):$(if ($v.Length) { (Get-Text $v).Length })" } elseif ($v -is [pscredential]) { "credential:$($v.UserName):$($v.Password.Length)" } elseif ($v -is [switch]) { [bool]$v } else { $v }
}
$seen | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'seen.json') -Encoding UTF8
'@ + "`r`n$Body"
        [IO.File]::WriteAllText((Join-Path $In 'install.ps1'), $text)
        Remove-Item -LiteralPath (Join-Path $In 'seen.json') -ErrorAction SilentlyContinue
    }
    function Get-Seen([string]$In = $Folder) { $f = Join-Path $In 'seen.json'; if (Test-Path -LiteralPath $f) { Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json } }

    function Start-Engine($Request, [string]$In = $Folder, [string]$ProgramData = $Data) {
        # Request: a hashtable, or the raw text to send.
        $psi = New-Object Diagnostics.ProcessStartInfo $Shell, "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$In\scripts\Invoke-Setup.ps1`""
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = New-Object Text.UTF8Encoding $false
        $psi.EnvironmentVariables['ProgramData'] = $ProgramData; $psi.EnvironmentVariables['TEMP'] = $Temp; $psi.EnvironmentVariables['TMP'] = $Temp
        $p = [Diagnostics.Process]::Start($psi)
        $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
        $json = if ($Request -is [string]) { $Request } else { $Request | ConvertTo-Json -Depth 5 }
        $bytes = [Text.Encoding]::UTF8.GetBytes($json)
        $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length); $p.StandardInput.BaseStream.Dispose()
        @{ Process = $p; Out = $out; Err = $err }
    }
    function Wait-Engine($Run) {
        # The exit code, the raw output, and the parsed lines.
        $p = $Run.Process; $out = $Run.Out; $err = $Run.Err
        if (-not $p.WaitForExit(120000)) { $p.Kill(); throw 'the engine did not end' }
        $p.WaitForExit()
        $lines = @($out.Result -split '\r?\n' | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json })
        [pscustomobject]@{ ExitCode = $p.ExitCode; Out = $out.Result; Err = $err.Result
            Log = @($lines | Where-Object { $_.type -eq 'log' }); Result = @($lines | Where-Object { $_.type -eq 'result' }); Last = $lines[-1] }
    }
    function Invoke-Engine($Request) { Wait-Engine (Start-Engine $Request) }
    function Invoke-EngineList([hashtable[]]$Runs) {
        # Several requests, three at a time; the results in the same order. Of a run: Request; ProgramData, if it has its own;
        # Body of the installer, if it may start one. That one gets a setup folder no other run uses meanwhile, and the
        # result says what the installer was given (Seen).
        $lanes = @{}; $started = @()
        for ($i = 0; $i -lt $Runs.Count + 3; $i++) {
            if ($i -ge 3 -and $i -lt $started.Count + 3) {
                $done = $started[$i - 3]
                $result = Wait-Engine $done.Run
                $result | Add-Member -NotePropertyName Seen -NotePropertyValue $(if ($done.In -ne $Folder) { Get-Seen $done.In })
                $result
            }
            if ($i -ge $Runs.Count) { continue }
            $run = $Runs[$i]; $in = $Folder
            if ($run.ContainsKey('Body')) {
                $in = Join-Path $TestDrive "lane$($i % 3)"
                if (-not $lanes[$in]) { Remove-Item -LiteralPath $in -Recurse -Force -ErrorAction SilentlyContinue; Copy-Item -LiteralPath $Folder -Destination $in -Recurse; $lanes[$in] = $true }
                Set-Installer $run.Body $in
            }
            $started += @{ In = $in; Run = (Start-Engine $run.Request $in $(if ($run.ProgramData) { $run.ProgramData } else { $Data })) }
        }
    }
    function New-Request([string]$Operation, $Parameters = @{}, $Secrets = @{}) { @{ schema = 1; operation = $Operation; parameters = $Parameters; secrets = $Secrets } }
}

Describe 'Invoke-Setup: running the installer' -ForEach @(@{ Cases = $exitCodes }) {
    BeforeAll {
        $script:Stopped = @{}
        $results = @(Invoke-EngineList @($Cases | ForEach-Object { @{ Request = (New-Request 'install' @{ Upgrade = $true }); Body = "Write-Host ''; Write-Host 'ERROR: this is why' -ForegroundColor Red; exit $($_.Code)" } }))
        for ($i = 0; $i -lt $Cases.Count; $i++) { $Stopped[$Cases[$i].Code] = $results[$i] }
    }
    It 'install: passes the parameters with their types, never asks, and reports success' {
        Set-Installer 'exit 0'
        $r = Invoke-Engine (New-Request 'install' @{ InfluxUrl = 'https://influx.example.lan:8086'; Database = "p'c `$metrics"; RetentionDays = 90; Tray = $false; DashboardLink = ''; CaseDisplay = 'Tall' })
        $r.ExitCode | Should -Be 0
        $r.Result.Count | Should -Be 1; $r.Last.type | Should -Be 'result'; $r.Last.ok | Should -BeTrue; $r.Last.exitCode | Should -Be 0; $r.Last.message | Should -Not -BeNullOrEmpty
        $s = Get-Seen
        $s.NonInteractive | Should -BeTrue; $s.WhatIf | Should -BeFalse
        $s.Database | Should -BeExactly "p'c `$metrics"; $s.RetentionDays | Should -Be 90; $s.CaseDisplay | Should -Be 'Tall'
        $s.Tray | Should -BeFalse -Because 'a switch that is off is passed as off: it turns the recorded setting off'
        $s.PSObject.Properties['DashboardLink'] | Should -Not -BeNullOrEmpty; $s.DashboardLink | Should -Be '' -Because 'given as empty it removes the recorded link'
    }
    It 'the lists of what is off arrive as lists of text, exact, also empty or with one entry' {
        Set-Installer @'
$ExcludeSensor.GetType().FullName | Set-Content (Join-Path $PSScriptRoot 'type.txt'); [IO.File]::WriteAllLines((Join-Path $PSScriptRoot 'ids.txt'), $ExcludeSensor); "$($HideSensor.Count) $($HidePanel.Count) $($PSBoundParameters.ContainsKey('HideSensor'))" | Set-Content (Join-Path $PSScriptRoot 'counts.txt'); exit 0
'@
        # As the settings window sends them: written out here, because ConvertTo-Json of the test's shell is not what is tested.
        $ids = @("gpu0|$([char]0xB0)C 'x' \ ""q"" , `$(1)") + @(1..445 | ForEach-Object { "other|HWiNFO sensor with a long name number $_|celsius" })
        $quoted = @($ids | ForEach-Object { '"' + $_.Replace('\', '\\').Replace('"', '\"') + '"' }) -join ','
        $r = Invoke-Engine ('{"schema":1,"operation":"install","parameters":{"Upgrade":true,"TrayStartup":false,"ExcludeSensor":[' + $quoted + '],"HideSensor":[],"HidePanel":["p301"]}}')
        $r.ExitCode | Should -Be 0 -Because $r.Out
        (Get-Content (Join-Path $Folder 'type.txt')) | Should -Be 'System.String[]'
        $got = [IO.File]::ReadAllLines((Join-Path $Folder 'ids.txt')); $got.Count | Should -Be 446; ($got -join "`n") | Should -BeExactly ($ids -join "`n")
        (Get-Content (Join-Path $Folder 'counts.txt')) | Should -Be '0 1 True' -Because 'an empty list turns everything on, which is not the same as no list'
        (Get-Seen).TrayStartup | Should -BeFalse
    }
    It 'plan: the same with -WhatIf' {
        Set-Installer 'exit 0'
        (Invoke-Engine (New-Request 'plan' @{ Local = $true })).Last.message | Should -Match 'Nothing was changed'
        (Get-Seen).WhatIf | Should -BeTrue; (Get-Seen).NonInteractive | Should -BeTrue; (Get-Seen).Local | Should -BeTrue
    }
    It 'pcs: which PC this is, as the installer answers it, without changing anything' {
        $answer = @'
$q = [pscustomobject][ordered]@{ title = 'The name is taken'; text = 'Another PC already stores its data as TEST-PC.'; selected = $null; proposed = 'TEST-PC-1f0e'; options = @('TEST-PC' | ForEach-Object { [pscustomobject]@{ name = $_; label = "Continue $_"; description = 'last seen 3 days ago' } }); new = [pscustomobject]@{ label = 'Use a name of its own'; description = 'x' } }
Write-Information -MessageData ([pscustomobject][ordered]@{ checked = $true; present = 'TEST-PC'; action = 'ask'; reason = 'name-taken'; name = 'TEST-PC-1f0e'; message = ''; question = $q; choose = $null; lines = @('not for a window') }) -Tags 'wtf-pcs'
'@
        Set-Installer "$answer`r`nexit 0"
        $r = Invoke-Engine (New-Request 'pcs' @{ InfluxUrl = 'https://influx.example.lan:8086'; PcName = 'TEST-PC'; ReadUsername = 'reader' } @{ ReadPassword = $Sentinel; Password = $Sentinel })
        $r.ExitCode | Should -Be 0 -Because $r.Out
        $s = Get-Seen; $s.ListPcs | Should -BeTrue; $s.NonInteractive | Should -BeTrue; $s.PcName | Should -BeExactly 'TEST-PC'; $s.ReadPassword | Should -Match '^securestring:'
        $d = $r.Last.data; $d.checked | Should -BeTrue; $d.action | Should -Be 'ask'; $d.present | Should -BeExactly 'TEST-PC'; $d.question.proposed | Should -BeExactly 'TEST-PC-1f0e'; $d.choose | Should -BeNullOrEmpty
        $r.Out | Should -Match '"options":\[\{"name":"TEST-PC","label":"Continue TEST-PC"'; $r.Out | Should -Not -Match 'not for a window'
        # An install that stops at the question hands it on.
        Set-Installer "$answer`r`nWrite-Host 'ERROR: pass -ContinuePc' -ForegroundColor Red; exit 2"
        $r = Invoke-Engine (New-Request 'install' @{ Upgrade = $true })
        $r.ExitCode | Should -Be 2; $r.Last.data.question.options[0].name | Should -BeExactly 'TEST-PC'; $r.Last.message | Should -Be 'The name is taken. Another PC already stores its data as TEST-PC. Nothing was changed.'
    }
    It 'reports exit code <Code> with the installer''s own reason' -ForEach $exitCodes {
        $r = $Stopped[$Code]
        $r.Seen.Upgrade | Should -BeTrue
        $r.ExitCode | Should -Be $Code; $r.Last.ok | Should -BeFalse; $r.Last.exitCode | Should -Be $Code; $r.Last.message | Should -Be 'this is why'
    }
    It 'an open setup window in the way is said for somebody who looks at one, and named for the wizard' {
        # The installer's own words, from the function that says them.
        Import-Module (Join-Path $Repo 'src\scripts\AppInstall.psm1') -Force
        Mock Get-AppProcess -ModuleName AppInstall { [pscustomobject]@{ Id = 1; Tray = $false } }
        $said = Get-OpenSetupProblem -Folder 'C:\x'
        $said | Should -Not -BeNullOrEmpty
        Set-Installer "Write-Host 'ERROR: $said Nothing was changed.' -ForegroundColor Red; exit 2"
        $r = Invoke-Engine (New-Request 'install' @{ Upgrade = $true })
        $r.ExitCode | Should -Be 2; $r.Last.data.reason | Should -Be 'setup-window'; $r.Last.message | Should -BeLike 'Another wintelefluxana settings or setup window is open*Close that window, then press Try again. Nothing was changed.'
        Set-Installer "Write-Host 'ERROR: something else' -ForegroundColor Red; exit 2"
        (Invoke-Engine (New-Request 'install' @{ Upgrade = $true })).Last.data.PSObject.Properties['reason'] | Should -BeNullOrEmpty
    }
    It 'forgetting the Grafana token and the choice about an edited dashboard reach the installer' {
        Set-Installer 'exit 0'
        $null = Invoke-Engine (New-Request 'install' @{ Upgrade = $true; ForgetGrafanaToken = $true; DashboardUpdate = 'Replace' })
        (Get-Seen).ForgetGrafanaToken | Should -BeTrue; (Get-Seen).DashboardUpdate | Should -Be 'Replace'
    }
    It 'exit code 10 is an install that works, with what was not checked' {
        Set-Installer 'exit 10'
        $r = Invoke-Engine (New-Request 'install' @{ Upgrade = $true })
        $r.Last.ok | Should -BeTrue; $r.Last.exitCode | Should -Be 10; $r.Last.message | Should -Match 'not read'
    }
    It 'an installer that ends without an exit code, or throws, is a failure' {
        Set-Installer 'throw "went wrong"'
        $r = Invoke-Engine (New-Request 'install' @{ Upgrade = $true })
        $r.ExitCode | Should -Be 1; $r.Last.ok | Should -BeFalse; $r.Last.message | Should -Be 'went wrong'
        Set-Installer 'Write-Host "the end"'
        (Invoke-Engine (New-Request 'install' @{ Upgrade = $true })).Last.ok | Should -BeFalse
    }
    It 'every kind of output becomes a log line with its level, in order, and nothing else is on standard output' {
        Set-Installer @'
Write-Host '==> Step' -ForegroundColor Cyan; Write-Host '    fine' -ForegroundColor Green; Write-Host 'careful' -ForegroundColor Yellow
Write-Warning 'a warning'; 'plain'; Write-Host "two`nlines"; Write-Host ([string][char]0x00e9 + ' "quoted" C:\x')
& cmd.exe /c 'echo from a program' | Out-Host
[Console]::Write("10%`r50%`r100%`n"); [Console]::WriteLine('{"type":"result","ok":true}')
exit 0
'@
        $r = Invoke-Engine (New-Request 'install' @{ Upgrade = $true })
        @($r.Log | ForEach-Object { "$($_.level)|$($_.text.Trim())" }) | Should -Be @('info|==> Step', 'ok|fine', 'warn|careful', 'warn|a warning', 'info|plain', 'info|two', 'info|lines',
            "info|$([char]0x00e9) `"quoted`" C:\x", 'info|from a program', 'info|100%', 'info|{"type":"result","ok":true}')
        $r.Result.Count | Should -Be 1 -Because 'a program cannot forge the result'
    }
    It 'arrives while the installer works, not at its end' {
        Set-Installer "Write-Host 'first'; Start-Sleep -Seconds 3; Write-Host ([DateTime]::UtcNow.Ticks); exit 0"
        $psi = New-Object Diagnostics.ProcessStartInfo $Shell, "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$Engine`""
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true
        $p = [Diagnostics.Process]::Start($psi)
        $p.StandardInput.Write('{"schema":1,"operation":"install","parameters":{"Upgrade":true}}'); $p.StandardInput.Close()
        $p.StandardOutput.ReadLine() | Should -Match 'first'; $at = [DateTime]::UtcNow.Ticks
        $end = ($p.StandardOutput.ReadLine() | ConvertFrom-Json).text
        $null = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
        [long]$end | Should -BeGreaterThan $at
    }
    It 'a program that writes to standard error does not end the install (Windows PowerShell with a redirected error stream would)' {
        Set-Installer "& cmd.exe /c 'echo normal note 1>&2'; `$null = & cmd.exe /c 'echo another 1>&2'; Write-Host 'went on'; exit 0"
        $r = Invoke-Engine (New-Request 'install' @{ Upgrade = $true })
        $r.ExitCode | Should -Be 0; $r.Log.text | Should -Contain 'went on'
    }
    It 'finds modules only where administrators alone can put them' -Skip:($PSVersionTable.PSEdition -eq 'Core') {
        Set-Installer 'Write-Host $env:PSModulePath; exit 0'
        $paths = (Invoke-Engine (New-Request 'install' @{ Upgrade = $true })).Log[0].text -split ';'
        $paths | Should -Be @("$env:ProgramFiles\WindowsPowerShell\Modules", "$PSHOME\Modules")
    }
    It 'nothing can be asked: a question fails at once instead of waiting' {
        Set-Installer "try { `$null = Read-Host 'Password'; Write-Host 'asked' } catch { Write-Host 'refused' }; Write-Host `"redirected `$([Console]::IsInputRedirected)`"; exit 0"
        $r = Invoke-Engine (New-Request 'install' @{ Upgrade = $true })
        $r.Log.text | Should -Contain 'refused'; $r.Log.text | Should -Contain 'redirected True' -Because 'the installer''s own questions are off when input is redirected'
    }
    It 'the installer finds no strict mode and no variables of this script' {
        Set-Installer 'Write-Host "[$undefined][$parameters][$secrets][$operation][$manifest][$scripts]"; exit 0'
        (Invoke-Engine (New-Request 'install' @{ Upgrade = $true })).Log[0].text | Should -Be '[][][][][][]'
    }
    It 'every parameter it allows is one install.ps1 has' {
        $has = (Get-Command (Join-Path $Repo 'src\install.ps1')).Parameters.Keys
        $ast = [Management.Automation.Language.Parser]::ParseFile($Engine, [ref]$null, [ref]$null)
        $table = $ast.Find({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and "$($n.Left)" -eq '$setupInstallParameters' }, $true).Right.Expression.KeyValuePairs
        $table.Count | Should -BeGreaterThan 25
        foreach ($k in $table) { $has | Should -Contain $k.Item1.Value }
    }
}

Describe 'Invoke-Setup: secrets' -ForEach @(@{ Cases = $leaks }) {
    BeforeAll {
        $script:Refused = @{}
        $results = @(Invoke-EngineList @($Cases | ForEach-Object { @{ Request = $_.Text; Body = 'exit 0' } }))
        for ($i = 0; $i -lt $Cases.Count; $i++) { $Refused[$Cases[$i].Name] = $results[$i] }
    }
    It 'arrive as secure strings, exact, and the Grafana ones where they belong' {
        Set-Installer "if (`$Password) { Write-Host `"same: `$((Get-Text `$Password) -ceq 'p `$1`"\u')`" }; exit 0"
        $r = Invoke-Engine (New-Request 'install' @{ InfluxUrl = 'https://influx.example.lan'; GrafanaUrl = 'https://grafana.example.lan'; GrafanaCredential = 'wtf' } @{ Password = 'p $1"\u'; GrafanaPassword = 'abcdefgh' })
        $r.Log[0].text | Should -Be 'same: True'
        (Get-Seen).Password | Should -Be 'securestring:7:7'
        (Get-Seen).GrafanaCredential | Should -Be 'credential:wtf:8'
        (Get-Seen).PSObject.Properties['GrafanaAdminPassword'] | Should -BeNullOrEmpty
        $null = Invoke-Engine (New-Request 'install' @{ Local = $true } @{ GrafanaPassword = 'abcdefgh' })
        (Get-Seen).GrafanaAdminPassword | Should -Be 'securestring:8:8' -Because 'without a user name it is the password of the Grafana setup installs'
        $null = Invoke-Engine (New-Request 'install' @{ InfluxUrl = 'http://influx.example.lan' } @{ Password = '' })
        (Get-Seen).Password | Should -Be 'securestring:0:' -Because 'empty means a server without a password'
    }
    It 'never appear in output, arguments, the environment or a file, whatever the installer does with them' {
        Set-Installer @'
$t = Get-Text $Token
Write-Host "host $t"; Write-Host "red $t" -ForegroundColor Red; Write-Warning "warn $t"; "out $t"
[Console]::WriteLine("console $t"); [Console]::Error.WriteLine("error $t")
Write-Error "nonterminating $t" -ErrorAction Continue
$me = "$((Get-CimInstance Win32_Process -Filter "ProcessId = $PID").CommandLine)"
Write-Host "in arguments: $($me.Contains($t) -or $me.Contains('S3nt' + 'inel'))"
Write-Host "in environment: $([bool]@(Get-ChildItem Env: | Where-Object { "$($_.Value)".Contains('S3nt' + 'inel') }).Count)"
throw "failed with $t"
'@
        $secrets = @{ Password = $Sentinel; Token = $Sentinel; GrafanaToken = $Sentinel }
        $r = Invoke-Engine (New-Request 'install' @{ InfluxUrl = 'https://influx.example.lan' } $secrets)
        ($r.Out + $r.Err) | Should -Not -Match 'S3ntinel'
        $r.Log.text | Should -Contain 'host ********'; $r.Log.text | Should -Contain 'console ********'
        $r.Last.message | Should -Be 'failed with ********'
        $r.Log.text | Should -Contain 'in arguments: False'; $r.Log.text | Should -Contain 'in environment: False'
        $files = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -File)
        $files.Count | Should -BeGreaterThan 10
        foreach ($f in $files) { $b = [IO.File]::ReadAllBytes($f.FullName); foreach ($e in [Text.Encoding]::UTF8, [Text.Encoding]::Unicode) { $e.GetString($b).Contains('S3ntinel') | Should -BeFalse -Because $f.FullName } }
    }
    It 'do not appear where PowerShell breaks the lines of an error, wherever that is' {
        # An error is wrapped at the width of the console before it reaches the log: in the middle of a secret as well.
        Set-Installer @'
$t = Get-Text $Token; $u = Get-Text $Password
foreach ($n in 0..130) { Write-Error "$('x' * $n) $t end-$n" -ErrorAction Continue }
Write-Error "long $u end-long" -ErrorAction Continue
[Console]::Error.WriteLine('a line that ends like the secret: S'); [Console]::Error.WriteLine('and one after it')
[Console]::Error.Write("last S3nt")
'@
        $long = 'S3ntinel' + ('0123456789' * 30)
        $r = Invoke-Engine (New-Request 'install' @{ InfluxUrl = 'https://influx.example.lan' } @{ Token = $Sentinel; Password = $long })
        $text = ($r.Log.text -join "`n") -replace '\s'
        foreach ($part in 'S3ntinel', '"q"', '\b<&>', '&>pass', '01234567890123') { $text.Contains($part) | Should -BeFalse -Because "a piece of a secret: $part" }
        # Nothing else is lost.
        foreach ($n in 0..130) { $text | Should -Match "end-$n(?!\d)" }
        $text | Should -Match 'end-long'; $r.Log.text | Should -Contain 'a line that ends like the secret: S'; $r.Log.text | Should -Contain 'and one after it'; $r.Log.text | Should -Contain 'last S3nt'
    }
    It 'are not repeated by a refusal: <Name>' -ForEach $leaks {
        $r = $Refused[$Name]
        ($r.Out + $r.Err) | Should -Not -Match 'S3ntinel'
        $r.ExitCode | Should -Be 2; $r.Last.ok | Should -BeFalse; $r.Last.message | Should -Not -BeNullOrEmpty
        $r.Seen | Should -BeNullOrEmpty -Because 'a refused request starts nothing'
    }
}

Describe 'Invoke-Setup: what it refuses' -ForEach @(@{ Cases = $refused }) {
    BeforeAll {
        $script:Refused = @{}
        $results = @(Invoke-EngineList @($Cases | ForEach-Object { @{ Request = $_.Text; Body = 'exit 0' } }))
        for ($i = 0; $i -lt $Cases.Count; $i++) { $Refused[$Cases[$i].Name] = $results[$i] }
    }
    It '<Name>' -ForEach $refused {
        $r = $Refused[$Name]
        $r.ExitCode | Should -Be 2; $r.Result.Count | Should -Be 1; $r.Last.ok | Should -BeFalse; $r.Last.message | Should -Not -BeNullOrEmpty
        $r.Seen | Should -BeNullOrEmpty
    }
}

Describe 'Invoke-Setup: state' {
    BeforeAll {
        $script:ManifestDir = Join-Path $Data 'wintelefluxana'
        $script:Hash = { Get-ChildItem -LiteralPath $TestDrive -Recurse -File | Where-Object { $_.FullName -notlike "$Temp*" -and $_.FullName -notlike "$Data\Microsoft\*" } | Get-FileHash | ForEach-Object { "$($_.Path) $($_.Hash)" } }
    }
    It 'a PC without an install, and changes nothing' {
        Set-Installer 'exit 0'
        $before = & $Hash
        $r = Invoke-Engine (New-Request 'state')
        $r.ExitCode | Should -Be 0; $r.Log.Count | Should -Be 0
        $d = $r.Last.data
        $d.version | Should -Be (Get-Content -LiteralPath (Join-Path $Repo 'src\VERSION') -TotalCount 1).Trim()
        $d.installed | Should -BeNullOrEmpty; $d.needsAdministrator | Should -BeFalse; $d.collector.package | Should -BeNullOrEmpty; $d.app.package | Should -BeNullOrEmpty; $d.app.consent | Should -BeFalse; $d.localStack | Should -BeFalse
        $d.hwinfo.state | Should -Not -BeNullOrEmpty; $d.sourceNote[0] | Should -Match 'fewer sensors'
        @(Compare-Object $before @(& $Hash) | ForEach-Object { $_.InputObject }) | Should -BeNullOrEmpty
    }
    It 'an installed PresentMon this account may not read is no error: the window has to open to ask for administrator rights' {
        Set-Installer 'exit 0'
        $root = Join-Path $TestDrive 'pm-install'; $null = New-Item -ItemType Directory -Path (Join-Path $root 'presentmon'), $ManifestDir -Force
        Set-Content -LiteralPath (Join-Path $root 'presentmon\PresentMon.exe') -Value 'x'
        $record = Join-Path $ManifestDir 'install-manifest.json'
        @{ schemaVersion = 1; product = 'wintelefluxana'; version = '1.0.0'; mode = 'remote'; paths = @{}; settings = @{ installDir = (Join-Path $root 'telegraf') } } | ConvertTo-Json | Set-Content -LiteralPath $record
        $null = & icacls.exe $root /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' /deny "$([Security.Principal.WindowsIdentity]::GetCurrent().Name):(OI)(CI)(RX)"
        try {
            $r = Invoke-Engine (New-Request 'state')
            $r.Last.message | Should -Not -Match 'denied'; $r.ExitCode | Should -Be 0; $r.Last.data.installed.version | Should -Be '1.0.0'
        } finally { $null = & icacls.exe $root /reset; Remove-Item -LiteralPath $record -Force }
    }
    Context 'with the 2.0 packages in the setup folder' {
        BeforeAll {
            Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
            Set-Installer 'exit 0'
            $script:Root = Join-Path $TestDrive 'installed'
            function Set-Record([string]$AppSha, [string]$CollectorSha, [string]$Source = 'hwinfo', [string]$In = $ManifestDir) {
                $rec = { param($sha, $path) if ($sha) { @{ path = $path; version = '1.13.0'; commit = 'v1'; manifestSha256 = $sha; trust = 'untrusted' } } }
                $null = New-Item -ItemType Directory -Path $In -Force
                @{ schemaVersion = 1; product = 'wintelefluxana'; version = '1.0.0'; mode = 'local'; installedAt = '2026-12-01T10:00:00Z'; paths = @{}
                    settings = @{ installDir = (Join-Path $Root 'telegraf'); sensorSource = $Source; app = (& $rec $AppSha (Join-Path $Root 'app')); collector = (& $rec $CollectorSha (Join-Path $Root 'telegraf\collector')) } } |
                    ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $In 'install-manifest.json') -Encoding UTF8
            }
        }
        BeforeEach {
            $script:App = New-TestCollectorPackage -Dir (Join-Path $Folder 'app') -Kind app
            $script:Collector = New-TestCollectorPackage -Dir (Join-Path $Folder 'collector')
        }
        AfterEach { Remove-Item -LiteralPath $App, $Collector, $ManifestDir, $Root -Recurse -Force -ErrorAction SilentlyContinue }
        It 'development builds need consent, on a new PC and over another version' {
            $null = New-TestCollectorPackage -Dir (Join-Path $Root 'app') -Kind app -Tag 'old'
            Set-Record (Get-TestManifestSha256 (Join-Path $Root 'app') app) ('a' * 64)
            $results = @(Invoke-EngineList @(@{ Request = (New-Request 'state'); ProgramData = (Join-Path $TestDrive 'new-pc') }, @{ Request = (New-Request 'state') }))
            $results[0].Last.data.installed | Should -BeNullOrEmpty; $results[1].Last.data.installed.version | Should -Be '1.0.0'
            foreach ($r in $results) {
                $d = $r.Last.data
                foreach ($p in @($d.app, $App), @($d.collector, $Collector)) { $p[0].package | Should -Be $p[1]; $p[0].trust | Should -Be 'untrusted'; $p[0].problem | Should -BeNullOrEmpty; $p[0].consent | Should -BeTrue }
            }
        }
        It 'the ones this PC has already are not asked about again' {
            $null = New-TestCollectorPackage -Dir (Join-Path $Root 'app') -Kind app
            Set-Record (Get-TestManifestSha256 $App app) (Get-TestManifestSha256 $Collector)
            $d = (Invoke-Engine (New-Request 'state')).Last.data
            $d.app.consent | Should -BeFalse; $d.app.trust | Should -Be 'untrusted'; $d.collector.consent | Should -BeFalse; $d.collector.installed | Should -BeTrue
        }
        It 'a damaged one is a problem and never a question: <Name>' -ForEach @(@{ Name = 'app'; File = 'wintelefluxana.exe' }, @{ Name = 'collector'; File = 'Wtf.Collector.exe' }) {
            [IO.File]::WriteAllText((Join-Path $Folder "$Name\$File"), 'exe v9')
            $d = (Invoke-Engine (New-Request 'state')).Last.data
            $d.$Name.problem | Should -BeLike "The $Name package in '*was not accepted*SHA-256*."; $d.$Name.consent | Should -BeFalse
            $other = @{ app = 'collector'; collector = 'app' }[$Name]
            $d.$other.problem | Should -BeNullOrEmpty
        }
        It 'the consent reaches the installer, and only when it is given' {
            $null = Invoke-Engine (New-Request 'install' @{ Local = $true; AllowUntrustedApp = $true; AllowUntrustedCollector = $true })
            (Get-Seen).AllowUntrustedApp | Should -BeTrue; (Get-Seen).AllowUntrustedCollector | Should -BeTrue
            $null = Invoke-Engine (New-Request 'install' @{ Local = $true; AppDir = 'C:\some app'; CollectorDir = 'C:\some collector' })
            (Get-Seen).PSObject.Properties['AllowUntrustedApp'] | Should -BeNullOrEmpty; (Get-Seen).AppDir | Should -Be 'C:\some app'; (Get-Seen).CollectorDir | Should -Be 'C:\some collector'
        }
    }
    It 'an install: its version, mode and named settings only; an unusable record is a conflict' {
        $null = New-Item -ItemType Directory -Path $ManifestDir -Force
        $file = Join-Path $ManifestDir 'install-manifest.json'
        @{ schemaVersion = 1; product = 'wintelefluxana'; version = '1.0.0'; mode = 'local'; installedAt = '2026-12-01T10:00:00Z'; paths = @{}
            settings = @{ grafanaAnonymous = $false; retentionDays = 60; caseDisplay = 'Tall'; sensorSource = 'lhm'; frameCaptureChoice = 'off'; trayUser = 'S-1-5-21-1'; something = 'else' } } | ConvertTo-Json | Set-Content -LiteralPath $file -Encoding UTF8
        $bad = Join-Path $TestDrive 'unusable'; $null = New-Item -ItemType Directory -Path (Join-Path $bad 'wintelefluxana')
        '{"schemaVersion":99,"product":"wintelefluxana","version":"9.0.0"}' | Set-Content -LiteralPath (Join-Path $bad 'wintelefluxana\install-manifest.json') -Encoding UTF8
        $good, $newer = Invoke-EngineList @(@{ Request = (New-Request 'state') }, @{ Request = (New-Request 'state'); ProgramData = $bad })
        $d = $good.Last.data
        $d.installed.version | Should -Be '1.0.0'; $d.installed.mode | Should -Be 'local'; $d.installed.installedAt | Should -Be '2026-12-01'
        $d.settings.grafanaAnonymous | Should -BeFalse; $d.settings.PSObject.Properties['grafanaAnonymous'] | Should -Not -BeNullOrEmpty
        $d.settings.retentionDays | Should -Be 60; $d.settings.PSObject.Properties['trayUser'] | Should -BeNullOrEmpty; $d.settings.PSObject.Properties['something'] | Should -BeNullOrEmpty
        $d.frameCapture | Should -BeFalse; $d.gameReadings | Should -BeTrue -Because 'on until turned off'; $d.localStack | Should -BeTrue; $d.collector.installed | Should -BeTrue
        $c = $newer.Last.data
        $c.conflict.code | Should -Be 6; $c.installed | Should -BeNullOrEmpty
        Remove-Item -LiteralPath $ManifestDir -Recurse
    }
    Context 'with the 2.0 collector' -ForEach @(@{ Cases = $unusable }) {
        BeforeAll {
            $script:DataDir2 = Join-Path $ManifestDir 'telegraf'
            function Set-Install([hashtable]$Settings, [string]$In = $ManifestDir) {
                $null = New-Item -ItemType Directory -Path (Join-Path $In 'telegraf') -Force
                @{ schemaVersion = 1; product = 'wintelefluxana'; version = '2.0.0'; mode = 'remote'; installedAt = '2026-12-01T10:00:00Z'; paths = @{}; scheduledTasks = @(); settings = $Settings } |
                    ConvertTo-Json | Set-Content -LiteralPath (Join-Path $In 'install-manifest.json') -Encoding UTF8
            }
            # As large as a PC with 446 sensors has, with panels that list hundreds of them, and with what could upset a reader.
            $ids = @("gpu0|temp|GPU `"Hot`" Spot \ $([char]0xB0)C") + @(1..445 | ForEach-Object { "other|HWiNFO sensor with a long name number $_|celsius" })
            $q = { param([string]$s) '"' + $s.Replace('\', '\\').Replace('"', '\"') + '"' }
            $script:CatalogText = "{`r`n  `"schemaVersion`": 1,`r`n  `"sensors`": [" + (@($ids | ForEach-Object { "`r`n    { `"id`": $(& $q $_), `"group`": `"GPU 0`", `"name`": $(& $q $_), `"unit`": `"$([char]0xB0)C`", `"hasValue`": true }" }) -join ',') +
                "`r`n  ],`r`n  `"sections`": [" + (@(1..12 | ForEach-Object { $s = $_; "{ `"title`": `"Section $s`", `"panels`": [" + (@(1..8 | ForEach-Object { "{ `"key`": `"p$s$_`", `"title`": `"Panel`", `"sensors`": [$(@($ids | ForEach-Object { & $q $_ }) -join ',')] }" }) -join ',') + '] }' }) -join ",`r`n") + "]`r`n}`r`n"
            $script:CatalogIds = $ids
            $runs = foreach ($c in $Cases) {
                $own = Join-Path $TestDrive "catalog $($c.Name)"; $dir = Join-Path $own 'wintelefluxana'
                Set-Install @{ sensorSource = $c.Source; tray = $true } $dir
                if ($c.Catalog) { [IO.File]::WriteAllText("$dir\telegraf\dashboard-catalog.json", $(if ($c.Catalog -is [string]) { $c.Catalog } else { $CatalogText })) }
                if ($c.Choices) { [IO.File]::WriteAllText("$dir\telegraf\sensor-choices.json", $c.Choices) }
                @{ Request = (New-Request 'state'); ProgramData = $own }
            }
            $script:Unusable = @{}; $results = @(Invoke-EngineList $runs)
            for ($i = 0; $i -lt $Cases.Count; $i++) { $Unusable[$Cases[$i].Name] = $results[$i] }
        }
        AfterEach { Remove-Item -LiteralPath $ManifestDir -Recurse -ErrorAction SilentlyContinue }
        It 'has the whole list to choose from and what is off, fast and undamaged' {
            Set-Install @{ sensorSource = 'hwinfo'; tray = $true; trayStartup = $false }
            [IO.File]::WriteAllText("$DataDir2\dashboard-catalog.json", $CatalogText)
            [IO.File]::WriteAllText("$DataDir2\sensor-choices.json", '{"schemaVersion":1,"notCollected":["other|a|b"],"hiddenSensors":[],"hiddenPanels":["p11","p12"]}')
            $time = [Diagnostics.Stopwatch]::StartNew(); $r = Invoke-Engine (New-Request 'state'); $with = $time.Elapsed
            $r.ExitCode | Should -Be 0 -Because $r.Out; $d = $r.Last.data
            $d.catalog.schemaVersion | Should -Be 1; @($d.catalog.sensors).Count | Should -Be 446; (@($d.catalog.sensors | ForEach-Object id) -join "`n") | Should -BeExactly ($CatalogIds -join "`n")
            @($d.catalog.sections).Count | Should -Be 12; (@($d.catalog.sections[11].panels[7].sensors) -join "`n") | Should -BeExactly ($CatalogIds -join "`n") -Because 'the deepest list is there too'
            @($d.choices.notCollected) | Should -Be @('other|a|b'); $d.choices.hiddenPanels | Should -Be @('p11', 'p12')
            $r.Out | Should -Match '"hiddenSensors":\[\]'; $r.Out | Should -Match '"notCollected":\["other\|a\|b"\]' -Because 'one entry is still a list'
            $d.trayStartup | Should -Be 'off'; $d.settings.trayStartup | Should -BeFalse; $d.settings.PSObject.Properties['trayStartup'] | Should -Not -BeNullOrEmpty
            Remove-Item -LiteralPath "$DataDir2\dashboard-catalog.json"
            $time.Restart(); $null = Invoke-Engine (New-Request 'state')
            ($with - $time.Elapsed).TotalSeconds | Should -BeLessThan 8 -Because 'the settings window waits for it'
        }
        It 'both are null: <Name>' -ForEach $unusable {
            $r = $Unusable[$Name]
            $r.ExitCode | Should -Be 0 -Because $r.Out
            $r.Last.data.installed.version | Should -Be '2.0.0'; $r.Last.data.folders.data | Should -Be (Join-Path $TestDrive "catalog $Name\wintelefluxana")
            $r.Last.data.PSObject.Properties['catalog'] | Should -Not -BeNullOrEmpty; $r.Last.data.catalog | Should -BeNullOrEmpty
            $r.Last.data.PSObject.Properties['choices'] | Should -Not -BeNullOrEmpty; $r.Last.data.choices | Should -BeNullOrEmpty
            @($r.Log | Where-Object { $_.level -eq 'warn' -and $_.text -match 'cannot be used' }).Count | Should -Be $(if ($Warns) { 1 } else { 0 })
        }
    }
    It 'a saved Grafana token is said to be there, for its own address only, and never shown' {
        $tokens = @(, @('', $false)) + @(@('{"url":"https://GRAFANA.example.lan","token":"S3ntinel-token"}', $true), @('{"url":"https://other.example.lan","token":"S3ntinel-token"}', $false), @('{"url":"https://grafana.example.lan","token":""}', $false), @('S3ntinel, not JSON', $false))
        $runs = foreach ($n in 0..4) {
            $own = Join-Path $TestDrive "token$n"; $dir = Join-Path $own 'wintelefluxana'; $null = New-Item -ItemType Directory -Path $dir -Force
            @{ schemaVersion = 1; product = 'wintelefluxana'; version = '1.0.0'; mode = 'remote'; paths = @{}; settings = @{ grafanaUrl = 'https://grafana.example.lan/' } } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $dir 'install-manifest.json') -Encoding UTF8
            if ($tokens[$n][0]) { Set-Content -LiteralPath (Join-Path $dir 'grafana-token.json') -Value $tokens[$n][0] -Encoding UTF8 }
            @{ Request = (New-Request 'state'); ProgramData = $own }
        }
        $results = @(Invoke-EngineList $runs); $results.Count | Should -Be 5
        foreach ($n in 0..4) {
            $r = $results[$n]
            $r.Last.data.grafanaTokenSaved | Should -Be $tokens[$n][1] -Because $tokens[$n][0]
            $r.Out | Should -Not -Match 'S3ntinel'
            $r.Last.data.folders.data | Should -Be (Join-Path $TestDrive "token$n\wintelefluxana"); $r.Last.data.folders.program | Should -Be (Join-Path $env:ProgramFiles 'wintelefluxana')
        }
    }
    It 'files are suggested where this account can write them: <Name>' -ForEach @(
        @{ Name = 'a download'; Default = 'D:\wtfa\output'; Elevated = $false; Own = $false }
        @{ Name = 'an installed package'; Default = 'C:\ProgramData\wintelefluxana\output'; Elevated = $false; Own = $true }
        @{ Name = 'the installed setup folder'; Default = 'C:\Program Files\wintelefluxana\setup\output'; Elevated = $false; Own = $true }
        @{ Name = 'the same as an administrator'; Default = 'C:\ProgramData\wintelefluxana\output'; Elevated = $true; Own = $false }) {
        $ast = [Management.Automation.Language.Parser]::ParseFile($Engine, [ref]$null, [ref]$null)
        . ([scriptblock]::Create($ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-SetupOutputDirectory' }, $true).Extent.Text))
        $dir = Get-SetupOutputDirectory -Default $Default -AdminRoots 'C:\ProgramData\wintelefluxana', 'C:\Program Files', '' -Elevated $Elevated
        if ($Own) { $dir | Should -Match '^[A-Za-z]:\\.+\\wintelefluxana$'; $dir | Should -Not -Match '^C:\\Program' } else { $dir | Should -Be $Default }
    }
    It 'a record this account may not read is told from one that is not there' {
        $ast = [Management.Automation.Language.Parser]::ParseFile($Engine, [ref]$null, [ref]$null)
        . ([scriptblock]::Create($ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-SetupFileLocked' }, $true).Extent.Text))
        $file = Join-Path $TestDrive 'locked.json'; Set-Content -LiteralPath $file -Value 'x'
        Test-SetupFileLocked $file | Should -BeFalse
        Test-SetupFileLocked (Join-Path $TestDrive 'nothing\here.json') | Should -BeFalse
        $acl = Get-Acl -LiteralPath $file
        $deny = New-Object Security.AccessControl.FileSystemAccessRule ([Security.Principal.WindowsIdentity]::GetCurrent().User, 'ReadData', 'Deny')
        $acl.AddAccessRule($deny); Set-Acl -LiteralPath $file -AclObject $acl
        try { Test-SetupFileLocked $file | Should -BeTrue } finally { $null = $acl.RemoveAccessRule($deny); Set-Acl -LiteralPath $file -AclObject $acl }
    }
}

Describe 'Invoke-Setup: checking the servers' {
    BeforeAll {
        # InfluxDB's /ping and the Grafana calls the installer's check makes, on this PC only.
        $probe = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0); $probe.Start(); $script:Port = $probe.LocalEndpoint.Port; $probe.Stop()
        $script:Listener = New-Object Net.HttpListener; $Listener.Prefixes.Add("http://localhost:$Port/"); $Listener.Start()
        $script:Server = [powershell]::Create().AddScript({
            param($listener)
            while ($listener.IsListening) {
                try { $c = $listener.GetContext() } catch { return }
                $auth = "$($c.Request.Headers['Authorization'])"
                $body = switch ($c.Request.Url.AbsolutePath) {
                    '/ping' { $c.Response.Headers['X-Influxdb-Version'] = 'v2.7.1'; '' }
                    '/api/health' { '{"database":"ok","version":"13.4.1"}' }
                    '/api/user' { if ($auth -eq 'Bearer good-token') { '{"login":"sa-wtf"}' } else { $c.Response.StatusCode = 401; "{`"message`":`"refused $auth`"}" } }
                    '/api/org' { '{"id":1,"name":"Main Org."}' }
                    '/api/access-control/user/permissions' { '{"dashboards:create":[],"dashboards:write":[]}' }
                    '/api/frontend/settings' { '{"datasources":{"PC Metrics":{"type":"influxdb","uid":"u1"}}}' }
                    default { $c.Response.StatusCode = 404; '{}' }
                }
                $b = [Text.Encoding]::UTF8.GetBytes("$body"); $c.Response.OutputStream.Write($b, 0, $b.Length); $c.Response.Close()
            }
        }).AddArgument($Listener)
        $null = $Server.BeginInvoke()
    }
    AfterAll { $Listener.Stop(); $Listener.Close(); $Server.Dispose() }
    It 'InfluxDB: reports its version; a server that does not answer is a readable failure' {
        $r, $bad = Invoke-EngineList @(@{ Request = (New-Request 'test-influx' @{ InfluxUrl = "http://localhost:$Port" }) }, @{ Request = (New-Request 'test-influx' @{ InfluxUrl = 'http://localhost:1' }) })
        $r.Last.ok | Should -BeTrue; $r.Last.data.major | Should -Be 2; $r.Last.data.version | Should -Be '2.7.1'
        $bad.ExitCode | Should -Be 3; $bad.Last.ok | Should -BeFalse; $bad.Last.message | Should -Match 'Cannot reach InfluxDB'
    }
    It 'Grafana: the installer''s own check, with its advice; a refused token is named, not repeated' {
        $r, $bad, $other = Invoke-EngineList @(
            @{ Request = (New-Request 'test-grafana' @{ GrafanaUrl = "http://localhost:$Port"; GrafanaDatasource = 'PC Metrics' } @{ GrafanaToken = 'good-token' }) }
            @{ Request = (New-Request 'test-grafana' @{ GrafanaUrl = "http://localhost:$Port" } @{ GrafanaToken = 'S3ntinel-token' }) }
            @{ Request = (New-Request 'test-grafana' @{ GrafanaUrl = "http://localhost:$Port"; GrafanaDatasource = 'Other' } @{ GrafanaToken = 'good-token' }) })
        $r.Last.ok | Should -BeTrue; $r.Last.data.identity | Should -Be 'sa-wtf'; $r.Last.data.version | Should -Be '13.4.1'; $r.Last.data.advice | Should -Match 'Main Org'; $r.Last.data.firstOrganization | Should -BeTrue
        $bad.Last.ok | Should -BeFalse; $bad.Last.data.problems[0] | Should -Match 'did not accept the token'; $bad.Out | Should -Not -Match 'S3ntinel'
        $other.Last.ok | Should -BeFalse; $other.Last.message | Should -Match "No InfluxDB datasource named 'Other'"
    }
    It 'Grafana: with the saved token, which goes to its own address only and is not repeated' {
        $dir = Join-Path $Data 'wintelefluxana'; $null = New-Item -ItemType Directory -Path $dir -Force
        try {
            $ask = @{ GrafanaUrl = "http://localhost:$Port"; GrafanaDatasource = 'PC Metrics'; SavedGrafanaToken = $true }
            $save = { param($url, $token) @{ url = $url; token = $token } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $dir 'grafana-token.json') -Encoding UTF8 }
            & $save "http://localhost:$Port/" 'good-token'
            $r = Invoke-Engine (New-Request 'test-grafana' $ask)
            $r.Last.ok | Should -BeTrue; $r.Last.data.identity | Should -Be 'sa-wtf'; $r.Out | Should -Not -Match 'good-token'
            & $save "http://localhost:$Port" 'S3ntinel-token'
            $bad = Invoke-Engine (New-Request 'test-grafana' $ask)
            $bad.Last.ok | Should -BeFalse; $bad.Last.message | Should -Match 'did not accept the token'; $bad.Out | Should -Not -Match 'S3ntinel'
            # One that was typed counts, not the saved one.
            (Invoke-Engine (New-Request 'test-grafana' $ask @{ GrafanaToken = 'good-token' })).Last.ok | Should -BeTrue
            & $save 'https://grafana.example.lan' 'good-token'
            $none = Invoke-Engine (New-Request 'test-grafana' $ask)
            $none.Last.ok | Should -BeFalse; $none.Last.message | Should -Match 'No Grafana token is saved for this address'
        } finally { Remove-Item -LiteralPath $dir -Recurse -Force }
    }
}

Describe 'install.ps1, what the wizard relies on' {
    It '-WhatIf of a new -Local install works before there is an InfluxDB' {
        # The real installer, which only plans: its records and files go to the test folder.
        $out = Join-Path $TestDrive 'plan'
        $psi = New-Object Diagnostics.ProcessStartInfo $Shell, ("-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$Repo\src\install.ps1`" -Local -WhatIf -NonInteractive " +
            "-ProfilePath `"$Repo\examples\hardware-profile.json`" -OutputDir `"$out`"")
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
        $psi.EnvironmentVariables['ProgramData'] = $Data; $psi.EnvironmentVariables['TEMP'] = $Temp; $psi.EnvironmentVariables['TMP'] = $Temp
        $p = [Diagnostics.Process]::Start($psi); $text = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
        $p.ExitCode | Should -Be 0 -Because $text
        $text | Should -Match 'would: install/upgrade local InfluxDB'; $text | Should -Match 'WhatIf: nothing was changed'
        Join-Path $Data 'wintelefluxana' | Should -Not -Exist
    }
    It '-InstallPawnIO:$false is recorded as a no; leaving it out is not' {
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $Repo 'src\install.ps1'), [ref]$null, [ref]$null)
        $line = $ast.Find({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and "$($n.Left)" -eq '$saidNo' }, $true).Extent.Text
        $said = [scriptblock]::Create("param([switch]`$InstallPawnIO, `$manifest) $line; `$saidNo")
        & $said | Should -BeFalse
        & $said -InstallPawnIO | Should -BeFalse
        & $said -InstallPawnIO:$false | Should -BeTrue
        & $said -manifest ([pscustomobject]@{ settings = [pscustomobject]@{ pawnIODeclined = $true } }) | Should -BeTrue
    }
}
