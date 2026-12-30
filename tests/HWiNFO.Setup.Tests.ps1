# Unit tests for scripts/HWiNFO.Setup.psm1: HWiNFO discovery, settings and the installer's
# prerequisite step. Everything that would install, start or read HWiNFO is mocked: no test ever
# installs or starts HWiNFO (also not on CI), and INI changes only touch temporary files.
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\HWiNFO.Setup.psm1') -Force
    $script:M = 'HWiNFO.Setup'

    function New-Inst([string]$Dir, [string]$Version = '8.61-6135', [string]$Edition = 'installed', [bool]$Signed = $true) {
        [pscustomobject]@{ Path = (Join-Path $Dir 'HWiNFO64.exe'); Directory = $Dir; Edition = $Edition; FoundBy = 'registry'; Version = $Version
            Signed = $Signed; Signer = 'CN=REALiX'; IniPath = (Join-Path $Dir 'HWiNFO64.INI') }
    }
    function New-Status([string]$State, $Inst = $null, [hashtable]$Ini = @{}, [bool]$CanLaunch = $true, [string]$PresentMon = 'unknown') {
        $ini2 = [ordered]@{}; foreach ($k in $Ini.Keys) { $ini2[$k] = $Ini[$k] }
        [pscustomobject]@{ State = $State; Installations = @($Inst | Where-Object { $_ }); Main = $Inst; Processes = @(); Ini = $ini2
            SharedMemory = [pscustomobject]@{ State = 'missing'; AgeSeconds = 3; Readings = 400; SensorNames = @(); Message = '' }
            Session = [pscustomobject]@{ ConsoleUser = 'PC\gamer'; UserLoggedIn = $true; CanLaunch = $CanLaunch }
            Autostart = $false; PresentMon = $PresentMon; Winget = $true }
    }
    # Feeds Get-HwinfoStatus a sequence of states (one per round); the last one repeats.
    function Set-StatusSequence([object[]]$Seq) {
        $script:seq = $Seq; $script:round = 0
        Mock -ModuleName $M Get-HwinfoStatus { $s = $script:seq[[Math]::Min($script:round, $script:seq.Count - 1)]; $script:round++; $s }
    }
}

Describe 'Health state (what is wrong with HWiNFO)' {
    It '<want>' -TestCases @(
        @{ want = 'healthy'; i = 1; r = $true; sm = 'fresh'; ssm = '1'; u = $true }
        @{ want = 'missing'; i = 0; r = $false; sm = 'missing'; ssm = '?'; u = $true }
        @{ want = 'not-running'; i = 1; r = $false; sm = 'missing'; ssm = '1'; u = $true }
        @{ want = 'waiting-for-login'; i = 1; r = $false; sm = 'missing'; ssm = '1'; u = $false }
        @{ want = 'shm-disabled'; i = 1; r = $true; sm = 'missing'; ssm = '0'; u = $true }
        @{ want = 'shm-disabled'; i = 1; r = $true; sm = 'missing'; ssm = ''; u = $true }
        @{ want = 'shm-possibly-expired'; i = 1; r = $true; sm = 'dead'; ssm = '1'; u = $true }
        @{ want = 'shm-possibly-expired'; i = 1; r = $true; sm = 'missing'; ssm = '1'; u = $true }
        @{ want = 'shm-stale'; i = 1; r = $true; sm = 'stale'; ssm = '1'; u = $true }
        @{ want = 'shm-unavailable'; i = 1; r = $true; sm = 'unreadable'; ssm = '1'; u = $true }
    ) {
        Get-HwinfoHealthState -Installations $i -Running $r -SharedMemory $sm -SensorsSM $ssm -UserLoggedIn $u | Should -Be $want
    }
    It 'never states the 12-hour limit as the certain cause' {
        $m = Get-HwinfoStateMessage -Status (New-Status 'shm-possibly-expired' (New-Inst 'C:\X'))
        $m | Should -Match '12 hours'; $m | Should -Match 'can also mean'; $m | Should -Match 'does not restart HWiNFO or re-enable'
    }
}

