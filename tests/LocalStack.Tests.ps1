# The local InfluxDB and Grafana (scripts/Install-LocalStack.ps1, scripts/LocalStack.psm1): what runs as SYSTEM, and the rollback.
BeforeDiscovery {
    $script:elevated = @([Security.Principal.WindowsIdentity]::GetCurrent().Groups | ForEach-Object { $_.Value }) -contains 'S-1-5-32-544'
    $script:rollbacks = @(foreach ($start in 'nothing', 'an install', 'kept data') {
            foreach ($f in @{ Fail = 'grafana-download'; Error = '*SHA-256 mismatch*' }, @{ Fail = 'grafana-in-use'; Error = '*denied*' }, @{ Fail = 'influx-silent'; Error = 'InfluxDB did not start*' },
                @{ Fail = 'influx-grant'; Error = 'injected*' }, @{ Fail = 'grafana-register'; Error = 'injected*' }, @{ Fail = 'grafana-silent'; Error = 'Grafana did not start*' }) {
                if ($f.Fail -ne 'grafana-in-use' -or $start -eq 'an install') { @{ Name = "rollback: $($f.Fail) over $start"; Expected = $f.Error } }
            } }
        foreach ($f in @{ Fail = 'influx-silent'; Error = 'InfluxDB did not start*' }, @{ Fail = 'grafana-silent'; Error = 'Grafana did not start*' }) { @{ Name = "rollback: $($f.Fail) over an install without a closed port"; Expected = $f.Error } }
        # The new InfluxDB was not only setup's before it had its accounts.
        foreach ($f in @{ Fail = 'influx-second-admin'; Found = 'administrator someone' }, @{ Fail = 'influx-own-name'; Found = 'administrator telegraf' }, @{ Fail = 'influx-second-account'; Found = 'account someone' }, @{ Fail = 'influx-database'; Found = 'database pcmetrics' }) {
            @{ Name = "rollback: $($f.Fail) over nothing"; Expected = "*not used*$($f.Found)*" }
        }
        @{ Name = 'rollback: influx-not-first over nothing'; Expected = 'The first account of the new InfluxDB could not be made*' })
}
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\LocalStack.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    # Nothing in this file may reach the filters of the PC it runs on.
    Mock -ModuleName PortFilter Initialize-PortFilter { throw 'not in this test' }
    $script:users = New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545'
    function Open-ToUsers([string]$Path) {
        $acl = Get-Acl -LiteralPath $Path
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($users, 'Modify', 'Allow'))); Set-Acl -LiteralPath $Path -AclObject $acl
    }
}

