# How the 2.0 app's tray starts (docs/sensor-choices.md, "Starting with Windows"): the PC's startup entry, the entry in the
# Start menu, and the start right after an install. install.ps1 decides what should be there and keeps what these functions
# saved for its rollback; uninstall.ps1 and Invoke-Setup.ps1 use the same functions.
#
# Ownership: a value or a shortcut with our name is ours only when it starts this install's own program. Anything else is
# never overwritten and never removed.

Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')      # Get-TrayProcess
Import-Module (Join-Path $PSScriptRoot 'Uninstall.psm1')       # Get-ServiceExecutablePath, Get-TaskActionTarget

$script:Name = 'wintelefluxana'
$script:RunKey = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
# Where Task Manager (Startup apps) keeps what was turned off: for the PC, or for one person.
$script:ApprovedKey = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run'
$script:StartTask = 'wintelefluxana-tray-start'

# ------------------------------------------------------------------ the startup entry
function Open-StartupHive([string]$Sid) {
    <# The PC's part of the registry, or that of one person ($null while it is not loaded). The 64-bit view, also from a 32-bit PowerShell. #>
    if (-not $Sid) { return [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', 'Registry64') }
    $users = [Microsoft.Win32.RegistryKey]::OpenBaseKey('Users', 'Registry64')
    try { $users.OpenSubKey($Sid) } finally { $users.Dispose() }
}

function Read-StartupValue([string]$Sid, [string]$Key) {
    <# Our value under a key: Sid, Key, Value and Kind; Value is $null when there is none. #>
    $r = [pscustomobject]@{ Sid = $Sid; Key = $Key; Value = $null; Kind = $null }
    $hive = Open-StartupHive $Sid
    if (-not $hive) { return $r }
    try {
        $k = $hive.OpenSubKey($Key)
        if ($k) { try { if ($k.GetValueNames() -contains $script:Name) { $r.Value = $k.GetValue($script:Name, $null, 'DoNotExpandEnvironmentNames'); $r.Kind = $k.GetValueKind($script:Name) } } finally { $k.Dispose() } }
    } finally { $hive.Dispose() }
    $r
}

function Write-StartupValue($Saved) {
    <# Makes our value what Read-StartupValue returned: also gone, when there was none. #>
    $hive = Open-StartupHive $Saved.Sid
    if (-not $hive) { return }            # that person signed out: their part of the registry is not there to change
    try {
        $k = $hive.OpenSubKey($Saved.Key, $true)
        if (-not $k) { if ($null -ne $Saved.Value) { throw "the registry key $($Saved.Key) is missing" }; return }
        try { if ($null -eq $Saved.Value) { $k.DeleteValue($script:Name, $false) } else { $k.SetValue($script:Name, $Saved.Value, $Saved.Kind) } } finally { $k.Dispose() }
    } finally { $hive.Dispose() }
}

function Get-StartupState {
    <#
    The startup entry as it is. Command and Executable: what it starts ('' and $null without one). Disabled: someone turned
    it off in Task Manager, for the PC or for one of -UserSid (only a person who is signed in can be looked up). Values:
    everything read, for Restore-StartupState.
    #>
    param([string[]]$UserSid = @())
    $values = @(Read-StartupValue '' $script:RunKey; foreach ($sid in @('') + @($UserSid | Where-Object { $_ -match '^S-1-' } | Select-Object -Unique)) { Read-StartupValue $sid $script:ApprovedKey })
    $command = "$($values[0].Value)"
    # The first byte: 2 and 6 are on, 3 and 7 off.
    $off = @($values | Select-Object -Skip 1 | Where-Object { $_.Value -is [byte[]] -and $_.Value.Length -and ($_.Value[0] -band 1) })
    [pscustomobject]@{ Command = $command; Executable = $(if ($command) { Get-ServiceExecutablePath $command }); Disabled = [bool]$off.Count; Values = $values }
}

function Get-StartupCommand { param([Parameter(Mandatory)][string]$Executable) "`"$Executable`" tray --startup" }

function Test-OwnExecutable {
    <# Whether a program is one of ours: -Own, full paths ('' and $null among them never match). #>
    param([AllowNull()][AllowEmptyString()][string]$Path, [AllowNull()][string[]]$Own)
    [bool]($Path -and @($Own | Where-Object { $_ -and [IO.Path]::GetFullPath($_) -ieq $Path }).Count)
}

function Set-StartupEntry {
    <# Makes the PC's startup entry start -Executable's tray at each sign-in. The caller has checked that an existing entry is ours. #>
    param([Parameter(Mandatory)][string]$Executable)
    Write-StartupValue ([pscustomobject]@{ Sid = ''; Key = $script:RunKey; Value = (Get-StartupCommand -Executable $Executable); Kind = [Microsoft.Win32.RegistryValueKind]::String })
}

function Remove-StartupEntry { Write-StartupValue ([pscustomobject]@{ Sid = ''; Key = $script:RunKey; Value = $null; Kind = $null }) }

function Clear-StartupDisabled {
    <# Forgets that the entry was turned off in Task Manager: it was asked for again, or is gone. For the PC and for -UserSid. #>
    param([string[]]$UserSid = @())
    foreach ($sid in @('') + @($UserSid | Where-Object { $_ -match '^S-1-' } | Select-Object -Unique)) { Write-StartupValue ([pscustomobject]@{ Sid = $sid; Key = $script:ApprovedKey; Value = $null; Kind = $null }) }
}

function Restore-StartupState {
    <# Puts back everything Get-StartupState read. #>
    param([Parameter(Mandatory)]$State)
    foreach ($v in $State.Values) { Write-StartupValue $v }
}

# ------------------------------------------------------------------ the Start menu
function Get-StartMenuPath {
    <# Our entry in the Start menu of every user ('' when Windows names no such folder). #>
    $folder = [Environment]::GetFolderPath('CommonPrograms')
    if ($folder) { Join-Path $folder "$($script:Name).lnk" } else { '' }
}

function Get-StartMenuEntry {
    <# The shortcut at -Path ($null: none): Target (its program, '' when it cannot be read), Arguments, and Bytes for Restore-StartMenuEntry. #>
    param([string]$Path = (Get-StartMenuPath))
    if (-not $Path -or -not [IO.File]::Exists($Path)) { return $null }
    $r = [pscustomobject]@{ Target = ''; Arguments = ''; Bytes = [IO.File]::ReadAllBytes($Path) }
    $shell = New-Object -ComObject WScript.Shell
    try { $l = $shell.CreateShortcut($Path); $r.Target = "$($l.TargetPath)"; $r.Arguments = "$($l.Arguments)" }
    catch { Write-Verbose "Not a readable shortcut: $Path ($($_.Exception.Message))" }
    finally { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell) }
    $r
}

function Set-StartMenuEntry {
    <# Writes the shortcut that opens the app (its tray and settings), and reads it back. The caller has checked that an existing one is ours. #>
    param([string]$Path = (Get-StartMenuPath), [Parameter(Mandatory)][string]$Executable)
    $shell = New-Object -ComObject WScript.Shell
    try {
        $l = $shell.CreateShortcut($Path)
        $l.TargetPath = $Executable; $l.Arguments = 'open'; $l.Description = 'wintelefluxana: tray icon and settings'
        # Not the app's own folder: Windows does not rename a folder that is some program's current one, and an upgrade renames it.
        $l.WorkingDirectory = [Environment]::GetFolderPath('System')
        $l.IconLocation = "$Executable,0"
        $l.Save()
    } finally { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell) }
    $now = Get-StartMenuEntry -Path $Path
    if (-not $now -or $now.Target -ine $Executable) { throw "Windows did not keep $Executable as the program of $Path" }
}

function Restore-StartMenuEntry {
    <# Puts back the shortcut Get-StartMenuEntry read; -Entry $null: there was none. #>
    param([string]$Path = (Get-StartMenuPath), [AllowNull()]$Entry)
    if ($Entry) { [IO.File]::WriteAllBytes($Path, $Entry.Bytes) } elseif ([IO.File]::Exists($Path)) { [IO.File]::Delete($Path) }
}

# ------------------------------------------------------------------ what uninstall.ps1 and the settings window need
function Get-StartupOwnership {
    <#
    For the uninstaller: what of the startup entry and the Start menu shortcut is this install's (-Own: its programs), and
    a message for each that carries our name and starts something else.
    #>
    param([AllowNull()][string[]]$Own, [string]$ShortcutPath = (Get-StartMenuPath))
    $r = [pscustomobject]@{ Entry = $false; Shortcut = $false; Foreign = @() }
    $s = Get-StartupState
    if ($s.Command) { if (Test-OwnExecutable $s.Executable -Own $Own) { $r.Entry = $true } else { $r.Foreign += "the startup entry '$($script:Name)': it starts $($s.Command), not this install's program" } }
    $l = Get-StartMenuEntry -Path $ShortcutPath
    if ($l) { if (Test-OwnExecutable $l.Target -Own $Own) { $r.Shortcut = $true } else { $r.Foreign += "the Start menu entry $ShortcutPath`: it starts $(if ($l.Target) { $l.Target } else { 'something that cannot be read' }), not this install's program" } }
    $r
}

function Get-TrayStartupChoice {
    <# Whether the installed tray starts with Windows, as Windows sees it: on, off, or disabled (turned off in Task Manager). #>
    param($Manifest, [string[]]$UserSid = @())
    if (-not $Manifest -or -not $Manifest.settings -or -not $Manifest.settings.PSObject.Properties['tray'] -or -not $Manifest.settings.tray) { return 'off' }
    $s = Get-StartupState -UserSid $UserSid
    $app = if ($Manifest.paths -and $Manifest.paths.PSObject.Properties['appDir']) { Join-Path "$($Manifest.paths.appDir)" 'wintelefluxana.exe' }
    if (Test-OwnExecutable $s.Executable -Own $app) { return $(if ($s.Disabled) { 'disabled' } else { 'on' }) }
    # Before the startup entry (or without the app) a task starts the tray.
    $task = if ('wintelefluxana-tray' -in @($Manifest.scheduledTasks)) { Get-ScheduledTask -TaskName 'wintelefluxana-tray' -ErrorAction SilentlyContinue }
    if ($task -and "$($task.State)" -ne 'Disabled') { 'on' } else { 'off' }
}

# ------------------------------------------------------------------ the start after an install
function Get-DesktopUser {
    <# The people with a Windows desktop open now: Sid, Name and SessionId ($null when only the name at the console is known). #>
    $seen = @{}
    foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction SilentlyContinue)) {
        $sid = "$((Invoke-CimMethod -InputObject $p -MethodName GetOwnerSid -ErrorAction SilentlyContinue).Sid)"
        if ($sid -notmatch '^S-1-(5-21|12-1)-' -or $seen.ContainsKey($sid)) { continue }
        $seen[$sid] = $true
        [pscustomobject]@{ Sid = $sid; Name = (ConvertTo-AccountName $sid); SessionId = [int]$p.SessionId }
    }
    # A console without Explorer: another shell, or a build machine.
    $name = "$((Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName)"
    if ($name) {
        try { $sid = (New-Object Security.Principal.NTAccount $name).Translate([Security.Principal.SecurityIdentifier]).Value } catch { return }
        if (-not $seen.ContainsKey($sid)) { [pscustomobject]@{ Sid = $sid; Name = $name; SessionId = $null } }
    }
}