Describe 'Discovery' {
    BeforeEach {
        $script:dir = New-TestDirectory 'hwinfo'
        Mock -ModuleName $M Get-HwinfoFileInfo { [pscustomobject]@{ Version = '8.10-5000'; Signed = $true; Signer = 'CN=REALiX'; SignatureStatus = 'Valid' } }
        Mock -ModuleName $M Get-HwinfoProcess { }
        Mock -ModuleName $M Get-HwinfoUninstallEntry { }
    }
    It 'finds a portable copy given with -Path (folder or exe)' {
        Set-Content (Join-Path $dir 'HWiNFO64.exe') 'x'
        foreach ($p in $dir, (Join-Path $dir 'HWiNFO64.exe')) {
            $f = @(Find-HwinfoInstallation -Path $p | Where-Object Directory -eq $dir)
            $f.Count | Should -Be 1; $f[0].Edition | Should -Be 'portable'; $f[0].IniPath | Should -Be (Join-Path $dir 'HWiNFO64.INI')
        }
    }
    It 'marks a copy in an uninstall-registry folder as installed' {
        Set-Content (Join-Path $dir 'HWiNFO64.exe') 'x'
        Mock -ModuleName $M Get-HwinfoUninstallEntry { [pscustomobject]@{ DisplayName = 'HWiNFO 64'; Version = '8.10'; InstallLocation = "$dir\" } }
        $f = @(Find-HwinfoInstallation | Where-Object Directory -eq $dir)
        $f[0].Edition | Should -Be 'installed'; $f[0].FoundBy | Should -Be 'registry'; $f[0].Version | Should -Be '8.10-5000'
    }
    It 'rejects a -Path without HWiNFO64.exe' {
        { Find-HwinfoInstallation -Path $dir } | Should -Throw '*HWiNFO64.exe not found*'
    }
    It 'reports winget missing' {
        Mock -ModuleName $M Get-WingetPath { $null }
        Test-WingetAvailable | Should -BeFalse
    }
}

Describe 'Status right after installing (no HWiNFO64.INI yet)' {
    It 'running with no INI = HWiNFO defaults = shared memory off, not "could not be read" (regression)' {
        $script:fresh = New-Inst (New-TestDirectory 'hwinfo-fresh')
        Mock -ModuleName $M Find-HwinfoInstallation { $script:fresh }
        Mock -ModuleName $M Get-HwinfoProcess { [pscustomobject]@{ ProcessId = 42; Path = $script:fresh.Path; SessionId = 1 } }
        Mock -ModuleName $M Get-HwinfoSharedMemoryState { [pscustomobject]@{ State = 'missing'; AgeSeconds = $null; Readings = 0; SensorNames = @(); Message = 'not found' } }
        Mock -ModuleName $M Get-HwinfoSessionContext { [pscustomobject]@{ ConsoleUser = 'PC\gamer'; UserLoggedIn = $true; CanLaunch = $true } }
        Mock -ModuleName $M Get-HwinfoAutostart { [pscustomobject]@{ Ok = $false; Found = $false; Entries = @() } }
        Mock -ModuleName $M Test-WingetAvailable { $true }
        (Get-HwinfoStatus).State | Should -Be 'shm-disabled'
    }
}

Describe 'HWiNFO64.INI write safety' {
    It 'keeps LF line endings, a UTF-8 BOM and a missing final newline' {
        $ini = Join-Path (New-TestDirectory 'ini') 'HWiNFO64.INI'
        [IO.File]::WriteAllText($ini, "[Settings]`nSensorsSM=0`nTheme=3", (New-Object Text.UTF8Encoding $true))
        $null = Set-HwinfoIniValue -Path $ini -Values @{ SensorsSM = '1' }
        $bytes = [IO.File]::ReadAllBytes($ini)
        $bytes[0..2] | Should -Be @(0xEF, 0xBB, 0xBF)
        [Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3) | Should -BeExactly "[Settings]`nSensorsSM=1`nTheme=3"
    }
    It 'keeps CRLF and the final newline, and leaves no temporary file' {
        $d = New-TestDirectory 'ini'; $ini = Join-Path $d 'HWiNFO64.INI'
        [IO.File]::WriteAllText($ini, "[Settings]`r`nSensorsSM=0`r`n", [Text.Encoding]::Default)
        $null = Set-HwinfoIniValue -Path $ini -Values @{ SensorsSM = '1' }
        [IO.File]::ReadAllText($ini, [Text.Encoding]::Default) | Should -BeExactly "[Settings]`r`nSensorsSM=1`r`n"
        @(Get-ChildItem -LiteralPath $d -Force -Filter '*.tmp').Count | Should -Be 0
    }
    It 'gives the backup the INI''s own access rules' {
        $ini = Join-Path (New-TestDirectory 'ini') 'HWiNFO64.INI'
        [IO.File]::WriteAllText($ini, "[Settings]`r`nSensorsSM=0`r`n")
        $acl = Get-Acl -LiteralPath $ini; $acl.SetAccessRuleProtection($true, $false)
        $acl.Access | Where-Object { $_.IdentityReference -notmatch 'SYSTEM|Administrators' } | ForEach-Object { [void]$acl.RemoveAccessRuleAll($_) }
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule ([Security.Principal.WindowsIdentity]::GetCurrent().User), 'FullControl', 'Allow'))
        Set-Acl -LiteralPath $ini -AclObject $acl
        $b = Set-HwinfoIniValue -Path $ini -Values @{ SensorsSM = '1' }
        $rules = { param($f) @((Get-Acl -LiteralPath $f).Access | ForEach-Object { "$($_.IdentityReference)|$($_.FileSystemRights)|$($_.AccessControlType)" } | Sort-Object) }
        & $rules $b | Should -Be (& $rules $ini)
        (Get-Acl -LiteralPath $b).AreAccessRulesProtected | Should -BeTrue
    }
    It 'refuses a path through a junction' {
        $d = New-TestDirectory 'ini'; $real = New-Item -ItemType Directory (Join-Path $d 'real')
        [IO.File]::WriteAllText((Join-Path $real 'HWiNFO64.INI'), "[Settings]`r`nSensorsSM=0`r`n")
        $null = New-Item -ItemType Junction -Path (Join-Path $d 'link') -Target $real.FullName
        { Set-HwinfoIniValue -Path (Join-Path $d 'link\HWiNFO64.INI') -Values @{ SensorsSM = '1' } } | Should -Throw '*junction or link*'
        [IO.File]::ReadAllText((Join-Path $real 'HWiNFO64.INI')) | Should -Match 'SensorsSM=0'
    }
    It 'refuses a hard-linked INI' {
        $d = New-TestDirectory 'ini'; $other = Join-Path $d 'elsewhere.ini'; [IO.File]::WriteAllText($other, "[Settings]`r`nSensorsSM=0`r`n")
        $ini = Join-Path $d 'HWiNFO64.INI'; $null = New-Item -ItemType HardLink -Path $ini -Target $other
        { Set-HwinfoIniValue -Path $ini -Values @{ SensorsSM = '1' } } | Should -Throw '*hard link*'
        [IO.File]::ReadAllText($other) | Should -Match 'SensorsSM=0'
    }
}

