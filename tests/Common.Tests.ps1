# Unit tests for scripts/Wtf.Common.psm1 and scripts/HardwareProfile.psm1 (no admin, no network).
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\HardwareProfile.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $script:Telegraf = Get-TestTelegraf
}

Describe 'TOML string escaping' {
    $cases = @(
        @{ V = 'plain' }, @{ V = 'with "quotes"' }, @{ V = 'back\slash' }, @{ V = 'dollar $HOME and ${VAR} and $$' },
        @{ V = "tab`tnewline`nreturn`r" }, @{ V = 'unicode ' + [char]0xE9 + ' ' + [char]0xFC + ' ' + [char]0x6F22 + [char]0x5B57 }, @{ V = '' }, @{ V = 'ctrl' + [char]1 + 'x' }
    )
    # Test names show control characters as \xNN: a raw one makes the NUnit result file invalid XML.
    foreach ($c in $cases) { $c.N = [regex]::Replace($c.V, '[\x00-\x1F]', { param($m) '\x{0:X2}' -f [int][char]$m.Value }) }
    It 'round-trips <N>' -TestCases $cases {
        param($V)
        ConvertFrom-TomlString (ConvertTo-TomlString $V) | Should -BeExactly $V
    }
    It 'doubles $ so Telegraf does not expand environment variables' {
        ConvertTo-TomlString 'a$b' | Should -BeExactly '"a$$b"'
    }
    It 'survives Telegraf''s own parser for <N>' -TestCases $cases {
        param($V)
        if (-not $script:Telegraf) { Set-ItResult -Skipped -Because 'no telegraf.exe (set WTF_TELEGRAF)'; return }
        if ($V -eq '') { Set-ItResult -Skipped -Because 'Telegraf drops empty tags'; return }
        $body = "[agent]`n  omit_hostname = true`n[[inputs.mock]]`n  metric_name = ""m""`n  [inputs.mock.tags]`n    v = $(ConvertTo-TomlString $V)`n  [[inputs.mock.constant]]`n    name = ""x""`n    value = 1`n"
        $m = @(Invoke-TelegrafOnce -Telegraf $script:Telegraf -ConfigBody $body)
        $m[0].tags.v | Should -BeExactly $V
    }
}

Describe 'Get-TelegrafSecret' {
    It 'reads an escaped password and ignores the ${INFLUX_PASSWORD} placeholder' {
        $d = New-TestDirectory 'sec'
        $f = Join-Path $d 'a.conf'
        Set-Content -LiteralPath $f -Value "  password = `"`${INFLUX_PASSWORD}`"`n" -Encoding utf8
        Get-TelegrafSecret $f | Should -BeNullOrEmpty
        Set-Content -LiteralPath $f -Value "[[outputs.influxdb]]`n  password = $(ConvertTo-TomlString 'p"w$1\')`n" -Encoding utf8
        $s = Get-TelegrafSecret $f
        $s.Kind | Should -Be 'password'; $s.Value | Should -BeExactly 'p"w$1\'
    }
}

Describe 'URL checks' {
    It 'rejects credentials in the URL' { { Protect-Url 'http://user:pw@host:8086' } | Should -Throw }
    It 'rejects non-http schemes' { { Protect-Url 'ftp://host' } | Should -Throw }
    It 'accepts http and https' { Protect-Url 'https://influx.example:8086/' | Should -Not -BeNullOrEmpty }
    It 'flags plain http to a remote host as insecure' { Test-InsecureTransport 'http://influx.example:8086' | Should -BeTrue }
    It 'does not flag https' { Test-InsecureTransport 'https://influx.example:8086' | Should -BeFalse }
}

Describe 'Get-TelegrafLogError (install verification reads only the current start)' {
    It 'ignores errors from before the service start, other levels, other plugins and malformed lines' {
        $log = Join-Path $TestDrive 'telegraf.log'
        [IO.File]::WriteAllLines($log, [string[]]@(
            '2026-12-01T10:00:00Z E! [outputs.influxdb] When writing to [http://192.0.2.10:8086]: 401 Unauthorized'   # old run
            '2026-12-01T10:00:10Z E! [outputs.influxdb] When writing to [http://192.0.2.10:8086]: 401 Unauthorized'   # old run
            '2026-12-08T05:00:01Z I! Starting Telegraf 1.40.4'
            '2026-12-08T05:00:05Z E! [inputs.nvidia_smi] executable not found'                                         # optional input
            '2026-12-08T05:00:20Z W! [outputs.influxdb] Metric buffer overflow'
            '2026-12-08T05:00:21Z E! [outputs.influxdb] When writing to [http://192.0.2.10:8086]: timeout'           # this run
            'garbage E! [outputs.influxdb] no timestamp'
            '2026-12-08T13:00:31+08:00 E! [outputs.influxdb] timezone offset'                                          # = 05:00:31Z
        ))
        $since = [DateTime]::new(2026, 12, 8, 5, 0, 0, [DateTimeKind]::Utc)
        $e = @(Get-TelegrafLogError -Path $log -Since $since -Plugin 'outputs.')
        $e | Should -HaveCount 2
        $e[0] | Should -Match 'timeout'
        @(Get-TelegrafLogError -Path $log -Since $since) | Should -HaveCount 3
    }
    It 'returns nothing for a missing log' { @(Get-TelegrafLogError -Path (Join-Path $TestDrive 'none.log') -Since (Get-Date)) | Should -HaveCount 0 }
}

Describe 'Find-ServiceTrustProblem (files the SYSTEM service uses, and the folders above them)' {
    BeforeAll {
        # Not elevated here: treat the current user as an administrator, as the elevated installer would.
        $script:admins = New-Object System.Collections.Generic.HashSet[string]
        foreach ($s in 'S-1-5-18', 'S-1-5-32-544', [Security.Principal.WindowsIdentity]::GetCurrent().User.Value) { [void]$admins.Add($s) }
        $script:users = New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545'
        function Add-Ace([string]$Path, [string]$Rights, [string]$Propagation = 'None', [string]$Inherit = 'None') {
            $acl = Get-Acl -LiteralPath $Path
            $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($users, $Rights, $Inherit, $Propagation, 'Allow')))
            Set-Acl -LiteralPath $Path -AclObject $acl
        }
        function New-Tree { $r = New-TestDirectory; $d = Join-Path $r 'app'; [void][IO.Directory]::CreateDirectory((Join-Path $d 'sub')); Set-Content (Join-Path $d 'sub\run.ps1') 'x'; @{ Root = $r; App = $d } }
    }
    It 'accepts a tree only administrators can change' {
        $t = New-Tree
        @(Find-ServiceTrustProblem -Path $t.App -AdminSid $admins) | Should -BeNullOrEmpty
    }
    It 'reports a script deep in the tree that Users can modify' {
        $t = New-Tree; Add-Ace (Join-Path $t.App 'sub\run.ps1') 'Modify'
        $p = @(Find-ServiceTrustProblem -Path $t.App -AdminSid $admins)
        $p.Count | Should -Be 1
        $p[0].Path | Should -Be (Join-Path $t.App 'sub\run.ps1'); $p[0].Scope | Should -Be 'tree'; $p[0].Problem | Should -Match 'Modify'
    }
    It 'accepts an entry that only lets Users read (the store an account may read), but not one that lets them write' {
        $t = New-Tree; Add-Ace (Join-Path $t.App 'sub\run.ps1') 'ReadAndExecute'; Add-Ace $t.App 'Read'
        @(Find-ServiceTrustProblem -Path $t.App -AdminSid $admins) | Should -BeNullOrEmpty
        foreach ($r in 'WriteData', 'AppendData', 'WriteAttributes', 'Delete', 'ChangePermissions', 'TakeOwnership') {
            $t = New-Tree; Add-Ace (Join-Path $t.App 'sub\run.ps1') "ReadAndExecute, $r"
            @(Find-ServiceTrustProblem -Path $t.App -AdminSid $admins).Count | Should -Be 1 -Because $r
        }
    }
    It 'reports a junction instead of following it' {
        $t = New-Tree; $outside = New-TestDirectory; Add-Ace $outside 'FullControl'
        $null = cmd /c mklink /J (Join-Path $t.App 'link') $outside
        $p = @(Find-ServiceTrustProblem -Path $t.App -AdminSid $admins)
        $p.Problem | Should -Contain 'is a link or junction'
        $p.Path | Should -Not -Contain $outside
    }
    It 'flags a folder above that lets Users delete or replace what is below, but not one where they can only create files' {
        $t = New-Tree
        Add-Ace $t.Root 'CreateFiles, AppendData'                                   # like C:\ProgramData: harmless
        Add-Ace $t.Root 'Modify' -Propagation 'InheritOnly' -Inherit 'ContainerInherit, ObjectInherit'   # applies to new children only
        @(Find-ServiceTrustProblem -Path $t.App -Ancestors -AdminSid $admins | Where-Object Path -eq $t.Root) | Should -BeNullOrEmpty
        Add-Ace $t.Root 'DeleteSubdirectoriesAndFiles'
        $p = @(Find-ServiceTrustProblem -Path $t.App -Ancestors -AdminSid $admins | Where-Object Path -eq $t.Root)
        $p.Count | Should -Be 1; $p[0].Scope | Should -Be 'ancestor'
    }
}

Describe 'Who may change what runs with administrator rights (one rule for every check)' {
    BeforeAll {
        Import-Module (Join-Path $script:Repo 'src\scripts\Tray.psm1') -Force
        $script:dir = New-TestDirectory 'trust'
        $script:me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        # A folder's or file's permissions from SDDL, returned by Get-Acl: any owner, without needing the rights to set it.
        function New-Security([string]$Sddl) { $s = New-Object Security.AccessControl.DirectorySecurity; $s.SetSecurityDescriptorSddlForm($Sddl); $s }
        $script:getAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Repo 'src\get.ps1'), [ref]$null, [ref]$null)
    }
    AfterAll { Remove-Item -LiteralPath $script:dir -Recurse -Force -ErrorAction SilentlyContinue }
    It 'counts only SYSTEM, Administrators and TrustedInstaller, never an account' {
        $sids = Get-AdminEquivalentSid
        @($sids | Sort-Object) | Should -Be @('S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
        $sids | Should -Not -Contain $me
    }
    It '<Name>: <Expect>' -ForEach @(
        @{ Name = 'administrators only'; Aces = ''; Owner = 'BA'; Tree = $true; Above = $true; Expect = 'accepted' }
        @{ Name = 'Users may read'; Aces = '(A;OICI;FRFX;;;BU)'; Owner = 'BA'; Tree = $true; Above = $true; Expect = 'accepted' }
        @{ Name = 'generic read for Users'; Aces = '(A;OICIIO;GRGX;;;BU)'; Owner = 'BA'; Tree = $true; Above = $true; Expect = 'accepted' }
        @{ Name = 'CREATOR OWNER for new children'; Aces = '(A;OICIIO;GA;;;CO)'; Owner = 'SY'; Tree = $true; Above = $true; Expect = 'accepted' }
        @{ Name = 'owned by an account'; Aces = ''; Owner = 'ME'; Tree = $false; Above = $false; Expect = 'refused' }
        @{ Name = 'an account has full control'; Aces = '(A;OICI;FA;;;ME)'; Owner = 'BA'; Tree = $false; Above = $false; Expect = 'refused' }
        @{ Name = 'generic all for Users'; Aces = '(A;;GA;;;BU)'; Owner = 'BA'; Tree = $false; Above = $false; Expect = 'refused' }
        @{ Name = 'generic write for Users'; Aces = '(A;;GW;;;BU)'; Owner = 'BA'; Tree = $false; Above = $true; Expect = 'refused, but harmless above' }
        @{ Name = 'Users may add files'; Aces = '(A;;0x6;;;BU)'; Owner = 'BA'; Tree = $false; Above = $true; Expect = 'refused, but harmless above' }
        @{ Name = 'new children are open to Users'; Aces = '(A;OICIIO;FA;;;BU)'; Owner = 'BA'; Tree = $false; Above = $true; Expect = 'refused, but harmless above' }
        @{ Name = 'Users may delete it'; Aces = '(A;;SD;;;BU)'; Owner = 'BA'; Tree = $false; Above = $false; Expect = 'refused' }
        @{ Name = 'Users may change its permissions'; Aces = '(A;;WD;;;BU)'; Owner = 'BA'; Tree = $false; Above = $false; Expect = 'refused' }
        @{ Name = 'a deny entry does not make up for it'; Aces = '(D;;FA;;;BU)(A;;FA;;;AU)'; Owner = 'BA'; Tree = $false; Above = $false; Expect = 'refused' }
    ) {
        $sddl = ("O:$($Owner)D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)$Aces").Replace('ME', $me)
        $acl = New-Security $sddl
        Mock -ModuleName Wtf.Common Get-Acl { $acl }
        Mock -ModuleName Tray Get-Acl { $acl }
        (@(Get-AclTrustProblem -Path 'C:\x\y').Count -eq 0) | Should -Be $Tree
        (@(Get-AclTrustProblem -Path 'C:\x\y' -Scope ancestor).Count -eq 0) | Should -Be $Above
        Test-AdminOnlyAcl -Path 'C:\x\y' | Should -Be $Tree
        # get.ps1's own copy of the rule (it runs before anything is installed to import): the same verdicts.
        foreach ($n in 'adminSids', 'writeRights', 'replaceRights', 'aclProblem') {
            $def = @($getAst.FindAll({ param($x) $x -is [Management.Automation.Language.AssignmentStatementAst] -and "$($x.Left)" -eq "`$$n" }, $true))
            $def.Count | Should -Be 1 -Because "get.ps1 sets `$$n once"
            . ([scriptblock]::Create($def[0].Extent.Text))
        }
        Mock Get-Acl { $acl }
        (-not (& $aclProblem 'C:\x\y' $writeRights)) | Should -Be $Tree
        (-not (& $aclProblem 'C:\x\y' $replaceRights)) | Should -Be $Above
        # Every folder has these permissions: the tray's own check, and the ones the installer uses, say the same.
        $all = $Tree -and $Above
        (-not (Find-TrayPathProblem -Path $dir)) | Should -Be $all
        (@(Find-ServiceTrustProblem -Path $dir -Ancestors).Count -eq 0) | Should -Be $all
        (-not (Get-AncestorTrustProblem -Path $dir)) | Should -Be $Above
    }
    It 'does not mind that a drive''s root "can be deleted", as on a data drive, but does for a folder on it' {
        $acl = New-Security 'O:BAD:P(A;OICI;FA;;;BA)(A;OICI;0x1301bf;;;AU)'       # Authenticated Users: Modify
        Mock -ModuleName Wtf.Common Get-Acl { $acl }
        @(Get-AclTrustProblem -Path 'D:\' -Scope ancestor) | Should -BeNullOrEmpty
        @(Get-AclTrustProblem -Path 'D:\Apps' -Scope ancestor) | Should -HaveCount 1
    }
    It 'accepts the folders an install uses by default' {
        foreach ($p in (Join-Path $env:ProgramFiles 'wtf-none\telegraf'), (Join-Path $env:ProgramData 'wtf-none\telegraf')) { Get-AncestorTrustProblem -Path $p | Should -BeNullOrEmpty -Because $p }
    }
    It 'refuses a path through a junction' {
        $real = Join-Path $dir 'real'; [void][IO.Directory]::CreateDirectory((Join-Path $real 'in'))
        $null = cmd /c mklink /J (Join-Path $dir 'way') $real
        Get-AncestorTrustProblem -Path (Join-Path $dir 'way\in') | Should -Match 'is a link or junction$'
        New-ProtectedInstallDirectory -Path (Join-Path $dir 'way\new') | Should -Match 'is a link or junction$'
        Test-Path (Join-Path $real 'new') | Should -BeFalse
        { New-RestrictedDirectory -Path (Join-Path $dir 'way') } | Should -Throw '*is a link or junction*'
    }
}

Describe 'The data folder before an install uses it' -Skip:(-not (@([Security.Principal.WindowsIdentity]::GetCurrent().Groups | ForEach-Object { $_.Value }) -contains 'S-1-5-32-544')) {
    BeforeEach {
        $script:d = Join-Path (New-TestDirectory 'data') 'wintelefluxana'
        $script:users = New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545'
        function Open-ToUsers([string]$Path) {
            $acl = Get-Acl -LiteralPath $Path
            $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($users, 'Modify', 'Allow'))); Set-Acl -LiteralPath $Path -AclObject $acl
        }
    }
    AfterEach { Remove-Item -LiteralPath (Split-Path -Parent $script:d) -Recurse -Force -ErrorAction SilentlyContinue }
    It 'is created admin-only, and used again as it is' {
        foreach ($i in 1, 2) { Initialize-ProtectedDataDirectory -Path $d -Recurse | Should -BeNullOrEmpty }
        Test-AdminOnlyAcl -Path $d | Should -BeTrue
    }
    It 'is refused, untouched, when someone else could have put files in it' {
        [void][IO.Directory]::CreateDirectory($d); Open-ToUsers $d; [IO.File]::WriteAllText("$d\telegraf.conf", 'planted')
        $before = (Get-Acl -LiteralPath $d).Sddl
        Initialize-ProtectedDataDirectory -Path $d -Recurse | Should -Match 'cannot be trusted'
        (Get-Acl -LiteralPath $d).Sddl | Should -Be $before
    }
    It 'is made anew when it is empty, not taken over: whoever made it could still have it open' {
        [void][IO.Directory]::CreateDirectory($d); Open-ToUsers $d
        Initialize-ProtectedDataDirectory -Path $d | Should -BeNullOrEmpty
        Test-AdminOnlyAcl -Path $d | Should -BeTrue
        (Get-Acl -LiteralPath $d).Sddl | Should -Not -Match ';;;BU\)'
    }
    It 'is closed to Users again when they could read it, with everything in it' {
        New-ProtectedInstallDirectory -Path $d | Should -BeNullOrEmpty
        $f = Join-Path $d 'influx.txt'; Write-RestrictedFile -Path $f -Content 'x'
        foreach ($p in $d, $f) { $acl = Get-Acl -LiteralPath $p; $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($users, 'ReadAndExecute', 'Allow'))); Set-Acl -LiteralPath $p -AclObject $acl; Test-AdminOnlyAcl -Path $p | Should -BeTrue }
        Initialize-ProtectedDataDirectory -Path $d -Recorded -Recurse | Should -BeNullOrEmpty
        foreach ($p in $d, $f) { (Get-Acl -LiteralPath $p).Sddl | Should -Not -Match ';;;BU\)' -Because $p }
    }
    It 'is refused when it is empty but someone holds it open' {
        [void][IO.Directory]::CreateDirectory($d); Open-ToUsers $d
        Push-Location $d; [Environment]::CurrentDirectory = $d       # an open handle on the folder
        try { Initialize-ProtectedDataDirectory -Path $d | Should -Match 'in use' } finally { Pop-Location; [Environment]::CurrentDirectory = $env:SystemRoot }
    }
    It 'of a recorded install gets back every file that belongs to an account, although the folder itself is right' {
        New-ProtectedInstallDirectory -Path $d | Should -BeNullOrEmpty
        $f = Join-Path $d 'install.json'; [IO.File]::WriteAllText($f, '{}')
        $acl = Get-Acl -LiteralPath $f; $acl.SetOwner([Security.Principal.WindowsIdentity]::GetCurrent().User); Set-Acl -LiteralPath $f -AclObject $acl
        Test-AdminOnlyAcl -Path $f | Should -BeFalse
        Initialize-ProtectedDataDirectory -Path $d -Recorded -Recurse | Should -BeNullOrEmpty
        @(Find-ServiceTrustProblem -Path $d) | Should -BeNullOrEmpty
    }
    It 'does not hand its permissions to a file elsewhere (a hard link)' {
        New-ProtectedInstallDirectory -Path $d | Should -BeNullOrEmpty
        $out = Join-Path (Split-Path -Parent $d) 'elsewhere.txt'; [IO.File]::WriteAllText($out, 'x'); Open-ToUsers $out
        $null = New-Item -ItemType HardLink -Path (Join-Path $d 'in.txt') -Target $out
        $before = (Get-Acl -LiteralPath $out).Sddl
        Initialize-ProtectedDataDirectory -Path $d -Recorded -Recurse | Should -Match 'hard link'
        (Get-Acl -LiteralPath $out).Sddl | Should -Be $before
    }
    It 'does not close a file elsewhere either, when only administrators can change it but Users may read it' {
        New-ProtectedInstallDirectory -Path $d | Should -BeNullOrEmpty
        $out = Join-Path (Split-Path -Parent $d) 'readable.txt'; Write-RestrictedFile -Path $out -Content 'x'
        $acl = Get-Acl -LiteralPath $out; $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($users, 'ReadAndExecute', 'Allow'))); Set-Acl -LiteralPath $out -AclObject $acl
        $null = New-Item -ItemType HardLink -Path (Join-Path $d 'in.txt') -Target $out
        $before = (Get-Acl -LiteralPath $out).Sddl
        Initialize-ProtectedDataDirectory -Path $d -Recorded -Recurse | Should -Match 'hard link'
        (Get-Acl -LiteralPath $out).Sddl | Should -Be $before
    }
    It 'keeps a copy of the previous file that belongs to Administrators, not to the account that made it' {
        New-ProtectedInstallDirectory -Path $d | Should -BeNullOrEmpty
        $f = Join-Path $d 'm.json'
        Write-RestrictedFile -Path $f -Content '1'; Write-RestrictedFile -Path $f -Content '2' -BackupPath "$f.previous"
        [IO.File]::ReadAllText("$f.previous") | Should -Be '1'
        Test-AdminOnlyAcl -Path "$f.previous" -Explain | Should -Be ''
    }
}