Describe 'Installing the local InfluxDB and Grafana (the real script against doubles, LocalStackDouble.ps1)' -Skip:(-not $elevated) {
    BeforeAll {
        # Below ProgramData: the installer refuses a place like %TEMP%, where the account could replace what SYSTEM runs.
        $script:work = Join-Path $env:ProgramData ('wtf-ls-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $out = Join-Path $TestDrive 'results.json'
        $exe = (Get-Process -Id $PID).Path
        try {
            $log = & $exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'LocalStackDouble.ps1') -Root $work -Repo $Repo -ResultPath $out 2>&1 | ForEach-Object { "$_" }
            if (-not (Test-Path -LiteralPath $out)) { throw "No results: $($log -join ' ')" }
        } finally { if (Test-Path -LiteralPath $work) { Remove-SafePath -Path $work -Under @($env:ProgramData) } }
        $script:R = [IO.File]::ReadAllText($out) | ConvertFrom-Json
        function Get-Result([string]$Name) {
            $x = $script:R.PSObject.Properties[$Name]
            if (-not $x) { throw "No scenario '$Name'." }
            if ($x.Value.PSObject.Properties['Harness']) { throw $x.Value.Harness }
            $x.Value
        }
    }
    It 'installs both, and nothing is downloaded, unpacked or run where others could change it' {
        $x = Get-Result 'fresh'
        $x.Error | Should -BeNullOrEmpty
        $x.Tasks | Should -Be @('wtf-double Grafana Running', 'wtf-double InfluxDB Running')
        $x.Unsafe | Should -BeNullOrEmpty
        $x.Leftovers | Should -BeNullOrEmpty
        $x.PasswordLeft | Should -BeFalse; $x.Marker | Should -BeFalse
        $x.Accounts | Should -Be @('wtf_admin True', 'telegraf False', 'grafana False'); $x.Databases | Should -Be 'pcmetrics'
    }
    It 'closes InfluxDB''s second port before InfluxDB starts, and changes nothing on the next run' {
        $x = Get-Result 'fresh'
        $x.Closed | Should -Be 58088; $x.Recorded | Should -Be 58088; $x.PortWarnings | Should -BeNullOrEmpty
        $calls = @($x.Calls); $calls | Should -Contain 'close 58088'
        [Array]::IndexOf($calls, 'close 58088') | Should -BeLessThan ([Array]::IndexOf($calls, 'register wtf-double InfluxDB'))
        $x.Again.Closed | Should -Be 58088; $x.Again.Recorded | Should -Be 58088
        @($x.Again.Calls | Where-Object { $_ -match '^(close|open)' }) | Should -BeNullOrEmpty
    }
    It 'closes it too when an earlier version left it open, and the new one when the port changes' {
        (Get-Result 'port of an earlier version').Closed | Should -Be 58088
        $x = Get-Result 'another port'
        $x.Closed | Should -Be 58098; $x.Recorded | Should -Be 58098
        $x.Back.Error | Should -BeLike 'Grafana did not start*'; $x.Back.Closed | Should -Be 58098 -Because 'the rollback puts back what was there'
    }
    It 'goes on with a warning when <Name>' -ForEach @(
        @{ Name = 'Windows refuses the filter'; In = 'filter-refused'; Says = 'Port 58088*stays open*Access is denied*docs/troubleshooting.md*'; Closed = 0 }
        @{ Name = 'another program uses the port'; In = 'port-taken'; Says = 'Port 58088*stays open*also uses it*docs/troubleshooting.md*'; Closed = 0 }
        @{ Name = 'a program uses the port that Windows gives no path for'; In = 'port-taken-by-system'; Says = 'Port 58088*stays open*process 4 also uses it*'; Closed = 0 }
        @{ Name = 'another program uses a port that was closed'; In = 'port taken later'; Says = 'Port 58088*stays open*also uses it*'; Closed = 0 }
        @{ Name = 'the port still answers'; In = 'still-answers'; Says = 'Port 58088*still answers*docs/troubleshooting.md*'; Closed = 58088 }
    ) {
        $x = Get-Result $In
        $x.Error | Should -BeNullOrEmpty; $x.PortWarnings | Should -HaveCount 1; $x.PortWarnings[0] | Should -BeLike $Says
        $x.Closed | Should -Be $Closed; $x.Recorded | Should -Be $Closed
    }
    It 'closes the port when the other program uses it on another address, which the filter does not touch' {
        $x = Get-Result 'port-taken-elsewhere'; $x.PortWarnings | Should -BeNullOrEmpty; $x.Closed | Should -Be 58088
    }
    It 'refuses a second administrator again on the next run, when a rollback leaves the accounts' {
        $x = Get-Result 'second administrator over old data'
        $x.Accounts | Should -Contain 'someone True' -Because 'they belong to data that was there before'
        $x.MarkerProblem | Should -BeNullOrEmpty
        foreach ($r in $x, $x.Again) {
            $r.Error | Should -BeLike '*not used*the administrator someone*move that folder away*'
            $r.Error | Should -Not -BeLike '*Run setup again. If*' -Because 'that alone does not help here'
        }
    }
    It 'accepts the accounts once the check has passed, and then also an administrator its owner adds' {
        $x = Get-Result 'second administrator over old data'
        $x.Cleared.Error | Should -BeNullOrEmpty; $x.Marker | Should -BeFalse
        $x.OwnAdmin.Error | Should -BeNullOrEmpty
    }
    It 'still knows on the next run that the InfluxDB was new' {
        $x = Get-Result 'an unfinished first run'
        $x.Error | Should -BeLike '*not used*the database pcmetrics*'
        $x.Again.Error | Should -BeNullOrEmpty; $x.Marker | Should -BeFalse
    }
    It 'checks the accounts on the next run when InfluxDB did not answer while the first was made' {
        $x = Get-Result 'no answer to the first account'
        $x.Error | Should -BeLike '*timed out*'; $x.Again.Error | Should -BeLike '*not used*the administrator someone*'
    }
    It 'does not check accounts that setup did not make: the accounts file was missing for one run' {
        $x = Get-Result 'accounts file restored'
        $x.Error | Should -BeLike 'InfluxDB already has accounts that*'; $x.Marker | Should -BeFalse
        $x.Again.Error | Should -BeNullOrEmpty
    }
    It 'keeps both on the next run, although they have written data since' {
        $x = (Get-Result 'fresh').Again
        $x.Error | Should -BeNullOrEmpty; $x.Downloads | Should -BeNullOrEmpty; $x.Unsafe | Should -BeNullOrEmpty
    }
    It 'replaces both with a new pinned version' {
        $x = Get-Result 'upgrade'
        $x.Error | Should -BeNullOrEmpty; $x.Downloads | Should -HaveCount 2; $x.Leftovers | Should -BeNullOrEmpty
        $x.Program | Should -Be 'grafana-2.0/public/app.js of 2.0'
    }
    It 'installs a program again when one of its files was changed, and only that program' {
        $x = Get-Result 'changed file'
        $x.Error | Should -BeNullOrEmpty; $x.Downloads | Should -Be @('grafana-1.0.zip'); $x.Same | Should -BeTrue
    }
    It 'installs a program again when others could change a file of it, and only that program' {
        $x = Get-Result 'open program'
        $x.Error | Should -BeNullOrEmpty; $x.Downloads | Should -Be @('influxdb-1.0.zip'); $x.Unsafe | Should -BeNullOrEmpty
    }
    It 'installs the programs of 2.0.0, which have no list of their files, once more and then keeps them' {
        $x = Get-Result 'install of 2.0.0'
        $x.Error | Should -BeNullOrEmpty; $x.Downloads | Should -HaveCount 2
        $x.Again.Error | Should -BeNullOrEmpty; $x.Again.Downloads | Should -BeNullOrEmpty
    }
    It 'recovers from an install that was killed between moving the old program away and the new one in' {
        $x = Get-Result 'killed between the renames'
        $x.Error | Should -BeNullOrEmpty; $x.Leftovers | Should -BeNullOrEmpty; $x.Unsafe | Should -BeNullOrEmpty
    }
    It 'makes only files that pass the check of the next upgrade, also where new files belong to the account' {
        $x = Get-Result 'files made by the installer'
        $x.NewOwner | Should -BeLike 'S-1-5-21-*'       # that this PC is one of those in this test
        $x.Written | Should -Be @('Created', 'Replaced')
        $x.Problem | Should -BeNullOrEmpty; $x.Again.Error | Should -BeNullOrEmpty
    }
    It 'refuses data that belongs to an administrator''s account, and upgrades it with its history after the commands of the message' {
        $x = Get-Result 'the way on'
        $x.Said | Should -HaveCount 1 -Because 'it names every folder in doubt at once'
        $x.Said[0] | Should -BeLike '*influxdb*owned by*icacls*\influxdb"*icacls*\grafana"*'
        $x.Error | Should -BeNullOrEmpty; $x.Kept | Should -BeTrue; $x.Unsafe | Should -BeNullOrEmpty
    }
    It 'starts nothing with data that was opened to others meanwhile, not in the rollback either' {
        $x = Get-Result 'data opened during the install'
        $x.Error | Should -BeLike 'InfluxDB was not started.*influxdb\data*'
        @($x.Calls) -like 'start *' | Should -BeNullOrEmpty
        $x.States | Should -Be @('Disabled', 'Disabled')
        $x.Leftovers | Should -BeNullOrEmpty
    }
    It 'refuses data that others could have changed, and changes nothing: <_>' -ForEach @(foreach ($how in 'open', 'theirs') {
            foreach ($f in 'influxdb', 'influxdb\credentials.json', 'influxdb\influxdb.conf', 'influxdb\meta\meta.db', 'grafana\grafana.ini', 'grafana\data\grafana.db', 'grafana\logs\grafana.log', 'grafana\provisioning\dashboards\wintelefluxana.yaml', 'grafana\plugins') { "${how}: $f" } }) {
        $x = Get-Result $_
        $x.Error | Should -BeLike "*could have changed their data: *\data\$($_ -replace '^\w+: ')*icacls*"
        $x.Difference | Should -BeNullOrEmpty; $x.Calls | Should -BeNullOrEmpty; $x.Downloads | Should -BeNullOrEmpty
    }
    It 'refuses <Name>, and changes nothing' -ForEach @(
        @{ Name = 'planted accounts'; Expected = '*could have changed their data: *influxdb*' }      # not "Cannot read": it is not read
        @{ Name = 'planted data root'; Expected = '*could have changed their data: *\data: *Move the whole folder away*' }
        @{ Name = 'open data root'; Expected = '*could have changed their data: *\data: *Move the whole folder away*' }
        @{ Name = 'passed down'; Expected = '*could have changed their data: *icacls*' }
        @{ Name = 'readable accounts'; Expected = '*credentials.json: others can read it*icacls*' }
        @{ Name = 'accounts with another user name'; Expected = '*credentials.json*is not one the installer wrote*' }
        @{ Name = 'accounts with more than a password'; Expected = '*credentials.json*is not one the installer wrote*' }
        @{ Name = 'foreign program folder'; Expected = '*does not look like one the installer made*' }
        @{ Name = 'task of another account'; Expected = '*not as SYSTEM*' }
        @{ Name = 'task of another program'; Expected = '*not wintelefluxana''s program*' }
    ) {
        $x = Get-Result $Name
        $x.Error | Should -BeLike $Expected
        $x.Difference | Should -BeNullOrEmpty
        $x.Calls | Should -BeNullOrEmpty
        $x.Downloads | Should -BeNullOrEmpty
    }
    It 'offers no commands that would go through a link: <Name>' -ForEach @(
        @{ Name = 'linked plugins'; Expected = '*plugins: is a link or junction*' }       # the open logs folder is not what it names
        @{ Name = 'second name'; Expected = '*grafana.db: has a second name*' }
    ) {
        $x = Get-Result $Name
        $x.Error | Should -BeLike $Expected; $x.Error | Should -Not -BeLike '*icacls*'
        $x.Difference | Should -BeNullOrEmpty; $x.Calls | Should -BeNullOrEmpty
    }
    It '<Name>: everything is as it was before' -ForEach $rollbacks {
        $x = Get-Result $Name
        $x.Error | Should -BeLike $Expected
        $x.Difference | Should -BeNullOrEmpty
        $x.Leftovers | Should -BeNullOrEmpty
        $x.Unsafe | Should -BeNullOrEmpty
    }
}

