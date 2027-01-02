# Choosing what the uninstaller removes (src/scripts/Uninstall.psm1, src/uninstall.ps1): the optional components
# an install added, the defaults and flags, the record of what an uninstall kept, and -WhatIf runs of
# uninstall.ps1 against a fake install (child process, no administrator rights needed), and the ownership
# checks: nothing is removed on the strength of a name, a substring or a path alone.
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\src\scripts\Wtf.Common.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '..\src\scripts\Uninstall.psm1') -Force
    $script:Uninstall = Join-Path $PSScriptRoot '..\src\uninstall.ps1'

    function New-FakeInstall {
        <# A local install's folders and manifest under TestDrive. -Without: parts that are not there. #>
        param([string[]]$Without = @(), [string]$Mode = 'local', $HwinfoInstalled, $PawnIOInstalled)
        $base = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $pf = Join-Path $base 'pf'; $pd = Join-Path $base 'pd'
        $dirs = @{ presentmon = "$pf\presentmon"; influxHome = "$pf\influxdb"; grafanaHome = "$pf\grafana"; telegraf = "$pf\telegraf"
            influxData = "$pd\influxdb"; grafanaData = "$pd\grafana"; incidents = "$pd\incidents"; captures = "$pd\captures"; dataDir = "$pd\telegraf" }
        foreach ($k in $dirs.Keys) { if ($k -notin $Without) { New-Item -ItemType Directory -Force -Path $dirs[$k] | Out-Null; Set-Content -LiteralPath (Join-Path $dirs[$k] 'f.txt') -Value 'x' } }
        $paths = [ordered]@{ installRoot = $pf; dataRoot = $pd; installDir = $dirs.telegraf; dataDir = $dirs.dataDir; config = "$($dirs.dataDir)\telegraf.conf" }
        if ($Mode -eq 'local') { $paths.localInfluxDb = $dirs.influxHome; $paths.localGrafana = $dirs.grafanaHome; $paths.localData = $pd }
        $m = [ordered]@{ schemaVersion = 1; product = 'wintelefluxana'; version = '1.12.0'; installedAt = '2026-12-01T00:00:00Z'; mode = $Mode; paths = $paths
            services = @(@{ name = 'wtf-uninstall-test-no-such-service'; binary = "$($dirs.telegraf)\telegraf.exe" })
            scheduledTasks = @(if ($Mode -eq 'local') { 'wtf-test InfluxDB', 'wtf-test Grafana' }) + 'wintelefluxana-tray'
            firewallRules = @(if ($Mode -eq 'local') { 'wtf-test Grafana (TCP 3000)' }); portFilter = $(if ($Mode -eq 'local') { 8088 } else { 0 }); settings = [ordered]@{ hwinfoInstalled = $HwinfoInstalled; pawnIOInstalled = $PawnIOInstalled } }
        $json = $m | ConvertTo-Json -Depth 6
        [IO.File]::WriteAllText((Join-Path (New-Item -ItemType Directory -Force -Path $pd).FullName 'install-manifest.json'), $json)
        [pscustomobject]@{ Manifest = ($json | ConvertFrom-Json); InstallRoot = $pf; DataRoot = $pd; Dirs = $dirs }
    }
    function Grant-UsersWrite([string]$Path) {
        <# What a planted or loosened file looks like: BUILTIN\Users may change it. #>
        $acl = Get-Acl -LiteralPath $Path
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545'), 'Modify', 'Allow')))
        Set-Acl -LiteralPath $Path -AclObject $acl
    }
    function Invoke-UninstallWhatIf([string]$DataRoot, [string[]]$Arguments = @()) {
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:Uninstall -DataRoot $DataRoot -WhatIf @Arguments 2>&1 | Out-String
        [pscustomobject]@{ Code = $LASTEXITCODE; Text = $out }
    }
}