Describe 'Local stack transaction (install.ps1 -Local rolls InfluxDB/Grafana back with the rest)' {
    BeforeAll {
        Import-Module (Join-Path $script:Repo 'src\scripts\LocalStack.psm1') -Force
        # An upgrade of an existing InfluxDB plus a first install of Grafana, done the way Install-LocalStack.ps1 does it.
        function New-Upgrade {
            $r = New-TestDirectory; $inst = Join-Path $r 'Program Files\wtf'; $data = Join-Path $r 'ProgramData\wtf'
            $p = @{ InfluxHome = "$inst\influxdb"; GrafanaHome = "$inst\grafana"; InfluxData = "$data\influxdb"; GrafanaData = "$data\grafana" }
            foreach ($d in $p.InfluxHome, $p.InfluxData) { [void][IO.Directory]::CreateDirectory($d) }
            Set-Content "$($p.InfluxHome)\old.exe" 'old'; Set-Content "$($p.InfluxData)\influxdb.conf" 'old config'; Set-Content "$($p.InfluxData)\shard.tsm" 'data'
            $tx = New-LocalStackTransaction -InstallRoot $inst -DataRoot $data -Paths $p -Tasks @{ Influx = "wtf-test-$([guid]::NewGuid())"; Grafana = "wtf-test-$([guid]::NewGuid())" }
            Move-Item $p.InfluxHome "$($p.InfluxHome).previous"; $tx.ProgramPrevious[$p.InfluxHome] = "$($p.InfluxHome).previous"
            [void][IO.Directory]::CreateDirectory($p.InfluxHome); Set-Content "$($p.InfluxHome)\new.exe" 'new'
            Save-StackConfigBackup $tx "$($p.InfluxData)\influxdb.conf"; Set-Content "$($p.InfluxData)\influxdb.conf" 'new config'
            Save-StackConfigBackup $tx "$($p.InfluxData)\influxdb.conf"; Set-Content "$($p.InfluxData)\influxdb.conf" 'newer config'   # backed up once only
            foreach ($d in $p.GrafanaHome, $p.GrafanaData) { [void][IO.Directory]::CreateDirectory($d); Set-Content "$d\f" 'x' }
            @{ Tx = $tx; P = $p }
        }
    }
    It 'undo restores the replaced program folder and config, keeps the data, and removes what was new' {
        $u = New-Upgrade; $p = $u.P
        @(Undo-LocalStack $u.Tx) | Should -BeNullOrEmpty
        Test-Path "$($p.InfluxHome)\old.exe" | Should -BeTrue
        Test-Path "$($p.InfluxHome)\new.exe" | Should -BeFalse
        Test-Path "$($p.InfluxHome).previous" | Should -BeFalse
        (Get-Content "$($p.InfluxData)\influxdb.conf") | Should -Be 'old config'
        Test-Path "$($p.InfluxData)\influxdb.conf.previous" | Should -BeFalse
        Test-Path "$($p.InfluxData)\shard.tsm" | Should -BeTrue
        Test-Path $p.GrafanaHome | Should -BeFalse
        Test-Path $p.GrafanaData | Should -BeFalse
        @(Undo-LocalStack $u.Tx) | Should -BeNullOrEmpty          # second call is a no-op
    }
    It 'complete keeps the new install and deletes what was kept aside' {
        $u = New-Upgrade; $p = $u.P
        Complete-LocalStack $u.Tx
        Test-Path "$($p.InfluxHome)\new.exe" | Should -BeTrue
        Test-Path "$($p.InfluxHome).previous" | Should -BeFalse
        (Get-Content "$($p.InfluxData)\influxdb.conf") | Should -Be 'newer config'
        Test-Path "$($p.InfluxData)\influxdb.conf.previous" | Should -BeFalse
        Test-Path $p.GrafanaHome | Should -BeTrue
        @(Undo-LocalStack $u.Tx) | Should -BeNullOrEmpty
        Test-Path "$($p.InfluxHome)\new.exe" | Should -BeTrue    # undo after complete changes nothing
    }
    It 'undo of a first install also removes the empty root folders it created, but not ones that were there or are in use' {
        $r = New-TestDirectory; $inst = Join-Path $r 'Program Files\wtf'; $data = Join-Path $r 'ProgramData\wtf'
        $p = @{ InfluxHome = "$inst\influxdb"; GrafanaHome = "$inst\grafana"; InfluxData = "$data\influxdb"; GrafanaData = "$data\grafana" }
        $tasks = @{ Influx = "wtf-test-$([guid]::NewGuid())"; Grafana = "wtf-test-$([guid]::NewGuid())" }
        $tx = New-LocalStackTransaction -InstallRoot $inst -DataRoot $data -Paths $p -Tasks $tasks
        foreach ($d in $p.Values) { [void][IO.Directory]::CreateDirectory($d); Set-Content "$d\f" 'x' }
        Set-Content "$data\telegraf-part.txt" 'not ours'                       # e.g. the Telegraf part's files
        @(Undo-LocalStack $tx) | Should -BeNullOrEmpty
        Test-Path $inst | Should -BeFalse
        Test-Path "$data\telegraf-part.txt" | Should -BeTrue
    }
}

Describe 'Pre-install input test (telegraf --test exits 0 even when inputs fail)' {
    It 'lists the inputs of a config once each' {
        Get-TelegrafInputName "[[inputs.cpu]]`n  percpu = true`n[[inputs.exec]]`n[[inputs.exec]]`n  [inputs.exec.tags]`n[[outputs.influxdb]]`n  [[inputs.win_perf_counters.object]]" | Should -Be @('cpu', 'exec')
    }
    It 'finds per-input errors in real Telegraf 1.40 output, gather and start failures alike' {
        $out = @(
            '2026-12-08T06:59:25Z I! Loaded inputs: win_perf_counters'
            '2026-12-08T06:59:25Z W! Outputs are not used in testing mode!'
            '2026-12-08T06:59:25Z E! [inputs.win_perf_counters] Invalid counterPath "\\NoSuchObject(*)\\x": The specified object was not found on the computer.'
            '2026-12-08T06:59:26Z E! [agent] Starting input inputs.win_eventlog: subscription of Windows Event Log failed: The specified query is invalid.'
            '2026-12-08T06:59:26Z E! [inputs.exec::config-watch] Error in plugin: exec: exit status 3'
            '> cpu,cpu=cpu-total usage_user=1 1796712360000000000'
        )
        $e = @(Get-TelegrafTestError $out)
        $e.Input | Should -Be @('win_perf_counters', 'win_eventlog', 'exec')
        $e[1].Message | Should -BeLike 'subscription of Windows Event Log failed*'
        @(Get-TelegrafTestError @('2026-12-08T06:59:25Z W! Outputs are not used in testing mode!', '> mem used=1i 1')) | Should -BeNullOrEmpty
    }
    It 'builds a delivery check that requires this collector''s marker' {
        $q = Get-DeliveryCheckQuery -HostName 'PC/1' -Seconds 95
        $q.Marker | Should -Match '"wtf_collector" = ''wintelefluxana'' AND "alias" = ''hwinfo'''
        $q.Marker | Should -Match '/\(\?i\)\^PC\\/1\$/ AND time > now\(\) - 95s'
        $q.Data | Should -Match '^SELECT count\(\*\) FROM "hwinfo"'
    }
    It 'checks the 2.0 collector under -Source wtf (alias "wtf", measurement wtf_sensor)' {
        $q = Get-DeliveryCheckQuery -HostName 'PC/1' -Seconds 30 -Source wtf
        $q.Marker | Should -Match '"alias" = ''wtf'''
        $q.Data | Should -Match '^SELECT count\(\*\) FROM "wtf_sensor"'
        $q.Health | Should -Match '^SELECT sum\("written"\) .* FROM "wtf_collector_health" WHERE "host" =~ '
        (Get-DeliveryCheckQuery -HostName 'PC/1' -Seconds 30).ContainsKey('Health') | Should -BeFalse
    }
}