Describe 'HWiNFO64.INI changes keep everything else' {
    It 'changes only the given keys, keeps other keys, sections, comments and order, and backs up' {
        $d = New-TestDirectory 'ini'; $ini = Join-Path $d 'HWiNFO64.INI'
        $orig = "[Settings]`r`n; my comment`r`nSensorsSM=0`r`nTheme=3`r`nSensorInterval=500`r`n`r`n[LicenseInfo]`r`nSomething=keep-me`r`n"
        [IO.File]::WriteAllText($ini, $orig, [Text.Encoding]::Default)
        $b = Set-HwinfoIniValue -Path $ini -Values ([ordered]@{ SensorsSM = '1'; Autorun = '1' })
        [IO.File]::ReadAllText($b, [Text.Encoding]::Default) | Should -Be $orig
        $lines = [IO.File]::ReadAllLines($ini, [Text.Encoding]::Default)
        $lines | Should -Be @('[Settings]', '; my comment', 'SensorsSM=1', 'Theme=3', 'SensorInterval=500', 'Autorun=1', '', '[LicenseInfo]', 'Something=keep-me')
        $r = Read-HwinfoIni -Path $ini
        $r['SensorsSM'] | Should -Be '1'; $r['Theme'] | Should -Be '3'; $r.Contains('Something') | Should -BeFalse
    }
    It 'creates the [Settings] section when there is no INI yet' {
        $ini = Join-Path (New-TestDirectory 'ini') 'HWiNFO64.INI'
        Set-HwinfoIniValue -Path $ini -Values @{ SensorsSM = '1' } | Should -BeNullOrEmpty
        [IO.File]::ReadAllLines($ini) | Should -Be @('[Settings]', 'SensorsSM=1')
    }
    It 'proposes only settings that differ, and only keys HWiNFO itself writes' {
        $c = @(Get-HwinfoConfigChange -Ini ([ordered]@{ SensorsSM = '1'; SensorsOnly = '1'; Autorun = '1'; ShowWelcomeAndProgress = '1' }))
        $c.Name | Should -Be @('Autostart', 'Minimized', 'CloseToTray')
        $c[0].Keys.Keys | Should -Be @('ShowWelcomeAndProgress')
        $all = @(Get-HwinfoConfigChange -Ini ([ordered]@{})) | ForEach-Object { $_.Keys.Keys }
        $all | Sort-Object | Should -Be (@('Autorun', 'MinimalizeSensors', 'MinimalizeSensorsClose', 'SensorsOnly', 'SensorsSM', 'ShowWelcomeAndProgress') | Sort-Object)
    }
}