Describe 'A pinned download between its hash and its last unpacked file' {
    BeforeAll {
        Add-Type -AssemblyName System.IO.Compression
        $script:cache = New-TestDirectory 'dep'
        $fs = [IO.File]::Open("$cache\tool.zip", 'Create'); $z = New-Object IO.Compression.ZipArchive($fs, [IO.Compression.ZipArchiveMode]::Create)
        $w = New-Object IO.StreamWriter($z.CreateEntry('tool-1/tool.exe').Open()); $w.Write('the real one'); $w.Dispose(); $z.Dispose(); $fs.Dispose()
        $script:dep = [pscustomobject]@{ version = '1'; url = 'http://127.0.0.1/tool.zip'; sha256 = (Get-FileHash "$cache\tool.zip").Hash; archive = 'zip'; executable = 'tool.exe'; signature = [pscustomobject]@{ required = $false } }
    }
    AfterAll { Remove-Item -LiteralPath $cache -Recurse -Force -ErrorAction SilentlyContinue }
    It 'cannot be changed, deleted or replaced' {
        Mock -ModuleName Wtf.Common Get-WtfDependency { $dep }
        $script:tried = @()
        Mock -ModuleName Wtf.Common Expand-WtfZip {
            foreach ($try in { [IO.File]::WriteAllText($Path, 'x') }, { [IO.File]::Delete($Path) }, { [IO.File]::Move($Path, "$Path.away") }) { $script:tried += $(try { & $try; 'done' } catch { 'refused' }) }
            [void][IO.Directory]::CreateDirectory($Destination); [IO.File]::WriteAllText((Join-Path $Destination 'tool.exe'), 'x')
        }
        $null = Save-WtfDependency -Name 'tool' -Directory "$cache\locked" -CachePath "$cache\tool.zip"
        $script:tried | Should -Be @('refused', 'refused', 'refused')
    }
    It 'is unpacked as it was, and free again afterwards' {
        Mock -ModuleName Wtf.Common Get-WtfDependency { $dep }
        $d = Save-WtfDependency -Name 'tool' -Directory "$cache\ok" -CachePath "$cache\tool.zip"
        Get-Content -LiteralPath $d.Executable -Raw | Should -Be 'the real one'
        { [IO.File]::Delete($d.Download) } | Should -Not -Throw
    }
}