Describe 'Native command lines (Invoke-Native quoting)' {
    BeforeAll {
        if (-not ('WtfTest.Argv' -as [type])) {
            Add-Type -Namespace WtfTest -Name Argv -MemberDefinition '[DllImport("shell32.dll", SetLastError = true, CharSet = CharSet.Unicode)] public static extern System.IntPtr CommandLineToArgvW(string cmd, out int n); [DllImport("kernel32.dll")] public static extern System.IntPtr LocalFree(System.IntPtr p);'
        }
        function Split-WindowsCommandLine([string]$Line) {
            $n = 0; $p = [WtfTest.Argv]::CommandLineToArgvW("x.exe $Line", [ref]$n)
            try { @(for ($i = 1; $i -lt $n; $i++) { [Runtime.InteropServices.Marshal]::PtrToStringUni([Runtime.InteropServices.Marshal]::ReadIntPtr($p, $i * [IntPtr]::Size)) }) }
            finally { [void][WtfTest.Argv]::LocalFree($p) }
        }
    }
    It 'round-trips <Name> through the Windows argv parser' -ForEach @(
        @{ Name = 'a service binPath with quotes'; V = '"C:\Program Files\wintelefluxana\telegraf\telegraf.exe" --config "C:\ProgramData\wintelefluxana\telegraf\telegraf.conf" --service-name wintelefluxana-telegraf' }
        @{ Name = 'a plain word'; V = 'create' }, @{ Name = 'an empty string'; V = '' }, @{ Name = 'spaces'; V = 'wintelefluxana Telegraf' }
        @{ Name = 'a trailing backslash'; V = 'C:\Program Files\x\' }, @{ Name = 'backslashes before a quote'; V = 'a\\"b' }, @{ Name = 'a lone quote'; V = '"' }
    ) {
        $args2 = @('binPath=', $V, 'start=', 'auto')
        $line = ($args2 | ForEach-Object { ConvertTo-WindowsArgument $_ }) -join ' '
        Split-WindowsCommandLine $line | Should -Be $args2
    }
    It 'runs a program and returns its output and exit code' {
        $out = Invoke-Native 'cmd.exe' @('/d', '/c', 'echo hello & echo oops 1>&2')
        ($out -join ' ') | Should -Match 'hello'
        ($out -join ' ') | Should -Match 'oops'
        { Invoke-Native 'cmd.exe' @('/d', '/c', 'exit 3') -What 'exit-three' -Quiet } | Should -Throw '*exit-three failed (exit code 3)*'
    }
}

Describe 'Service settings captured for rollback' {
    It 'decodes recovery actions as the SCM stores them (and drops trailing "none", like sc qfailure)' {
        # Bytes as found for a real service: reset 3600 s, 3 actions: restart 5000 ms, restart 5000 ms, none.
        $b = [byte[]](0x10, 0x0e, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 0x14, 0, 0, 0, 1, 0, 0, 0, 0x88, 0x13, 0, 0, 1, 0, 0, 0, 0x88, 0x13, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        $r = ConvertFrom-ServiceFailureAction $b
        $r.ResetSeconds | Should -Be 3600
        $r.Actions | Should -Be @('restart/5000', 'restart/5000')
        (ConvertFrom-ServiceFailureAction $null).Actions | Should -HaveCount 0
    }
    It 'decodes reboot and run-command actions and a "none" between real ones' {
        $b = [byte[]](@(0x80, 0x51, 1, 0) + @(0) * 8 + @(3, 0, 0, 0) + @(0x14, 0, 0, 0) + @(2, 0, 0, 0, 0xE8, 3, 0, 0) + @(0, 0, 0, 0, 0, 0, 0, 0) + @(3, 0, 0, 0, 0x10, 0x27, 0, 0))
        (ConvertFrom-ServiceFailureAction $b).Actions | Should -Be @('reboot/1000', '/0', 'run/10000')
    }
    It 'accepts only accounts it can set back without a password: <A>' -ForEach @(
        @{ A = 'LocalSystem'; R = $true }, @{ A = 'NT AUTHORITY\LocalService'; R = $true }, @{ A = 'NT AUTHORITY\NetworkService'; R = $true }
        @{ A = '.\gamer'; R = $false }, @{ A = 'DOMAIN\svc-telegraf'; R = $false }, @{ A = 'NT SERVICE\telegraf'; R = $false }
    ) { Test-RestorableServiceAccount $A | Should -Be $R }
    It 'reports every restorable difference and ignores run state' {
        $a = [pscustomobject]@{ PathName = 'x'; StartMode = 'Auto'; DelayedAutoStart = $true; Account = 'LocalSystem'; Description = 'd'; FailureReset = 86400; FailureActions = @('restart/10000'); State = 'Running' }
        $b = $a.PSObject.Copy(); $b.State = 'Stopped'
        @(Compare-ServiceInfo -Expected $a -Actual $b) | Should -HaveCount 0
        $b.Description = 'other'; $b.FailureActions = @(); $b.DelayedAutoStart = $false
        @(Compare-ServiceInfo -Expected $a -Actual $b) | Should -HaveCount 3
    }
}

Describe 'Atomic file replacement' {
    BeforeEach { $script:d = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $script:d | Out-Null }
    It 'creates, then replaces content, leaving no temporary files' {
        $p = Join-Path $script:d 'state.json'
        Write-Utf8File -Path $p -Content 'one'
        Write-Utf8File -Path $p -Content 'two'
        [IO.File]::ReadAllText($p) | Should -Be 'two'
        @(Get-ChildItem -LiteralPath $script:d -Force).Name | Should -Be @('state.json')
    }
    It 'keeps the old content intact when the replace fails' {
        $p = Join-Path $script:d 'telegraf.conf'
        Write-RestrictedFile -Path $p -Content 'old' -SkipAcl
        $lock = [IO.File]::Open($p, 'Open', 'Read', 'None')      # another process holds it: the rename must fail
        try { { Write-RestrictedFile -Path $p -Content 'new' -SkipAcl } | Should -Throw } finally { $lock.Dispose() }
        [IO.File]::ReadAllText($p) | Should -Be 'old'
        @(Get-ChildItem -LiteralPath $script:d -Force -Filter '*.tmp').Count | Should -Be 0
    }
    It 'creates the file admin-only from the first byte, in Windows PowerShell and PowerShell 7 (needs admin)' -Skip:(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        $p = Join-Path $script:d 'secret.json'
        Write-RestrictedFile -Path $p -Content 'token'
        [IO.File]::ReadAllText($p) | Should -Be 'token'
        $who = @((Get-Acl -LiteralPath $p).Access | ForEach-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } | Sort-Object -Unique)
        $who | Should -Be @('S-1-5-18', 'S-1-5-32-544') -Because 'SYSTEM and Administrators only'
    }
    It 'keeps a backup of the previous version when asked' {
        $p = Join-Path $script:d 'install-manifest.json'; $b = Join-Path $script:d 'install-manifest.json.bak'
        Write-RestrictedFile -Path $p -Content 'v1' -SkipAcl
        Write-RestrictedFile -Path $p -Content 'v2' -SkipAcl -BackupPath $b
        [IO.File]::ReadAllText($p) | Should -Be 'v2'
        [IO.File]::ReadAllText($b) | Should -Be 'v1'
    }
    It 'writes UTF-8 without a BOM' {
        $p = Join-Path $script:d 'x.txt'; Write-Utf8File -Path $p -Content ([string][char]0xE9)
        [IO.File]::ReadAllBytes($p) | Should -Be @(0xC3, 0xA9)
    }
}

Describe 'Protected install directory' {
    BeforeAll {
        $script:root = Join-Path ([IO.Path]::GetTempPath()) ('wtf-acl-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:root | Out-Null
    }
    AfterAll {
        # Admin-only folders made without elevation: as owner, take access back before deleting.
        & icacls.exe $script:root /grant "*$([Security.Principal.WindowsIdentity]::GetCurrent().User.Value):(OI)(CI)F" /T /C /Q | Out-Null
        Remove-Item -LiteralPath $script:root -Recurse -Force -ErrorAction SilentlyContinue
    }
    It 'creates the folder (and, elevated, every missing parent) admin-only, without inherited entries' {
        # Without elevation nothing can be created inside an admin-only folder: test nesting where elevated (CI).
        $levels = @(if (Test-WtfElevated) { 'Vendor', 'Vendor\wintelefluxana', 'Vendor\wintelefluxana\telegraf' } else { 'single' })
        $dir = Join-Path $script:root $levels[-1]
        New-ProtectedInstallDirectory -Path $dir | Should -BeNullOrEmpty
        foreach ($d in $levels | ForEach-Object { Join-Path $script:root $_ }) {
            $acl = if ($PSVersionTable.PSEdition -eq 'Core') { [IO.FileSystemAclExtensions]::GetAccessControl([IO.DirectoryInfo]$d) } else { [IO.Directory]::GetAccessControl($d) }     # (Get-Acl needs read access a non-elevated owner lacks)
            $acl.AreAccessRulesProtected | Should -BeTrue -Because $d
            $sids = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | ForEach-Object { $_.IdentityReference.Value } | Sort-Object -Unique)
            $sids | Should -Be @('S-1-5-18', 'S-1-5-32-544') -Because $d
        }
    }
    It 'refuses an existing folder that inherits user-writable permissions' {
        $dir = Join-Path $script:root 'plain'
        New-Item -ItemType Directory -Path $dir | Out-Null
        & icacls.exe $dir /grant '*S-1-5-32-545:(OI)(CI)M' /Q | Out-Null      # BUILTIN\Users: Modify
        New-ProtectedInstallDirectory -Path $dir | Should -Not -BeNullOrEmpty
        Test-AdminOnlyAcl -Path $dir | Should -BeFalse
    }
    It 'treats a folder owned by a non-admin principal as not protected (the owner can rewrite the ACL)' {
        if (Test-WtfElevated) { Set-ItResult -Skipped -Because 'elevated: new folders are owned by Administrators'; return }
        $dir = Join-Path $script:root 'owned'
        New-ProtectedInstallDirectory -Path $dir | Out-Null       # admin-only ACL, but owned by this (non-admin) user
        Test-AdminOnlyAcl -Path $dir -Explain | Should -Match '^owned by '
    }
}
Describe 'Generated files in the setup folder' {
    # In C:\Program Files, CREATOR OWNER gives whoever creates a folder full control of it: an install or rescan
    # writing setup\output made it writable by the signed-in user, and the tray refused the setup folder.
    BeforeAll {
        $script:root = Join-Path ([IO.Path]::GetTempPath()) ('wtf-out-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:root | Out-Null
        $script:me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    }
    AfterAll {
        & icacls.exe $script:root /grant "*$($script:me):(OI)(CI)F" /T /C /Q | Out-Null
        Remove-Item -LiteralPath $script:root -Recurse -Force -ErrorAction SilentlyContinue
    }
    It 'makes the output folder and every file in it readable by Users, changeable only by administrators, so the tray accepts the setup folder (needs admin)' -Skip:(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Import-Module (Join-Path $script:Repo 'src\scripts\Tray.psm1') -Force      # Find-TrayPathProblem: the tray's own check
        # An install root as the installer makes it, under ProgramData (whose parents the tray accepts).
        $root = Join-Path $env:ProgramData ('wtf-out-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        try {
            New-PublicReadDirectory -Path (Join-Path $root 'setup') | Should -BeNullOrEmpty
            $setup = Join-Path $root 'setup'; $out = Join-Path $setup 'output'
            Set-Content -LiteralPath (Join-Path $setup 'install.ps1') -Value '#'
            $null = New-PublicReadDirectory -Path $setup
            Find-TrayPathProblem -Path $setup | Should -BeNullOrEmpty -Because 'the starting setup folder is one the tray accepts'
            # The state found on a real PC: output owned by the user who ran the installer, with full control (CREATOR OWNER).
            New-Item -ItemType Directory -Path $out | Out-Null
            Set-Content -LiteralPath (Join-Path $out 'dashboard.json') -Value '{}'
            & icacls.exe $out /grant "*$($script:me):(OI)(CI)F" /Q | Out-Null
            & icacls.exe $out /setowner "*$($script:me)" /T /C /Q | Out-Null
            Find-TrayPathProblem -Path $setup | Should -Match 'output' -Because 'that is the state the tray refused'

            Initialize-OutputDirectory -Path $out -InstallRoot $root | Should -BeNullOrEmpty
            Find-TrayPathProblem -Path $setup | Should -BeNullOrEmpty
            foreach ($p in $out, (Join-Path $out 'dashboard.json')) {
                # The tray runs as the signed-in user and reads the whole setup folder to check it (1.10.2 left output unreadable).
                $users = @((Get-Acl -LiteralPath $p).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) |
                    Where-Object { $_.IdentityReference.Value -eq 'S-1-5-32-545' -and $_.AccessControlType -eq 'Allow' -and ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::Read) -eq [Security.AccessControl.FileSystemRights]::Read })
                $users.Count | Should -BeGreaterThan 0 -Because "Users must be able to read $p"
            }

            # A file written afterwards is owned by its writer until the call after the last write.
            Set-Content -LiteralPath (Join-Path $out 'overview.json') -Value '{}'
            & icacls.exe (Join-Path $out 'overview.json') /setowner "*$($script:me)" /C /Q | Out-Null
            Find-TrayPathProblem -Path $setup | Should -Match 'overview'
            Initialize-OutputDirectory -Path $out -InstallRoot $root | Should -BeNullOrEmpty
            Find-TrayPathProblem -Path $setup | Should -BeNullOrEmpty
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'only creates a folder outside the install (an -OutputDir of your own), leaving its permissions alone' {
        $mine = Join-Path ([IO.Path]::GetTempPath()) ('wtf-mine-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        try {
            Initialize-OutputDirectory -Path $mine -InstallRoot $script:root | Should -BeNullOrEmpty
            Test-Path -LiteralPath $mine | Should -BeTrue
            (Get-Acl -LiteralPath $mine).AreAccessRulesProtected | Should -BeFalse
        } finally { Remove-Item -LiteralPath $mine -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
Describe 'Deletion never follows junctions or links' {
    # Everything happens inside a temporary folder: "outside" is a sibling folder that must survive.
    BeforeEach {
        $script:base = Join-Path ([IO.Path]::GetTempPath()) ('wtf-rp-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $script:outside = Join-Path $script:base 'outside'; $script:proj = Join-Path $script:base 'proj\data'
        New-Item -ItemType Directory -Force -Path $script:outside, $script:proj | Out-Null
        Set-Content -LiteralPath (Join-Path $script:outside 'keep.txt') -Value 'precious'
        function New-Junction([string]$Link, [string]$Target) { $null = Invoke-Native 'cmd.exe' @('/d', '/c', 'mklink', '/J', $Link, $Target) -Quiet }
    }
    AfterEach {
        # Remove links as links first, so cleanup itself cannot follow them.
        Get-ChildItem -LiteralPath $script:base -Recurse -Force -Attributes ReparsePoint -ErrorAction SilentlyContinue | ForEach-Object { [IO.Directory]::Delete($_.FullName, $false) }
        Remove-Item -LiteralPath $script:base -Recurse -Force -ErrorAction SilentlyContinue
    }
    It 'removes a junction inside the tree as a link, leaving its target intact' {
        New-Junction (Join-Path $script:proj 'evil') $script:outside
        Set-Content -LiteralPath (Join-Path $script:proj 'own.txt') -Value 'x'
        Remove-SafePath -Path $script:proj
        Test-Path -LiteralPath $script:proj | Should -BeFalse
        Get-Content -LiteralPath (Join-Path $script:outside 'keep.txt') | Should -Be 'precious'
    }
    It 'refuses a path whose ancestor is a junction' {
        $link = Join-Path $script:base 'proj\linked'
        New-Junction $link $script:outside
        Find-ReparsePointInPath (Join-Path $link 'sub') | Should -Be $link
        Test-SafeRemovalPath -Path (Join-Path $link 'sub') | Should -BeFalse
        { Remove-SafePath -Path $link } | Should -Throw '*Refusing*'
        Get-Content -LiteralPath (Join-Path $script:outside 'keep.txt') | Should -Be 'precious'
    }
    It 'removes a symbolic link to a folder as a link (where this account may create one)' {
        $sl = Join-Path $script:proj 'sym'
        try { New-Item -ItemType SymbolicLink -Path $sl -Target $script:outside -ErrorAction Stop | Out-Null }
        catch { Set-ItResult -Skipped -Because 'creating symbolic links needs Developer Mode or elevation'; return }
        Remove-SafePath -Path $script:proj
        Get-Content -LiteralPath (Join-Path $script:outside 'keep.txt') | Should -Be 'precious'
    }
    It 'refuses alternate data streams, device prefixes and ".." that climbs to a protected folder' {
        Test-SafeRemovalPath -Path ($script:proj + ':stream') | Should -BeFalse
        Test-SafeRemovalPath -Path ('\\?\' + $script:proj) | Should -BeFalse
        Test-SafeRemovalPath -Path (Join-Path $env:ProgramData 'wintelefluxana\..\..') | Should -BeFalse
        Test-SafeRemovalPath -Path $script:proj | Should -BeTrue
    }
}

Describe 'Get-UnownedEntry (only our files are deleted)' {
    It 'lists names wintelefluxana did not create, per folder kind' {
        $d = Join-Path $TestDrive 'data'; New-Item -ItemType Directory -Force -Path (Join-Path $d 'logs'), (Join-Path $d 'backups') | Out-Null
        foreach ($n in 'telegraf.conf', 'hardware-profile.json', 'hardware-profile-1.x.json', 'config-state.json', 'family-photos.zip') { Set-Content -LiteralPath (Join-Path $d $n) -Value x }
        Get-UnownedEntry -Path $d -Kind DataDir | Should -Be @('family-photos.zip')
        $i = Join-Path $TestDrive 'bin'; New-Item -ItemType Directory -Path $i | Out-Null
        foreach ($n in 'telegraf.exe', 'hwinfo-telegraf-plugin.exe', 'Watch-ConfigChanges.ps1', 'ConfigSnapshot.psm1', 'Sync-EventLog.ps1', 'EventLog.psm1') { Set-Content -LiteralPath (Join-Path $i $n) -Value x }
        @(Get-UnownedEntry -Path $i -Kind InstallDir) | Should -HaveCount 0
        Set-Content -LiteralPath (Join-Path $i 'telegraf.conf') -Value x      # belongs in the data folder, not here
        Get-UnownedEntry -Path $i -Kind InstallDir | Should -Be @('telegraf.conf')
        @(Get-UnownedEntry -Path (Join-Path $TestDrive 'missing') -Kind DataDir) | Should -HaveCount 0
    }
    It 'owns every script the installer copies into the program folder for the service' {
        $src = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\src\install.ps1'))
        $m = [regex]::Match($src, '(?m)^\$ServiceScripts = @\(([^)]*)\)')
        $m.Success | Should -BeTrue
        $names = @([regex]::Matches($m.Groups[1].Value, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value })
        $names | Should -Contain 'Get-CollectionEvent.ps1'
        $names | Should -Contain 'Get-DowntimeEvent.ps1'
        $i = Join-Path $TestDrive 'bin-svc'; New-Item -ItemType Directory -Path $i | Out-Null
        foreach ($n in $names) { Set-Content -LiteralPath (Join-Path $i $n) -Value x }
        @(Get-UnownedEntry -Path $i -Kind InstallDir) | Should -HaveCount 0
    }
    It 'owns every file the installer writes into the data folder' {
        # One that is missing from the names here stays after an uninstall, and the next install refuses the folder.
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '..\src\install.ps1'), [ref]$null, [ref]$null)
        $assigned = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] }, $true))
        $written = @($assigned | Where-Object { $_.Left.Extent.Text -ceq '$targetFiles' })
        $written.Count | Should -Be 2
        $DataDir = 'D'; $InstallDir = 'P'; $ServiceScripts = @('x.ps1')
        $null = $DataDir, $InstallDir, $ServiceScripts      # used by the lines of the installer below
        # The variables in the list (the installed telegraf.conf, the registration) as the installer sets them, then the list itself.
        foreach ($v in $written | ForEach-Object { $_.Right.FindAll({ param($n) $n -is [Management.Automation.Language.VariableExpressionAst] }, $true) } | ForEach-Object { $_.VariablePath.UserPath } | Select-Object -Unique) {
            if ($v -in 'DataDir', 'InstallDir', 'ServiceScripts', '_') { continue }
            $set = @($assigned | Where-Object { $_.Left.Extent.Text -ceq "`$$v" -and $_.Right.Extent.Text -match '^\(?Join-Path \$DataDir ''' }); $set.Count | Should -Be 1 -Because $v
            Set-Variable -Name $v -Value (& ([scriptblock]::Create($set[0].Right.Extent.Text)))
        }
        $names = @($written | ForEach-Object { & ([scriptblock]::Create($_.Right.Extent.Text)) } | Where-Object { $_ -like 'D\*' } | Split-Path -Leaf)
        foreach ($n in 'telegraf.conf', 'influxdb-ca.pem', 'hardware-profile.json', 'pc-registration.lp', 'sensor-choices.json', 'dashboard-catalog.json') { $names | Should -Contain $n }
        $d = Join-Path $TestDrive 'data-written'; New-Item -ItemType Directory -Path $d | Out-Null
        foreach ($n in $names) { Set-Content -LiteralPath (Join-Path $d $n) -Value x }
        @(Get-UnownedEntry -Path $d -Kind DataDir) | Should -BeNullOrEmpty
    }
    It 'owns the 2.0 collector folder and its profile, and nothing that merely looks like them' {
        $i = Join-Path $TestDrive 'bin-c20'
        New-Item -ItemType Directory -Path (Join-Path $i 'collector'), (Join-Path $i 'collectors') | Out-Null
        Set-Content -LiteralPath (Join-Path $i 'collector\Wtf.Collector.exe') -Value x
        @(Get-UnownedEntry -Path $i -Kind InstallDir) | Should -Be @('collectors')   # the anchored names match, look-alikes do not
        $d = Join-Path $TestDrive 'data-c20'
        New-Item -ItemType Directory -Path $d | Out-Null
        foreach ($n in 'collector-profile.json', 'telegraf.conf', 'hardware-profile.json', 'sensor-choices.json', 'dashboard-catalog.json') { Set-Content -LiteralPath (Join-Path $d $n) -Value x }
        @(Get-UnownedEntry -Path $d -Kind DataDir) | Should -HaveCount 0
        foreach ($n in 'sensor-choices.json.bak', 'my-dashboard-catalog.json') { Set-Content -LiteralPath (Join-Path $d $n) -Value x }
        @(Get-UnownedEntry -Path $d -Kind DataDir | Sort-Object) | Should -Be @('my-dashboard-catalog.json', 'sensor-choices.json.bak')
    }
}

Describe 'Collector package verification (Test-CollectorPackage)' {
    BeforeAll {
        # A package shaped like what tools/Build-Collector.ps1 writes: a manifest listing every file,
        # nothing in the folder the manifest does not list. Small stand-in files, no .NET build.
        function New-FakeCollectorPackage([string]$Dir) {
            [void][IO.Directory]::CreateDirectory($Dir)
            $exe = Join-Path $Dir 'Wtf.Collector.exe'; [IO.File]::WriteAllBytes($exe, [byte[]](1, 2, 3))
            $lib = Join-Path $Dir 'lib'; [void][IO.Directory]::CreateDirectory($lib)
            $dll = Join-Path $lib 'Newtonsoft.Json.dll'; [IO.File]::WriteAllBytes($dll, [byte[]](4, 5))
            $files = @(
                [pscustomobject]@{ path = 'Wtf.Collector.exe'; sha256 = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash; bytes = 3 },
                [pscustomobject]@{ path = 'lib/Newtonsoft.Json.dll'; sha256 = (Get-FileHash -LiteralPath $dll -Algorithm SHA256).Hash; bytes = 2 })
            $m = [ordered]@{ schemaVersion = 1; name = 'wtf-collector'; version = '1.13.0'; commit = 'abc1234'; executable = 'Wtf.Collector.exe'; files = $files }
            [IO.File]::WriteAllText((Join-Path $Dir 'collector-manifest.json'), ($m | ConvertTo-Json -Depth 5))
            $Dir
        }
        function Read-FakeManifest([string]$Dir) { Get-Content -LiteralPath (Join-Path $Dir 'collector-manifest.json') -Raw | ConvertFrom-Json }
        function Write-FakeManifest([string]$Dir, $Manifest) { [IO.File]::WriteAllText((Join-Path $Dir 'collector-manifest.json'), ($Manifest | ConvertTo-Json -Depth 5)) }
    }
    It 'accepts a good package (nothing back, install.ps1 takes that as "verified")' {
        $p = New-FakeCollectorPackage (New-TestDirectory 'pkg')
        Test-CollectorPackage -Path $p | Should -BeNullOrEmpty
    }
    It 'rejects a folder that is not a package' {
        $d = New-TestDirectory 'notpkg'; Set-Content -LiteralPath (Join-Path $d 'readme.txt') -Value x
        Test-CollectorPackage -Path $d | Should -BeLike '*collector-manifest.json is missing*'
        Test-CollectorPackage -Path (Join-Path $d 'nope') | Should -BeLike 'no such folder*'
    }
    It 'rejects a manifest it does not know' {
        $p = New-FakeCollectorPackage (New-TestDirectory 'pkg')
        $m = Read-FakeManifest $p; $m.schemaVersion = 2; Write-FakeManifest $p $m
        Test-CollectorPackage -Path $p | Should -BeLike '*unknown collector manifest schemaVersion*'
        $m = Read-FakeManifest $p; $m.schemaVersion = 1; $m.name = 'something-else'; Write-FakeManifest $p $m
        Test-CollectorPackage -Path $p | Should -BeLike "*collector manifest name 'something-else'*"
        $m = Read-FakeManifest $p; $m.name = 'wtf-collector'; $m.executable = ''; Write-FakeManifest $p $m
        Test-CollectorPackage -Path $p | Should -BeLike '*lists no executable*'
    }
    It 'rejects a package whose files do not match the manifest' {
        $p = New-FakeCollectorPackage (New-TestDirectory 'pkg')
        Remove-Item -LiteralPath (Join-Path $p 'Wtf.Collector.exe') -Force
        Test-CollectorPackage -Path $p | Should -BeLike "*the collector executable 'Wtf.Collector.exe' is missing*"
        $p = New-FakeCollectorPackage (New-TestDirectory 'pkg')
        Remove-Item -LiteralPath (Join-Path $p 'lib\Newtonsoft.Json.dll') -Force
        Test-CollectorPackage -Path $p | Should -BeLike "*the listed file 'lib/Newtonsoft.Json.dll' is missing*"
        $p = New-FakeCollectorPackage (New-TestDirectory 'pkg')      # same size, different bytes: the hash must catch it
        [IO.File]::WriteAllBytes((Join-Path $p 'Wtf.Collector.exe'), [byte[]](9, 9, 9))
        Test-CollectorPackage -Path $p | Should -BeLike '*does not match its SHA-256*'
        $p = New-FakeCollectorPackage (New-TestDirectory 'pkg')      # right bytes, wrong recorded size
        $m = Read-FakeManifest $p; $m.files[0].bytes = 99; Write-FakeManifest $p $m
        Test-CollectorPackage -Path $p | Should -BeLike '*does not have its recorded size*'
        $p = New-FakeCollectorPackage (New-TestDirectory 'pkg')
        $m = Read-FakeManifest $p; $m.files[0].sha256 = $null; Write-FakeManifest $p $m
        Test-CollectorPackage -Path $p | Should -BeLike '*no path, SHA-256 or size*'
    }
    It 'rejects a folder holding a file the manifest does not list' {
        $p = New-FakeCollectorPackage (New-TestDirectory 'pkg')
        Set-Content -LiteralPath (Join-Path $p 'extra.dll') -Value x
        Test-CollectorPackage -Path $p | Should -BeLike '*1 file(s) the manifest does not list*'
        $p = New-FakeCollectorPackage (New-TestDirectory 'pkg')
        Set-Content -LiteralPath (Join-Path $p 'lib\extra.dll') -Value x      # an extra file inside a listed folder too
        Test-CollectorPackage -Path $p | Should -BeLike '*extra.dll*'
    }
    It 'rejects a package reached through, or holding, a link or junction' {
        $p = New-FakeCollectorPackage (New-TestDirectory 'pkg')
        $outside = New-TestDirectory 'link-target'; Set-Content -LiteralPath (Join-Path $outside 'evil.dll') -Value x
        $link = Join-Path $p 'link'
        try { New-Item -ItemType Junction -Path $link -Target $outside -ErrorAction Stop | Out-Null }
        catch { Set-ItResult -Skipped -Because 'creating junctions is not permitted here'; return }
        Test-CollectorPackage -Path $p | Should -BeLike '*is a link or junction*'
    }
    It 'Read-CollectorManifest reads the manifest and nothing else' {
        $p = New-FakeCollectorPackage (New-TestDirectory 'pkg')
        $m = Read-CollectorManifest -Path $p
        $m.version | Should -Be '1.13.0'; $m.commit | Should -Be 'abc1234'; $m.executable | Should -Be 'Wtf.Collector.exe'
        Read-CollectorManifest -Path (New-TestDirectory 'empty') | Should -BeNullOrEmpty
    }
}

Describe 'Collector manifest: path safety and schema (Get-CollectorManifestProblem)' {
    BeforeAll {
        function New-Entry([string]$Path) { [pscustomobject]@{ path = $Path; sha256 = ('a' * 64); bytes = 1 } }
        function New-Manifest([object[]]$Entries, [string]$Executable = 'Wtf.Collector.exe') {
            [pscustomobject]@{ schemaVersion = 1; name = 'wtf-collector'; version = '1.13.0'; commit = 'abc'; executable = $Executable; files = @($Entries) }
        }
        $script:exeEntry = New-Entry 'Wtf.Collector.exe'
    }
    It 'accepts the manifest shape tools/Build-Collector.ps1 writes' {
        Get-CollectorManifestProblem -Manifest (New-Manifest @($script:exeEntry, (New-Entry 'lib/Helper.dll'), (New-Entry 'runtimes/win-x64/native/x.dll'))) | Should -BeNullOrEmpty
    }
    It 'refuses the entry path <Path> (<Why>)' -TestCases @(
        @{ Path = 'C:\Windows\x.dll'; Why = 'absolute with a drive' }, @{ Path = '\x.dll'; Why = 'rooted' }, @{ Path = '/x.dll'; Why = 'rooted, forward slash' }
        @{ Path = '\\server\share\x.dll'; Why = 'UNC' }, @{ Path = '../x.dll'; Why = 'traversal' }, @{ Path = 'lib/../../x.dll'; Why = 'traversal inside' }
        @{ Path = './x.dll'; Why = 'dot segment' }, @{ Path = 'Wtf.Collector.exe:evil'; Why = 'alternate data stream' }, @{ Path = 'C:x.dll'; Why = 'drive-relative' }
        @{ Path = 'NUL'; Why = 'device name' }, @{ Path = 'lib/con.txt'; Why = 'device name with extension' }, @{ Path = 'COM1.dll'; Why = 'COM device' }
        @{ Path = 'lib//x.dll'; Why = 'empty segment' }, @{ Path = 'lib/'; Why = 'trailing separator' }, @{ Path = 'x.dll.'; Why = 'trailing dot' }
        @{ Path = 'x.dll '; Why = 'trailing space' }, @{ Path = 'WTFCOL~1.EXE'; Why = '8.3 short name' }, @{ Path = 'x*.dll'; Why = 'wildcard' }
        @{ Path = ''; Why = 'empty' }
    ) {
        param($Path)
        Get-CollectorPathProblem -Path $Path | Should -Not -BeNullOrEmpty
        if ($Path) { Get-CollectorManifestProblem -Manifest (New-Manifest @($script:exeEntry, (New-Entry $Path))) | Should -Not -BeNullOrEmpty }
    }
    It 'refuses a path listed twice, also when only the case or separator differs' {
        Get-CollectorManifestProblem -Manifest (New-Manifest @($script:exeEntry, (New-Entry 'lib/A.dll'), (New-Entry 'LIB\a.DLL'))) | Should -BeLike '*more than once*'
    }
    It 'refuses a name listed both as a file and as a folder, and a manifest that lists itself' {
        Get-CollectorManifestProblem -Manifest (New-Manifest @($script:exeEntry, (New-Entry 'lib'), (New-Entry 'lib/x.dll'))) | Should -BeLike '*both as a file and as a folder*'
        Get-CollectorManifestProblem -Manifest (New-Manifest @($script:exeEntry, (New-Entry 'collector-manifest.json'))) | Should -BeLike '*lists itself*'
    }
    It 'runs only Wtf.Collector.exe, and only when it is one of the listed files' {
        Get-CollectorManifestProblem -Manifest (New-Manifest @((New-Entry 'evil.exe')) -Executable 'evil.exe') | Should -BeLike "*names 'evil.exe' as its executable*"
        Get-CollectorManifestProblem -Manifest (New-Manifest @((New-Entry 'lib/x.dll'))) | Should -BeLike '*is not one of the listed files*'
        Get-CollectorManifestProblem -Manifest (New-Manifest @((New-Entry 'lib/Wtf.Collector.exe')) -Executable 'lib/Wtf.Collector.exe') | Should -BeLike '*only Wtf.Collector.exe is accepted*'
    }
    It 'bounds the number of files and refuses entries without a valid SHA-256 or size' {
        $many = @($script:exeEntry) + @(1..4096 | ForEach-Object { New-Entry "f$_.dll" })
        Get-CollectorManifestProblem -Manifest (New-Manifest $many) | Should -BeLike '*at most 4096*'
        Get-CollectorManifestProblem -Manifest (New-Manifest @()) | Should -BeLike '*lists no files*'
        Get-CollectorManifestProblem -Manifest (New-Manifest @($script:exeEntry, [pscustomobject]@{ path = 'x.dll'; sha256 = 'abc'; bytes = 1 })) | Should -BeLike '*no valid SHA-256*'
        Get-CollectorManifestProblem -Manifest (New-Manifest @($script:exeEntry, [pscustomobject]@{ path = 'x.dll'; sha256 = ('a' * 64); bytes = -1 })) | Should -BeLike '*no valid size*'
        Get-CollectorManifestProblem -Manifest 'not an object' | Should -BeLike '*not a JSON object*'
    }
    It 'a package listing a path outside its folder is refused, and nothing outside is read or written' {
        $root = New-TestDirectory 'trav'
        $pkg = Join-Path $root 'pkg'
        New-TestCollectorPackage -Dir $pkg | Out-Null
        $outside = Join-Path $root 'outside.dll'; [IO.File]::WriteAllText($outside, 'outside')
        $m = Get-Content -LiteralPath (Join-Path $pkg 'collector-manifest.json') -Raw | ConvertFrom-Json
        $m.files = @($m.files) + [pscustomobject]@{ path = '../outside.dll'; sha256 = (Get-FileHash -LiteralPath $outside).Hash; bytes = 7 }
        [IO.File]::WriteAllText((Join-Path $pkg 'collector-manifest.json'), (ConvertTo-Json -InputObject $m -Depth 5))
        Test-CollectorPackage -Path $pkg | Should -BeLike "*entry '../outside.dll' has a `".`" or `"..`" segment*"
        $stageDir = Join-Path $root 'stage'; New-Item -ItemType Directory -Path $stageDir | Out-Null
        { Copy-CollectorPackage -Source $pkg -Destination $stageDir } | Should -Throw "*entry '../outside.dll'*"
        @(Get-ChildItem -LiteralPath $stageDir -Recurse -File | Where-Object Name -ne 'collector-manifest.json') | Should -HaveCount 0
        [IO.File]::ReadAllText($outside) | Should -Be 'outside'
    }
}

Describe 'Collector package trust (Confirm-CollectorPackage): integrity is not provenance' {
    BeforeAll {
        $script:noTrust = [pscustomobject]@{ Pinned = @(); Publisher = $null; OtherPublishers = @() }
        $script:pub = 'Example Collector Publisher'
        $script:eku = '1.3.6.1.4.1.311.97.11.22.33.44'
        $script:signed = [pscustomobject]@{ Pinned = @(); Publisher = $script:pub; PublisherEku = $script:eku; OtherPublishers = @('Microsoft Corporation') }
        function New-Signature([string]$Subject, [string]$Status = 'Valid', [string[]]$Eku = @($script:eku)) {
            $oids = New-Object Security.Cryptography.OidCollection
            foreach ($o in @('1.3.6.1.5.5.7.3.3', '1.3.6.1.4.1.311.97.1.0') + $Eku) { if ($o) { [void]$oids.Add((New-Object Security.Cryptography.Oid $o)) } }
            $ext = New-Object Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension $oids, $false
            [pscustomobject]@{ Status = $Status; SignerCertificate = $(if ($Subject) { [pscustomobject]@{ Subject = $Subject; Extensions = @($ext) } } else { $null }) }
        }
    }
    It 'refuses an intact package that is neither pinned nor signed, and says how to opt in' {
        $p = New-TestCollectorPackage -Dir (New-TestDirectory 'pkg')
        Test-CollectorPackage -Path $p | Should -BeNullOrEmpty            # intact...
        $r = Confirm-CollectorPackage -Path $p -Policy $script:noTrust    # ...but from nobody this installer trusts
        $r.Problem | Should -BeLike '*not a collector release this installer trusts*'
        $r.Problem | Should -BeLike '*-AllowUntrustedCollector*'
        $r.Trust | Should -BeNullOrEmpty
    }
    It 'refuses it with the trust policy in dependencies.json today (nothing pinned, not signed by the publisher)' {
        $policy = Get-CollectorTrustPolicy
        @($policy.Pinned) | Should -HaveCount 0
        $policy.Publisher | Should -Not -BeNullOrEmpty
        $r = Confirm-CollectorPackage -Path (New-TestCollectorPackage -Dir (New-TestDirectory 'pkg'))
        $r.Problem | Should -BeLike '*not a collector release this installer trusts*not a signed build*'
        $r.Trust | Should -BeNullOrEmpty
    }
    It 'accepts what the signing workflow makes with the trust policy in dependencies.json: one signed executable and license texts' {
        # The subject of the certificates Azure Artifact Signing issues (CN and O are the publisher). Another subject is refused.
        $p = New-TestCollectorPackage -Dir (New-TestDirectory 'pkg') -ExtraFile @{ 'THIRD-PARTY-NOTICES.txt' = 'x'; 'licenses/MPL-2.0.txt' = 'x' }
        $policy = Get-CollectorTrustPolicy
        $name = $policy.Publisher
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common { New-Signature "CN=$name, O=$name, L=Town, S=st, C=US" -Eku $policy.PublisherEku }
        (Confirm-CollectorPackage -Path $p).Trust | Should -Be 'signed'
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common { New-Signature "CN=$name Ltd, O=$name Ltd, C=US" -Eku $policy.PublisherEku }
        (Confirm-CollectorPackage -Path $p).Problem | Should -BeLike '*not a signed build*'
    }
    It 'accepts it with -AllowUntrusted, as untrusted' {
        $r = Confirm-CollectorPackage -Path (New-TestCollectorPackage -Dir (New-TestDirectory 'pkg')) -Policy $script:noTrust -AllowUntrusted
        $r.Problem | Should -BeNullOrEmpty
        $r.Trust | Should -Be 'untrusted'
    }
    It 'accepts a package whose collector-manifest.json SHA-256 is pinned, and only that one' {
        $p = New-TestCollectorPackage -Dir (New-TestDirectory 'pkg')
        $pin = [pscustomobject]@{ Pinned = @([pscustomobject]@{ version = '1.13.0'; manifestSha256 = (Get-TestManifestSha256 $p).ToUpper() }); Publisher = $null; OtherPublishers = @() }
        $r = Confirm-CollectorPackage -Path $p -Policy $pin
        $r.Problem | Should -BeNullOrEmpty
        $r.Trust | Should -Be 'pinned'
        $r.ManifestSha256 | Should -Be (Get-TestManifestSha256 $p)
        $other = New-TestCollectorPackage -Dir (New-TestDirectory 'pkg') -Tag 'v2'
        (Confirm-CollectorPackage -Path $other -Policy $pin).Problem | Should -BeLike '*not a collector release this installer trusts*'
    }
    It 'checks integrity first: a pinned or opted-in package with a changed file is refused' {
        $p = New-TestCollectorPackage -Dir (New-TestDirectory 'pkg')
        $pin = [pscustomobject]@{ Pinned = @([pscustomobject]@{ manifestSha256 = (Get-TestManifestSha256 $p) }); Publisher = $null; OtherPublishers = @() }
        [IO.File]::WriteAllText((Join-Path $p 'lib\Helper.dll'), 'dll v9')
        (Confirm-CollectorPackage -Path $p -Policy $pin).Problem | Should -BeLike '*does not match its SHA-256*'
        (Confirm-CollectorPackage -Path $p -Policy $script:noTrust -AllowUntrusted).Problem | Should -BeLike '*does not match its SHA-256*'
    }
    It 'accepts a signed build: Wtf.Collector.exe by the configured publisher, every other program file validly signed' {
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common { New-Signature "CN=$($script:pub), O=$($script:pub), C=US" }
        $r = Confirm-CollectorPackage -Path (New-TestCollectorPackage -Dir (New-TestDirectory 'pkg')) -Policy $script:signed
        $r.Problem | Should -BeNullOrEmpty
        $r.Trust | Should -Be 'signed'
        Should -Invoke Get-AuthenticodeSignature -ModuleName Wtf.Common -Times 2 -Exactly      # the executable and lib\Helper.dll
    }
    It 'refuses a valid signature by someone else with the same name (<Name>)' -ForEach @(
        @{ Name = 'another signing identity'; Eku = @('1.3.6.1.4.1.311.97.11.22.33.45') }
        @{ Name = 'an ID that only starts the same'; Eku = @('1.3.6.1.4.1.311.97.11.22.33.440') }
        @{ Name = 'no identity ID'; Eku = @() }
    ) {
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common { New-Signature "CN=$($script:pub), O=$($script:pub), C=US" -Eku $Eku }
        $r = Confirm-CollectorPackage -Path (New-TestCollectorPackage -Dir (New-TestDirectory 'pkg')) -Policy $script:signed
        $r.Problem | Should -BeLike "*Wtf.Collector.exe is signed by*not by $($script:pub) (signing identity $($script:eku))*"
        $r.Trust | Should -BeNullOrEmpty
    }
    It 'refuses a DLL signed by someone else with the same name next to our signed executable' {
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common { New-Signature "CN=$($script:pub)" }
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common -ParameterFilter { $LiteralPath -like '*Helper.dll' } { New-Signature "CN=$($script:pub)" -Eku '1.3.6.1.4.1.311.97.11.22.33.45' }
        (Confirm-CollectorPackage -Path (New-TestCollectorPackage -Dir (New-TestDirectory 'pkg')) -Policy $script:signed).Problem | Should -BeLike "*'lib/Helper.dll' is signed by*"
    }
    It 'accepts no signature when the policy names no signing identity, or the ID every Artifact Signing certificate has' {
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common { New-Signature "CN=$($script:pub)" }
        $p = New-TestCollectorPackage -Dir (New-TestDirectory 'pkg')
        foreach ($id in $null, '', '1.3.6.1.4.1.311.97.1.0', '1.3.6.1.5.5.7.3.3') {
            $policy = [pscustomobject]@{ Pinned = @(); Publisher = $script:pub; PublisherEku = $id; OtherPublishers = @() }
            (Confirm-CollectorPackage -Path $p -Policy $policy).Problem | Should -BeLike '*names no valid signing identity*' -Because "'$id'"
        }
    }
    It 'refuses a signature by a publisher whose name only contains the configured one' {
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common { New-Signature "CN=$($script:pub) Evil, O=Someone Else" }
        $r = Confirm-CollectorPackage -Path (New-TestCollectorPackage -Dir (New-TestDirectory 'pkg')) -Policy $script:signed
        $r.Problem | Should -BeLike '*not a signed build*'
    }
    It 'refuses a signed executable that comes with an unsigned DLL (the executable would load it)' {
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common { New-Signature "CN=$($script:pub)" }
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common -ParameterFilter { $LiteralPath -like '*Helper.dll' } { New-Signature '' 'NotSigned' }
        $r = Confirm-CollectorPackage -Path (New-TestCollectorPackage -Dir (New-TestDirectory 'pkg')) -Policy $script:signed
        $r.Problem | Should -BeLike "*'lib/Helper.dll' carries no valid signature*"
    }
    It 'refuses an invalid signature, and accepts a runtime DLL signed by an accepted other publisher' {
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common { New-Signature "CN=$($script:pub)" 'HashMismatch' }
        (Confirm-CollectorPackage -Path (New-TestCollectorPackage -Dir (New-TestDirectory 'pkg')) -Policy $script:signed).Problem | Should -BeLike '*not a signed build*'
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common { New-Signature "CN=$($script:pub)" }
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common -ParameterFilter { $LiteralPath -like '*Helper.dll' } { New-Signature 'CN=Microsoft Corporation, O=Microsoft Corporation' }
        (Confirm-CollectorPackage -Path (New-TestCollectorPackage -Dir (New-TestDirectory 'pkg')) -Policy $script:signed).Trust | Should -Be 'signed'
    }
    It 'refuses signed trust for a package that lists a file the .NET host reads to decide what loads (runtimeconfig, deps): single-file publish only' {
        # Unsigned and vouched for only by the (unpinned) manifest: configProperties can name STARTUP_HOOKS, i.e. outside code run as SYSTEM.
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common { New-Signature "CN=$($script:pub)" }
        foreach ($name in 'Wtf.Collector.runtimeconfig.json', 'Wtf.Collector.deps.json', 'lib/Other.DEPS.JSON', 'Wtf.Collector.runtimeconfig.dev.json') {
            $p = New-TestCollectorPackage -Dir (New-TestDirectory 'pkg') -ExtraFile @{ $name = '{ "configProperties": { "STARTUP_HOOKS": "C:\\evil.dll" } }' }
            $r = Confirm-CollectorPackage -Path $p -Policy $script:signed
            $r.Problem | Should -BeLike '*not a signed build*' -Because $name
            $r.Problem | Should -BeLike '*single-file*' -Because $name
            $r.Trust | Should -BeNullOrEmpty
            # Development builds and pinned releases are not affected: only signed trust needs a single-file publish.
            (Confirm-CollectorPackage -Path $p -Policy $script:signed -AllowUntrusted).Trust | Should -Be 'untrusted'
            $pin = [pscustomobject]@{ Pinned = @([pscustomobject]@{ manifestSha256 = (Get-TestManifestSha256 $p) }); Publisher = $script:pub; OtherPublishers = @() }
            (Confirm-CollectorPackage -Path $p -Policy $pin).Trust | Should -Be 'pinned'
        }
        # A file merely named like one is not one.
        $p = New-TestCollectorPackage -Dir (New-TestDirectory 'pkg') -ExtraFile @{ 'notes-deps.json.txt' = 'x' }
        (Confirm-CollectorPackage -Path $p -Policy $script:signed).Trust | Should -Be 'signed'
    }
    It 'requires Wtf.Collector.dll to be signed by the main publisher, not by one of the other publishers' {
        $p = New-TestCollectorPackage -Dir (New-TestDirectory 'pkg') -ExtraFile @{ 'Wtf.Collector.dll' = 'own code' }
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common { New-Signature "CN=$($script:pub)" }
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common -ParameterFilter { $LiteralPath -like '*Wtf.Collector.dll' } { New-Signature 'CN=Microsoft Corporation, O=Microsoft Corporation' }
        $r = Confirm-CollectorPackage -Path $p -Policy $script:signed
        $r.Problem | Should -BeLike "*'Wtf.Collector.dll' is signed by 'CN=Microsoft Corporation, O=Microsoft Corporation', not by $($script:pub)*"
        $r.Trust | Should -BeNullOrEmpty
        # Signed by the main publisher it passes; the runtime's other files may still be signed by another publisher.
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common -ParameterFilter { $LiteralPath -like '*Wtf.Collector.dll' } { New-Signature "CN=$($script:pub)" }
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common -ParameterFilter { $LiteralPath -like '*Helper.dll' } { New-Signature 'CN=Microsoft Corporation' }
        (Confirm-CollectorPackage -Path $p -Policy $script:signed).Trust | Should -Be 'signed'
    }
    It 'matches the publisher name exactly, case included: a signature by a differently cased name is not the publisher''s' {
        $p = New-TestCollectorPackage -Dir (New-TestDirectory 'pkg')
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common { New-Signature "CN=$($script:pub.ToLowerInvariant()), O=Someone" }
        $r = Confirm-CollectorPackage -Path $p -Policy $script:signed
        $r.Problem | Should -BeLike "*not a signed build*is signed by*not by $($script:pub)*"
        $r.Trust | Should -BeNullOrEmpty
    }
    It 'keeps the installed collector the install manifest records, with the trust it was installed with; any other is checked anew' {
        $p = New-TestCollectorPackage -Dir (New-TestDirectory 'pkg')
        $rec = [pscustomobject]@{ manifestSha256 = (Get-TestManifestSha256 $p); trust = 'pinned' }
        $r = Confirm-CollectorPackage -Path $p -Policy $script:noTrust -Recorded $rec
        $r.Problem | Should -BeNullOrEmpty
        $r.Trust | Should -Be 'pinned'
        $rec.manifestSha256 = ('0' * 64)
        (Confirm-CollectorPackage -Path $p -Policy $script:noTrust -Recorded $rec).Problem | Should -BeLike '*not a collector release this installer trusts*'
    }
    It 'Test-CertificateSubjectName matches CN or O exactly' {
        Test-CertificateSubjectName -Subject 'CN=Example, O=Example Org, C=US' -Name 'Example' | Should -BeTrue
        Test-CertificateSubjectName -Subject 'CN=Other, O="Example Org", C=US' -Name 'Example Org' | Should -BeTrue
        Test-CertificateSubjectName -Subject 'CN=Example Evil, O=Example Evil' -Name 'Example' | Should -BeFalse
        Test-CertificateSubjectName -Subject '' -Name 'Example' | Should -BeFalse
    }
    It 'Test-CertificateSubjectName is case-sensitive: exactly means the same characters' {
        Test-CertificateSubjectName -Subject 'CN=example, O=example org' -Name 'Example' | Should -BeFalse
        Test-CertificateSubjectName -Subject 'CN=EXAMPLE' -Name 'Example' | Should -BeFalse
        Test-CertificateSubjectName -Subject 'CN=Example' -Name 'Example' | Should -BeTrue
    }
    Context 'Get-CollectorTrustPolicy (pinned entries)' {
        It 'warns, naming the entry, about a pinned entry whose manifestSha256 is malformed or missing, and keeps the valid ones' {
            $good = 'ab' * 32
            $f = Join-Path (New-TestDirectory 'deps') 'dependencies.json'
            $json = [ordered]@{ collector = [ordered]@{ pinned = @(
                [ordered]@{ version = '1.0.0'; manifestSha256 = $good },
                [ordered]@{ version = '1.1.0'; manifestSha256 = 'not-a-sha' },
                [ordered]@{ commit = 'abc123' },
                [ordered]@{ version = '1.2.0'; manifestSha256 = ('CD' * 32) }) } } | ConvertTo-Json -Depth 5
            [IO.File]::WriteAllText($f, $json)
            $out = @(Get-CollectorTrustPolicy -Path $f 3>&1)
            $w = @($out | Where-Object { $_ -is [Management.Automation.WarningRecord] })
            $policy = @($out | Where-Object { $_ -isnot [Management.Automation.WarningRecord] })[0]
            @($policy.Pinned | ForEach-Object { $_.version }) | Should -Be @('1.0.0', '1.2.0')
            @($w).Count | Should -Be 2
            "$($w[0])" | Should -BeLike '*entry 2 (version 1.1.0)*manifestSha256*'
            "$($w[1])" | Should -BeLike '*entry 3 (commit abc123)*manifestSha256*'
        }
        It 'warns about nothing when every pinned entry is valid (and the empty list in dependencies.json today)' {
            $f = Join-Path (New-TestDirectory 'deps') 'dependencies.json'
            [IO.File]::WriteAllText($f, (@{ collector = @{ pinned = @(@{ version = '1'; manifestSha256 = ('0' * 64) }) } } | ConvertTo-Json -Depth 5))
            @(Get-CollectorTrustPolicy -Path $f 3>&1 | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Count | Should -Be 0
            @(Get-CollectorTrustPolicy 3>&1 | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Count | Should -Be 0
        }
    }
}

Describe 'Collector staging: the checked copy is the installed copy (Copy-CollectorPackage)' {
    It 'copies the manifest and exactly the files it lists into an empty staging folder' {
        $src = New-TestCollectorPackage -Dir (New-TestDirectory 'src')
        $dst = New-TestDirectory 'stage'
        $m = Copy-CollectorPackage -Source $src -Destination $dst
        $m.commit | Should -Be 'v1'
        @(Get-ChildItem -LiteralPath $dst -Recurse -File | ForEach-Object { $_.FullName.Substring($dst.Length + 1) } | Sort-Object) | Should -Be @('collector-manifest.json', 'lib\Helper.dll', 'Wtf.Collector.exe')
        (Confirm-CollectorPackage -Path $dst -Policy ([pscustomobject]@{ Pinned = @(); Publisher = $null; OtherPublishers = @() }) -AllowUntrusted).Problem | Should -BeNullOrEmpty
        Get-TestManifestSha256 $dst | Should -Be (Get-TestManifestSha256 $src)
    }
    It 'catches a staged file changed after the copy: the check reads the staged bytes' {
        $src = New-TestCollectorPackage -Dir (New-TestDirectory 'src')
        $dst = New-TestDirectory 'stage'
        $null = Copy-CollectorPackage -Source $src -Destination $dst
        [IO.File]::WriteAllText((Join-Path $dst 'Wtf.Collector.exe'), 'exe v9')        # same size, other bytes
        (Confirm-CollectorPackage -Path $dst -AllowUntrusted -Policy ([pscustomobject]@{ Pinned = @(); Publisher = $null; OtherPublishers = @() })).Problem | Should -BeLike "*'Wtf.Collector.exe' does not match its SHA-256*"
    }
    It 'is not affected by the source changing after the copy (nothing is read from the source again)' {
        $src = New-TestCollectorPackage -Dir (New-TestDirectory 'src')
        $dst = New-TestDirectory 'stage'
        $null = Copy-CollectorPackage -Source $src -Destination $dst
        [IO.File]::WriteAllText((Join-Path $src 'Wtf.Collector.exe'), 'exe v9')
        (Confirm-CollectorPackage -Path $dst -AllowUntrusted -Policy ([pscustomobject]@{ Pinned = @(); Publisher = $null; OtherPublishers = @() })).Problem | Should -BeNullOrEmpty
        [IO.File]::ReadAllText((Join-Path $dst 'Wtf.Collector.exe')) | Should -Be 'exe v1'
    }
    It 'stops at the recorded size: a larger source file is refused, not copied in full' {
        $src = New-TestCollectorPackage -Dir (New-TestDirectory 'src')
        [IO.File]::WriteAllText((Join-Path $src 'lib\Helper.dll'), ('x' * 200000))
        $dst = New-TestDirectory 'stage'
        { Copy-CollectorPackage -Source $src -Destination $dst } | Should -Throw "*'lib/Helper.dll' is larger than its recorded size*"
        (Get-Item -LiteralPath (Join-Path $dst 'lib\Helper.dll')).Length | Should -BeLessOrEqual 81920
    }
    It 'refuses a source holding an unlisted file or a junction, and a staging folder that is not empty' {
        $src = New-TestCollectorPackage -Dir (New-TestDirectory 'src')
        Set-Content -LiteralPath (Join-Path $src 'extra.dll') -Value x
        { Copy-CollectorPackage -Source $src -Destination (New-TestDirectory 'stage') } | Should -Throw '*does not list (extra.dll)*'
        $src = New-TestCollectorPackage -Dir (New-TestDirectory 'src')
        $dst = New-TestDirectory 'stage'; Set-Content -LiteralPath (Join-Path $dst 'planted.dll') -Value x
        { Copy-CollectorPackage -Source $src -Destination $dst } | Should -Throw '*not a new, empty folder*'
        $outside = New-TestDirectory 'link-target'; Set-Content -LiteralPath (Join-Path $outside 'evil.dll') -Value x
        try { New-Item -ItemType Junction -Path (Join-Path $src 'link') -Target $outside -ErrorAction Stop | Out-Null }
        catch { Set-ItResult -Skipped -Because 'creating junctions is not permitted here'; return }
        { Copy-CollectorPackage -Source $src -Destination (New-TestDirectory 'stage') } | Should -Throw '*is a link or junction*'
    }
    It 'makes a new, unpredictably named staging folder in the install root each time, and deletes only staging leftovers' {
        $root = New-TestDirectory 'iroot'
        $a = New-CollectorStagingDirectory -InstallRoot $root -SkipAcl
        $b = New-CollectorStagingDirectory -InstallRoot $root -SkipAcl
        $a | Should -Not -Be $b
        foreach ($d in $a, $b) { Split-Path -Leaf $d | Should -Match '^collector\.staging-[0-9a-f]{32}$'; Split-Path -Parent $d | Should -Be $root }
        New-Item -ItemType Directory -Path (Join-Path $root 'collector.staging-keep'), (Join-Path $root 'telegraf\collector') | Out-Null
        @(Remove-CollectorStagingLeftover -InstallRoot $root | Sort-Object) | Should -Be @(@($a, $b) | Sort-Object)
        @(Get-ChildItem -LiteralPath $root -Directory | ForEach-Object Name | Sort-Object) | Should -Be @('collector.staging-keep', 'telegraf')
    }
    It 'warns and goes on when a staging leftover cannot be deleted (a locked file), and deletes the others' {
        $root = New-TestDirectory 'iroot'
        $stuck = Join-Path $root ('collector.staging-' + ('a' * 32)); $gone = Join-Path $root ('collector.staging-' + ('b' * 32))
        New-Item -ItemType Directory -Path $stuck, $gone | Out-Null
        Set-Content -LiteralPath (Join-Path $stuck 'Wtf.Collector.exe') -Value x; Set-Content -LiteralPath (Join-Path $gone 'x.dll') -Value x
        $lock = New-Object IO.FileStream((Join-Path $stuck 'Wtf.Collector.exe'), 'Open', 'Read', 'Read')
        try {
            $out = @(Remove-CollectorStagingLeftover -InstallRoot $root 3>&1)
            $w = @($out | Where-Object { $_ -is [Management.Automation.WarningRecord] })
            @($out | Where-Object { $_ -isnot [Management.Automation.WarningRecord] }) | Should -Be @($gone)       # only what was deleted
            $w | Should -HaveCount 1
            "$($w[0])" | Should -BeLike "*Could not delete $stuck*left in place*"
            Test-Path $stuck | Should -BeTrue
            Test-Path $gone | Should -BeFalse
            # A new staging folder (a fresh random name) is not in its way.
            Split-Path -Leaf (New-CollectorStagingDirectory -InstallRoot $root -SkipAcl) | Should -Not -Be (Split-Path -Leaf $stuck)
        } finally { $lock.Dispose() }
        @(Remove-CollectorStagingLeftover -InstallRoot $root | ForEach-Object { Split-Path -Leaf $_ }) | Should -Contain (Split-Path -Leaf $stuck)     # once nothing locks it, the next run deletes it
        Test-Path $stuck | Should -BeFalse
    }
    It 'tells a refused package from a failure to copy it, and does not claim "Nothing was changed" after deleting leftovers' {
        $src = New-TestCollectorPackage -Dir (New-TestDirectory 'src')
        Set-Content -LiteralPath (Join-Path $src 'extra.dll') -Value x
        $refused = try { Copy-CollectorPackage -Source $src -Destination (New-TestDirectory 'stage') } catch { $_ }
        $m = Get-CollectorStagingFailureMessage -Source $src -ErrorRecord $refused
        $m | Should -BeLike "The collector package in '$src' was not accepted: *does not list (extra.dll)*Nothing was changed.*"
        # The same refusal after two leftovers were deleted: what was changed is said.
        $m = Get-CollectorStagingFailureMessage -Source $src -ErrorRecord $refused -LeftoversRemoved 2
        $m | Should -BeLike '*was not accepted*'
        $m | Should -Not -BeLike '*Nothing was changed.*'
        $m | Should -BeLike '*only 2 collector staging folder(s) left by an unfinished install were deleted*'
        # A source file another process holds open: copying fails, nothing is known about the package.
        $src2 = New-TestCollectorPackage -Dir (New-TestDirectory 'src')
        $lock = New-Object IO.FileStream((Join-Path $src2 'lib\Helper.dll'), 'Open', 'Read', 'None')
        try { $io = try { Copy-CollectorPackage -Source $src2 -Destination (New-TestDirectory 'stage') } catch { $_ } } finally { $lock.Dispose() }
        $io | Should -Not -BeNullOrEmpty
        $m = Get-CollectorStagingFailureMessage -Source $src2 -ErrorRecord $io
        $m | Should -BeLike "The collector package in '$src2' could not be copied for checking: *"
        $m | Should -BeLike '*not a verdict on the package*Nothing was changed.*'
        $m | Should -Not -BeLike '*was not accepted*'
    }
    It 'install.ps1 reports staging failures through Get-CollectorStagingFailureMessage and keeps the step an interrupted move carries' {
        $src = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\src\install.ps1'))
        $src | Should -Match 'Fail 2 \(Get-CollectorStagingFailureMessage -Source \$collectorSource -ErrorRecord \$_ -LeftoversRemoved \$leftovers\.Count\)'
        $src | Should -Not -Match 'was not accepted: \$\("\$\(\$_\.Exception\.Message\)"'
        $src | Should -Match "Exception\.Data\['CollectorStep'\]"
    }
    It 'creates the staging folder administrators-only (elevated runs)' {
        if (-not (Test-WtfElevated)) { Set-ItResult -Skipped -Because 'needs an elevated run (the folder would lock this account out)'; return }
        $root = New-TestDirectory 'iroot'
        $d = New-CollectorStagingDirectory -InstallRoot $root
        Test-AdminOnlyAcl -Path $d | Should -BeTrue
    }
    It 'a first install makes the same install root with the collector as without: readable by Users, the staging folder closed (elevated runs)' {
        if (-not (Test-WtfElevated)) { Set-ItResult -Skipped -Because 'needs an elevated run'; return }
        $root = Join-Path $env:ProgramData ('wtf-root-' + [guid]::NewGuid().ToString('N').Substring(0, 8)); $plain = "$root-1x"
        try {
            $d = New-CollectorStagingDirectory -InstallRoot $root
            Initialize-InstallRoot -Path $root | Should -BeNullOrEmpty       # what install.ps1 does later: it changes nothing here
            Initialize-InstallRoot -Path $plain | Should -BeNullOrEmpty
            (Get-Acl -LiteralPath $root).Sddl | Should -Be (Get-Acl -LiteralPath $plain).Sddl
            $list = { param($p) try { $null = [IO.Directory]::GetFileSystemEntries($p); 'listed' } catch { 'refused' } }
            Invoke-AsStandardUser { & $list $root } | Should -Be 'listed' -Because 'the tray checks the folders above its own'
            Invoke-AsStandardUser { & $list $d } | Should -Be 'refused'
        } finally { foreach ($x in $root, $plain) { if (Test-Path -LiteralPath $x) { Remove-Item -LiteralPath $x -Recurse -Force } } }
    }
}

Describe 'Collector folder transaction: reuse, install, replace, rollback and recovery' {
    BeforeEach {
        $script:inst = Join-Path (New-TestDirectory 'tx') 'telegraf'
        New-Item -ItemType Directory -Path $script:inst | Out-Null
        [IO.File]::WriteAllText((Join-Path $script:inst 'telegraf.exe'), 'telegraf')          # not the collector's: never touched
        $script:cdir = Join-Path $script:inst 'collector'; $script:prev = "$($script:cdir).previous"
    }
    It 'reuse, then a failure: the collector already installed is kept (a rollback deletes nothing)' {
        New-TestCollectorPackage -Dir $script:cdir | Out-Null
        $sha = Get-TestManifestSha256 $script:cdir
        $step = Update-CollectorFolder -InstallDir $script:inst -RecordedSha256 $sha
        $step.State | Should -Be 'reused'
        Undo-CollectorUpdate -Step $step
        Test-CollectorPackage -Path $script:cdir | Should -BeNullOrEmpty
        Get-TestManifestSha256 $script:cdir | Should -Be $sha
        Test-Path $script:prev | Should -BeFalse
    }
    It 'replace, then a failure: the previous collector comes back and the new one goes' {
        New-TestCollectorPackage -Dir $script:cdir -Tag 'old' | Out-Null
        $old = Get-TestManifestSha256 $script:cdir
        $staged = New-TestCollectorPackage -Dir (Join-Path (Split-Path -Parent $script:inst) 'collector.staging-test') -Tag 'new'
        $step = Update-CollectorFolder -InstallDir $script:inst -Staged $staged -RecordedSha256 $old
        $step.State | Should -Be 'replaced'
        (Read-CollectorManifest -Path $script:cdir).commit | Should -Be 'new'
        Get-TestManifestSha256 $script:prev | Should -Be $old
        Test-Path $staged | Should -BeFalse                                                 # moved, not copied
        Undo-CollectorUpdate -Step $step
        Get-TestManifestSha256 $script:cdir | Should -Be $old
        Test-Path $script:prev | Should -BeFalse
        Undo-CollectorUpdate -Step $step                                                    # twice: nothing more happens
        Get-TestManifestSha256 $script:cdir | Should -Be $old
    }
    It 'replace, then the commit: the folder kept for the rollback is deleted, the new one stays' {
        New-TestCollectorPackage -Dir $script:cdir -Tag 'old' | Out-Null
        $staged = New-TestCollectorPackage -Dir (Join-Path (Split-Path -Parent $script:inst) 'collector.staging-test') -Tag 'new'
        $step = Update-CollectorFolder -InstallDir $script:inst -Staged $staged
        Complete-CollectorUpdate -Step $step
        (Read-CollectorManifest -Path $script:cdir).commit | Should -Be 'new'
        Test-Path $script:prev | Should -BeFalse
    }
    It 'new install, then a failure: only the folder this run created is removed' {
        $staged = New-TestCollectorPackage -Dir (Join-Path (Split-Path -Parent $script:inst) 'collector.staging-test')
        $step = Update-CollectorFolder -InstallDir $script:inst -Staged $staged
        $step.State | Should -Be 'installed'
        Undo-CollectorUpdate -Step $step
        Test-Path $script:cdir | Should -BeFalse
        [IO.File]::ReadAllText((Join-Path $script:inst 'telegraf.exe')) | Should -Be 'telegraf'
    }
    It 'a failure while moving the new folder in puts the previous one back before it is reported' {
        New-TestCollectorPackage -Dir $script:cdir -Tag 'old' | Out-Null
        $old = Get-TestManifestSha256 $script:cdir
        $staged = New-TestCollectorPackage -Dir (Join-Path (Split-Path -Parent $script:inst) 'collector.staging-test') -Tag 'new'
        $lock = New-Object IO.FileStream((Join-Path $staged 'lib\Helper.dll'), 'Open', 'Read', 'Read')     # an open file: the staged folder cannot be renamed
        $err = $null
        try { $null = Update-CollectorFolder -InstallDir $script:inst -Staged $staged } catch { $err = $_ } finally { $lock.Dispose() }
        # The rename itself failed (not a check before it, and not a missing command): the previous folder had been moved aside.
        $base = $err.Exception.GetBaseException()
        ($base -is [IO.IOException] -or $base -is [UnauthorizedAccessException]) | Should -BeTrue -Because "the move failed with: $($err.Exception.Message)"
        Get-TestManifestSha256 $script:cdir | Should -Be $old
        Test-Path $script:prev | Should -BeFalse
        Test-Path $staged | Should -BeTrue
    }
    It 'a rollback that finds the previous collector folder missing fails loudly: it is not "undone", and the new collector is not deleted' {
        New-TestCollectorPackage -Dir $script:cdir -Tag 'old' | Out-Null
        $staged = New-TestCollectorPackage -Dir (Join-Path (Split-Path -Parent $script:inst) 'collector.staging-test') -Tag 'new'
        $step = Update-CollectorFolder -InstallDir $script:inst -Staged $staged
        $step.State | Should -Be 'replaced'
        Remove-Item -LiteralPath $script:prev -Recurse -Force                               # whatever happened to it
        { Undo-CollectorUpdate -Step $step } | Should -Throw '*Cannot restore the previous collector folder*is missing*'
        $step.State | Should -Be 'replaced'                                                 # not reported as undone
        (Read-CollectorManifest -Path $script:cdir).commit | Should -Be 'new'              # nothing was deleted
        { Undo-CollectorUpdate -Step $step } | Should -Throw '*Cannot restore*'             # and it says so every time
    }
    It 'a failed move that cannot be compensated keeps the original error, hands over the step, and a rollback (or the next run) puts the previous folder back' {
        New-TestCollectorPackage -Dir $script:cdir -Tag 'old' | Out-Null
        $old = Get-TestManifestSha256 $script:cdir
        $staged = New-TestCollectorPackage -Dir (Join-Path (Split-Path -Parent $script:inst) 'collector.staging-test') -Tag 'new'
        Mock Move-CollectorFolder -ModuleName Wtf.Common { [IO.Directory]::Move($From, $To) }
        Mock Move-CollectorFolder -ModuleName Wtf.Common -ParameterFilter { $From -like '*collector.staging-test' } { throw (New-Object IO.IOException 'staged move failed') }
        Mock Move-CollectorFolder -ModuleName Wtf.Common -ParameterFilter { $From -like '*collector.previous' } { throw (New-Object IO.IOException 'put back failed') }
        $err = $null
        try { $null = Update-CollectorFolder -InstallDir $script:inst -Staged $staged } catch { $err = $_ }
        $err | Should -Not -BeNullOrEmpty
        $err.Exception.Message | Should -BeLike '*staged move failed*'                      # the original failure...
        $err.Exception.Message | Should -BeLike '*put back failed*'                         # ...and the second one
        $err.Exception.GetBaseException().Message | Should -Be 'staged move failed'
        Test-Path $script:cdir | Should -BeFalse                                            # the state is what it is: the collector is in collector.previous
        Get-TestManifestSha256 $script:prev | Should -Be $old
        $step = $err.Exception.Data['CollectorStep']
        $step | Should -Not -BeNullOrEmpty
        $step.State | Should -Be 'replaced'                                                 # never 'reused' or 'undone'
        # The rollback has what it needs: the previous folder comes back.
        Undo-CollectorUpdate -Step $step
        Get-TestManifestSha256 $script:cdir | Should -Be $old
        Test-Path $script:prev | Should -BeFalse
        Test-Path $staged | Should -BeTrue
    }
    It 'a failed move that cannot be compensated is recovered by the next run when no rollback happens' {
        New-TestCollectorPackage -Dir $script:cdir -Tag 'old' | Out-Null
        $old = Get-TestManifestSha256 $script:cdir
        $staged = New-TestCollectorPackage -Dir (Join-Path (Split-Path -Parent $script:inst) 'collector.staging-test') -Tag 'new'
        Mock Move-CollectorFolder -ModuleName Wtf.Common { [IO.Directory]::Move($From, $To) }
        Mock Move-CollectorFolder -ModuleName Wtf.Common -ParameterFilter { $From -like '*collector.staging-test' } { throw (New-Object IO.IOException 'staged move failed') }
        Mock Move-CollectorFolder -ModuleName Wtf.Common -ParameterFilter { $From -like '*collector.previous' } { throw (New-Object IO.IOException 'put back failed') }
        { Update-CollectorFolder -InstallDir $script:inst -Staged $staged } | Should -Throw '*staged move failed*'
        (Get-CollectorRecovery -InstallDir $script:inst -RecordedSha256 $old).Action | Should -Be 'restore-previous'
    }
    It 'interrupted run (collector.previous intact, collector partial): recovered by putting the previous one back; recovery twice is safe' {
        New-TestCollectorPackage -Dir $script:prev -Tag 'old' | Out-Null
        $old = Get-TestManifestSha256 $script:prev
        New-TestCollectorPackage -Dir $script:cdir -Tag 'new' | Out-Null
        Remove-Item -LiteralPath (Join-Path $script:cdir 'lib\Helper.dll')                 # the unfinished copy
        (Get-CollectorRecovery -InstallDir $script:inst -RecordedSha256 $old).Action | Should -Be 'restore-previous'
        Repair-CollectorFolder -InstallDir $script:inst -RecordedSha256 $old | Should -BeLike 'put back the collector*'
        Get-TestManifestSha256 $script:cdir | Should -Be $old
        Test-CollectorPackage -Path $script:cdir | Should -BeNullOrEmpty
        Test-Path $script:prev | Should -BeFalse
        Repair-CollectorFolder -InstallDir $script:inst -RecordedSha256 $old | Should -BeNullOrEmpty
        Get-TestManifestSha256 $script:cdir | Should -Be $old
    }
    It 'interrupted run, killed between the two moves (only collector.previous): put back' {
        New-TestCollectorPackage -Dir $script:prev -Tag 'old' | Out-Null
        Repair-CollectorFolder -InstallDir $script:inst | Should -Not -BeNullOrEmpty
        (Read-CollectorManifest -Path $script:cdir).commit | Should -Be 'old'
        Test-Path $script:prev | Should -BeFalse
    }
    It 'interrupted after the commit: collector.previous is dropped only because the collector in place is the recorded one' {
        New-TestCollectorPackage -Dir $script:prev -Tag 'old' | Out-Null
        New-TestCollectorPackage -Dir $script:cdir -Tag 'new' | Out-Null
        $new = Get-TestManifestSha256 $script:cdir
        (Get-CollectorRecovery -InstallDir $script:inst -RecordedSha256 $new).Action | Should -Be 'drop-previous'
        $null = Repair-CollectorFolder -InstallDir $script:inst -RecordedSha256 $new
        Get-TestManifestSha256 $script:cdir | Should -Be $new
        Test-Path $script:prev | Should -BeFalse
        # Without a record the state before the unfinished install wins: the previous one is put back, not deleted.
        New-TestCollectorPackage -Dir $script:prev -Tag 'old' | Out-Null
        (Get-CollectorRecovery -InstallDir $script:inst).Action | Should -Be 'restore-previous'
    }
    It 'refuses, deleting nothing, when collector.previous is damaged and the collector is not the recorded one' {
        New-TestCollectorPackage -Dir $script:prev -Tag 'old' | Out-Null
        Remove-Item -LiteralPath (Join-Path $script:prev 'lib\Helper.dll')
        New-TestCollectorPackage -Dir $script:cdir -Tag 'new' | Out-Null
        $r = Get-CollectorRecovery -InstallDir $script:inst -RecordedSha256 ('0' * 64)
        $r.Action | Should -Be 'refuse'
        $r.Message | Should -BeLike '*Nothing was deleted*'
        { Repair-CollectorFolder -InstallDir $script:inst -RecordedSha256 ('0' * 64) } | Should -Throw '*Nothing was deleted*'
        Test-Path (Join-Path $script:prev 'Wtf.Collector.exe') | Should -BeTrue
        Test-Path (Join-Path $script:cdir 'Wtf.Collector.exe') | Should -BeTrue
    }
    It 'never deletes an existing collector.previous to make room: recovers it first, or refuses' {
        # The old code deleted collector.previous before moving the current folder aside; after a killed run it
        # can be the only working copy.
        New-TestCollectorPackage -Dir $script:prev -Tag 'old' | Out-Null
        $old = Get-TestManifestSha256 $script:prev
        New-Item -ItemType Directory -Path $script:cdir | Out-Null                         # partial: nothing in it yet
        $staged = New-TestCollectorPackage -Dir (Join-Path (Split-Path -Parent $script:inst) 'collector.staging-test') -Tag 'new'
        $step = Update-CollectorFolder -InstallDir $script:inst -Staged $staged -RecordedSha256 $old
        $step.State | Should -Be 'replaced'
        $step.Message | Should -BeLike 'put back the collector*'
        Get-TestManifestSha256 $script:prev | Should -Be $old                                # the recovered copy is what a rollback restores
        Undo-CollectorUpdate -Step $step
        Get-TestManifestSha256 $script:cdir | Should -Be $old
        # Damaged previous, unrecorded collector: refused before anything moves.
        Remove-Item -LiteralPath $script:cdir -Recurse -Force
        New-TestCollectorPackage -Dir $script:prev -Tag 'old' | Out-Null; Remove-Item -LiteralPath (Join-Path $script:prev 'lib\Helper.dll')
        New-TestCollectorPackage -Dir $script:cdir -Tag 'other' | Out-Null
        $staged = New-TestCollectorPackage -Dir (Join-Path (Split-Path -Parent $script:inst) 'collector.staging-test2') -Tag 'new'
        { Update-CollectorFolder -InstallDir $script:inst -Staged $staged -RecordedSha256 ('0' * 64) } | Should -Throw '*Nothing was deleted*'
        Test-Path (Join-Path $script:prev 'Wtf.Collector.exe') | Should -BeTrue
        (Read-CollectorManifest -Path $script:cdir).commit | Should -Be 'other'
        Test-Path $staged | Should -BeTrue
    }
    It 'never moves or deletes through a junction: a linked collector.previous or collector is refused, its target untouched' {
        $outside = New-TestDirectory 'link-target'; New-TestCollectorPackage -Dir $outside | Out-Null
        try { New-Item -ItemType Junction -Path $script:prev -Target $outside -ErrorAction Stop | Out-Null }
        catch { Set-ItResult -Skipped -Because 'creating junctions is not permitted here'; return }
        (Get-CollectorRecovery -InstallDir $script:inst).Action | Should -Be 'refuse'
        { Repair-CollectorFolder -InstallDir $script:inst } | Should -Throw '*link*'
        Test-CollectorPackage -Path $outside | Should -BeNullOrEmpty
        [IO.Directory]::Delete($script:prev)                                                # the junction itself
        New-Item -ItemType Junction -Path $script:cdir -Target $outside | Out-Null
        $staged = New-TestCollectorPackage -Dir (Join-Path (Split-Path -Parent $script:inst) 'collector.staging-test') -Tag 'new'
        { Update-CollectorFolder -InstallDir $script:inst -Staged $staged } | Should -Throw '*link*'
        Test-CollectorPackage -Path $outside | Should -BeNullOrEmpty
        Test-Path $script:prev | Should -BeFalse
    }
    It 'owns collector.previous in the install folder (uninstall removes it), and nothing that merely looks like it' {
        New-Item -ItemType Directory -Path $script:prev, (Join-Path $script:inst 'collector.previous2') | Out-Null
        @(Get-UnownedEntry -Path $script:inst -Kind InstallDir) | Should -Be @('collector.previous2')
    }
}

Describe 'Protect-ServiceTree (the collector package the SYSTEM service runs)' {
    BeforeAll {
        $script:me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $script:root = Join-Path ([IO.Path]::GetTempPath()) ('wtf-tree-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:root | Out-Null
    }
    AfterAll {
        # Admin-only folders made without elevation: as owner, take access back before deleting.
        & icacls.exe $script:root /grant "*$($script:me):(OI)(CI)F" /T /C /Q | Out-Null
        Remove-Item -LiteralPath $script:root -Recurse -Force -ErrorAction SilentlyContinue
    }
    BeforeEach {
        $script:tree = Join-Path $script:root ('collector-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path (Join-Path $script:tree 'lib') | Out-Null
        Set-Content -LiteralPath (Join-Path $script:tree 'Wtf.Collector.exe') -Value x
        Set-Content -LiteralPath (Join-Path $script:tree 'lib\Newtonsoft.Json.dll') -Value y
    }
    It 'gives the folder, its files and its subfolders the admin-only ACL' {
        Protect-ServiceTree -Path $script:tree | Should -BeNullOrEmpty
        if (Test-WtfElevated) {
            foreach ($p in @($script:tree, (Join-Path $script:tree 'Wtf.Collector.exe'), (Join-Path $script:tree 'lib'), (Join-Path $script:tree 'lib\Newtonsoft.Json.dll'))) {
                Test-AdminOnlyAcl -Path $p | Should -BeTrue -Because $p
            }
            return
        }
        # Not elevated: as the creator, the owner may still read each security descriptor - but only
        # while the path to it stays open, so a folder is checked before its access is taken back and
        # the paths below it can be checked.
        $readSids = {
            param([string]$p, [bool]$Directory)
            $acl = if ($Directory) {
                if ($PSVersionTable.PSEdition -eq 'Core') { [IO.FileSystemAclExtensions]::GetAccessControl([IO.DirectoryInfo]$p) } else { [IO.Directory]::GetAccessControl($p) }
            } else {
                if ($PSVersionTable.PSEdition -eq 'Core') { [IO.FileSystemAclExtensions]::GetAccessControl([IO.FileInfo]$p) } else { [IO.File]::GetAccessControl($p) }
            }
            $acl.AreAccessRulesProtected | Should -BeTrue -Because "no inherited entries on $p"
            @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | ForEach-Object { $_.IdentityReference.Value } | Sort-Object -Unique) -join ','
        }
        $adminOnly = 'S-1-5-18,S-1-5-32-544'
        $exe = Join-Path $script:tree 'Wtf.Collector.exe'; $lib = Join-Path $script:tree 'lib'; $dll = Join-Path $lib 'Newtonsoft.Json.dll'
        (& $readSids $script:tree $true) | Should -Be $adminOnly -Because 'SYSTEM and Administrators only on the collector folder'
        & icacls.exe $script:tree /grant "*$($script:me):F" /Q | Out-Null    # as owner: take the folder back so what is inside stays checkable
        (& $readSids $exe $false) | Should -Be $adminOnly -Because 'SYSTEM and Administrators only on the executable'
        (& $readSids $lib $true) | Should -Be $adminOnly -Because 'SYSTEM and Administrators only on the subfolder'
        & icacls.exe $lib /grant "*$($script:me):F" /Q | Out-Null
        (& $readSids $dll $false) | Should -Be $adminOnly -Because 'SYSTEM and Administrators only on the file inside'
        foreach ($p in @($script:tree, $exe, $lib, $dll)) { & icacls.exe $p /grant "*$($script:me):F" /Q | Out-Null }   # leave the tree deletable
    }
    It 'refuses a missing folder and a tree holding a link or junction' {
        Protect-ServiceTree -Path (Join-Path $script:root 'gone') | Should -BeLike 'no such folder*'
        $outside = New-TestDirectory 'link-target'; Set-Content -LiteralPath (Join-Path $outside 'evil.dll') -Value x
        $link = Join-Path $script:tree 'link'
        try { New-Item -ItemType Junction -Path $link -Target $outside -ErrorAction Stop | Out-Null }
        catch { Set-ItResult -Skipped -Because 'creating junctions is not permitted here'; return }
        Protect-ServiceTree -Path $script:tree | Should -BeLike '*is a link or junction*'
    }
}

Describe 'Upgrade backup pruning' {
    BeforeEach {
        $script:bd = Join-Path (New-TestDirectory 'backups') 'backups'
        foreach ($n in '20261201-100000', '20261202-100000', '20261203-100000', '20261204-100000', '20261205-100000', 'legacy-20261101-100000') {
            $d = New-Item -ItemType Directory -Force (Join-Path $bd $n)
            'exe' | Set-Content (Join-Path $d 'telegraf.exe'); 'exe' | Set-Content (Join-Path $d 'hwinfo-telegraf-plugin.exe'); 'conf' | Set-Content (Join-Path $d 'telegraf.conf')
        }
    }
    It 'keeps the newest 3 backups, with program files only in the newest' {
        $removed = @(Invoke-BackupPrune -BackupsDir $bd)
        @(Get-ChildItem $bd -Directory | ForEach-Object Name | Sort-Object) | Should -Be @('20261203-100000', '20261204-100000', '20261205-100000', 'legacy-20261101-100000')
        @(Get-ChildItem (Join-Path $bd '20261205-100000') | ForEach-Object Name | Sort-Object) | Should -Be @('hwinfo-telegraf-plugin.exe', 'telegraf.conf', 'telegraf.exe')
        foreach ($n in '20261203-100000', '20261204-100000') { @(Get-ChildItem (Join-Path $bd $n) | ForEach-Object Name) | Should -Be @('telegraf.conf') }
        $removed.Count | Should -Be 6    # 2 folders + 4 program files
    }
    It 'leaves backups it did not name (legacy-*) untouched' {
        $null = Invoke-BackupPrune -BackupsDir $bd
        @(Get-ChildItem (Join-Path $bd 'legacy-20261101-100000') | ForEach-Object Name | Sort-Object) | Should -Be @('hwinfo-telegraf-plugin.exe', 'telegraf.conf', 'telegraf.exe')
    }
    It 'does nothing when there are no backups yet' {
        @(Invoke-BackupPrune -BackupsDir (Join-Path $bd 'missing')).Count | Should -Be 0
    }
}

Describe 'Test-SafeRemovalPath' {
    $bad = @(
        @{ P = '' }, @{ P = 'C:\' }, @{ P = 'C:' }, @{ P = $env:SystemRoot }, @{ P = $env:ProgramFiles }, @{ P = $env:ProgramData },
        @{ P = $env:USERPROFILE }, @{ P = (Split-Path -Parent $env:USERPROFILE) }, @{ P = '\\server\share\x\y' }, @{ P = 'C:\Program Files\*' },
        @{ P = (Join-Path $env:SystemRoot 'System32\drivers') }
    )
    It 'refuses <P>' -TestCases $bad { param($P) Test-SafeRemovalPath -Path $P | Should -BeFalse }
    It 'accepts a project folder' { Test-SafeRemovalPath -Path (Join-Path $env:ProgramFiles 'wintelefluxana\telegraf') | Should -BeTrue }
    It 'enforces -Under' {
        $root = Join-Path $env:ProgramData 'wintelefluxana'
        Test-SafeRemovalPath -Path (Join-Path $root 'telegraf') -Under $root | Should -BeTrue
        Test-SafeRemovalPath -Path (Join-Path $env:ProgramData 'Other\x') -Under $root | Should -BeFalse
        Test-SafeRemovalPath -Path ($root + '-evil\x') -Under $root | Should -BeFalse
        Test-SafeRemovalPath -Path (Join-Path $root '..\Other\x') -Under $root | Should -BeFalse
    }
}

Describe 'Install manifest' {
    It 'round-trips and carries no secrets' {
        $d = New-TestDirectory 'man'
        $p = Join-Path $d 'install-manifest.json'
        $m = New-WtfManifest -Mode remote -Paths @{ installDir = 'C:\x'; dataDir = 'C:\y' } -Services @([ordered]@{ name = 'wintelefluxana-telegraf'; binary = 'C:\x\telegraf.exe' }) `
            -Settings @{ influxUrl = 'http://h:8086'; username = 'u' }
        Write-WtfManifest -Manifest $m -Path $p -SkipAcl
        $r = Read-WtfManifest -Path $p
        $r.product | Should -Be 'wintelefluxana'
        $r.services[0].name | Should -Be 'wintelefluxana-telegraf'
        # PowerShell 7's ConvertFrom-Json turns ISO dates into DateTime; Windows PowerShell keeps the string.
        if ($r.updatedAt -is [datetime]) { $r.updatedAt.Kind | Should -Be 'Utc' } else { $r.updatedAt | Should -Match 'Z$|[+-]\d\d:\d\d$' }
    }
    It 'refuses to write a credential field' {
        $d = New-TestDirectory 'man2'
        $m = New-WtfManifest -Settings @{ password = 'x' }
        { Write-WtfManifest -Manifest $m -Path (Join-Path $d 'm.json') -SkipAcl } | Should -Throw
    }
    It 'refuses a manifest from a newer schema' {
        $d = New-TestDirectory 'man3'
        $p = Join-Path $d 'm.json'
        Set-Content -LiteralPath $p -Value '{"schemaVersion": 999, "product": "wintelefluxana"}'
        { Read-WtfManifest -Path $p } | Should -Throw
    }
}

Describe 'Hardware profiles' {
    BeforeDiscovery { $profiles = @(Get-ChildItem (Join-Path (Split-Path -Parent $PSScriptRoot) 'tests\fixtures\profiles') -Filter *.json | ForEach-Object { @{ Path = $_.FullName; Name = $_.Name } }) }
    It '<Name> loads, migrates to the current schema and validates' -TestCases $profiles {
        param($Path)
        $p = Read-HardwareProfile -Path $Path
        $p.SchemaVersion | Should -Be 1
        @(Test-HardwareProfile $p).Count | Should -Be 0
        @($p.Readings).Count | Should -BeGreaterThan 50
    }
    It 'rejects a profile without readings' {
        @(Test-HardwareProfile ([pscustomobject]@{ SchemaVersion = 1; ComputerName = 'X'; Readings = @() })).Count | Should -BeGreaterThan 0
    }
    It 'Protect-ProfileIdentity removes drive serials and the computer name' {
        $p = [pscustomobject]@{ SchemaVersion = 1; ComputerName = 'SECRET-PC'; Readings = @(
                [pscustomobject]@{ Sensor = 'S.M.A.R.T.: Samsung SSD 980 PRO 2TB (S9ZZ12345678X) [C:]'; Reading = 'Drive Temperature'; Field = 'temp' }
                [pscustomobject]@{ Sensor = 'CPU [#0]: AMD Ryzen'; Reading = 'Core 0'; Field = 'clock' }) }
        $j = Protect-ProfileIdentity -Profile $p | ConvertTo-Json -Depth 10
        $j | Should -Not -Match 'S9ZZ12345678X'
        $j | Should -Not -Match 'SECRET-PC'
        $j | Should -Match 'Samsung SSD 980 PRO 2TB \(SERIAL\) \[C:\]'
    }
    It 'ConvertTo-HardwareProfile is deterministic apart from the timestamp' {
        $r = @([pscustomobject]@{ SensorName = 'CPU [#0]: AMD Ryzen 7 9800X3D'; ReadingName = 'CPU (Tctl/Tdie)'; Type = 'temp'; Unit = 'C' }
               [pscustomobject]@{ SensorName = 'dGPU [#0]: NVIDIA GeForce RTX 5090'; ReadingName = 'GPU Temperature'; Type = 'temp'; Unit = 'C' })
        $a = ConvertTo-HardwareProfile -Readings $r -ComputerName X -SystemDrive C: -NvidiaSmiAvailable:$false | ConvertTo-Json -Depth 10
        $b = ConvertTo-HardwareProfile -Readings $r -ComputerName X -SystemDrive C: -NvidiaSmiAvailable:$false | ConvertTo-Json -Depth 10
        ($a -replace '"GeneratedAt":\s*"[^"]*"') | Should -BeExactly ($b -replace '"GeneratedAt":\s*"[^"]*"')
    }
}

Describe 'Dashboard links to a remote Grafana' {
    BeforeAll {
        # A fake web: path -> response, as Resolve-GrafanaRoot's -Get returns them.
        function New-FakeWeb([hashtable]$Map) {
            $seen = New-Object System.Collections.Generic.List[string]
            $get = { param($u) $seen.Add($u); if ($Map.ContainsKey($u)) { $Map[$u] } else { @{ Status = 404; Location = $null; Body = '' } } }.GetNewClosure()
            @{ Get = $get; Seen = $seen }
        }
        $script:Health = @{ Status = 200; Location = $null; Body = '{"database":"ok","version":"13.3.0"}' }
    }
    It 'finds the sub-path a proxy moved Grafana to (Home Assistant add-on: every path redirects to the ingress root)' {
        $ing = 'https://ha.lan:3000/api/hassio_ingress/abc123/'
        $w = New-FakeWeb @{ 'https://ha.lan:3000/api/health' = @{ Status = 302; Location = $ing; Body = '' }; "$($ing)api/health" = $script:Health }
        Resolve-GrafanaRoot -Url 'https://ha.lan:3000' -Get $w.Get | Should -Be 'https://ha.lan:3000/api/hassio_ingress/abc123'
        # A pasted dashboard link works too; so does a relative redirect.
        $w = New-FakeWeb @{ 'https://ha.lan:3000/api/health' = @{ Status = 302; Location = '/api/hassio_ingress/abc123/'; Body = '' }; "$($ing)api/health" = $script:Health }
        Resolve-GrafanaRoot -Url 'https://ha.lan:3000/d/wintelefluxana-gaming?orgId=1&from=now-6h' -Get $w.Get | Should -Be 'https://ha.lan:3000/api/hassio_ingress/abc123'
        $w.Seen[0] | Should -Be 'https://ha.lan:3000/api/health'
    }
    It 'keeps a plain Grafana address, and one under a sub-path, as they are' {
        $w = New-FakeWeb @{ 'http://grafana.lan:3000/api/health' = $script:Health }
        Resolve-GrafanaRoot -Url 'http://grafana.lan:3000/' -Get $w.Get | Should -Be 'http://grafana.lan:3000'
        $w = New-FakeWeb @{ 'https://nas.lan/grafana/api/health' = $script:Health }
        Resolve-GrafanaRoot -Url 'https://nas.lan/grafana/d/abc/name' -Get $w.Get | Should -Be 'https://nas.lan/grafana'
    }
    It 'returns nothing when no Grafana answers, redirects loop, or the address has a password in it' {
        (Resolve-GrafanaRoot -Url 'http://grafana.lan:3000' -Get (New-FakeWeb @{}).Get) | Should -BeNullOrEmpty
        $w = New-FakeWeb @{ 'http://grafana.lan:3000/api/health' = @{ Status = 200; Location = $null; Body = '<html>a router page</html>' } }
        (Resolve-GrafanaRoot -Url 'http://grafana.lan:3000' -Get $w.Get) | Should -BeNullOrEmpty
        $w = New-FakeWeb @{ 'http://a.lan/api/health' = @{ Status = 302; Location = 'http://a.lan/x/'; Body = '' }; 'http://a.lan/x/api/health' = @{ Status = 302; Location = 'http://a.lan/'; Body = '' } }
        (Resolve-GrafanaRoot -Url 'http://a.lan' -Get $w.Get) | Should -BeNullOrEmpty
        $w.Seen.Count | Should -Be 6 -Because 'at most 5 redirects are followed'
        { Resolve-GrafanaRoot -Url 'http://admin:pw@grafana.lan:3000' -Get (New-FakeWeb @{}).Get } | Should -Throw '*credentials*'
    }
    It 'the installer imports through the found root, and never builds a remote link from it' {
        $src = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\src\install.ps1'))
        # The import goes through the checked connection (New-GrafanaConnection finds the root), never the address as given.
        $src | Should -Match "import-dashboard\.ps1'\) -Connection \`$grafanaConn "
        $src | Should -Not -Match "import-dashboard\.ps1'\) -GrafanaUrl "
        $src | Should -Match 'New-GrafanaConnection -Url \$GrafanaUrl -Token \$GrafanaToken'
        # Remote links: only the one the user gave (a link built from the Grafana address broke the Home Assistant add-on).
        $src | Should -Match ([regex]::Escape('$grafanaBase = if ($stack) { "$($stack.GrafanaUrl)".TrimEnd(''/'') } else { $null }'))
        $src | Should -Match ([regex]::Escape('} elseif ($DashboardLink) { $dashLink = Protect-Url $DashboardLink }'))
        $src | Should -Not -Match 'dashboardUrl = \$\(if'      # with no output, Windows PowerShell 5.1 writes {} for $(if ...)
    }
}

Describe 'Faster upgrades: ZIP unpacking' {
    BeforeAll {
        Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
        function New-TestZip([string]$Path, [string[]]$Names) {
            $fs = [IO.File]::Open($Path, 'Create')
            $z = New-Object IO.Compression.ZipArchive($fs, [IO.Compression.ZipArchiveMode]::Create)
            foreach ($n in $Names) { $w = New-Object IO.StreamWriter($z.CreateEntry($n).Open()); $w.Write("content of $n"); $w.Dispose() }
            $z.Dispose(); $fs.Dispose()
        }
    }
    It 'unpacks a ZIP with folders' {
        $zip = Join-Path $TestDrive 'ok.zip'; New-TestZip $zip @('app/bin/app.exe', 'app/conf/defaults.ini', 'readme.txt')
        $x = Join-Path $TestDrive 'ok-x'
        Expand-WtfZip -Path $zip -Destination $x
        Get-Content (Join-Path $x 'app\bin\app.exe') -Raw | Should -Be 'content of app/bin/app.exe'
        (Get-ChildItem $x -Recurse -File).Count | Should -Be 3
    }
    It 'replaces what an earlier unpack left in the destination' {
        $zip = Join-Path $TestDrive 'again.zip'; New-TestZip $zip @('a.txt')
        $x = Join-Path $TestDrive 'again-x'; New-Item -ItemType Directory $x | Out-Null; Set-Content (Join-Path $x 'a.txt') 'old'
        Expand-WtfZip -Path $zip -Destination $x
        Get-Content (Join-Path $x 'a.txt') -Raw | Should -Be 'content of a.txt'
    }
    It 'refuses an entry that would land outside the destination, before writing anything' {
        $zip = Join-Path $TestDrive 'slip.zip'; New-TestZip $zip @('fine.txt', '../outside.txt')
        $x = Join-Path $TestDrive 'slip-x'
        { Expand-WtfZip -Path $zip -Destination $x } | Should -Throw '*outside*'
        Join-Path $TestDrive 'outside.txt' | Should -Not -Exist
        Join-Path $x 'fine.txt' | Should -Not -Exist
    }
}

Describe 'Windows PowerShell module path when started from PowerShell 7' {
    It 'drops PowerShell 7 folders, keeps Windows PowerShell and the rest, and adds its own once (case-insensitive)' {
        $p = 'C:\Users\u\Documents\PowerShell\Modules;C:\Program Files\PowerShell\Modules;c:\program files\windowsapps\microsoft.powershell_7.7.0.0_x64__8wekyb3d8bbwe\Modules;' +
             'C:\Program Files\PowerShell\7\Modules;C:\Users\u\Documents\WindowsPowerShell\Modules;C:\Program Files\WindowsPowerShell\Modules;C:\Tools\Modules;C:\WINDOWS\system32\WindowsPowerShell\v1.0\Modules'
        Get-WindowsPowerShellModulePath -Path $p -PowerShellHome 'C:\Windows\System32\WindowsPowerShell\v1.0' |
            Should -Be 'C:\Users\u\Documents\WindowsPowerShell\Modules;C:\Program Files\WindowsPowerShell\Modules;C:\Tools\Modules;C:\WINDOWS\system32\WindowsPowerShell\v1.0\Modules'
        Get-WindowsPowerShellModulePath -Path '' -PowerShellHome 'C:\Windows\System32\WindowsPowerShell\v1.0' | Should -Be 'C:\Windows\System32\WindowsPowerShell\v1.0\Modules'
    }
}

Describe 'The setup folder as the signed-in user sees it' {
    # The tray is not elevated and checks the folder before it starts anything from it (Find-TrayPathProblem). Up to 1.13.1
    # an install from the ZIP or a checkout left the setup folder, and a new install root, closed to Users: the check
    # failed, and with it Settings and Rescan, and with a closed root also Pause, benchmarks and exports.
    # Under ProgramData, whose parents the tray accepts; read with a token without administrators (Invoke-AsStandardUser).
    BeforeDiscovery { $script:isAdminD = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
    BeforeAll {
        Import-Module (Join-Path $script:Repo 'src\scripts\Tray.psm1') -Force
        function Get-TrayAnswer([string]$Path) { Invoke-AsStandardUser { try { "$(Find-TrayPathProblem -Path $Path)" } catch { "cannot check: $($_.Exception.Message)" } } }
        function Test-CanWrite([string]$Directory) { Invoke-AsStandardUser { try { [IO.File]::WriteAllText((Join-Path $Directory 'planted.ps1'), 'x'); $true } catch { $false } } }
    }
    BeforeEach {
        $script:root = Join-Path $env:ProgramData ('wtf-root-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $script:src = New-TestDirectory 'wtf-src'
        foreach ($f in 'install.ps1', 'VERSION') { [IO.File]::WriteAllText((Join-Path $src $f), '1.0.0') }
        [void][IO.Directory]::CreateDirectory((Join-Path $src 'scripts')); [IO.File]::WriteAllText((Join-Path $src 'scripts\a.psm1'), 'new')
    }
    AfterEach { foreach ($d in $root, $src) { if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force } } }
    It 'the token it is read with is refused what only administrators may read (the check below means something; needs admin)' -Skip:(-not $isAdminD) {
        New-ProtectedInstallDirectory -Path $root | Should -BeNullOrEmpty
        Get-TrayAnswer $root | Should -BeLike 'cannot check:*'
        Get-ChildItem -LiteralPath $root | Should -BeNullOrEmpty       # this process itself may
    }
    It 'after a first install from a download, the tray can check the setup folder and its own, and cannot change them (needs admin)' -Skip:(-not $isAdminD) {
        # As install.ps1 does: the program folder (and the root above it), the tray's folder, the setup copy.
        Initialize-InstallRoot -Path $root | Should -BeNullOrEmpty
        New-ProtectedInstallDirectory -Path (Join-Path $root 'telegraf') | Should -BeNullOrEmpty
        New-PublicReadDirectory -Path (Join-Path $root 'tray') | Should -BeNullOrEmpty
        $s = Update-SetupFolder -Source $src -InstallRoot $root
        Get-TrayAnswer $s.Directory | Should -BeNullOrEmpty
        Get-TrayAnswer (Join-Path $root 'tray') | Should -BeNullOrEmpty
        foreach ($d in $root, $s.Directory, (Join-Path $s.Directory 'scripts')) { Test-CanWrite $d | Should -BeFalse -Because $d }
        Get-TrayAnswer (Join-Path $root 'telegraf') | Should -BeLike 'cannot check:*' -Because 'the collector''s folder stays closed'
    }
    It 'an install 1.13.1 left closed is repaired by the next upgrade, run from <from> (needs admin)' -Skip:(-not $isAdminD) -TestCases @(
        @{ from = 'the setup folder itself' }, @{ from = 'a new get.ps1 download in the setup folder (inherits from the closed root)' }, @{ from = 'a download elsewhere' }
    ) {
        # As 1.13.1 left it: the root and the setup copy with administrators only.
        New-ProtectedInstallDirectory -Path (Join-Path $root 'telegraf') | Should -BeNullOrEmpty
        New-PublicReadDirectory -Path (Join-Path $root 'tray') | Should -BeNullOrEmpty
        $setup = Join-Path $root 'setup'
        if ($from -notlike 'a new get.ps1*') { New-ProtectedInstallDirectory -Path $setup | Should -BeNullOrEmpty } else { [void][IO.Directory]::CreateDirectory($setup) }
        Copy-Item (Join-Path $src '*') $setup -Recurse
        if ($from -notlike 'a new get.ps1*') { Set-Acl -LiteralPath $setup -AclObject (New-AdminOnlySecurity -Directory) }
        Get-TrayAnswer $setup | Should -Not -BeNullOrEmpty -Because 'that is the state being repaired'
        Get-TrayAnswer (Join-Path $root 'tray') | Should -BeLike 'cannot check:*'
        Initialize-InstallRoot -Path $root | Should -BeNullOrEmpty
        $s = Update-SetupFolder -Source $(if ($from -eq 'a download elsewhere') { $src } else { $setup }) -InstallRoot $root
        Complete-SetupFolderUpdate -Step $s -InstallRoot $root
        Get-TrayAnswer $setup | Should -BeNullOrEmpty
        Get-TrayAnswer (Join-Path $root 'tray') | Should -BeNullOrEmpty
        foreach ($d in $root, $setup) { Test-CanWrite $d | Should -BeFalse -Because $d }
        Get-TrayAnswer (Join-Path $root 'telegraf') | Should -BeLike 'cannot check:*'
    }
    It 'opening an existing install root opens nothing in it, and a root with other permissions is left as it is (needs admin)' -Skip:(-not $isAdminD) {
        # -InstallDir D:\Tools\telegraf makes D:\Tools the root, with someone's own files in it.
        New-ProtectedInstallDirectory -Path $root | Should -BeNullOrEmpty
        [IO.File]::WriteAllText((Join-Path $root 'mine.txt'), 'private'); [void][IO.Directory]::CreateDirectory((Join-Path $root 'other'))
        Initialize-InstallRoot -Path $root | Should -BeNullOrEmpty
        Invoke-AsStandardUser { try { [IO.File]::ReadAllText((Join-Path $root 'mine.txt')) } catch { 'refused' } } | Should -Be 'refused'
        Invoke-AsStandardUser { try { $null = [IO.Directory]::GetFiles((Join-Path $root 'other')); 'listed' } catch { 'refused' } } | Should -Be 'refused'
        $null = & icacls.exe $root /grant '*S-1-5-19:(OI)(CI)R' /Q      # someone gave another account access: not the installer's permissions any more
        $null = & icacls.exe $root /remove '*S-1-5-32-545' /Q
        $was = (Get-Acl -LiteralPath $root).Sddl
        Initialize-InstallRoot -Path $root | Should -BeNullOrEmpty
        (Get-Acl -LiteralPath $root).Sddl | Should -Be $was
    }
    It 'passwords in deploy\...\.env and files someone added are neither copied nor opened, and the tray still accepts the folder (needs admin)' -Skip:(-not $isAdminD) {
        foreach ($d in 'deploy\influxdb2', 'my-notes') { [void][IO.Directory]::CreateDirectory((Join-Path $src $d)) }
        $private = 'deploy\influxdb2\.env', 'my-notes\a.txt', 'keys.txt'
        foreach ($f in $private + 'deploy\influxdb2\.env.example') { [IO.File]::WriteAllText((Join-Path $src $f), 'PASSWORD=x') }
        New-PublicReadDirectory -Path $root | Should -BeNullOrEmpty
        $s = Update-SetupFolder -Source $src -InstallRoot $root
        foreach ($f in $private) { Test-Path (Join-Path $s.Directory $f) | Should -BeFalse -Because "$f is not part of a release" }
        Test-Path (Join-Path $s.Directory 'deploy\influxdb2\.env.example') | Should -BeTrue
        # Already in a setup folder that was closed until now: they stay closed when it is opened.
        $setup = $s.Directory
        foreach ($f in $private) { [void][IO.Directory]::CreateDirectory((Split-Path -Parent (Join-Path $setup $f))); [IO.File]::WriteAllText((Join-Path $setup $f), 'PASSWORD=x') }
        New-ProtectedInstallDirectory -Path $setup | Should -BeNullOrEmpty
        foreach ($i in @(Get-Item $setup) + @(Get-ChildItem $setup -Recurse -Force)) { Set-Acl -LiteralPath $i.FullName -AclObject (New-AdminOnlySecurity -Directory:$i.PSIsContainer) }
        (Update-SetupFolder -Source $setup -InstallRoot $root).Changed | Should -BeFalse
        Get-TrayAnswer $setup | Should -BeNullOrEmpty
        foreach ($f in $private) {
            Invoke-AsStandardUser { try { [IO.File]::ReadAllText((Join-Path $setup $f)) } catch { 'refused' } } | Should -Be 'refused' -Because $f
            Test-Path (Join-Path $setup $f) | Should -BeTrue
        }
        Invoke-AsStandardUser { [IO.File]::ReadAllText((Join-Path $setup 'scripts\a.psm1')) } | Should -Be 'new'
    }
    It 'the list of what a setup folder is made of matches what a release contains' {
        $build = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Repo 'tools\Build-Release.ps1'), [ref]$null, [ref]$null)
        $list = $build.Find({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and "$($n.Left)" -eq '$allow' }, $true)
        $allow = @($list.Right.FindAll({ param($n) $n -is [Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object Value)
        $allow.Count | Should -BeGreaterThan 5
        $top = @(git -C $script:Repo ls-files | Where-Object { $f = $_; @($allow | Where-Object { $f -match $_ }).Count } |
            ForEach-Object { ($_ -replace '^src/', '' -replace '^\.github/', '').Split('/')[0] }) + 'VERSION' | Sort-Object -Unique
        # The compiled packages are not tracked files: Build-Release.ps1 adds them with -AppDir and -CollectorDir.
        foreach ($p in 'AppDir', 'CollectorDir') { @($build.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) | Should -Contain $p }
        $top = @($top) + @('app', 'collector' | ForEach-Object { (Get-ProgramKind -Kind $_).Folder }) | Sort-Object -Unique
        $list = & (Get-Module Wtf.Common) { $script:PackageEntries }
        ($list | Sort-Object) -join ' ' | Should -Be ($top -join ' ')
    }
}

Describe 'Deleting a folder with a file in use (Remove-SafePath)' {
    BeforeEach {
        $script:base = New-TestDirectory 'wtf-inuse'; $script:dir = Join-Path $base 'app'
        [void][IO.Directory]::CreateDirectory($dir); $script:file = Join-Path $dir 'wintelefluxana.exe'; [IO.File]::WriteAllText($file, 'x')
    }
    AfterEach { Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue }
    It 'waits for one that is let go of, as a program that was just ended is' {
        $ready = Join-Path $base 'ready'
        $holder = Start-Job { $h = [IO.File]::Open($using:file, 'Open', 'Read', 'Read'); [IO.File]::WriteAllText($using:ready, ''); while (-not (Test-Path "$using:ready.tried")) { Start-Sleep -Milliseconds 50 }; $h.Dispose() }
        try {
            $until = [DateTime]::UtcNow.AddSeconds(60); while (-not (Test-Path $ready) -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 100 }
            { Remove-SafePath -Path $dir -Under @($base) -Tries 1 } | Should -Throw '*being used by another process*'
            [IO.File]::WriteAllText("$ready.tried", '')
            Remove-SafePath -Path $dir -Under @($base) -Tries 40
            Test-Path $dir | Should -BeFalse
        } finally { $holder | Stop-Job -PassThru | Remove-Job -Force }
    }
    It 'gives up with the reason when it stays in use' {
        $h = [IO.File]::Open($file, 'Open', 'Read', 'Read')
        try { { Remove-SafePath -Path $dir -Under @($base) -Tries 2 } | Should -Throw '*being used by another process*' } finally { $h.Dispose() }
        Test-Path $file | Should -BeTrue
    }
}

Describe 'Replacing a program that may still be in use (Wait-FileFree)' {
    BeforeAll {
        $script:exe = Join-Path $TestDrive 'waits.exe'
        Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\PING.EXE') $script:exe
        function Start-Waiting([int]$Seconds) { $p = Start-Process -FilePath $script:exe -ArgumentList '-n', ($Seconds + 1), '127.0.0.1' -WindowStyle Hidden -PassThru; Start-Sleep -Milliseconds 300; $p }
    }
    It 'waits for a program that is ending' {
        $p = Start-Waiting 2
        try { Wait-FileFree -Path $script:exe -TimeoutSec 20 | Should -BeNullOrEmpty; $p.HasExited | Should -BeTrue }
        finally { if (-not $p.HasExited) { $p.Kill(); $p.WaitForExit() } }
        { Copy-Item -LiteralPath $script:exe "$($script:exe).2"; Copy-Item -LiteralPath "$($script:exe).2" $script:exe -Force } | Should -Not -Throw
    }
    It 'names the program that keeps it in use, and leaves that alone' {
        $p = Start-Waiting 30
        try { Wait-FileFree -Path $script:exe -TimeoutSec 1 | Should -BeLike "*waits.exe is in use by waits.exe (process $($p.Id))*"; $p.HasExited | Should -BeFalse }
        finally { $p.Kill(); $p.WaitForExit() }
    }
    It 'says so when another program has the file open' {
        $path = Join-Path $TestDrive 'open.bin'; [IO.File]::WriteAllText($path, 'x'); $open = [IO.File]::Open($path, 'Open', 'Read', 'Read')
        try { Wait-FileFree -Path $path -TimeoutSec 1 | Should -BeLike '*open.bin is in use by another program*' } finally { $open.Dispose() }
        Wait-FileFree -Path $path -TimeoutSec 1 | Should -BeNullOrEmpty
    }
    It 'has nothing to wait for without the file' { Wait-FileFree -Path (Join-Path $TestDrive 'no\such.exe') -TimeoutSec 1 | Should -BeNullOrEmpty }
    It 'is asked by the installer before the first file is replaced' {
        $text = [IO.File]::ReadAllText((Join-Path (Get-RepoRoot) 'src\install.ps1'))
        $wait = $text.IndexOf('$why = Wait-FileFree -Path $f'); $wait | Should -BeGreaterThan $text.IndexOf('Stop-Service -Name $ServiceName')
        $wait | Should -BeLessThan $text.IndexOf("Copy-Item -LiteralPath (Join-Path `$bin 'telegraf.exe')")
    }
    It 'is not held up by the tests: they never run the installed Telegraf' {
        $t = Get-TestTelegraf
        if ($t) { $t | Should -Not -BeLike "$env:ProgramFiles\*" }
    }
}

Describe 'Whether a service that was just started stays up (Wait-ServiceRunning)' {
    BeforeAll {
        $script:log = Join-Path $TestDrive 'telegraf.log'
        function Write-Log([DateTime]$At, [string]$Text = 'I! [agent] Config: Interval:10s, Quiet:false') { [IO.File]::WriteAllText($script:log, "$($At.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')) $Text`n") }
        function Measure-Wait([int]$TimeoutSec = 3) {
            $c = [Diagnostics.Stopwatch]::StartNew()
            [pscustomobject]@{ Up = (Wait-ServiceRunning -Name 'test-svc' -LogPath $script:log -Since ([DateTime]::UtcNow) -TimeoutSec $TimeoutSec -SettleSec 0.5); Seconds = $c.Elapsed.TotalSeconds }
        }
    }
    It 'is done a moment after Telegraf has loaded its config' {
        Mock -ModuleName Wtf.Common Get-Service { [pscustomobject]@{ Status = 'Running' } }
        Write-Log ([DateTime]::UtcNow)
        $w = Measure-Wait 10; $w.Up | Should -BeTrue; $w.Seconds | Should -BeGreaterOrEqual 0.5; $w.Seconds | Should -BeLessThan 5
    }
    It 'waits the whole time without that line: none, one of an earlier start, or no log' {
        Mock -ModuleName Wtf.Common Get-Service { [pscustomobject]@{ Status = 'Running' } }
        Write-Log ([DateTime]::UtcNow.AddMinutes(-5)); $w = Measure-Wait 1; $w.Up | Should -BeTrue; $w.Seconds | Should -BeGreaterOrEqual 1
        Write-Log ([DateTime]::UtcNow) 'I! Starting Telegraf 1.40.4'; (Measure-Wait 1).Seconds | Should -BeGreaterOrEqual 1
        Remove-Item -LiteralPath $script:log; (Measure-Wait 1).Seconds | Should -BeGreaterOrEqual 1
    }
    It 'says at once that it stopped, also after its config was loaded' {
        $script:asked = 0
        Mock -ModuleName Wtf.Common Get-Service { $script:asked++; [pscustomobject]@{ Status = $(if ($script:asked -gt 1) { 'Stopped' } else { 'Running' }) } }
        Write-Log ([DateTime]::UtcNow)
        $w = Measure-Wait 10; $w.Up | Should -BeFalse; $w.Seconds | Should -BeLessThan 5
    }
    It 'says that a service that is gone does not run' {
        Mock -ModuleName Wtf.Common Get-Service { }
        (Measure-Wait 10).Up | Should -BeFalse
    }
}

Describe 'Setup folder for the tray' {
    BeforeDiscovery { $script:isAdminD = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
    BeforeEach {
        $script:root = Join-Path (New-TestDirectory 'wtf-setup') 'wintelefluxana'
        [void][IO.Directory]::CreateDirectory($root)
        $script:src = New-TestDirectory 'wtf-src'
        foreach ($f in 'install.ps1', 'VERSION') { [IO.File]::WriteAllText((Join-Path $src $f), 'new') }
        [void][IO.Directory]::CreateDirectory((Join-Path $src 'scripts')); [IO.File]::WriteAllText((Join-Path $src 'scripts\a.psm1'), 'new')
        [void][IO.Directory]::CreateDirectory((Join-Path $src 'output')); [IO.File]::WriteAllText((Join-Path $src 'output\telegraf.conf'), 'secret')
        [void][IO.Directory]::CreateDirectory((Join-Path $src '.git'))
    }
    AfterEach { Remove-Item -LiteralPath (Split-Path -Parent $root), $src -Recurse -Force -ErrorAction SilentlyContinue }
    It 'copies the compiled packages of the setup folder, and not the source code a checkout keeps in app (needs admin)' -Skip:(-not $isAdminD) {
        [void][IO.Directory]::CreateDirectory("$src\app\Wtf.App\obj"); [IO.File]::WriteAllText("$src\app\Wtf.App\Program.cs", 'code')
        $null = New-TestCollectorPackage -Dir "$src\collector"
        $s = Update-SetupFolder -Source $src -InstallRoot $root
        Test-Path (Join-Path $s.Directory 'app') | Should -BeFalse
        Test-CollectorPackage -Path (Join-Path $s.Directory 'collector') | Should -BeNullOrEmpty
        Remove-Item -LiteralPath "$src\app" -Recurse
        $null = New-TestCollectorPackage -Dir "$src\app" -Kind app
        $installed = New-TestCollectorPackage -Dir "$root\app" -Kind app
        $s = Update-SetupFolder -Source $src -InstallRoot $root -App $installed
        Test-CollectorPackage -Path (Join-Path $s.Directory 'app') -Kind app | Should -BeNullOrEmpty
    }
    It 'its app is the installed one that was checked, never the bytes in the source folder (needs admin)' -Skip:(-not $isAdminD) {
        # Settings starts it with administrator rights. The source's app was changed after the check, or -AppDir named another.
        $null = New-TestCollectorPackage -Dir "$src\app" -Kind app -Tag 'unchecked'
        $installed = New-TestCollectorPackage -Dir "$root\app" -Kind app -Tag 'checked'
        $s = Update-SetupFolder -Source $src -InstallRoot $root -App $installed
        Get-TestManifestSha256 (Join-Path $s.Directory 'app') app | Should -Be (Get-TestManifestSha256 $installed app)
        [IO.File]::ReadAllText((Join-Path $s.Directory 'app\wintelefluxana.exe')) | Should -Be 'exe checked'
        # No app in use: none in the copy. And a source without the package gets none either.
        Test-Path (Join-Path (Update-SetupFolder -Source $src -InstallRoot $root).Directory 'app') | Should -BeFalse
        Remove-Item -LiteralPath "$src\app" -Recurse
        Test-Path (Join-Path (Update-SetupFolder -Source $src -InstallRoot $root -App $installed).Directory 'app') | Should -BeFalse
    }
    It 'run from the setup folder itself: nothing changes' {
        $d = Join-Path $root 'setup'; [void][IO.Directory]::CreateDirectory($d)
        $s = Update-SetupFolder -Source $d -InstallRoot $root
        $s.Changed | Should -BeFalse; $s.Directory | Should -Be $d
    }
    It 'run from elsewhere: copies the package without output or hidden folders, admin-only; undo puts the old one back (needs admin)' -Skip:(-not $isAdminD) {
        $d = Join-Path $root 'setup'; [void][IO.Directory]::CreateDirectory($d)
        foreach ($f in 'install.ps1', 'VERSION') { [IO.File]::WriteAllText((Join-Path $d $f), 'old') }
        $s = Update-SetupFolder -Source $src -InstallRoot $root
        $s.Changed | Should -BeTrue
        [IO.File]::ReadAllText((Join-Path $d 'install.ps1')) | Should -Be 'new'
        Test-Path (Join-Path $d 'scripts\a.psm1') | Should -BeTrue
        Test-Path (Join-Path $d 'output') | Should -BeFalse
        Test-Path (Join-Path $d '.git') | Should -BeFalse
        Test-AdminOnlyAcl -Path $d -Explain | Should -BeNullOrEmpty
        Undo-SetupFolderUpdate -Step $s -InstallRoot $root
        [IO.File]::ReadAllText((Join-Path $d 'install.ps1')) | Should -Be 'old'
        @(Get-ChildItem $root -Directory | Where-Object Name -Match '^setup\.').Count | Should -Be 0
    }
    It 'completing deletes the old one; a folder that is not ours is never replaced (needs admin)' -Skip:(-not $isAdminD) {
        $d = Join-Path $root 'setup'; [void][IO.Directory]::CreateDirectory($d); foreach ($f in 'install.ps1', 'VERSION') { [IO.File]::WriteAllText((Join-Path $d $f), 'old') }
        $s = Update-SetupFolder -Source $src -InstallRoot $root
        Complete-SetupFolderUpdate -Step $s -InstallRoot $root
        @(Get-ChildItem $root -Directory | Where-Object Name -Match '^setup\.').Count | Should -Be 0
        Remove-Item $d -Recurse -Force; [void][IO.Directory]::CreateDirectory($d); [IO.File]::WriteAllText((Join-Path $d 'mine.txt'), 'keep')
        { Update-SetupFolder -Source $src -InstallRoot $root } | Should -Throw '*not an earlier wintelefluxana setup folder*'
        [IO.File]::ReadAllText((Join-Path $d 'mine.txt')) | Should -Be 'keep'
        @(Get-ChildItem $root -Directory | Where-Object Name -Match '^setup\.').Count | Should -Be 0
    }
    It 'after a killed run: a folder moved aside with none in its place is put back, leftovers removed (needs admin)' -Skip:(-not $isAdminD) {
        $old = Join-Path $root 'setup.old-0123abcd'; [void][IO.Directory]::CreateDirectory($old); foreach ($f in 'install.ps1', 'VERSION') { [IO.File]::WriteAllText((Join-Path $old $f), 'old') }
        [void][IO.Directory]::CreateDirectory((Join-Path $root 'setup.new-89abcdef'))
        $s = Update-SetupFolder -Source (Join-Path $root 'setup') -InstallRoot $root
        $s.Changed | Should -BeFalse
        [IO.File]::ReadAllText((Join-Path $root 'setup\install.ps1')) | Should -Be 'old'
        @(Get-ChildItem $root -Directory | Where-Object Name -Match '^setup\.').Count | Should -Be 0
    }
}