Describe 'The optional components an install added' {
    It 'lists frame capture, the local InfluxDB and Grafana, their history and reports, with their defaults' {
        $f = New-FakeInstall
        $c = @(Get-UninstallComponent -Manifest $f.Manifest)
        ($c | ForEach-Object Id) | Should -Be @('frameCapture', 'localStack', 'localData', 'reports')
        ($c | ForEach-Object Default) | Should -Be @('remove', 'remove', 'keep', 'remove')
        $ls = $c | Where-Object Id -eq 'localStack'
        $ls.Tasks | Should -Be @('wtf-test InfluxDB', 'wtf-test Grafana')          # never the tray task: that is part of wintelefluxana itself
        $ls.FirewallRules | Should -Be @('wtf-test Grafana (TCP 3000)')
        ($c | Where-Object Id -eq 'reports').Folders | Should -Be @($f.Dirs.incidents, $f.Dirs.captures)
    }
    It 'names the benchmark sessions with the local history, also where there is no other' {
        $f = New-FakeInstall; $users = Join-Path $f.Manifest.paths.dataRoot 'users'; $null = New-Item -ItemType Directory -Path $users
        $d = @(Get-UninstallComponent -Manifest $f.Manifest) | Where-Object Id -eq 'localData'
        $d.Folders | Should -Contain $users; $d.Folders | Should -HaveCount 3
        $d.Description | Should -Be 'the InfluxDB data, the Grafana settings and dashboards and the benchmark sessions on this PC'
        $f = New-FakeInstall -Mode remote -Without presentmon, influxData, grafanaData, incidents, captures
        $null = New-Item -ItemType Directory -Path (Join-Path $f.Manifest.paths.dataRoot 'users')
        $d = @(Get-UninstallComponent -Manifest $f.Manifest)
        $d.Id | Should -Be 'localData'; $d.Default | Should -Be 'keep'; $d.Description | Should -Be 'the benchmark sessions on this PC'
    }
    It 'says that the local InfluxDB and Grafana keep running only where they are kept' {
        $ls = @(Get-UninstallComponent -Manifest (New-FakeInstall).Manifest) | Where-Object Id -eq 'localStack'
        Get-UninstallComponentLine $ls remove | Should -Be 'Remove  Local InfluxDB and Grafana: the programs, their startup tasks and firewall rule'
        Get-UninstallComponentLine $ls keep | Should -Be 'Keep    Local InfluxDB and Grafana: the programs, their startup tasks and firewall rule. They keep running'
    }
    It 'lists only what is still on the PC' {
        $f = New-FakeInstall -Mode remote -Without presentmon, influxData, grafanaData, incidents, captures
        @(Get-UninstallComponent -Manifest $f.Manifest) | Should -BeNullOrEmpty
    }
    It 'offers HWiNFO only when the installer installed it and that install is still there' {
        $rec = [pscustomobject]@{ id = 'REALiX.HWiNFO'; key = 'HKEY_LOCAL_MACHINE\SOFTWARE\x\HWiNFO64_is1'; installLocation = 'C:\Program Files\HWiNFO64\'; version = '8.30' }
        $f = New-FakeInstall -Mode remote -HwinfoInstalled $rec
        $here = [pscustomobject]@{ DisplayName = 'HWiNFO64'; Key = $rec.key; InstallLocation = 'C:\Program Files\HWiNFO64'; Version = '8.30' }
        $hw = @(Get-UninstallComponent -Manifest $f.Manifest -HwinfoEntries @($here)) | Where-Object Id -eq 'hwinfo'
        $hw.Default | Should -Be 'keep'
        $notes = New-Object System.Collections.Generic.List[string]
        @(Get-UninstallComponent -Manifest $f.Manifest -HwinfoEntries @() -Notes $notes) | Where-Object Id -eq 'hwinfo' | Should -BeNullOrEmpty
        $notes[0] | Should -Match 'not offered for removal: the uninstall entry the installer created is gone'
        $g = New-FakeInstall -Mode remote          # HWiNFO that was on the PC before: never recorded, never offered
        @(Get-UninstallComponent -Manifest $g.Manifest -HwinfoEntries @($here)) | Where-Object Id -eq 'hwinfo' | Should -BeNullOrEmpty
    }
    It 'offers the PawnIO driver by the same rule: only the one the installer installed, kept unless asked' {
        $rec = [pscustomobject]@{ id = 'namazso.PawnIO'; key = 'HKEY_LOCAL_MACHINE\SOFTWARE\x\PawnIO'; installLocation = 'C:\Program Files\PawnIO'; version = '2.2.0.0' }
        $here = [pscustomobject]@{ Key = $rec.key; InstallLocation = $rec.installLocation; Version = '2.2.0.0' }
        $f = New-FakeInstall -Mode remote -PawnIOInstalled $rec
        $c = @(Get-UninstallComponent -Manifest $f.Manifest -PawnIOEntries @($here)) | Where-Object Id -eq 'pawnio'
        $c.Default | Should -Be 'keep'
        $newer = [pscustomobject]@{ Key = $rec.key; InstallLocation = $rec.installLocation; Version = '2.3.0.0' }
        $notes = New-Object System.Collections.Generic.List[string]
        @(Get-UninstallComponent -Manifest $f.Manifest -PawnIOEntries @($newer) -Notes $notes) | Where-Object Id -eq 'pawnio' | Should -BeNullOrEmpty
        $notes[0] | Should -Match 'PawnIO is not offered for removal: it was updated'
        $g = New-FakeInstall -Mode remote
        @(Get-UninstallComponent -Manifest $g.Manifest -PawnIOEntries @($here)) | Where-Object Id -eq 'pawnio' | Should -BeNullOrEmpty
    }
    It 'a PawnIO and an HWiNFO whose removal failed are both recorded, read back and offered again' {
        $hw = [pscustomobject]@{ id = 'REALiX.HWiNFO'; key = 'HKLM\x\H'; installLocation = 'C:\H'; version = '8' }; $pw = [pscustomobject]@{ id = 'namazso.PawnIO'; key = 'HKLM\x\P'; installLocation = 'C:\P'; version = '2' }
        $f = New-FakeInstall -Mode remote
        $rec = New-KeptRecord -Choice ([ordered]@{}) -InstallRoot $f.InstallRoot -DataRoot $f.DataRoot -Version '2.0.0' -HwinfoPending $hw -PawnIOPending $pw
        $file = Get-KeptRecordPath -DataRoot $f.DataRoot
        [IO.File]::WriteAllText($file, ($rec | ConvertTo-Json -Depth 5))
        $kept = Read-KeptRecord -Path $file
        $c = @(Get-UninstallComponent -Kept $kept -HwinfoEntries @([pscustomobject]@{ Key = $hw.key; InstallLocation = 'C:\H'; Version = '8' }) -PawnIOEntries @([pscustomobject]@{ Key = $pw.key; InstallLocation = 'C:\P'; Version = '2' }))
        @($c | ForEach-Object Id | Where-Object { $_ -in 'hwinfo', 'pawnio' }) | Should -Be @('hwinfo', 'pawnio')
    }
}

Describe 'HWiNFO ownership' {
    BeforeAll {
        $script:Rec = [pscustomobject]@{ id = 'REALiX.HWiNFO'; key = 'HKEY_LOCAL_MACHINE\SOFTWARE\x\HWiNFO64_is1'; installLocation = 'C:\Program Files\HWiNFO64'; version = '8.30' }
        function New-Entry([string]$Key = $script:Rec.key, [string]$Dir = 'C:\Program Files\HWiNFO64\', [string]$Version = '8.30') {
            [pscustomobject]@{ DisplayName = 'HWiNFO64'; Key = $Key; InstallLocation = $Dir; Version = $Version }
        }
    }
    It 'is the recorded install while its entry, folder and version are unchanged' {
        (Get-HwinfoOwnership -Record $script:Rec -Entries @(New-Entry)).Owned | Should -BeTrue
    }
    It 'is not, and says why, when <why>' -TestCases @(
        @{ why = 'it was updated since'; entries = { @(New-Entry -Version '8.40') }; rx = 'updated or reinstalled since \(the installer added 8\.30, now 8\.40\)' }
        @{ why = 'it was moved'; entries = { @(New-Entry -Dir 'D:\Tools\HWiNFO64') }; rx = 'now in D:\\Tools' }
        @{ why = 'it was removed'; entries = { @() }; rx = 'entry the installer created is gone' }
        @{ why = 'another install has the same name and folder (another entry)'; entries = { @(New-Entry -Key 'HKEY_CURRENT_USER\SOFTWARE\x\HWiNFO64') }; rx = 'entry the installer created is gone' }
    ) {
        $r = Get-HwinfoOwnership -Record $script:Rec -Entries (& $entries)
        $r.Owned | Should -BeFalse; $r.Reason | Should -Match $rx
    }
    It 'is not for a 1.12 record without the entry (name and folder alone prove nothing)' {
        $old = [pscustomobject]@{ id = 'REALiX.HWiNFO'; installLocation = 'C:\Program Files\HWiNFO64\'; version = '8.30' }
        $r = Get-HwinfoOwnership -Record $old -Entries @(New-Entry)
        $r.Owned | Should -BeFalse; $r.Reason | Should -Match 'recorded by wintelefluxana 1\.12'
    }
    It 'is not when nothing was recorded (HWiNFO that was on the PC before)' {
        (Get-HwinfoOwnership -Record $null -Entries @(New-Entry)).Owned | Should -BeFalse
    }
}

Describe 'Services, tasks and firewall rules: ownership by exact program path' {
    It 'service command line: <cl> -> <want>' -TestCases @(
        @{ cl = '"C:\pf\telegraf\telegraf.exe" --service-name telegraf --config "C:\pd\telegraf.conf"'; want = $true }
        @{ cl = 'C:\pf\telegraf\telegraf.exe --service-name telegraf'; want = $true }
        @{ cl = '"c:\PF\Telegraf\TELEGRAF.EXE"'; want = $true }
        @{ cl = '"C:\other\agent.exe" --plugin C:\pf\telegraf\telegraf.exe'; want = $false }     # contains the path, runs something else
        @{ cl = '"C:\pf\telegraf\telegraf.exe.bak\x.exe"'; want = $false }
        @{ cl = '"C:\pf\telegraf\..\evil\telegraf.exe"'; want = $false }
        @{ cl = ''; want = $false }
    ) { Test-OwnedServiceBinary -CommandLine $cl -Binary 'C:\pf\telegraf\telegraf.exe' | Should -Be $want }

    It 'path within roots: <p> -> <want>' -TestCases @(
        @{ p = 'C:\pf\grafana\bin\grafana.exe'; want = $true }
        @{ p = 'C:\pf\grafana'; want = $true }
        @{ p = 'C:\pf\grafana-evil\bin\grafana.exe'; want = $false }
        @{ p = 'C:\pf\grafana\..\x.exe'; want = $false }
        @{ p = '\\server\share\grafana.exe'; want = $false }
        @{ p = 'grafana.exe'; want = $false }
        @{ p = 'Any'; want = $false }
    ) { Test-PathWithin -Path $p -Roots @('C:\pf\grafana') | Should -Be $want }

    It 'a task is ours only when every action runs a program or script inside our folders' {
        $act = { param($e, $a) [pscustomobject]@{ Execute = $e; Arguments = $a } }
        $stack = [pscustomobject]@{ Actions = @(& $act 'C:\pf\influxdb\influxd.exe' '--bolt-path C:\pd\influxdb') }
        $tray = [pscustomobject]@{ Actions = @(& $act 'C:\Windows\System32\conhost.exe' '--headless "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -File "C:\pf\tray\Start-Tray.ps1"') }
        $trayPs = [pscustomobject]@{ Actions = @(& $act 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' '-NoProfile -File C:\pf\tray\Start-Tray.ps1') }
        $foreign = [pscustomobject]@{ Actions = @(& $act 'C:\Tools\backup.exe' '') }
        $psNoFile = [pscustomobject]@{ Actions = @(& $act 'powershell.exe' '-Command "Remove-Item C:\pf\tray"') }
        $mixed = [pscustomobject]@{ Actions = @((& $act 'C:\pf\influxdb\influxd.exe' ''), (& $act 'C:\Tools\backup.exe' '')) }
        Get-TaskOwnershipProblem -Name s -Roots 'C:\pf\influxdb' -Task $stack | Should -Be ''
        Get-TaskOwnershipProblem -Name t -Roots 'C:\pf' -Task $tray | Should -Be ''
        Get-TaskOwnershipProblem -Name t -Roots 'C:\pf' -Task $trayPs | Should -Be ''
        Get-TaskOwnershipProblem -Name f -Roots 'C:\pf' -Task $foreign | Should -Match "runs C:\\Tools\\backup\.exe, not wintelefluxana's program"
        Get-TaskOwnershipProblem -Name p -Roots 'C:\pf' -Task $psNoFile | Should -Match 'unreadable'
        Get-TaskOwnershipProblem -Name m -Roots 'C:\pf' -Task $mixed | Should -Match 'backup\.exe'
        Get-TaskOwnershipProblem -Name e -Roots 'C:\pf' -Task ([pscustomobject]@{ Actions = @() }) | Should -Match 'no action'
        Get-TaskOwnershipProblem -Name gone -Roots 'C:\pf' -Task $null | Should -Be ''          # nothing there: nothing to do
    }
    It 'a firewall rule is ours only when it allows our Grafana and nothing else' {
        Get-FirewallRuleOwnershipProblem -DisplayName r -Roots 'C:\pf\grafana' -Programs @('C:\pf\grafana\bin\grafana.exe') | Should -Be ''
        Get-FirewallRuleOwnershipProblem -DisplayName r -Roots 'C:\pf\grafana' -Programs @('Any') | Should -Match 'allows any program'
        Get-FirewallRuleOwnershipProblem -DisplayName r -Roots 'C:\pf\grafana' -Programs @('C:\Other\grafana.exe') | Should -Match 'Other'
        Get-FirewallRuleOwnershipProblem -DisplayName r -Roots 'C:\pf\grafana' -Programs @('C:\pf\grafana\bin\grafana.exe', 'Any') | Should -Match 'any program'
    }
}

Describe 'The files that say what was installed' {
    It 'are not trusted when a non-administrator owns them or can change them, or when they are missing' {
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $p = Join-Path $TestDrive 'planted.json'; Set-Content -LiteralPath $p -Value '{}'
        # As if the account that wrote it were a standard user: it owns the file (or, elevated, has Full Control on it).
        Get-ProtectedFileProblem -Path $p -AdminSid @('S-1-5-18', 'S-1-5-32-544') | Should -Match 'can be changed by non-administrators \((owned by|.* has )'
        # An administrator account owns it (installs before 1.1.1), but Users may change it.
        Grant-UsersWrite $p
        Get-ProtectedFileProblem -Path $p -AdminSid @('S-1-5-18', 'S-1-5-32-544', $me) | Should -Match 'can be changed by non-administrators \(.*Users has'
        Get-ProtectedFileProblem -Path (Join-Path $TestDrive 'none.json') | Should -Match 'does not exist'
    }
    It 'are not trusted when an administrator''s own account owns them or can change them (its programs that are not elevated could too)' {
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $d = New-Item -ItemType Directory -Force -Path (Join-Path $TestDrive 'mine')
        $p = Join-Path $d 'm.json'; Set-Content -LiteralPath $p -Value '{}'
        foreach ($x in $d.FullName, $p) {            # only SYSTEM, Administrators and this account
            $acl = Get-Acl -LiteralPath $x; $acl.SetAccessRuleProtection($true, $false)
            foreach ($sid in 'S-1-5-18', 'S-1-5-32-544', $me) { $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $sid), 'FullControl', 'Allow'))) }
            Set-Acl -LiteralPath $x -AclObject $acl
        }
        Get-ProtectedFileProblem -Path $p | Should -Match 'can be changed by non-administrators'
    }
    It 'are not trusted through a junction' {
        $real = New-Item -ItemType Directory -Force -Path (Join-Path $TestDrive 'real'); Set-Content -LiteralPath (Join-Path $real 'm.json') -Value '{}'
        $link = Join-Path $TestDrive 'link'
        New-Item -ItemType Junction -Path $link -Target $real.FullName | Out-Null
        Get-ProtectedFileProblem -Path (Join-Path $link 'm.json') | Should -Match 'junction or link'
    }
    It 'are trusted when only administrators can change them (elevated runs only)' -Skip:(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        # Under C:\ProgramData: the folders above count too, and the ones above $TestDrive belong to an account.
        $d = Join-Path $env:ProgramData ('wtf-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        try {
            $null = New-RestrictedDirectory -Path $d
            $p = Join-Path $d 'm.json'; Write-RestrictedFile -Path $p -Content '{}'
            Get-ProtectedFileProblem -Path $p | Should -Be ''
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Removing all local data' {
    It 'removes only what an install creates in the data folder' {
        $d = New-Item -ItemType Directory -Force -Path (Join-Path $TestDrive 'pd-entries')
        foreach ($n in 'influxdb', 'grafana', 'telegraf', 'status', 'users', 'incidents', 'staging-0123456789ab', 'my-notes', 'other-app') { New-Item -ItemType Directory -Path (Join-Path $d $n) | Out-Null }
        foreach ($n in 'grafana-token.json', 'install-manifest.json', 'kept-components.json', 'export.csv') { Set-Content -LiteralPath (Join-Path $d $n) -Value 'x' }
        $e = Get-DataRootEntry -DataRoot $d.FullName -Exclude 'install-manifest.json', 'kept-components.json'
        (@($e.Owned | ForEach-Object { Split-Path -Leaf $_ }) | Sort-Object) | Should -Be (@('grafana', 'grafana-token.json', 'influxdb', 'incidents', 'staging-0123456789ab', 'status', 'telegraf', 'users') | Sort-Object)
        ($e.Foreign | Sort-Object) | Should -Be @('export.csv', 'my-notes', 'other-app')
    }
}

Describe 'Choices' {
    BeforeAll { $script:C = @(Get-UninstallComponent -Manifest (New-FakeInstall).Manifest) }
    It 'uses the defaults unless told otherwise' {
        $r = Resolve-UninstallChoice -Components $script:C
        $r['frameCapture'], $r['localStack'], $r['localData'], $r['reports'] | Should -Be @('remove', 'remove', 'keep', 'remove')
        $r = Resolve-UninstallChoice -Components $script:C -Choices @{ localData = 'remove'; reports = 'keep'; hwinfo = 'remove' }
        $r['localData'], $r['reports'] | Should -Be @('remove', 'keep')
        $r.Contains('hwinfo') | Should -BeFalse                 # not installed by this install: no choice to make
    }
    It 'keeps the history of a kept local InfluxDB and Grafana, and refuses to remove it explicitly' {
        (Resolve-UninstallChoice -Components $script:C -Choices @{ localStack = 'keep' })['localData'] | Should -Be 'keep'
        { Resolve-UninstallChoice -Components $script:C -Choices @{ localStack = 'keep'; localData = 'remove' } } | Should -Throw '*-KeepLocalStack or -RemoveData*'
    }
}

Describe 'The record of what an uninstall kept' {
    It 'is written only when something of wintelefluxana''s own is kept' {
        $f = New-FakeInstall
        $c = @(Get-UninstallComponent -Manifest $f.Manifest)
        $all = @{}; foreach ($x in $c) { $all[$x.Id] = 'remove' }
        New-KeptRecord -Components $c -Choice $all -InstallRoot $f.InstallRoot -DataRoot $f.DataRoot | Should -BeNullOrEmpty
        $hwOnly = [pscustomobject]@{ Id = 'hwinfo'; Default = 'keep' }
        New-KeptRecord -Components @($hwOnly) -Choice @{ hwinfo = 'keep' } | Should -BeNullOrEmpty     # kept HWiNFO is an ordinary program afterwards
    }
    It 'keeps HWiNFO whose removal failed, so a later uninstall can try again (and only while it is still that install)' {
        $f = New-FakeInstall -Mode remote -Without presentmon, influxData, grafanaData, incidents, captures
        $hw = [pscustomobject]@{ id = 'REALiX.HWiNFO'; key = 'HKLM\x\HWiNFO64_is1'; installLocation = 'C:\HW'; version = '8.30' }
        $rec = New-KeptRecord -Components @() -Choice @{} -InstallRoot $f.InstallRoot -DataRoot $f.DataRoot -Version '1.12.2' -HwinfoPending $hw
        $rec.kept | Should -Be @('hwinfo')
        $path = Get-KeptRecordPath -DataRoot $f.DataRoot
        Write-RestrictedFile -Path $path -Content ($rec | ConvertTo-Json -Depth 5) -SkipAcl
        $back = Read-KeptRecord -Path $path
        $same = [pscustomobject]@{ Key = 'HKLM\x\HWiNFO64_is1'; InstallLocation = 'C:\HW\'; Version = '8.30' }
        (@(Get-UninstallComponent -Kept $back -HwinfoEntries @($same)) | ForEach-Object Id) | Should -Be @('hwinfo')
        $same.Version = '8.40'
        @(Get-UninstallComponent -Kept $back -HwinfoEntries @($same)) | Should -BeNullOrEmpty
    }
    It 'holds the kept local InfluxDB and Grafana, and gives them back to a later uninstall and install' {
        $f = New-FakeInstall
        $c = @(Get-UninstallComponent -Manifest $f.Manifest)
        $choice = Resolve-UninstallChoice -Components $c -Choices @{ localStack = 'keep'; frameCapture = 'keep' }
        $rec = New-KeptRecord -Components $c -Choice $choice -InstallRoot $f.InstallRoot -DataRoot $f.DataRoot -Version '1.12.0'
        $rec.kept | Should -Be @('frameCapture', 'localStack', 'localData')
        $path = Get-KeptRecordPath -DataRoot $f.DataRoot
        Write-RestrictedFile -Path $path -Content ($rec | ConvertTo-Json -Depth 5) -SkipAcl
        $back = Read-KeptRecord -Path $path
        $again = @(Get-UninstallComponent -Kept $back)
        ($again | ForEach-Object Id) | Should -Be @('frameCapture', 'localStack', 'localData', 'reports')
        ($again | Where-Object Id -eq 'localStack').Tasks | Should -Be @('wtf-test InfluxDB', 'wtf-test Grafana')
        $stack = Get-KeptStack $back
        $stack.InfluxHome, $stack.GrafanaHome, $stack.DataRoot | Should -Be @($f.Dirs.influxHome, $f.Dirs.grafanaHome, $f.DataRoot)
        $stack.Rules | Should -Be @('wtf-test Grafana (TCP 3000)')
        $stack.PortFilter | Should -Be 8088 -Because 'the kept InfluxDB keeps its closed port'; ($again | Where-Object Id -eq 'localStack').PortFilter | Should -Be 8088
        $stack.Remove | Should -BeFalse
    }
    It 'records no closed port as a number too, also from a manifest of an earlier version' {
        (New-WtfManifest -Paths @{} -PortFilter $(if ($false) { 1 }) | ConvertTo-Json -Depth 5 | ConvertFrom-Json).portFilter | Should -Be 0
        $f = New-FakeInstall; $f.Manifest.PSObject.Properties.Remove('portFilter')
        $c = @(Get-UninstallComponent -Manifest $f.Manifest)
        $rec = New-KeptRecord -Components $c -Choice (Resolve-UninstallChoice -Components $c -Choices @{ localStack = 'keep' }) -InstallRoot $f.InstallRoot -DataRoot $f.DataRoot -Version '1.12.0'
        $back = $rec | ConvertTo-Json -Depth 5 | ConvertFrom-Json
        $back.localStack.portFilter | Should -Be 0; (Get-KeptStack $back).PortFilter | Should -Be 0
    }
    It 'refuses a file that is not a wintelefluxana record, or one from a newer version' {
        $p = Join-Path $TestDrive 'kept.json'
        Set-Content -LiteralPath $p -Value '{"product":"other","schemaVersion":1}'
        { Read-KeptRecord -Path $p } | Should -Throw '*not a wintelefluxana record*'
        Set-Content -LiteralPath $p -Value '{"product":"wintelefluxana","schemaVersion":99}'
        { Read-KeptRecord -Path $p } | Should -Throw '*newer wintelefluxana*'
        Read-KeptRecord -Path (Join-Path $TestDrive 'none.json') | Should -BeNullOrEmpty
    }
    It 'refuses a record that names folders it cannot own: <why>' -TestCases @(
        @{ why = 'another data folder'; change = { param($r, $f) $r.dataRoot = 'C:\Users' }; rx = '*names another data folder*' }
        @{ why = 'no install folder'; change = { param($r, $f) $r.installRoot = '' }; rx = '*no valid install folder*' }
        @{ why = 'a Grafana outside the install folder'; change = { param($r, $f) $r.localStack.grafanaHome = 'C:\Windows\System32' }; rx = '*not *\grafana; it is not used*' }
        @{ why = 'a Grafana in a look-alike folder'; change = { param($r, $f) $r.localStack.grafanaHome = "$($f.InstallRoot)\grafana-old" }; rx = '*not *\grafana; it is not used*' }
        @{ why = 'parts this version does not know'; change = { param($r, $f) $r.kept = @($r.kept) + 'everything' }; rx = '*does not know (everything)*' }
    ) {
        $f = New-FakeInstall
        $c = @(Get-UninstallComponent -Manifest $f.Manifest)
        $rec = New-KeptRecord -Components $c -Choice (Resolve-UninstallChoice -Components $c -Choices @{ localStack = 'keep' }) -InstallRoot $f.InstallRoot -DataRoot $f.DataRoot -Version '1.12.0'
        & $change $rec $f
        $path = Get-KeptRecordPath -DataRoot $f.DataRoot
        Write-RestrictedFile -Path $path -Content ($rec | ConvertTo-Json -Depth 5) -SkipAcl
        { Read-KeptRecord -Path $path } | Should -Throw $rx
    }
}

Describe 'Uninstalling without questions (-NonInteractive)' {
    It 'never shows the menu, whatever else is given; without it the menu is as before' {
        foreach ($console in $true, $false) { foreach ($n in 0, 1, 3) { Test-UninstallMenu -NonInteractive -OptionCount $n -Console $console | Should -BeFalse } }
        Test-UninstallMenu -OptionCount 0 -Console $true | Should -BeTrue
        Test-UninstallMenu -OptionCount 0 -Console $false | Should -BeFalse
        Test-UninstallMenu -OptionCount 1 -Console $true | Should -BeFalse
        Test-UninstallMenu -Interactive -OptionCount 2 -Console $false | Should -BeTrue      # uninstall.ps1 then says that it needs a console
    }
    It 'refuses the options that would ask something: <opt>' -TestCases @(@{ opt = 'Interactive' }, @{ opt = 'RemoveHWiNFO' }, @{ opt = 'RemovePawnIO' }, @{ opt = 'ConfirmEachStep'; named = 'Confirm' }) {
        $o = @{ $opt = $true }
        Get-UninstallOptionProblem -NonInteractive @o | Should -Match "-$(if ($named) { $named } else { $opt })\b"
        Get-UninstallOptionProblem @o | Should -BeNullOrEmpty
        $o = @{ $opt = $false }
        Get-UninstallOptionProblem -NonInteractive @o | Should -BeNullOrEmpty
    }
    It 'the defaults it goes by keep the history and HWiNFO' {
        $f = New-FakeInstall -HwinfoInstalled ([pscustomobject]@{ id = 'REALiX.HWiNFO'; key = 'HKLM\x\HWiNFO64_is1'; installLocation = 'C:\HW'; version = '8.30' })
        $c = @(Get-UninstallComponent -Manifest $f.Manifest -HwinfoEntries @([pscustomobject]@{ Key = 'HKLM\x\HWiNFO64_is1'; InstallLocation = 'C:\HW'; Version = '8.30' }))
        $choice = Resolve-UninstallChoice -Components $c
        $choice['localData'], $choice['hwinfo'] | Should -Be @('keep', 'keep')
    }
    It 'generated files in the data folder count as wintelefluxana''s, for removing all local data' {
        $f = New-FakeInstall
        [void][IO.Directory]::CreateDirectory("$($f.DataRoot)\output"); [void][IO.Directory]::CreateDirectory("$($f.DataRoot)\output-mine")
        $e = Get-DataRootEntry -DataRoot $f.DataRoot
        $e.Owned | Should -Contain "$($f.DataRoot)\output"
        $e.Foreign | Should -Be @('output-mine')
    }
}

Describe 'The closed port of InfluxDB, when it is uninstalled' {
    BeforeAll {
        # Those parts of uninstall.ps1, with stand-ins for what they call.
        $text = [IO.File]::ReadAllText($script:Uninstall)
        $own = [regex]::Match($text, '(?s)function Remove-OwnedPortFilter.*?\n\}').Value; $part = [regex]::Match($text, '(?s)function Remove-OptionalPart.*?\n\}').Value
        $own | Should -Match 'Remove-PortFilter'; $part | Should -Match 'Remove-OwnedPortFilter'
        $script:Port = [scriptblock]::Create("[CmdletBinding(SupportsShouldProcess)] param(`$components, `$choice, `$There, `$Fails, `$KeepFiles)
            function Info(`$t) { `"info: `$t`" }
            function Get-Component(`$id) { `$components | Where-Object Id -eq `$id }
            function Get-PortFilter { if (`$Fails -eq 'read') { throw 'Access is denied' }; `$There }
            function Remove-PortFilter { if (`$Fails) { throw 'Access is denied' }; 'opened' | Write-Output; `$true }
            function Remove-OwnedTask { }; function Stop-ProcessesUnder { }; function Remove-OwnedFirewallRule { }; function Start-Sleep { }; function Remove-Folder { }
            $own
            $part
            Remove-OptionalPart 'C:\pf' 'C:\pd'")
        function Get-Said([string]$Choice, $There = 8088, [string]$Fails, [switch]$OnlyShow, [switch]$NoStack) {
            $c = @(if (-not $NoStack) { [pscustomobject]@{ Id = 'localStack'; Folders = @(); Tasks = @(); FirewallRules = @(); PortFilter = 8088 } })
            @(& $script:Port -components $c -choice @{ localStack = $Choice } -There $There -Fails $Fails -KeepFiles $true -WhatIf:$OnlyShow 3>&1) -join '|'
        }
    }
    It 'goes with the local InfluxDB, and stays with one that is kept' {
        Get-Said 'remove' | Should -Match 'info: Removed the filter'
        Get-Said 'keep' | Should -BeNullOrEmpty
    }
    It 'goes too when nothing is recorded, and is not mentioned when there is none' {
        Get-Said -NoStack | Should -Match 'info: Removed the filter'
        Get-Said -NoStack -There 0 | Should -BeNullOrEmpty; Get-Said 'remove' -There 0 | Should -BeNullOrEmpty
    }
    It 'names the way to remove it when Windows refuses (<_>), if an install recorded it' -ForEach 'read', 'remove' {
        Get-Said 'remove' -Fails $_ | Should -Match 'could not be removed \(Access is denied\).*docs/troubleshooting\.md'
    }
    It 'says nothing when it cannot be looked for and was never recorded' { Get-Said -NoStack -Fails 'read' | Should -BeNullOrEmpty }
    It '-WhatIf removes nothing' { Get-Said 'remove' -OnlyShow | Should -BeNullOrEmpty }
}

Describe 'What starts the 2.0 app, when it is uninstalled' {
    BeforeAll {
        # That part of uninstall.ps1, with stand-ins for what it calls.
        $code = [regex]::Match([IO.File]::ReadAllText($script:Uninstall), '(?s)# What starts the app, by the program.*?(?=\s+if \(\(\$m\.paths\.trayDir)').Value
        $code | Should -Match 'Get-StartupOwnership'
        $script:Part = [scriptblock]::Create("[CmdletBinding(SupportsShouldProcess)] param(`$hasApp, `$appDir, `$m, `$Is)
            function Info(`$t) { `"info: `$t`" }
            function Get-StartupOwnership(`$Own) { `$script:AskedFor = `$Own; `$Is }
            function Remove-StartupEntry { 'removed entry' }
            function Clear-StartupDisabled(`$UserSid) { `"cleared for `$(`$UserSid -join ',')`" }
            function Get-DesktopUser { [pscustomobject]@{ Sid = 'S-1-5-21-9' } }
            function Get-StartMenuPath { 'C:\menu\wintelefluxana.lnk' }
            function Restore-StartMenuEntry(`$Entry) { `"removed shortcut `$(`$null -eq `$Entry)`" }
            function Remove-TrayStartTask(`$Executable) { `"looked for leftovers of `$Executable`" }
            $code")
        $script:Install = @{ hasApp = $true; appDir = 'C:\pf\app'; m = [pscustomobject]@{ settings = [pscustomobject]@{ trayUser = 'S-1-5-21-1' } } }
    }
    It 'removes the startup entry and the Start menu entry that are its own, asked for by the app''s program' {
        $out = @(& $script:Part @script:Install -Is ([pscustomobject]@{ Entry = $true; Shortcut = $true; Foreign = @() }) 6>$null) -join '|'
        $out | Should -Match 'removed entry\|cleared for S-1-5-21-1,S-1-5-21-9'; $out | Should -Match 'removed shortcut True'; $out | Should -Match 'leftovers of C:\\pf\\app\\wintelefluxana\.exe'
        $script:AskedFor | Should -Be 'C:\pf\app\wintelefluxana.exe'
    }
    It 'leaves what is another program''s, and says so; without the app nothing is its own' {
        $out = @(& $script:Part @script:Install -Is ([pscustomobject]@{ Entry = $false; Shortcut = $false; Foreign = @('the startup entry: it starts X', 'the Start menu entry: it starts Y') }) 3>&1 6>$null) -join '|'
        $out | Should -Not -Match 'removed'; $out | Should -Match 'Left the startup entry: it starts X\.\|Left the Start menu entry: it starts Y\.'
        $none = $script:Install.Clone(); $none.hasApp = $false
        $null = & $script:Part @none -Is ([pscustomobject]@{ Entry = $false; Shortcut = $false; Foreign = @() }) 6>$null
        $script:AskedFor | Should -BeNullOrEmpty
    }
    It '-WhatIf removes nothing' {
        $out = @(& $script:Part @script:Install -WhatIf -Is ([pscustomobject]@{ Entry = $true; Shortcut = $true; Foreign = @() }) 6>$null) -join '|'
        $out | Should -Not -Match 'removed|cleared|leftovers'
    }
}

Describe 'uninstall.ps1 -WhatIf' -Tag 'RunsUninstaller' {
    # These start the real uninstaller (against a fake install under TestDrive). On a PC with wintelefluxana installed,
    # leave them to CI: Pester's ExcludeTag.
    It '-NonInteractive goes by the defaults and removes the generated files of a package install' {
        $f = New-FakeInstall
        [void][IO.Directory]::CreateDirectory("$($f.DataRoot)\output")
        $r = Invoke-UninstallWhatIf $f.DataRoot @('-NonInteractive')
        $r.Code | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'Keep    Local history'
        $r.Text | Should -Match ([regex]::Escape("on target `"$($f.DataRoot)\output`""))
    }
    It '-NonInteractive with an option that asks: exit code 2, nothing changed' {
        $f = New-FakeInstall
        foreach ($o in '-Interactive', '-RemoveHWiNFO', '-RemovePawnIO') {
            $r = Invoke-UninstallWhatIf $f.DataRoot @('-NonInteractive', $o)
            $r.Code | Should -Be 2 -Because $r.Text
            $r.Text | Should -Match 'Nothing was changed'
        }
    }
    It 'cancelled in the menu (<at>): exit code 3, nothing changed' -TestCases @(@{ at = 'choosing the parts'; answers = '' }, @{ at = 'the last question'; answers = 'parts' }) {
        $f = New-FakeInstall
        # A copy of the package whose menu module answers instead of a person at a console.
        $copy = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8)); Copy-Item (Join-Path $PSScriptRoot '..\src') $copy -Recurse
        [IO.File]::WriteAllText((Join-Path $copy 'scripts\Wtf.Tui.psm1'), @"
function Test-TuiAvailable { `$true }
function Show-TuiSummary { }
function Read-TuiMenu { param([string]`$Title, [switch]`$Multi, [bool[]]`$Selected, [object[]]`$Options, [int]`$Default) if (`$Multi -and '$answers') { return , `$Selected }; `$null }
Export-ModuleMember -Function *
"@)
        # The fake install is in this account's temporary folder, which a real run rightly refuses before it asks anything.
        $module = Join-Path $copy 'scripts\Uninstall.psm1'
        [IO.File]::WriteAllText($module, [IO.File]::ReadAllText($module).Replace('function Get-ProtectedFileProblem {', "function Get-ProtectedFileProblem { '' }`r`nfunction Get-RealProtectedFileProblem {"))
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $copy 'uninstall.ps1') -DataRoot $f.DataRoot -Interactive 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 3 -Because $out
        $out | Should -Match 'Cancelled: nothing was changed'
        foreach ($d in $f.Dirs.Values) { Test-Path -LiteralPath $d | Should -BeTrue }
    }
    It 'shows the defaults: removes frame capture, the local InfluxDB and Grafana and reports, keeps the history' {
        $f = New-FakeInstall
        $r = Invoke-UninstallWhatIf $f.DataRoot
        $r.Code | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'Remove  Frame capture'
        $r.Text | Should -Match 'Remove  Local InfluxDB and Grafana'
        $r.Text | Should -Match 'Keep    Local history'
        $r.Text | Should -Match 'Remove  Reports'
        $r.Text | Should -Match ([regex]::Escape("local influxdb program files)`" on target `"$($f.Dirs.influxHome)"))
        $r.Text | Should -Match ([regex]::Escape($f.Dirs.presentmon))
        $r.Text | Should -Match ([regex]::Escape("$($f.DataRoot)\kept-components.json"))      # the kept history is recorded
        $r.Text | Should -Not -Match ([regex]::Escape("Delete folder (local history"))
        $r.Text | Should -Not -Match 'Retrieve the value'
        Test-Path $f.Dirs.presentmon | Should -BeTrue                                          # -WhatIf changed nothing
    }
    It 'follows the flags' {
        $f = New-FakeInstall
        $r = Invoke-UninstallWhatIf $f.DataRoot @('-KeepLocalStack', '-KeepFrameCapture', '-KeepReports')
        $r.Code | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'Keep    Local InfluxDB and Grafana'
        $r.Text | Should -Not -Match 'program files\)'
        $r.Text | Should -Not -Match ([regex]::Escape("on target `"$($f.Dirs.presentmon)"))
        $r.Text | Should -Match 'kept-components\.json'
        Set-Content -LiteralPath (Join-Path $f.DataRoot 'my-notes.txt') -Value 'x'
        $r = Invoke-UninstallWhatIf $f.DataRoot @('-RemoveData')
        $r.Text | Should -Match 'Remove  Local history'
        $r.Text | Should -Match ([regex]::Escape("Delete folder (local data)`" on target `"$($f.Dirs.influxData)"))
        $r.Text | Should -Not -Match ([regex]::Escape("on target `"$($f.DataRoot)`""))             # never the whole data folder
        $r.Text | Should -Not -Match ([regex]::Escape("on target `"$($f.DataRoot)\my-notes.txt"))
        ($r.Text -replace '\s+', ' ') | Should -Match 'Kept in .*my-notes\.txt \(not created by wintelefluxana\)'     # warnings wrap at the console width
    }
    It 'warns that a manifest non-administrators can change would be refused, and a real run refuses it before anything else' {
        $f = New-FakeInstall
        Grant-UsersWrite (Join-Path $f.DataRoot 'install-manifest.json')
        $r = Invoke-UninstallWhatIf $f.DataRoot
        ($r.Text -replace '\s+', ' ') | Should -Match 'can be changed by non-administrators.*A real run would refuse'
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "& '$script:Uninstall' -DataRoot '$($f.DataRoot)' -Confirm:`$false -RemoveData; exit `$LASTEXITCODE" 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 1 -Because $out
        $out | Should -Match 'nothing was changed'
        foreach ($d in $f.Dirs.Values) { Test-Path -LiteralPath $d | Should -BeTrue }
        Test-Path -LiteralPath (Join-Path $f.DataRoot 'install-manifest.json') | Should -BeTrue
    }
    It 'refuses to keep the local InfluxDB and Grafana without their data, before changing anything' {
        $f = New-FakeInstall
        $r = Invoke-UninstallWhatIf $f.DataRoot @('-KeepLocalStack', '-RemoveData')
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'Nothing was changed'
    }
    It 'offers what an earlier uninstall kept' {
        $f = New-FakeInstall
        $c = @(Get-UninstallComponent -Manifest $f.Manifest)
        $rec = New-KeptRecord -Components $c -Choice (Resolve-UninstallChoice -Components $c -Choices @{ localStack = 'keep' }) -InstallRoot $f.InstallRoot -DataRoot $f.DataRoot -Version '1.12.0'
        Remove-Item (Join-Path $f.DataRoot 'install-manifest.json')
        Write-RestrictedFile -Path (Get-KeptRecordPath -DataRoot $f.DataRoot) -Content ($rec | ConvertTo-Json -Depth 5) -SkipAcl
        $r = Invoke-UninstallWhatIf $f.DataRoot @('-RemoveData')
        $r.Code | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'Removing what the uninstall of wintelefluxana 1\.12\.0 kept'
        $r.Text | Should -Match ([regex]::Escape("local grafana program files)`" on target `"$($f.Dirs.grafanaHome)"))
        $r.Text | Should -Match ([regex]::Escape("Delete folder (local data)`" on target `"$($f.Dirs.grafanaData)"))
        $r.Text | Should -Match ([regex]::Escape("Delete the record of kept parts"))
    }
}
