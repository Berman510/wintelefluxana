# How the 2.0 app's tray starts (src/scripts/AppStartup.psm1): the startup entry, the Start menu entry, and the start after
# an install. The registry is Pester's throw-away key, the shortcut is in TestDrive, and no scheduled task is made: how
# install.ps1 uses them on a real PC is tested by tests/Invoke-Lifecycle.ps1.

BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\Uninstall.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\AppStartup.psm1') -Force
    $script:Exe = 'C:\Program Files\wintelefluxana\app\wintelefluxana.exe'
    $script:Command = "`"$script:Exe`" tray --startup"
    $script:Me = 'S-1-5-21-1-2-3-1001'; $script:Other = 'S-1-5-21-1-2-3-1002'
}

Describe 'The startup entry' {
    BeforeEach {
        $script:Hives = (Get-Item 'TestRegistry:\').Name -replace '^HKEY_CURRENT_USER\\', ''
        foreach ($h in 'pc', $Me) { foreach ($k in 'Run', 'Explorer\StartupApproved\Run') { $null = New-Item -Path "TestRegistry:\$h\SOFTWARE\Microsoft\Windows\CurrentVersion\$k" -Force } }
        Mock Open-StartupHive -ModuleName AppStartup { [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("$script:Hives\$(if ($Sid) { $Sid } else { 'pc' })", $true) }
        function Get-Value([string]$Hive, [string]$Key) { (Get-Item "TestRegistry:\$Hive\SOFTWARE\Microsoft\Windows\CurrentVersion\$Key").GetValue('wintelefluxana') }
        function Set-Value([string]$Hive, [string]$Key, $Value) { $null = New-ItemProperty -Path "TestRegistry:\$Hive\SOFTWARE\Microsoft\Windows\CurrentVersion\$Key" -Name wintelefluxana -Value $Value -Force }
        $script:Off = [byte[]](3, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8); $script:On = [byte[]](2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    }
    It 'starts this install''s app with tray --startup, and is read back' {
        Set-StartupEntry -Executable $Exe
        Get-Value pc Run | Should -BeExactly $Command
        $s = Get-StartupState -UserSid $Me
        $s.Command | Should -BeExactly $Command; $s.Executable | Should -Be $Exe; $s.Disabled | Should -BeFalse
        Remove-StartupEntry
        (Get-StartupState).Command | Should -Be ''; (Get-StartupState).Executable | Should -BeNullOrEmpty
        { Remove-StartupEntry } | Should -Not -Throw
    }
    It 'is in the 64-bit view of the PC''s registry, which every account''s sign-in reads' {
        $text = [IO.File]::ReadAllText((Join-Path $Repo 'src\scripts\AppStartup.psm1'))
        $text | Should -Match "OpenBaseKey\('LocalMachine', 'Registry64'\)"
        $text | Should -Match "RunKey = 'SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Run'"
        $text | Should -Match "ApprovedKey = 'SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Explorer\\StartupApproved\\Run'"
    }
    It 'says when it was turned off in Task Manager, for the PC or for the tray''s user' {
        Set-StartupEntry -Executable $Exe
        Set-Value pc 'Explorer\StartupApproved\Run' $On; (Get-StartupState -UserSid $Me).Disabled | Should -BeFalse
        Set-Value $Me 'Explorer\StartupApproved\Run' $Off; (Get-StartupState -UserSid $Me).Disabled | Should -BeTrue
        (Get-StartupState).Disabled | Should -BeFalse -Because 'another person''s choice is theirs'
        (Get-StartupState -UserSid $Other).Disabled | Should -BeFalse -Because 'somebody who is not signed in cannot be looked up'
        Set-Value pc 'Explorer\StartupApproved\Run' $Off; (Get-StartupState).Disabled | Should -BeTrue
        Clear-StartupDisabled -UserSid $Me
        (Get-StartupState -UserSid $Me).Disabled | Should -BeFalse
        Get-Value $Me 'Explorer\StartupApproved\Run' | Should -BeNullOrEmpty
    }
    It 'a rollback puts back exactly what was there: <Name>' -ForEach @(@{ Name = 'an entry that was turned off'; Before = $true }, @{ Name = 'nothing'; Before = $false }) {
        if ($Before) { Set-Value pc Run '"C:\old\app\wintelefluxana.exe" tray --startup'; Set-Value $Me 'Explorer\StartupApproved\Run' $Off }
        $was = Get-StartupState -UserSid $Me
        Set-StartupEntry -Executable $Exe; Clear-StartupDisabled -UserSid $Me
        Restore-StartupState -State $was
        if ($Before) { Get-Value pc Run | Should -BeExactly '"C:\old\app\wintelefluxana.exe" tray --startup'; (Get-Value $Me 'Explorer\StartupApproved\Run') -join ',' | Should -Be ($Off -join ',') }
        else { Get-Value pc Run | Should -BeNullOrEmpty; Get-Value $Me 'Explorer\StartupApproved\Run' | Should -BeNullOrEmpty }
        Get-Value pc 'Explorer\StartupApproved\Run' | Should -BeNullOrEmpty
    }
    It 'is ours only when it starts this install''s program: <Value>' -ForEach @(
        @{ Value = '"C:\Program Files\wintelefluxana\app\wintelefluxana.exe" tray --startup'; Ours = $true }
        @{ Value = '"C:\PROGRAM FILES\wintelefluxana\app\WINTELEFLUXANA.exe"'; Ours = $true }
        @{ Value = '"D:\other\app\wintelefluxana.exe" tray --startup'; Ours = $false }
        @{ Value = '"C:\Program Files\wintelefluxana\app\wintelefluxana.exe.bat"'; Ours = $false }
        @{ Value = 'cmd.exe /c "C:\Program Files\wintelefluxana\app\wintelefluxana.exe"'; Ours = $false }
        @{ Value = '"unfinished'; Ours = $false }
    ) {
        Set-Value pc Run $Value
        $o = Get-StartupOwnership -Own $Exe -ShortcutPath (Join-Path $TestDrive 'none.lnk')
        $o.Entry | Should -Be $Ours; @($o.Foreign).Count | Should -Be $(if ($Ours) { 0 } else { 1 })
        if (-not $Ours) { $o.Foreign[0] | Should -BeLike "*startup entry*$Value*" }
        (Get-StartupOwnership -Own $null -ShortcutPath (Join-Path $TestDrive 'none.lnk')).Entry | Should -BeFalse -Because 'an install without the app owns no entry'
    }
    It 'what the settings window is told: <Want> (<Name>)' -ForEach @(
        @{ Name = 'the entry is there'; Entry = $true; Want = 'on' }
        @{ Name = 'turned off in Task Manager'; Entry = $true; Disabled = $true; Want = 'disabled' }
        @{ Name = 'no entry'; Want = 'off' }
        @{ Name = 'no tray'; Entry = $true; NoTray = $true; Want = 'off' }
        @{ Name = 'the task of an earlier version'; Task = 'Ready'; Want = 'on' }
        @{ Name = 'that task, turned off'; Task = 'Disabled'; Want = 'off' }
        @{ Name = 'another program''s entry'; Foreign = $true; Want = 'off' }
    ) {
        if ($Entry) { Set-StartupEntry -Executable $Exe }
        if ($Foreign) { Set-Value pc Run '"D:\x\wintelefluxana.exe"' }
        if ($Disabled) { Set-Value $Me 'Explorer\StartupApproved\Run' $Off }
        $state = $Task
        Mock Get-ScheduledTask -ModuleName AppStartup { [pscustomobject]@{ State = $state } }.GetNewClosure()
        $m = [pscustomobject]@{ settings = [pscustomobject]@{ tray = -not $NoTray }; paths = [pscustomobject]@{ appDir = (Split-Path -Parent $Exe) }; scheduledTasks = @(if ($Task) { 'wintelefluxana-tray' }) }
        Get-TrayStartupChoice -Manifest $m -UserSid $Me | Should -Be $Want
        Get-TrayStartupChoice -Manifest $null | Should -Be 'off'
    }
}

Describe 'The Start menu entry' {
    BeforeEach { $script:Link = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).lnk"; $script:Here = Join-Path $env:SystemRoot 'System32\where.exe' }
    It 'opens the app, and does not keep its folder in use' {
        Get-StartMenuEntry -Path $Link | Should -BeNullOrEmpty
        Set-StartMenuEntry -Path $Link -Executable $Here
        $e = Get-StartMenuEntry -Path $Link
        $e.Target | Should -Be $Here; $e.Arguments | Should -BeExactly 'open'
        $s = (New-Object -ComObject WScript.Shell).CreateShortcut($Link)
        $s.WorkingDirectory | Should -Be ([Environment]::GetFolderPath('System'))
    }
    It 'a rollback puts back the earlier file byte for byte, or none' {
        Set-StartMenuEntry -Path $Link -Executable $Here
        Restore-StartMenuEntry -Path $Link -Entry $null; $Link | Should -Not -Exist
        $s = (New-Object -ComObject WScript.Shell).CreateShortcut($Link); $s.TargetPath = Join-Path $env:SystemRoot 'notepad.exe'; $s.Save()
        $bytes = [IO.File]::ReadAllBytes($Link); $was = Get-StartMenuEntry -Path $Link
        Set-StartMenuEntry -Path $Link -Executable $Here
        Restore-StartMenuEntry -Path $Link -Entry $was
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($Link)) | Should -BeExactly ([Convert]::ToBase64String($bytes))
    }
    It 'is ours only when it starts this install''s program; one that cannot be read is not' {
        Mock Get-StartupState -ModuleName AppStartup { [pscustomobject]@{ Command = ''; Executable = $null } }
        Set-StartMenuEntry -Path $Link -Executable $Here
        (Get-StartupOwnership -Own $Here -ShortcutPath $Link).Shortcut | Should -BeTrue
        $o = Get-StartupOwnership -Own $Exe -ShortcutPath $Link
        $o.Shortcut | Should -BeFalse; $o.Foreign[0] | Should -BeLike "*$Link*$Here*"
        [IO.File]::WriteAllText($Link, 'not a shortcut')
        (Get-StartupOwnership -Own $Here -ShortcutPath $Link).Shortcut | Should -BeFalse
    }
    It 'a PC whose Start menu folder is not known gets none' {
        Get-StartMenuEntry -Path '' | Should -BeNullOrEmpty
        Get-StartMenuPath | Should -Match '(\\wintelefluxana\.lnk$|^$)'
    }
}

Describe 'Starting the tray after an install' {
    BeforeAll {
        # A desktop of two people. What runs is $Trays (session ids); $Start says what a start does: a list, one entry for each.
        #  runs: the tray is there; dies: it is gone a moment later; nothing: Windows accepted the start and nothing came of it; fails: refused
        function Set-Desktop([string[]]$Start = @('runs'), $Users) {
            $script:Trays = New-Object Collections.Generic.List[int]; $script:Starts = New-Object Collections.Queue; foreach ($s in $Start) { $script:Starts.Enqueue($s) }
            $script:Dying = New-Object Collections.Generic.List[int]; $script:Tasks = New-Object Collections.Generic.List[object]; $script:Made = New-Object Collections.Generic.List[object]; $script:Calls = New-Object Collections.Generic.List[string]
            $script:Users = if ($PSBoundParameters.ContainsKey('Users')) { $Users } else { @([pscustomobject]@{ Sid = $Me; Name = 'PC\me'; SessionId = 1 }) }
        }
        $script:Both = @([pscustomobject]@{ Sid = 'S-1-5-21-1-2-3-1001'; Name = 'PC\me'; SessionId = 1 }, [pscustomobject]@{ Sid = 'S-1-5-21-1-2-3-1002'; Name = 'PC\other'; SessionId = 2 })
        function Invoke-Start([hashtable]$With) { $r = Start-InstalledTray @With -TrayDir 'C:\t' -AppDir 'C:\a' -WaitSec 0 -SettleSec 1; $r }
    }
    BeforeEach {
        Mock Get-DesktopUser -ModuleName AppStartup { $script:Users }
        Mock Get-TrayProcess -ModuleName AppStartup { foreach ($s in $script:Trays) { [pscustomobject]@{ Id = 100 + $s; SessionId = $s } } }
        Mock Start-Sleep -ModuleName AppStartup { foreach ($s in $script:Dying) { [void]$script:Trays.Remove($s) }; $script:Dying.Clear() } -ParameterFilter { $Seconds }
        Mock Register-ScheduledTask -ModuleName AppStartup { $t = [pscustomobject]@{ TaskName = $TaskName; Task = $InputObject; Actions = $InputObject.Actions }; $script:Tasks.Add($t); $script:Made.Add($t) }
        Mock Get-ScheduledTask -ModuleName AppStartup { $script:Tasks | Where-Object { $_.TaskName -like $TaskName } }
        Mock Unregister-ScheduledTask -ModuleName AppStartup { $script:Calls.Add("remove $TaskName"); foreach ($t in @($script:Tasks | Where-Object { $_.TaskName -eq $TaskName })) { [void]$script:Tasks.Remove($t) } }
        Mock Stop-ScheduledTask -ModuleName AppStartup { $script:Calls.Add("stop $TaskName") }
        Mock Start-ScheduledTask -ModuleName AppStartup {
            $script:Calls.Add("start $TaskName")
            $made = $script:Tasks | Where-Object { $_.TaskName -eq $TaskName -and $_.PSObject.Properties['Task'] }
            $session = if ($made) { ($script:Users | Where-Object Sid -eq $made.Task.Principal.UserId).SessionId } else { 1 }
            switch ($script:Starts.Dequeue()) { 'runs' { $script:Trays.Add($session) } 'dies' { $script:Trays.Add($session); $script:Dying.Add($session) } 'fails' { throw 'The operator or administrator has refused the request.' } }
        }
    }
    It 'runs the app as the signed-in person, not as administrator, and leaves no scheduled task behind' {
        Set-Desktop
        $r = Invoke-Start @{ Executable = $Exe; UserSid = $Me }
        $r.Running | Should -Be @('PC\me'); $r.Missing.Count | Should -Be 0; $r.Problem | Should -Be ''
        $Made.Count | Should -Be 1; $Tasks.Count | Should -Be 0
        $t = $Made[0].Task
        $t.Principal.UserId | Should -Be $Me; "$($t.Principal.LogonType)" | Should -Be 'Interactive'; "$($t.Principal.RunLevel)" | Should -Be 'Limited'
        $t.Actions[0].Execute | Should -Be $Exe; $t.Actions[0].Arguments | Should -BeExactly 'tray'
        # Never due by itself, and Windows deletes it when this process is killed before it can.
        [datetime]$t.Triggers[0].StartBoundary | Should -BeLessThan (Get-Date); $end = [datetime]$t.Triggers[0].EndBoundary
        $end | Should -BeGreaterThan (Get-Date); $end | Should -BeLessThan (Get-Date).AddMinutes(10)
        $t.Settings.DeleteExpiredTaskAfter | Should -Be 'PT1M'; $t.Settings.ExecutionTimeLimit | Should -Be 'PT0S'
    }
    It 'tries once more, and reports what is true: <Name>' -ForEach @(
        @{ Name = 'the start came to nothing'; Start = 'nothing', 'runs'; Runs = $true }
        @{ Name = 'the tray ended a few seconds later'; Start = 'dies', 'runs'; Runs = $true }
        @{ Name = 'Windows refused the first start'; Start = 'fails', 'runs'; Runs = $true }
        @{ Name = 'accepted twice, and no tray'; Start = 'nothing', 'nothing'; Runs = $false }
        @{ Name = 'ended both times'; Start = 'dies', 'dies'; Runs = $false }
        @{ Name = 'refused twice'; Start = 'fails', 'fails'; Runs = $false; Problem = 'has refused the request' }
    ) {
        Set-Desktop -Start $Start
        $r = Invoke-Start @{ Executable = $Exe; UserSid = $Me }
        $Made.Count | Should -Be 2; $Tasks.Count | Should -Be 0 -Because 'the temporary task goes, whatever happened'
        @($r.Running).Count | Should -Be $(if ($Runs) { 1 } else { 0 }); @($r.Missing).Count | Should -Be $(if ($Runs) { 0 } else { 1 })
        $text = Get-TrayStartText -Result $r -Startup on
        $text.Ok | Should -Be $Runs
        if ($Runs) { $text.Text | Should -Match '^The tray is running for PC\\me'; $r.Problem | Should -Be '' }
        else { $text.Text | Should -Match 'did not stay running for PC\\me'; $text.Text | Should -Match 'at the next sign-in, or from the Start menu'; $text.Text | Should -Not -Match 'is running'; $r.Problem | Should -Match "$Problem" }
    }
    It 'nobody it is for is signed in: nothing is tried, and it says so' {
        Set-Desktop -Users @()
        $r = Invoke-Start @{ Executable = $Exe; Everyone = $true }
        $r.Nobody | Should -BeTrue; $Made.Count | Should -Be 0
        (Get-TrayStartText -Result $r -Startup on).Text | Should -Match 'was not started: nobody it is for is signed in\. It starts at the next sign-in'
        Set-Desktop -Users @($Both[1])
        (Invoke-Start @{ Executable = $Exe; UserSid = $Me }).Nobody | Should -BeTrue -Because 'somebody else''s desktop gets no tray'
    }
    It 'everyone''s tray starts in each session; else its user''s, and one that ran before' {
        Set-Desktop -Start 'runs', 'runs' -Users $Both
        (Invoke-Start @{ Executable = $Exe; Everyone = $true }).Running | Should -Be @('PC\me', 'PC\other')
        @($Made | ForEach-Object { $_.Task.Principal.UserId }) | Should -Be @($Me, $Other)
        Set-Desktop -Users $Both
        (Invoke-Start @{ Executable = $Exe; SessionId = 2 }).Running | Should -Be @('PC\other')
        Set-Desktop -Start 'runs', 'nothing', 'nothing' -Users $Both
        $r = Invoke-Start @{ Executable = $Exe; Everyone = $true }
        $r.Running | Should -Be @('PC\me'); $r.Missing | Should -Be @('PC\other')
        (Get-TrayStartText -Result $r -Startup on).Ok | Should -BeFalse
    }
    It 'a tray that still runs is not started a second time' {
        Set-Desktop; $Trays.Add(1)
        (Invoke-Start @{ Executable = $Exe; SessionId = 1 }).Running | Should -Be @('PC\me'); $Made.Count | Should -Be 0
    }
    It 'the PowerShell tray starts by its own task, which is ended first: a start while it counts as running is ignored' {
        Set-Desktop -Start 'nothing', 'runs'
        (Invoke-Start @{ TaskName = 'wintelefluxana-tray'; UserSid = $Me }).Running | Should -Be @('PC\me')
        $Calls | Should -Be @('stop wintelefluxana-tray', 'start wintelefluxana-tray', 'stop wintelefluxana-tray', 'start wintelefluxana-tray')
        $Made.Count | Should -Be 0
    }
    It 'removes what a killed run left, and no other task of that name' {
        Set-Desktop
        $Tasks.Add([pscustomobject]@{ TaskName = 'wintelefluxana-tray-start-0000aaaa'; Actions = @([pscustomobject]@{ Execute = $Exe; Arguments = 'tray' }) })
        $Tasks.Add([pscustomobject]@{ TaskName = 'wintelefluxana-tray-start-notours'; Actions = @([pscustomobject]@{ Execute = 'C:\x\y.exe'; Arguments = '' }) })
        $null = Invoke-Start @{ Executable = $Exe; UserSid = $Me }
        @($Tasks | ForEach-Object TaskName) | Should -Be @('wintelefluxana-tray-start-notours')
    }
    It 'what is said without a start: <Startup>, app <App>' -ForEach @(
        @{ Startup = 'off'; App = $true; Want = 'Start with Windows is off\. It starts from the Start menu' }
        @{ Startup = 'disabled'; App = $true; Want = 'turned off in Task Manager \(Startup apps\)\. It starts from the Start menu' }
        @{ Startup = 'off'; App = $false; Want = 'does not start by itself' }
    ) {
        $t = Get-TrayStartText -Result $null -Startup $Startup -App $App
        $t.Ok | Should -BeTrue; $t.Text | Should -Match $Want; $t.Text | Should -Not -Match 'running|next sign-in'
    }
}