Describe 'What an installed program must be to be kept' {
    BeforeEach {
        $script:h = Join-Path (New-TestDirectory 'prog') 'grafana'; $script:exe = Join-Path $h 'bin\grafana.exe'
        [void][IO.Directory]::CreateDirectory("$h\bin"); [void][IO.Directory]::CreateDirectory("$h\public"); [IO.File]::WriteAllText($exe, 'program'); [IO.File]::WriteAllText("$h\public\a b.js", 'script')
        $script:a = @{ ProgramHome = $h; Executable = $exe; Version = '13.4.1'; Sha256 = 'ABC'; SkipAcl = $true }
        Write-StackProgramRecord -ProgramHome $h -Version '13.4.1' -Sha256 'ABC'
    }
    AfterEach { Remove-Item -LiteralPath (Split-Path -Parent $h) -Recurse -Force -ErrorAction SilentlyContinue }
    It 'keeps the pinned release with exactly the files it was installed with' { Get-StackProgramProblem @a | Should -BeNullOrEmpty }
    It 'does not keep one that <Why>' -ForEach @(
        @{ Why = 'has a changed file of the same size'; Change = { [IO.File]::WriteAllText("$h\public\a b.js", 'tpircs') }; Expected = 'public\a b.js in it was changed' }
        @{ Why = 'has a changed file of another size'; Change = { [IO.File]::WriteAllText($exe, 'x') }; Expected = 'bin\grafana.exe in it was changed' }
        @{ Why = 'has a file more'; Change = { [IO.File]::WriteAllText("$h\bin\version.dll", 'x') }; Expected = 'bin\version.dll in it is not part of the release' }
        @{ Why = 'has a file less'; Change = { [IO.File]::Delete("$h\public\a b.js") }; Expected = '1 of its files are missing' }
        @{ Why = 'has no program'; Change = { [IO.File]::Delete($exe) }; Expected = 'it is not installed' }
        @{ Why = 'has no list of its files, only the version file of 2.0.0'; Change = { [IO.File]::Delete("$h\wintelefluxana-files.txt"); [IO.File]::WriteAllText("$h\wintelefluxana-version.txt", '13.4.1 ABC') }; Expected = 'it was installed without a list*' }
        @{ Why = 'has a damaged list'; Change = { [IO.File]::AppendAllText("$h\wintelefluxana-files.txt", "x`n") }; Expected = 'the list of its files is damaged' }
        @{ Why = 'is another version'; Change = { $a.Version = '13.5.0' }; Expected = 'it is another version' }
        @{ Why = 'came from another download'; Change = { $a.Sha256 = 'DEF' }; Expected = 'it is another version' }
    ) { & $Change; Get-StackProgramProblem @a | Should -BeLike $Expected }
    It 'does not keep one below a folder that others can replace' -Skip:(-not $elevated) {
        # %TEMP% belongs to the account, whatever the permissions of the program folder are.
        Protect-ServiceTree -Path $h | Should -BeNullOrEmpty
        $a.SkipAcl = $false
        Get-StackProgramProblem @a | Should -BeLike 'it can be changed by non-administrators (*'
    }
}