Describe 'WinGet install' {
    BeforeEach { Mock -ModuleName $M Test-WingetAvailable { $true } }
    It 'uses the exact official package, interactively, without accepting the license for the user' {
        Mock -ModuleName $M Invoke-HwinfoWinget { 0 }
        (Install-HwinfoPackage).Ok | Should -BeTrue
        Should -Invoke -ModuleName $M Invoke-HwinfoWinget -Times 1 -ParameterFilter {
            ($Arguments -join ' ') -eq 'install --id REALiX.HWiNFO --exact --source winget --interactive' -and -not ($Arguments -match 'accept|silent|--force')
        }
    }
    It 'returns the one uninstall entry the install added, as evidence of what it installed' {
        $script:afterInstall = $false
        $other = [pscustomobject]@{ DisplayName = 'HWiNFO32'; Version = '6.0'; InstallLocation = 'C:\Old\HW32'; Key = 'HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\x\HWiNFO32_is1' }
        $new = [pscustomobject]@{ DisplayName = 'HWiNFO64'; Version = '8.30'; InstallLocation = 'C:\Program Files\HWiNFO64\'; Key = 'HKEY_LOCAL_MACHINE\SOFTWARE\x\HWiNFO64_is1' }
        Mock -ModuleName $M Get-HwinfoUninstallEntry { if ($script:afterInstall) { $other, $new } else { $other } }
        Mock -ModuleName $M Invoke-HwinfoWinget { $script:afterInstall = $true; 0 }
        (Install-HwinfoPackage).Entry.Key | Should -Be $new.Key
    }
    It 'returns no evidence when it cannot tell which entry the install added' {
        $a = [pscustomobject]@{ DisplayName = 'HWiNFO64'; Version = '8.30'; InstallLocation = 'C:\A'; Key = 'HKLM\a' }
        $b = [pscustomobject]@{ DisplayName = 'HWiNFO64'; Version = '8.30'; InstallLocation = 'C:\B'; Key = 'HKLM\b' }
        $script:afterInstall = $false
        Mock -ModuleName $M Get-HwinfoUninstallEntry { if ($script:afterInstall) { $a, $b } }
        Mock -ModuleName $M Invoke-HwinfoWinget { $script:afterInstall = $true; 0 }
        (Install-HwinfoPackage).Entry | Should -BeNullOrEmpty                          # two new entries
        $script:afterInstall = $false
        Mock -ModuleName $M Get-HwinfoUninstallEntry { }
        (Install-HwinfoPackage).Entry | Should -BeNullOrEmpty                          # none (installed elsewhere, or not registered)
    }
    It 'never upgrades or reinstalls an existing (older) HWiNFO' {
        Mock -ModuleName $M Invoke-HwinfoWinget { 0 }
        { Install-HwinfoPackage -Existing @(New-Inst 'C:\HW' '7.20-4000') } | Should -Throw '*never upgrades*'
        Should -Invoke -ModuleName $M Invoke-HwinfoWinget -Times 0
    }
    It 'explains a missing winget' {
        Mock -ModuleName $M Test-WingetAvailable { $false }
        Mock -ModuleName $M Invoke-HwinfoWinget { 0 }
        $r = Install-HwinfoPackage
        $r.Ok | Should -BeFalse; $r.Message | Should -Match 'hwinfo.com/download'
        Should -Invoke -ModuleName $M Invoke-HwinfoWinget -Times 0
    }
    It 'reports <what>' -TestCases @(
        @{ what = 'a failure or cancel'; code = -1978335226; ok = $false; rx = 'cancelled or failed' }
        @{ what = 'a package missing from the source'; code = -1978335212; ok = $false; rx = 'could not find' }
        @{ what = 'a required restart'; code = 3010; ok = $true; rx = 'restart' }
    ) {
        Mock -ModuleName $M Invoke-HwinfoWinget { $code }
        $r = Install-HwinfoPackage
        $r.Ok | Should -Be $ok; $r.Message | Should -Match $rx
    }
}

Describe 'Auto Start check (does HWiNFO come back after a reboot?)' {
    It 'program of a command line: <cmd>' -TestCases @(
        @{ cmd = '"C:\Program Files\HWiNFO64\HWiNFO64Launcher.exe"'; want = 'C:\Program Files\HWiNFO64\HWiNFO64Launcher.exe' }
        @{ cmd = '"C:\Program Files\HWiNFO64\HWiNFO64.exe" -minimized'; want = 'C:\Program Files\HWiNFO64\HWiNFO64.exe' }
        @{ cmd = 'C:\Program Files\HWiNFO64\HWiNFO64.exe -minimized'; want = 'C:\Program Files\HWiNFO64\HWiNFO64.exe' }
        @{ cmd = 'D:\Tools\HWiNFO64.EXE'; want = 'D:\Tools\HWiNFO64.EXE' }
    ) { Get-CommandExecutable $cmd | Should -Be $want }

    It 'same account: <a> / <b> -> <want>' -TestCases @(
        @{ a = 'PC\gamer'; b = 'PC\gamer'; want = $true }
        @{ a = 'gamer'; b = 'PC\GAMER'; want = $true }
        @{ a = 'PC\admin'; b = 'PC\gamer'; want = $false }
        @{ a = 'OTHERPC\gamer'; b = 'PC\gamer'; want = $false }
        @{ a = ''; b = 'PC\gamer'; want = $false }
        @{ a = 'S-1-5-21-1-2-3-1001'; b = 'PC\gamer'; want = $true }
    ) { Test-SameAccount $a $b | Should -Be $want }

    It 'a task that names its account by SID is compared too' {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        Test-SameAccount $id.User.Value $id.Name | Should -BeTrue
        Test-SameAccount 'S-1-5-18' $id.Name | Should -Be ($id.User.Value -eq 'S-1-5-18')
        Test-SameAccount 'S-1-5-18' 'S-1-5-19' | Should -BeFalse
        @(Get-HwinfoAutostartProblem -Command 'C:\H\HWiNFO64.exe' -RunAs 'S-1-5-19' -ConsoleUser $id.Name) | Should -Match 'it starts HWiNFO for S-1-5-19, not for'
    }
    It 'the case display refuses an address that would add options to Edge''s command line' {
        Mock Register-ScheduledTask { }; Mock Start-ScheduledTask { }; Mock Start-Process { }; Mock Test-Path { $true }
        foreach ($a in @{ Url = 'http://127.0.0.1/public-dashboards/a" --x "' }, @{ GrafanaUrl = 'http://127.0.0.1/a" --x "' }) {
            { & (Join-Path $PSScriptRoot '..\src\scripts\Register-CaseDisplay.ps1') @a -Screen 1 -NoStart } | Should -Throw '*quotation mark*'
        }
        Should -Invoke Register-ScheduledTask -Times 0 -Exactly
    }

    It 'HWiNFO''s own logon task, as it registers it: no problems' {
        @(Get-HwinfoAutostartProblem -Command '"C:\Program Files\HWiNFO64\HWiNFO64Launcher.exe"' -TimeLimit 'PT0S' -RunAs 'gamer' -ConsoleUser 'PC\gamer' `
            -InstalledPaths 'C:\Program Files\HWiNFO64\HWiNFO64.exe').Count | Should -Be 0
    }
    It 'finds <why>' -TestCases @(
        @{ why = 'a disabled task'; p = @{ Enabled = $false }; want = 'disabled' }
        @{ why = 'a time limit (Task Scheduler default 72 h)'; p = @{ TimeLimit = 'PT72H' }; want = 'stops it after PT72H' }
        @{ why = 'a moved or old HWiNFO'; p = @{ Command = '"D:\Old\HWiNFO64\HWiNFO64.exe"' }; want = 'not the installed HWiNFO' }
        @{ why = 'another user'; p = @{ RunAs = 'admin' }; want = 'for admin, not for PC\\gamer' }
    ) {
        $a = @{ Command = '"C:\Program Files\HWiNFO64\HWiNFO64Launcher.exe"'; TimeLimit = 'PT0S'; RunAs = 'gamer'; ConsoleUser = 'PC\gamer'; InstalledPaths = @('C:\Program Files\HWiNFO64\HWiNFO64.exe') }
        foreach ($k in $p.Keys) { $a[$k] = $p[$k] }
        $r = @(Get-HwinfoAutostartProblem @a)
        $r.Count | Should -Be 1; $r[0] | Should -Match $want
    }
    It 'warning: none when fine, "does not appear" when missing, the reason when broken' {
        Get-HwinfoAutostartMessage -Autostart ([pscustomobject]@{ Ok = $true; Found = $true; Entries = @() }) | Should -BeNullOrEmpty
        Get-HwinfoAutostartMessage -Autostart ([pscustomobject]@{ Ok = $false; Found = $false; Entries = @() }) | Should -Match 'does not appear to start with Windows'
        $e = [pscustomobject]@{ Source = 'scheduled task \HWiNFO'; Command = 'x'; Problems = @('it is disabled') }
        Get-HwinfoAutostartMessage -Autostart ([pscustomobject]@{ Ok = $false; Found = $true; Entries = @($e) }) | Should -Match 'would not bring it back.*\\HWiNFO: it is disabled'
    }
}

Describe 'Installer prerequisite step' {
    BeforeEach {
        $script:dir = New-TestDirectory 'hwinfo'
        $script:inst = New-Inst $dir
        Mock -ModuleName $M Install-HwinfoPackage { [pscustomobject]@{ Ok = $true; RebootRequired = $false; Message = 'ok' } }
        Mock -ModuleName $M Start-HwinfoProcess { }
        Mock -ModuleName $M Wait-HwinfoReading { }
        Mock -ModuleName $M Wait-HwinfoExit { $true }
        Mock -ModuleName $M Get-HwinfoStateMessage { "state message" }
        Mock -ModuleName $M Read-TuiMenu { throw 'unexpected prompt' }
        Mock -ModuleName $M Read-TuiConfirm { throw 'unexpected prompt' }
        Mock -ModuleName $M Start-Process { }
    }
    It 'continues without changing anything when HWiNFO already publishes fresh readings' {
        Set-StatusSequence @(New-Status 'healthy' $inst)
        $r = Invoke-HwinfoPrerequisite -AllowInstall -AllowConfigure
        $r.Ok | Should -BeTrue; $r.Changes | Should -BeNullOrEmpty
        Should -Invoke -ModuleName $M Install-HwinfoPackage -Times 0; Should -Invoke -ModuleName $M Start-HwinfoProcess -Times 0
    }
    It 'missing, no console and no -InstallHWiNFO: installs nothing and says how' {
        Set-StatusSequence @(New-Status 'missing')
        $r = Invoke-HwinfoPrerequisite
        $r.Ok | Should -BeFalse; $r.Message | Should -Match 'InstallHWiNFO'
        Should -Invoke -ModuleName $M Install-HwinfoPackage -Times 0
    }
    It 'missing with -InstallHWiNFO: installs, then configures (with -ConfigureHWiNFO) and starts it' {
        Set-StatusSequence @((New-Status 'missing'), (New-Status 'not-running' $inst), (New-Status 'healthy' $inst))
        $r = Invoke-HwinfoPrerequisite -AllowInstall -AllowConfigure
        $r.Ok | Should -BeTrue
        $r.Changes[0] | Should -Match 'WinGet'
        (Read-HwinfoIni -Path $inst.IniPath)['SensorsSM'] | Should -Be '1'
        Should -Invoke -ModuleName $M Start-HwinfoProcess -Times 1
        $r.Installed | Should -BeNullOrEmpty                 # the mocked install gave no entry: nothing to record
    }
    It 'passes on the uninstall entry the install added (what the manifest records)' {
        $entry = [pscustomobject]@{ Key = 'HKEY_LOCAL_MACHINE\SOFTWARE\x\HWiNFO64_is1'; InstallLocation = 'C:\Program Files\HWiNFO64'; Version = '8.30' }
        Mock -ModuleName $M Install-HwinfoPackage { [pscustomobject]@{ Ok = $true; RebootRequired = $false; Message = 'ok'; Entry = $entry } }
        Set-StatusSequence @((New-Status 'missing'), (New-Status 'not-running' $inst), (New-Status 'healthy' $inst))
        (Invoke-HwinfoPrerequisite -AllowInstall -AllowConfigure).Installed.Key | Should -Be $entry.Key
        Set-StatusSequence @(New-Status 'healthy' $inst)
        (Invoke-HwinfoPrerequisite -AllowInstall -AllowConfigure).Installed | Should -BeNullOrEmpty   # nothing installed by this run
    }
    It 'stops when winget fails (no console)' {
        Mock -ModuleName $M Install-HwinfoPackage { [pscustomobject]@{ Ok = $false; RebootRequired = $false; Message = 'WinGet exited with code 0x8A150006' } }
        Set-StatusSequence @(New-Status 'missing')
        $r = Invoke-HwinfoPrerequisite -AllowInstall
        $r.Ok | Should -BeFalse; $r.Message | Should -Match '0x8A150006'
    }
    It 'the user declines installing (Exit)' {
        Mock -ModuleName $M Read-TuiMenu { 3 }
        Set-StatusSequence @(New-Status 'missing')
        (Invoke-HwinfoPrerequisite -CanPrompt).Ok | Should -BeFalse
        Should -Invoke -ModuleName $M Install-HwinfoPackage -Times 0
    }
    It 'the user picks the official download page' {
        Mock -ModuleName $M Read-TuiMenu { 2 }
        Mock -ModuleName $M Read-TuiConfirm { $true }
        Set-StatusSequence @((New-Status 'missing'), (New-Status 'healthy' $inst))
        (Invoke-HwinfoPrerequisite -CanPrompt).Ok | Should -BeTrue
        Should -Invoke -ModuleName $M Start-Process -Times 1 -ParameterFilter { $FilePath -eq 'https://www.hwinfo.com/download/' }
    }
    It 'installed but not running, no console, no consent: neither changes settings nor starts it' {
        Set-StatusSequence @(New-Status 'not-running' $inst)
        $r = Invoke-HwinfoPrerequisite
        $r.Ok | Should -BeFalse
        Test-Path $inst.IniPath | Should -BeFalse
        Should -Invoke -ModuleName $M Start-HwinfoProcess -Times 0
    }
    It 'the user declines the settings: the INI is untouched and HWiNFO is not started' {
        [IO.File]::WriteAllText($inst.IniPath, "[Settings]`r`nSensorsSM=0`r`nTheme=3`r`n")
        Mock -ModuleName $M Read-TuiMenu { [bool[]]@($false, $false, $false, $false, $false) } -ParameterFilter { $Multi }
        Set-StatusSequence @(New-Status 'not-running' $inst @{ SensorsSM = '0'; Theme = '3' })
        $r = Invoke-HwinfoPrerequisite -CanPrompt
        $r.Ok | Should -BeFalse; $r.Message | Should -Match 'Shared Memory Support must be on'
        [IO.File]::ReadAllText($inst.IniPath) | Should -Be "[Settings]`r`nSensorsSM=0`r`nTheme=3`r`n"
        @(Get-ChildItem $dir -Filter '*.bak').Count | Should -Be 0
        Should -Invoke -ModuleName $M Start-HwinfoProcess -Times 0
    }
    It 'the user accepts only shared memory: other settings stay as they were' {
        [IO.File]::WriteAllText($inst.IniPath, "[Settings]`r`nSensorsSM=0`r`nTheme=3`r`n")
        Mock -ModuleName $M Read-TuiMenu { [bool[]]@($true, $false, $false, $false, $false) } -ParameterFilter { $Multi }
        Mock -ModuleName $M Read-TuiConfirm { $true }
        Set-StatusSequence @((New-Status 'not-running' $inst @{ SensorsSM = '0'; Theme = '3' }), (New-Status 'healthy' $inst))
        $r = Invoke-HwinfoPrerequisite -CanPrompt
        $r.Ok | Should -BeTrue; $r.Backup | Should -Not -BeNullOrEmpty
        $ini = Read-HwinfoIni -Path $inst.IniPath
        $ini['SensorsSM'] | Should -Be '1'; $ini['Theme'] | Should -Be '3'; $ini.Contains('SensorsOnly') | Should -BeFalse
    }
    It 'does not start HWiNFO from another session than the console user''s' {
        Set-StatusSequence @(New-Status 'not-running' $inst @{ SensorsSM = '1' } -CanLaunch $false)
        $r = Invoke-HwinfoPrerequisite -AllowConfigure
        $r.Ok | Should -BeFalse; $r.Message | Should -Match 'another session'
        Should -Invoke -ModuleName $M Start-HwinfoProcess -Times 0
    }
    It 'does not start HWiNFO or change its settings when elevated as another account than the console user' {
        [IO.File]::WriteAllText($inst.IniPath, "[Settings]`r`nSensorsSM=0`r`n")
        $st = New-Status 'not-running' $inst @{ SensorsSM = '0' } -CanLaunch $false
        $st.Session = [pscustomobject]@{ ConsoleUser = 'PC\gamer'; CurrentUser = 'PC\admin'; SameUser = $false; UserLoggedIn = $true; CanLaunch = $false }
        Set-StatusSequence @($st)
        $r = Invoke-HwinfoPrerequisite -AllowConfigure
        $r.Ok | Should -BeFalse; $r.Message | Should -Match 'runs as PC\\admin.*PC\\gamer is signed in'
        [IO.File]::ReadAllText($inst.IniPath) | Should -Be "[Settings]`r`nSensorsSM=0`r`n"
        Should -Invoke -ModuleName $M Start-HwinfoProcess -Times 0
    }
    It 'does not start an HWiNFO64.exe that is not signed by REALiX' {
        Mock -ModuleName $M Get-HwinfoFileInfo { [pscustomobject]@{ SignatureStatus = 'NotSigned' } }
        Set-StatusSequence @(New-Status 'not-running' (New-Inst $dir -Signed $false) @{ SensorsSM = '1' })
        (Invoke-HwinfoPrerequisite -AllowConfigure).Message | Should -Match 'not signed by REALiX'
        Should -Invoke -ModuleName $M Start-HwinfoProcess -Times 0
    }
    It 'nobody logged in: waits for login, starts nothing' {
        Set-StatusSequence @(New-Status 'waiting-for-login' $inst)
        (Invoke-HwinfoPrerequisite -AllowConfigure -AllowInstall).Ok | Should -BeFalse
        Should -Invoke -ModuleName $M Start-HwinfoProcess -Times 0
    }
    It '<state>: never restarts HWiNFO or changes its settings' -TestCases @(@{ state = 'shm-possibly-expired' }, @{ state = 'shm-stale' }, @{ state = 'shm-unavailable' }) {
        [IO.File]::WriteAllText($inst.IniPath, "[Settings]`r`nSensorsSM=1`r`n")
        Set-StatusSequence @(New-Status $state $inst @{ SensorsSM = '1' })
        (Invoke-HwinfoPrerequisite -AllowConfigure -AllowInstall).Ok | Should -BeFalse
        Should -Invoke -ModuleName $M Start-HwinfoProcess -Times 0; Should -Invoke -ModuleName $M Wait-HwinfoExit -Times 0
        [IO.File]::ReadAllText($inst.IniPath) | Should -Be "[Settings]`r`nSensorsSM=1`r`n"
    }
    It 'shared memory off while running: no console means no change, with instructions' {
        Set-StatusSequence @(New-Status 'shm-disabled' $inst @{ SensorsSM = '0' })
        (Invoke-HwinfoPrerequisite -AllowConfigure).Message | Should -Match 'Close HWiNFO'
        Should -Invoke -ModuleName $M Wait-HwinfoExit -Times 0
    }
    It 'shared memory off while running: the user closes HWiNFO, accepts the change, and it is started again' {
        [IO.File]::WriteAllText($inst.IniPath, "[Settings]`r`nSensorsSM=0`r`n")
        Mock -ModuleName $M Read-TuiMenu { 0 } -ParameterFilter { -not $Multi }
        Mock -ModuleName $M Read-TuiMenu { [bool[]]@($true, $true, $true, $true) } -ParameterFilter { $Multi }
        Mock -ModuleName $M Read-TuiConfirm { $true }
        Set-StatusSequence @((New-Status 'shm-disabled' $inst @{ SensorsSM = '0' }), (New-Status 'not-running' $inst @{ SensorsSM = '0' }), (New-Status 'healthy' $inst))
        $r = Invoke-HwinfoPrerequisite -CanPrompt
        $r.Ok | Should -BeTrue
        Should -Invoke -ModuleName $M Wait-HwinfoExit -Times 1; Should -Invoke -ModuleName $M Start-HwinfoProcess -Times 1
        (Read-HwinfoIni -Path $inst.IniPath)['SensorsOnly'] | Should -Be '1'
    }
    It '-WhatIf (<state>) only plans: nothing is installed, started or written' -TestCases @(@{ state = 'missing' }, @{ state = 'not-running' }, @{ state = 'shm-disabled' }) {
        Set-StatusSequence @(New-Status $state $inst @{ SensorsSM = '0' })
        $r = Invoke-HwinfoPrerequisite -Plan -AllowInstall -AllowConfigure
        $r.Ok | Should -BeFalse; @($r.Planned).Count | Should -BeGreaterThan 0
        Should -Invoke -ModuleName $M Install-HwinfoPackage -Times 0; Should -Invoke -ModuleName $M Start-HwinfoProcess -Times 0
        Test-Path $inst.IniPath | Should -BeFalse
    }
    It '-GenerateOnly without HWiNFO: reports, changes nothing' {
        Set-StatusSequence @(New-Status 'missing')
        $r = Invoke-HwinfoPrerequisite -ReadOnly -AllowInstall -AllowConfigure
        $r.Ok | Should -BeFalse
        Should -Invoke -ModuleName $M Install-HwinfoPackage -Times 0
    }
}

Describe 'Installer and uninstaller boundaries' {
    It 'install.ps1 -GenerateOnly with -ProfilePath does not need HWiNFO (offline generation)' {
        $src = Get-Content (Join-Path $script:Repo 'src\install.ps1') -Raw
        $src | Should -Match '\$needHwinfo = -not \$ProfilePath -and -not \$Validate'
        $src | Should -Match '-ReadOnly:\$GenerateOnly'
        $src | Should -Match '-Plan:\$Plan'
    }
    It 'uninstall.ps1 removes HWiNFO only on request, only through its own uninstaller, and never its settings or license' {
        $src = Get-Content (Join-Path $script:Repo 'src\uninstall.ps1') -Raw
        $src | Should -Not -Match '(?i)winget\.exe|Invoke-HwinfoWinget'
        $src | Should -Not -Match '(?i)HWiNFO64\.(exe|INI)|HWiNFO64_KEY|unins000'
        @([regex]::Matches($src, 'Uninstall-HwinfoPackage')).Count | Should -Be 1
        # In the one function that removes programs, whatever was not chosen for removal is passed over before any uninstaller
        # is called (what it then does is tested in PawnIO.Tests.ps1).
        $fn = [regex]::Match($src, '(?ms)^function Remove-AddedProgram.*?^\}').Value
        $skip = $fn.IndexOf("`$choice[`$p.Id] -ne 'remove') { continue }")
        $skip | Should -BeGreaterThan 0
        foreach ($call in 'Uninstall-HwinfoPackage', 'Uninstall-PawnIOPackage') { $fn.IndexOf($call) | Should -BeGreaterThan $skip }
    }
    It 'Uninstall-HwinfoPackage runs the official package''s own uninstaller, interactively' {
        Mock -ModuleName $M Test-WingetAvailable { $true }
        Mock -ModuleName $M Invoke-HwinfoWinget { 0 }
        (Uninstall-HwinfoPackage).Ok | Should -BeTrue
        Should -Invoke -ModuleName $M Invoke-HwinfoWinget -Times 1 -ParameterFilter { ($Arguments -join ' ') -eq 'uninstall --id REALiX.HWiNFO --exact --source winget --interactive' }
        Mock -ModuleName $M Invoke-HwinfoWinget { -1 }
        $r = Uninstall-HwinfoPackage
        $r.Ok | Should -BeFalse
        $r.Message | Should -Match 'not removed'
        Mock -ModuleName $M Test-WingetAvailable { $false }
        (Uninstall-HwinfoPackage).Message | Should -Match 'Settings > Apps'
    }
    It 'no HWiNFO binaries, installers or keys are tracked in the repository' {
        $files = @(git -C $script:Repo ls-files)
        @($files | Where-Object { $_ -match '(?i)hwinfo[^/]*\.(exe|msi|zip|7z)$|HWiNFO64_KEY|\.key$' }) | Should -BeNullOrEmpty
    }
}

Describe 'Which winget.exe runs elevated (Get-WingetPath)' {
    BeforeAll {
        Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1') -Force
        $script:Apps = Join-Path $TestDrive 'WindowsApps'
        $script:Signed = Get-ChildItem $env:SystemRoot\System32\WindowsPowerShell\v1.0 -Filter 'powershell.exe'
        function New-AppInstaller([string]$Name, [string]$Version = '1.30.0.0', [string]$Family = 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe', [string]$Root = $script:Apps, [switch]$Planted) {
            $dir = Join-Path $Root $Name; [void][IO.Directory]::CreateDirectory($dir); $exe = Join-Path $dir 'winget.exe'
            if ($Planted) { [IO.File]::WriteAllText($exe, 'not signed') } else { Copy-Item -LiteralPath $script:Signed.FullName -Destination $exe -Force }
            [pscustomobject]@{ PackageFamilyName = $Family; Version = $Version; InstallLocation = $dir }
        }
        Mock -ModuleName Wtf.Common Get-AuthenticodeSignature {
            $bad = [IO.File]::ReadAllBytes($LiteralPath).Length -lt 100
            [pscustomobject]@{ Status = $(if ($bad) { 'NotSigned' } else { 'Valid' }); SignerCertificate = [pscustomobject]@{ Subject = $script:Subject } }
        }
    }
    BeforeEach { $script:Subject = 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond' }
    It 'the newest App Installer''s own, in WindowsApps' {
        $new = New-AppInstaller 'b' '1.30.0.0'
        Get-WingetPath -Package (New-AppInstaller 'a' '1.9.0.0'), $new -AppsRoot $Apps | Should -Be (Join-Path $new.InstallLocation 'winget.exe')
    }
    It 'not one outside WindowsApps, of another publisher, unsigned, or signed by somebody else' {
        Get-WingetPath -AppsRoot $Apps -Package (New-AppInstaller 'x' -Root (Join-Path $TestDrive 'user')) | Should -BeNullOrEmpty
        Get-WingetPath -AppsRoot $Apps -Package (New-AppInstaller 'y' -Family 'Microsoft.DesktopAppInstaller_abcdefghjkmnp') | Should -BeNullOrEmpty
        Get-WingetPath -AppsRoot $Apps -Package (New-AppInstaller 'z' -Planted) | Should -BeNullOrEmpty
        $script:Subject = 'CN=Somebody, O=Not Microsoft Corporation'
        Get-WingetPath -AppsRoot $Apps -Package (New-AppInstaller 'w') | Should -BeNullOrEmpty
    }
    It 'without App Installer: none, and running it fails instead of trying PATH' {
        Get-WingetPath -Package @() -AppsRoot $Apps | Should -BeNullOrEmpty
        Mock -ModuleName Wtf.Common Get-WingetPath { $null }
        { Invoke-Winget -Arguments 'list' } | Should -Throw '*not available*'
    }
    It 'no script starts winget by its bare name, which PATH would resolve' {
        $hits = foreach ($f in Get-ChildItem (Join-Path $script:Repo 'src') -Recurse -Include *.ps1, *.psm1) {
            $ast = [Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
            $ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and ("$($n.GetCommandName())" -match '^winget(\.exe)?$' -or $n.Extent.Text -match '^(Get-Command|gcm|Start-Process)\b.*\bwinget') }, $true) | ForEach-Object { "$($f.Name):$($_.Extent.StartLineNumber)" }
        }
        @($hits) | Should -HaveCount 0
    }
}