function ConvertTo-AccountName([string]$Sid) { try { (New-Object Security.Principal.SecurityIdentifier $Sid).Translate([Security.Principal.NTAccount]).Value } catch { $Sid } }

function Remove-TrayStartTask {
    <# The tasks Start-ProgramAsUser makes, by name and program: its own, and what a run that was killed left. #>
    param([Parameter(Mandatory)][string]$Executable, [string]$TaskName = "$($script:StartTask)-*")
    foreach ($t in @(Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)) {
        $targets = @(Get-TaskActionTarget -Task $t)
        if ($targets.Count -ne 1 -or $targets[0] -ine $Executable) { continue }
        try { Unregister-ScheduledTask -TaskName $t.TaskName -Confirm:$false -ErrorAction Stop } catch { Write-Warning "Could not remove the temporary scheduled task '$($t.TaskName)': $($_.Exception.Message) Windows deletes it by itself within minutes." }
    }
}

function Start-ProgramAsUser {
    <#
    Starts the app's tray in the session of a signed-in person (-Sid), with that person's own rights and never as administrator,
    whichever account runs this. A task that exists only for the start, because it is the one way that covers all of that
    without handling anybody's token here: asking Explorer to start it (ShellExecute through COM) works only when setup
    is elevated with that same account, and needs an Explorer. -While runs with the task in place; then the task is
    removed, whatever happened. Removing it does not end what it started. Should this process be killed in between,
    Windows deletes the task itself: it has expired by then.
    #>
    param([Parameter(Mandatory)][string]$Executable, [Parameter(Mandatory)][string]$Sid, [scriptblock]$While = {})
    $name = "$($script:StartTask)-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    # Never due by itself (its time has passed), and expired in five minutes.
    $trigger = New-ScheduledTaskTrigger -Once -At ([DateTime]::Now.AddMinutes(-10))
    $trigger.EndBoundary = "$([DateTime]::UtcNow.AddMinutes(5).ToString('s'))Z"
    # Priority 5: a program a person starts. A task's own default, 7, is below normal.
    $task = New-ScheduledTask -Description 'wintelefluxana: starts the tray once after an install, then goes away.' `
        -Action (New-ScheduledTaskAction -Execute $Executable -Argument 'tray') -Trigger $trigger `
        -Principal (New-ScheduledTaskPrincipal -UserId $Sid -LogonType Interactive -RunLevel Limited) `
        -Settings (New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -DeleteExpiredTaskAfter ([TimeSpan]::FromMinutes(1)) -Priority 5 -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries)
    try {
        Register-ScheduledTask -TaskName $name -InputObject $task -ErrorAction Stop | Out-Null
        Start-ScheduledTask -TaskName $name -ErrorAction Stop
        & $While
    } finally { Remove-TrayStartTask -Executable $Executable -TaskName $name }
}

function Wait-TrayProcess([scriptblock]$Running, [int]$Seconds) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    while (-not (& $Running)) { if ([DateTime]::UtcNow -ge $until) { return $false }; Start-Sleep -Milliseconds 300 }
    $true
}

function Start-InstalledTray {
    <#
    Starts the tray for the people who are signed in, and says what is true afterwards: it looks for the process, looks
    again a few seconds later, and tries once more when it is not there. A start that Windows accepted is not a tray that runs.
      -Executable  the app: started for each signed-in person by a task of its own (Start-ProgramAsUser)
      -TaskName    the PowerShell tray (or the app of an earlier version): by its own scheduled task
      -Everyone, -UserSid, -SessionId  for whom: everyone who is signed in, these accounts, and whoever has these sessions
    Returns Running and Missing (names), Nobody (nobody it is for is signed in) and Problem (what Windows said).
    #>
    param([string]$Executable, [string]$TrayDir, [string]$AppDir, [string]$TaskName, [switch]$Everyone, [AllowNull()][string[]]$UserSid, [AllowNull()][int[]]$SessionId, [int]$WaitSec = 20, [int]$SettleSec = 5)
    $r = [pscustomobject]@{ Running = @(); Missing = @(); Nobody = $false; Problem = '' }
    # Where only the name at the console is known, its session may be the one meant.
    $who = @(Get-DesktopUser | Where-Object { $Everyone -or $_.Sid -in $UserSid -or $_.SessionId -in $SessionId -or ($null -eq $_.SessionId -and @($SessionId).Count) })
    if (-not $who.Count) { $r.Nobody = $true; return $r }
    if ($Executable) { Remove-TrayStartTask -Executable $Executable }
    # Whose tray runs: by the session it is in. A task for the Users group may start in one session only, so any tray counts there.
    $look = @{ TrayDir = $TrayDir; AppDir = $AppDir }; $wait = @{ Seconds = $WaitSec }
    $runs = { param($user) [bool]@(Get-TrayProcess @look | Where-Object { $TaskName -or $null -eq $user.SessionId -or $_.SessionId -eq $user.SessionId }).Count }
    foreach ($attempt in 1, 2) {
        foreach ($user in @($who | Where-Object { -not (& $runs $_) })) {
            $seen = { $null = Wait-TrayProcess { & $runs $user } @wait }
            try {
                if ($TaskName) {
                    # Ending the old tray ends its task a moment later. Until then the task counts as running, and Windows
                    # ignores a start without an error (MultipleInstances IgnoreNew): so the task is ended first.
                    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
                    Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
                    & $seen
                } else { Start-ProgramAsUser -Executable $Executable -Sid $user.Sid -While $seen }
            } catch { $r.Problem = "$($_.Exception.Message)" }
        }
        Start-Sleep -Seconds $SettleSec
        $r.Missing = @($who | Where-Object { -not (& $runs $_) } | ForEach-Object Name)
        if (-not $r.Missing.Count) { break }
    }
    $r.Running = @($who | Where-Object { $_.Name -notin $r.Missing } | ForEach-Object Name)
    if (-not $r.Missing.Count) { $r.Problem = '' }
    $r
}

function Get-TrayStartText {
    <# What to tell about a start (Start-InstalledTray; $null: none was tried): Ok, and Text that promises nothing that is not so. #>
    param([AllowNull()]$Result, [Parameter(Mandatory)][ValidateSet('on', 'off', 'disabled')][string]$Startup, [bool]$App = $true)
    $later = @(if ($Startup -eq 'on') { 'at the next sign-in' }; if ($App) { 'from the Start menu (wintelefluxana)' }) -join ', or '
    $later = if ($later) { "It starts $later." } else { 'Its scheduled task is turned off, so it does not start by itself.' }
    $why = switch ($Startup) { 'off' { ' Start with Windows is off.' } 'disabled' { ' Its startup entry is turned off in Task Manager (Startup apps).' } default { '' } }
    if (-not $Result) { return [pscustomobject]@{ Ok = $true; Text = "The tray is installed, and was not started.$why $later" } }
    if ($Result.Nobody) { return [pscustomobject]@{ Ok = $true; Text = "The tray was not started: nobody it is for is signed in.$why $later" } }
    if ($Result.Missing.Count) {
        return [pscustomobject]@{ Ok = $false; Text = "The tray did not stay running for $($Result.Missing -join ', '), also after a second try$(if ($Result.Problem) { ": $("$($Result.Problem)".TrimEnd('.', ' '))" }).$why $later$(if ($Result.Running.Count) { " It runs for $($Result.Running -join ', ')." })" }
    }
    [pscustomobject]@{ Ok = $true; Text = "The tray is running for $($Result.Running -join ', ') (look in the notification area).$why" }
}

Export-ModuleMember -Function Get-StartupState, Get-StartupCommand, Test-OwnExecutable, Set-StartupEntry, Remove-StartupEntry, Clear-StartupDisabled, Restore-StartupState,
    Get-StartMenuPath, Get-StartMenuEntry, Set-StartMenuEntry, Restore-StartMenuEntry, Get-StartupOwnership, Get-TrayStartupChoice,
    Get-DesktopUser, Remove-TrayStartTask, Start-ProgramAsUser, Start-InstalledTray, Get-TrayStartText