Describe 'The quick permission check says what the shared rule says' -Skip:(-not $elevated) {
    BeforeEach { $script:d = Join-Path (New-TestDirectory 'acl') 'x'; New-ProtectedInstallDirectory -Path $d | Should -BeNullOrEmpty; $null = New-RestrictedDirectory "$d\sub"; foreach ($n in 'a', 'b', 'sub\c') { Write-RestrictedFile -Path "$d\$n" -Content $n } }
    AfterEach { Remove-Item -LiteralPath (Split-Path -Parent $d) -Recurse -Force -ErrorAction SilentlyContinue }
    It 'finds nothing in a folder only administrators can change' { Find-StackAclProblem -Path $d -Data | Should -BeNullOrEmpty; Find-ServiceTrustProblem -Path $d | Should -BeNullOrEmpty }
    It 'finds every file others can change, and one that belongs to an account' {
        foreach ($n in 'b', 'sub\c') { Open-ToUsers "$d\$n" }
        $acl = Get-Acl -LiteralPath "$d\a"; $acl.SetOwner([Security.Principal.WindowsIdentity]::GetCurrent().User); Set-Acl -LiteralPath "$d\a" -AclObject $acl
        $slow = @(Find-ServiceTrustProblem -Path $d | ForEach-Object { "$($_.Path): $($_.Problem)" } | Sort-Object)
        $slow | Should -HaveCount 3
        @(Find-StackAclProblem -Path $d | Sort-Object) | Should -Be $slow
    }
    It 'finds a junction and does not go through it' {
        $out = Join-Path (Split-Path -Parent $d) 'out'; [void][IO.Directory]::CreateDirectory($out); [IO.File]::WriteAllText("$out\f", 'x'); Open-ToUsers "$out\f"
        $null = cmd /c mklink /J "$d\way" $out
        Find-StackAclProblem -Path $d | Should -Be "$d\way: is a link or junction"
    }
    It 'finds what others can only read when that counts too' {
        Write-PublicReadFile -Path "$d\a" -Content 'x'
        Find-StackAclProblem -Path $d | Should -BeNullOrEmpty
        Find-StackAclProblem -Path $d -Data | Should -Be "$d\a: others can read it"
    }
}

Describe 'A rollback that cannot check what it would start' {
    It 'puts the task back disabled, and says so' {
        $r = New-TestDirectory 'undo'; $p = @{ InfluxHome = "$r\p\influxdb"; GrafanaHome = "$r\p\grafana"; InfluxData = "$r\d\influxdb"; GrafanaData = "$r\d\grafana" }
        foreach ($d in $p.Values) { [void][IO.Directory]::CreateDirectory($d) }
        $task = [pscustomobject]@{ TaskName = 't-influx'; TaskPath = '\'; State = 'Running'; Principal = [pscustomobject]@{ UserId = 'SYSTEM' }; Actions = @([pscustomobject]@{ Execute = "$r\p\influxdb\influxd.exe"; Arguments = '' }) }
        Mock -ModuleName LocalStack Get-ScheduledTask { if ($TaskName -eq 't-influx') { $task } }
        Mock -ModuleName LocalStack Export-ScheduledTask { '<xml/>' }
        foreach ($c in 'Stop-ScheduledTask', 'Start-ScheduledTask', 'Disable-ScheduledTask', 'Register-ScheduledTask', 'Unregister-ScheduledTask', 'Get-CimInstance', 'Get-NetFirewallRule') { Mock -ModuleName LocalStack $c { } }
        Mock -ModuleName LocalStack Get-StackStartProblem { throw 'no access' }
        try {
            $tx = New-LocalStackTransaction -InstallRoot "$r\p" -DataRoot "$r\d" -Paths $p -Tasks @{ Influx = 't-influx'; Grafana = 't-grafana' }
            $tx.TaskBefore['Influx'].State = 'Running'
            "$(Undo-LocalStack $tx)" | Should -BeLike '*task is disabled: it could not be checked: no access*'
            Should -Invoke -ModuleName LocalStack Disable-ScheduledTask -Times 1 -Exactly
            Should -Invoke -ModuleName LocalStack Start-ScheduledTask -Times 0 -Exactly
        } finally { Remove-Item -LiteralPath $r -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Get-FirstStartProblem: the accounts of an InfluxDB that had none' {
    It '<Why>: <Found>' -ForEach @(
        @{ Why = 'a new one with setup''s accounts'; User = 'wtf_admin', 'telegraf', 'grafana'; Admin = $true, $false, $false; New = $true; Found = $null }
        @{ Why = 'an older one whose accounts are its owner''s'; User = 'wtf_admin', 'mine', 'telegraf', 'grafana'; Admin = $true, $false, $false, $false; Database = 'pcmetrics', 'mine'; New = $false; Found = $null }
        @{ Why = 'a new one with another account'; User = 'wtf_admin', 'x', 'telegraf', 'grafana'; Admin = $true, $false, $false, $false; New = $true; Found = 'the account x' }
        @{ Why = 'an older one with another administrator'; User = 'x', 'wtf_admin', 'telegraf', 'grafana'; Admin = $true, $true, $false, $false; New = $false; Found = 'the administrator x' }
        @{ Why = 'an administrator with a name of setup''s'; User = 'wtf_admin', 'telegraf', 'grafana'; Admin = $true, $false, $true; New = $false; Found = 'the administrator grafana' }
        @{ Why = 'setup''s name in capitals'; User = 'wtf_admin', 'WTF_ADMIN'; Admin = $true, $true; New = $false; Found = 'the administrator WTF_ADMIN' }
        @{ Why = 'a new one with a database'; User = 'wtf_admin', 'telegraf', 'grafana'; Admin = $true, $false, $false; Database = @('pcmetrics'); New = $true; Found = 'the database pcmetrics' }
    ) {
        Get-FirstStartProblem -User $User -Admin $Admin -Database @($Database | Where-Object { $_ }) -NewServer:$New | Should -Be $Found
    }
}

Describe 'The closed port when the local InfluxDB goes, or stays without setup changing it' {
    BeforeEach {
        $script:port = 8088; $script:fails = $false
        foreach ($c in 'Get-ScheduledTask', 'Get-CimInstance', 'Get-NetFirewallRule', 'Get-NetTCPConnection') { Mock -ModuleName LocalStack $c { } }
        Mock -ModuleName LocalStack Get-PortFilter { if ($script:fails) { throw 'Access is denied' }; $script:port }
        Mock -ModuleName LocalStack Remove-PortFilter { if ($script:fails) { throw 'Access is denied' }; $script:port = 0; $true }
        Mock -ModuleName LocalStack Set-PortFilter { $script:port = $Port; $true }
        Mock -ModuleName LocalStack Test-LocalPort { $false }
    }
    It 'is opened again when they are removed' { Remove-LocalStack -Tasks 't' -InstallRoot 'C:\p'; $script:port | Should -Be 0 }
    It 'counts as left when it was recorded and cannot be opened, and only then' {
        $script:fails = $true
        { Remove-LocalStack -Tasks 't' -InstallRoot 'C:\p' -PortFilter 8088 } | Should -Throw 'Still there: *port 8088*Access is denied*'
        { Remove-LocalStack -Tasks 't' -InstallRoot 'C:\p' 3>$null } | Should -Not -Throw
    }
    It 'is closed for an InfluxDB that is kept, on the port in its configuration' {
        $r = New-TestDirectory 'kept'; [void][IO.Directory]::CreateDirectory("$r\influxdb")
        try {
            [IO.File]::WriteAllText("$r\influxdb\influxdb.conf", "# x`r`nbind-address = `"127.0.0.1:9088`"`r`n[http]`r`n  bind-address = `"127.0.0.1:9086`"`r`n")
            Set-KeptInfluxPort -Stack @{ DataRoot = $r; InfluxHome = 'C:\p\influxdb' } | Should -Be 9088; $script:port | Should -Be 9088
            [IO.File]::Delete("$r\influxdb\influxdb.conf")
            Set-KeptInfluxPort -Stack @{ DataRoot = $r; InfluxHome = 'C:\p\influxdb' } | Should -Be 0
            Set-KeptInfluxPort -Stack @{ DataRoot = $null; InfluxHome = $null } | Should -Be 0
        } finally { Remove-Item -LiteralPath $r -Recurse -Force }
    }
}

Describe 'A local InfluxDB that an install keeps without changing it (install.ps1)' {
    BeforeAll {
        $code = [regex]::Match([IO.File]::ReadAllText((Join-Path $script:Repo 'src\install.ps1')), '(?s)\} elseif \(\$oldStack\) \{(\s+# They stay.*?)\n        \}\r?\n        Remove-Item -LiteralPath \$journalPath').Groups[1].Value
        $code | Should -Match 'Set-KeptInfluxPort'
        $script:Keeps = [scriptblock]::Create("param(`$m, [int]`$Closes) `$oldStack = @{}; `$ManifestPath = 'x'
            function Set-KeptInfluxPort(`$Stack) { if (`$Closes -lt 0) { throw 'refused' }; `$Closes }
            function Write-WtfManifest(`$Manifest, `$Path) { `"written `$(`$Manifest.portFilter)`" }
            $code")
    }
    It 'has its port closed and recorded, once; a failure is only a warning' {
        & $script:Keeps @{ portFilter = 0 } 8088 | Should -Be 'written 8088'
        & $script:Keeps @{ portFilter = 8088 } 8088 | Should -BeNullOrEmpty
        & $script:Keeps @{ portFilter = 0 } 0 | Should -BeNullOrEmpty
        "$(& $script:Keeps @{ portFilter = 0 } -1 3>&1)" | Should -BeLike '*could not be closed or recorded*refused*'
    }
}

Describe 'Which task is ours' {
    BeforeAll {
        function New-Task([string]$User, [string]$Exe) { [pscustomobject]@{ TaskName = 't'; TaskPath = '\'; State = 'Running'; Principal = [pscustomobject]@{ UserId = $User }; Actions = @([pscustomobject]@{ Execute = $Exe; Arguments = '' }) } }
        Mock -ModuleName LocalStack Get-ScheduledTask { $script:task }
        Mock -ModuleName LocalStack Stop-ScheduledTask { }
        Mock -ModuleName LocalStack Unregister-ScheduledTask { }
        Mock -ModuleName LocalStack Get-CimInstance { }
        Mock -ModuleName LocalStack Get-NetFirewallRule { }
    }
    It 'one that runs <Exe> as <User>: <Ours>' -ForEach @(
        @{ User = 'SYSTEM'; Exe = 'C:\p\influxdb\influxd.exe'; Ours = $true }
        @{ User = 'S-1-5-18'; Exe = '"C:\p\influxdb\influxd.exe"'; Ours = $true }
        @{ User = 'S-1-5-21-1-2-3-1001'; Exe = 'C:\p\influxdb\influxd.exe'; Ours = $false }
        @{ User = 'no such account'; Exe = 'C:\p\influxdb\influxd.exe'; Ours = $false }
        @{ User = ''; Exe = 'C:\p\influxdb\influxd.exe'; Ours = $false }
        @{ User = 'SYSTEM'; Exe = 'C:\p\influxdb-2\influxd.exe'; Ours = $false }
        @{ User = 'SYSTEM'; Exe = 'C:\p\influxdb\..\other.exe'; Ours = $false }
    ) {
        $task = New-Task $User $Exe
        Mock -ModuleName LocalStack Get-ScheduledTask { $task }
        (-not (Get-StackTaskProblem -Name 't' -Roots 'C:\p\influxdb')) | Should -Be $Ours
        if ($Ours) { Stop-StackTask -Name 't' -Roots 'C:\p\influxdb'; Should -Invoke -ModuleName LocalStack Stop-ScheduledTask -Times 1 -Exactly }
        else {
            { Stop-StackTask -Name 't' -Roots 'C:\p\influxdb' } | Should -Throw 'Not stopped*'
            { Remove-LocalStack -Tasks 't' -ProgramFolders 'C:\p\influxdb' -InstallRoot 'C:\p' } | Should -Throw 'Nothing was removed*'
            Should -Invoke -ModuleName LocalStack Stop-ScheduledTask -Times 0 -Exactly
            Should -Invoke -ModuleName LocalStack Unregister-ScheduledTask -Times 0 -Exactly
        }
    }
}

Describe 'InfluxDB''s accounts file' {
    BeforeAll {
        $script:good = 'aB3xyZ0123456789aB3xyZ01'        # 24 letters and digits, as every version since 1.1.0 made them
        function New-Accounts([string]$User = 'grafana', $Third = $good) {
            ConvertTo-Json @{ admin = @{ user = 'wtf_admin'; password = $good }; telegraf = @{ user = 'telegraf'; password = $good }; grafana = @{ user = $User; password = $Third } }
        }
    }
    It 'is read when it is as the installer made it' {
        $f = Join-Path $TestDrive 'ok.json'; [IO.File]::WriteAllText($f, (New-Accounts))
        $c = Read-StackCredential -Path $f
        $c.admin.user, $c.telegraf.user, $c.grafana.user | Should -Be @('wtf_admin', 'telegraf', 'grafana')
        $c.grafana.password | Should -BeExactly $good
        Read-StackCredential -Path (Join-Path $TestDrive 'none.json') | Should -BeNullOrEmpty
    }
    It 'is refused with <Why>' -ForEach @(
        @{ Why = 'a quote in a password'; Text = { New-Accounts -Third "aaaaaaaa' WITH ALL PRIVILEGES--" } }
        @{ Why = 'a line break after a password'; Text = { New-Accounts -Third "$good`n" } }
        @{ Why = 'an empty password'; Text = { New-Accounts -Third '' } }
        @{ Why = 'a list for a password'; Text = { New-Accounts -Third @($good, $good) } }
        @{ Why = 'another user name'; Text = { New-Accounts -User 'Grafana' } }
        @{ Why = 'an account less'; Text = { ConvertTo-Json @{ admin = @{ user = 'wtf_admin'; password = $good } } } }
        @{ Why = 'nothing in it'; Text = { '' } }
        @{ Why = 'a list'; Text = { "[$(New-Accounts), $(New-Accounts)]" } }
    ) {
        $f = Join-Path $TestDrive 'bad.json'; [IO.File]::WriteAllText($f, (& $Text))
        { Read-StackCredential -Path $f } | Should -Throw '*is not one the installer wrote*'
    }
}

Describe 'What install.ps1 does before it comes to the local stack' {
    It 'checks its data before it repairs the data root, which would hide who could have changed it' {
        $text = [IO.File]::ReadAllText((Join-Path $Repo 'src\install.ps1'))
        $look = $text.IndexOf('Get-StackDataProblem -DataRoot')
        $look | Should -BeGreaterThan 0; $text.IndexOf('Initialize-ProtectedDataDirectory -Path') | Should -BeGreaterThan $look
    }
}
