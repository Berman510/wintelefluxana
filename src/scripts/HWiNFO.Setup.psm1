# HWiNFO64 as an external prerequisite: find it, check that its shared memory publishes fresh
# readings, and - only with the user's consent - install it through WinGet, start it, or change the
# few settings collection needs.
#
# HWiNFO is proprietary software by REALiX, with its own license (not this project's MIT license).
# wintelefluxana never bundles or redistributes HWiNFO, its installers or license keys; it installs
# the official WinGet package interactively (HWiNFO's own installer and license terms are shown),
# never upgrades or uninstalls an existing HWiNFO, never reads or touches license files, and never
# works around the free version's 12-hour shared-memory limit (no automatic restarts, no
# re-enabling of shared memory that stopped). The HWiNFO developer confirmed this kind of assisted
# install and setup is permissible; each user is responsible for their own HWiNFO license.
Set-StrictMode -Version 2
Import-Module (Join-Path $PSScriptRoot 'HWiNFO.psm1')
Import-Module (Join-Path $PSScriptRoot 'HardwareProfile.psm1')
Import-Module (Join-Path $PSScriptRoot 'Wtf.Tui.psm1')
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')   # Find-ReparsePointInPath, Invoke-Winget

$script:WingetId = 'REALiX.HWiNFO'
$script:DownloadUrl = 'https://www.hwinfo.com/download/'
$script:LicenseUrl = 'https://www.hwinfo.com/licenses/'

# The only HWiNFO64.INI [Settings] keys wintelefluxana ever writes. Each one was seen in an
# HWiNFO64.INI written by HWiNFO 8.x itself (not guessed); HWiNFO has no key for PresentMon here,
# so that is only explained, never changed.
$script:IniSettings = [ordered]@{
    SharedMemory = @{ Keys = [ordered]@{ SensorsSM = '1' }; Label = 'Shared Memory Support (required: this is how readings reach Telegraf)'; Required = $true }
    SensorsOnly  = @{ Keys = [ordered]@{ SensorsOnly = '1' }; Label = 'Sensors-only mode (opens just the sensors window; less to load)'; Required = $false }
    Autostart    = @{ Keys = [ordered]@{ Autorun = '1'; ShowWelcomeAndProgress = '0' }; Label = 'Auto Start at logon, without the welcome dialog (metrics resume after a reboot)'; Required = $false }
    Minimized    = @{ Keys = [ordered]@{ MinimalizeSensors = '1' }; Label = 'Start the sensors window minimized'; Required = $false }
    # HWiNFO's "Minimize Sensors instead of closing": seen written by HWiNFO 8.60 when the option was ticked (2026-12-08).
    CloseToTray  = @{ Keys = [ordered]@{ MinimalizeSensorsClose = '1' }; Label = 'Closing the sensors window keeps HWiNFO running (collection does not stop when you click X)'; Required = $false }
}

if (-not ('WTF.ConsoleSession' -as [type])) {
    Add-Type -Namespace WTF -Name ConsoleSession -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint WTSGetActiveConsoleSessionId();'
}

# ------------------------------------------------------------------ discovery (read-only)
function Get-HwinfoUninstallEntry {
    <#
    HWiNFO entries in the uninstall registry (machine and user; no Win32_Product, which triggers MSI repairs).
    Key is the entry's registry key: what tells one install apart from another that has the same name.
    #>
    $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    foreach ($k in $keys) {
        Get-ItemProperty -Path $k -ErrorAction SilentlyContinue | Where-Object { $_.PSObject.Properties['DisplayName'] -and "$($_.DisplayName)" -match '^HWiNFO' } |
            ForEach-Object { [pscustomobject]@{ DisplayName = "$($_.DisplayName)"; Version = "$(if ($_.PSObject.Properties['DisplayVersion']) { $_.DisplayVersion })"
                Key = "$($_.PSPath)" -replace '^Microsoft\.PowerShell\.Core\\Registry::', ''
                InstallLocation = "$(if ($_.PSObject.Properties['InstallLocation']) { $_.InstallLocation })" } }
    }
}

function Get-HwinfoProcess {
    <# Running HWiNFO64 processes: Id, SessionId, Path (Path is empty when HWiNFO runs elevated and we do not). #>
    foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name = 'HWiNFO64.exe'" -ErrorAction SilentlyContinue)) {
        [pscustomobject]@{ Id = [int]$p.ProcessId; SessionId = [int]$p.SessionId; Path = "$($p.ExecutablePath)" }
    }
}

function Get-HwinfoFileInfo {
    <# Version and Authenticode signature of an HWiNFO64.exe. #>
    param([Parameter(Mandatory)][string]$Path)
    $v = (Get-Item -LiteralPath $Path).VersionInfo
    $sig = Get-AuthenticodeSignature -LiteralPath $Path
    $signer = if ($sig.SignerCertificate) { $sig.SignerCertificate.Subject } else { '' }
    [pscustomobject]@{ Version = "$($v.ProductVersion)".Trim(); Signed = ($sig.Status -eq 'Valid' -and $signer -match 'REALiX'); Signer = $signer; SignatureStatus = "$($sig.Status)" }
}

function Find-HwinfoInstallation {
    <#
    Every HWiNFO64.exe that can be found without crawling the disk: -Path (file or folder, for
    portable or unusual installs), uninstall-registry install folders, running processes and the
    standard Program Files folders. Edition is 'installed' when an uninstall entry points to the
    folder, otherwise 'portable'. The INI lives next to the exe for both editions.
    #>
    param([string]$Path)
    $found = [ordered]@{}
    $add = { param([string]$p, [string]$how) if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) { $f = [IO.Path]::GetFullPath($p); if (-not $found.Contains($f)) { $found[$f] = $how } } }
    if ($Path) {
        $p = if (Test-Path -LiteralPath $Path -PathType Container) { Join-Path $Path 'HWiNFO64.exe' } else { $Path }
        if (-not (Test-Path -LiteralPath $p -PathType Leaf) -or (Split-Path -Leaf $p) -notmatch '^HWiNFO64\.exe$') { throw "HWiNFO64.exe not found at '$Path'. Give the path of HWiNFO64.exe or of the folder that contains it." }
        & $add $p 'path'
    }
    $installDirs = @(foreach ($e in @(Get-HwinfoUninstallEntry)) {
        if ($e.InstallLocation) { $d = [IO.Path]::GetFullPath($e.InstallLocation).TrimEnd('\'); & $add (Join-Path $d 'HWiNFO64.exe') 'registry'; $d }
    })
    foreach ($pr in @(Get-HwinfoProcess)) { & $add $pr.Path 'running' }
    foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }) { & $add (Join-Path $root 'HWiNFO64\HWiNFO64.exe') 'standard location' }
    foreach ($exe in @($found.Keys)) {
        $dir = Split-Path -Parent $exe
        $info = Get-HwinfoFileInfo -Path $exe
        [pscustomobject]@{ Path = $exe; Directory = $dir; Edition = $(if ($installDirs -contains $dir) { 'installed' } else { 'portable' }); FoundBy = $found[$exe]
            Version = $info.Version; Signed = $info.Signed; Signer = $info.Signer; IniPath = (Join-Path $dir 'HWiNFO64.INI') }
    }
}

function Read-HwinfoIni {
    <# The [Settings] values of an HWiNFO64.INI (empty when there is no file yet). #>
    param([Parameter(Mandatory)][string]$Path)
    $r = [ordered]@{}
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $r }
    $sec = ''
    foreach ($l in [IO.File]::ReadAllLines($Path, [Text.Encoding]::Default)) {
        if ($l -match '^\s*\[(.+?)\]\s*$') { $sec = $Matches[1]; continue }
        if ($sec -eq 'Settings' -and $l -match '^\s*([^=;\s][^=]*?)\s*=(.*)$') { $r[$Matches[1]] = $Matches[2].Trim() }
    }
    $r
}

function Get-HwinfoIniFormat {
    # How the INI is stored, so a rewrite keeps it: encoding (BOM, else the ANSI code page HWiNFO
    # uses), line ending, and whether the last line ends with one.
    param([byte[]]$Bytes)
    if (-not $Bytes) { $Bytes = [byte[]]@() }
    $enc = [Text.Encoding]::Default; $skip = 0
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) { $enc = New-Object Text.UTF8Encoding $true; $skip = 3 }
    elseif ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) { $enc = New-Object Text.UnicodeEncoding $false, $true; $skip = 2 }
    elseif ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF) { $enc = New-Object Text.UnicodeEncoding $true, $true; $skip = 2 }
    $text = if ($Bytes.Length) { $enc.GetString($Bytes, $skip, $Bytes.Length - $skip) } else { '' }
    $eol = if ($text -match "`r`n") { "`r`n" } elseif ($text -match "`n") { "`n" } else { "`r`n" }
    [pscustomobject]@{ Encoding = $enc; Text = $text; NewLine = $eol; FinalNewLine = ($text.Length -eq 0 -or $text.EndsWith("`n")) }
}

function Copy-HwinfoFileAccess {
    # Gives $To the access rules of $From (inherited ones become explicit), so a backup or a
    # replacement is never readable or writable by more accounts than the INI itself.
    param([Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$To)
    $sd = New-Object Security.AccessControl.FileSecurity
    $core = $PSVersionTable.PSEdition -eq 'Core'     # .NET: extension methods; .NET Framework: static methods
    $cur = if ($core) { [IO.FileSystemAclExtensions]::GetAccessControl([IO.FileInfo]$From) } else { [IO.File]::GetAccessControl($From) }
    $sd.SetSecurityDescriptorSddlForm($cur.GetSecurityDescriptorSddlForm('Access'))
    $sd.SetAccessRuleProtection($true, $true)
    if ($core) { [IO.FileSystemAclExtensions]::SetAccessControl([IO.FileInfo]$To, $sd) } else { [IO.File]::SetAccessControl($To, $sd) }
}

function Set-HwinfoIniValue {
    <#
    Sets the given [Settings] keys and changes nothing else: other keys, sections, comments and
    their order, the encoding and the line endings are kept. Runs elevated on a file in a folder
    users may control (portable HWiNFO), so: refuses a path through a junction, symbolic link or
    other reparse point, and a file with more than one hard link; writes a new file next to it and
    swaps it in atomically (a crash leaves the old or the new INI, never half of one); the backup
    (returned; $null if there was no file) and the new file get the INI's own access rules.
    HWiNFO must not be running (it rewrites the INI on exit).
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][System.Collections.IDictionary]$Values)
    $Path = [IO.Path]::GetFullPath($Path)
    $rp = Find-ReparsePointInPath -Path $Path
    if ($rp) { throw "Refusing to change '$Path': '$rp' is a junction or link, so the file may really be somewhere else." }
    $exists = [IO.File]::Exists($Path)
    if ($exists -and (Get-HwinfoHardLinkCount -Path $Path) -gt 1) { throw "Refusing to change '$Path': it is a hard link to another file." }
    $fmt = Get-HwinfoIniFormat -Bytes $(if ($exists) { [IO.File]::ReadAllBytes($Path) } else { [byte[]]@() })
    $lines = New-Object System.Collections.Generic.List[string]
    if ($fmt.Text.Length) { $lines.AddRange([string[]]($fmt.Text -split "`r?`n")); if ($fmt.FinalNewLine) { $lines.RemoveAt($lines.Count - 1) } }
    $backup = $null
    if ($exists) {
        $backup = "$Path.wintelefluxana-$([DateTime]::Now.ToString('yyyyMMdd-HHmmss')).bak"; $n = 1
        while ([IO.File]::Exists($backup) -or [IO.Directory]::Exists($backup)) { $backup = "$Path.wintelefluxana-$([DateTime]::Now.ToString('yyyyMMdd-HHmmss'))-$n.bak"; $n++ }
        [IO.File]::Copy($Path, $backup, $false); Copy-HwinfoFileAccess -From $Path -To $backup
    }
    $pending = [ordered]@{}; foreach ($k in $Values.Keys) { $pending[$k] = "$($Values[$k])" }
    $sec = ''; $end = -1; $has = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*\[(.+?)\]\s*$') { if ($sec -eq 'Settings') { $end = $i }; $sec = $Matches[1]; if ($sec -eq 'Settings') { $has = $true }; continue }
        if ($sec -eq 'Settings' -and $lines[$i] -match '^\s*([^=;\s][^=]*?)\s*=' -and $pending.Contains($Matches[1])) {
            $k = $Matches[1]; $lines[$i] = "$k=$($pending[$k])"; $pending.Remove($k)
        }
    }
    if ($sec -eq 'Settings') { $end = $lines.Count }
    if ($pending.Count) {
        $new = [string[]]@($pending.Keys | ForEach-Object { "$_=$($pending[$_])" })
        if ($has) { $at = $end; while ($at -gt 0 -and $lines[$at - 1].Trim() -eq '') { $at-- }; $lines.InsertRange($at, $new) }
        else { $lines.InsertRange(0, [string[]](@('[Settings]') + $new + @(if ($lines.Count) { '' }))) }
    }
    $text = ($lines.ToArray() -join $fmt.NewLine) + $(if ($fmt.FinalNewLine) { $fmt.NewLine } else { '' })
    $tmp = Join-Path ([IO.Path]::GetDirectoryName($Path)) ('.' + [IO.Path]::GetFileName($Path) + '.wintelefluxana-' + [Guid]::NewGuid().ToString('N').Substring(0, 8) + '.tmp')
    try {
        $fs = New-Object IO.FileStream $tmp, ([IO.FileMode]::CreateNew), ([IO.FileAccess]::Write), ([IO.FileShare]::None)
        try { $pre = $fmt.Encoding.GetPreamble(); $body = $fmt.Encoding.GetBytes($text); $fs.Write($pre, 0, $pre.Length); $fs.Write($body, 0, $body.Length); $fs.Flush($true) } finally { $fs.Dispose() }
        if ($exists) { Copy-HwinfoFileAccess -From $Path -To $tmp; [IO.File]::Replace($tmp, $Path, [NullString]::Value, $true) }
        else { [IO.File]::Move($tmp, $Path) }
    } finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
    $backup
}

function Get-HwinfoHardLinkCount {
    param([Parameter(Mandatory)][string]$Path)
    if (-not ('WTF.FileLinks' -as [type])) {
        Add-Type -Namespace WTF -Name FileLinks -MemberDefinition @"
[StructLayout(LayoutKind.Sequential, Pack = 4)] public struct BY_HANDLE_FILE_INFORMATION { public uint Attributes; public long Created; public long Accessed; public long Written; public uint Volume; public uint SizeHigh; public uint SizeLow; public uint Links; public uint IndexHigh; public uint IndexLow; }
[DllImport("kernel32.dll", SetLastError = true)] public static extern bool GetFileInformationByHandle(Microsoft.Win32.SafeHandles.SafeFileHandle h, out BY_HANDLE_FILE_INFORMATION info);
"@
    }
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try { $info = New-Object WTF.FileLinks+BY_HANDLE_FILE_INFORMATION; if (-not [WTF.FileLinks]::GetFileInformationByHandle($fs.SafeFileHandle, [ref]$info)) { throw 'GetFileInformationByHandle failed' }; [int]$info.Links } finally { $fs.Dispose() }
}
function Get-HwinfoSharedMemoryState {
    <#
    fresh / stale (published, but not updated within -FreshSeconds) / dead (HWiNFO closed it: exited,
    or the free version's 12-hour limit) / missing (not published) / unreadable. Reuses HWiNFO.psm1.
    #>
    param([int]$FreshSeconds = 15)
    try { $s = Get-HwinfoSnapshot }
    catch {
        $m = "$($_.Exception.Message)"
        $state = if ($m -match 'DEAD') { 'dead' } elseif ($m -match 'not found') { 'missing' } else { 'unreadable' }
        return [pscustomobject]@{ State = $state; AgeSeconds = $null; Readings = 0; SensorNames = @(); Message = $m }
    }
    $age = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $s.PollTime
    [pscustomobject]@{ State = $(if ($age -le $FreshSeconds -and $s.Readings.Count) { 'fresh' } else { 'stale' }); AgeSeconds = $age; Readings = $s.Readings.Count
        SensorNames = @($s.Readings | Select-Object -ExpandProperty SensorName -Unique); Message = '' }
}

function Get-HwinfoSessionContext {
    <#
    Who is at the console, and whether this process runs in that session. HWiNFO is a desktop app of
    the logged-in user: it is only started from the console session, never as SYSTEM or in session 0.
    #>
    $console = [WTF.ConsoleSession]::WTSGetActiveConsoleSessionId()
    $mine = (Get-Process -Id $PID).SessionId
    $user = "$((Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName)"
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $inConsole = ([bool]$user -and $console -ne [uint32]::MaxValue -and $mine -ne 0 -and [int]$console -eq $mine)
    # Elevating with another administrator's account keeps the console session but changes the user:
    # HWiNFO (and the Auto Start it registers) would then belong to that administrator.
    $sameUser = Test-SameAccount $me $user
    [pscustomobject]@{ ConsoleSession = $(if ($console -eq [uint32]::MaxValue) { $null } else { [int]$console }); CurrentSession = $mine
        ConsoleUser = $user; CurrentUser = $me; SameUser = $sameUser
        UserLoggedIn = [bool]$user; CanLaunch = ($inConsole -and $sameUser) }
}

function Test-SameAccount {
    <# True when two account names are the same account: "PC\gamer", "gamer" and "PC\GAMER" match, and a SID its account. A SID and a name Windows cannot resolve: taken as the same. #>
    param([string]$A, [string]$B)
    if (-not $A -or -not $B) { return $false }
    if ($A -match '^S-1-' -or $B -match '^S-1-') {
        try { $sids = @($A.Trim(), $B.Trim() | ForEach-Object { if ($_ -match '^S-1-') { $_ } else { ([Security.Principal.NTAccount]$_).Translate([Security.Principal.SecurityIdentifier]).Value } }) }
        catch [Security.Principal.IdentityNotMappedException] { return $true }      # nothing to compare: no warning about a guess
        return $sids[0] -ieq $sids[1]
    }
    $a1 = $A.Trim(); $b1 = $B.Trim()
    if ($a1 -like '*\*' -and $b1 -like '*\*') { return $a1 -ieq $b1 }
    ($a1 -split '\\')[-1] -ieq ($b1 -split '\\')[-1]
}

function Get-CommandExecutable {
    <# The program of a command line: "C:\x y\a.exe" -arg -> C:\x y\a.exe; C:\a.exe /s -> C:\a.exe. #>
    param([string]$Command)
    $c = "$Command".Trim()
    if ($c -match '^"([^"]+)"') { return $Matches[1] }
    if ($c -match '^(.+?\.exe)(\s|$)') { return $Matches[1] }
    ($c -split '\s+')[0]
}

function Get-HwinfoAutostartProblem {
    <#
    What would stop one autostart entry from bringing HWiNFO back after a reboot (pure, unit-tested).
    Nothing returned = fine. -TimeLimit is Task Scheduler's ExecutionTimeLimit (PT0S or empty = none).
    #>
    param([string]$Command, [bool]$Enabled = $true, [string]$TimeLimit = '', [string]$RunAs = '', [string]$ConsoleUser = '', [string[]]$InstalledPaths = @())
    if (-not $Enabled) { 'it is disabled' }
    $exe = Get-CommandExecutable $Command
    $dirs = @($InstalledPaths | Where-Object { $_ } | ForEach-Object { Split-Path -Parent $_ })
    # HWiNFO's task starts HWiNFO64Launcher.exe next to HWiNFO64.exe: the folder is what must match.
    if ($exe -and $dirs.Count -and -not @($dirs | Where-Object { $_ -ieq (Split-Path -Parent $exe) }).Count) {
        "it starts $exe, not the installed HWiNFO ($($InstalledPaths[0])): turn Auto Start off and on again in HWiNFO's settings"
    }
    if ($TimeLimit -and $TimeLimit -ne 'PT0S') { "Task Scheduler stops it after $TimeLimit (its time limit): HWiNFO would quit while you play" }
    if ($RunAs -and $ConsoleUser -and -not (Test-SameAccount $RunAs $ConsoleUser)) { "it starts HWiNFO for $RunAs, not for $ConsoleUser who uses this PC" }
}

function Get-HwinfoAutostart {
    <#
    HWiNFO's own Auto Start (a logon task it registers) or a Run entry, and what is wrong with each.
    Ok = at least one entry that should start the installed HWiNFO for the console user at logon.
    #>
    param([string[]]$InstalledPaths = @(), [string]$ConsoleUser = '')
    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($t in @(Get-ScheduledTask -ErrorAction SilentlyContinue)) {
        $cmd = @($t.Actions | ForEach-Object { if ($_.PSObject.Properties['Execute']) { "$($_.Execute)" } } | Where-Object { $_ -match 'HWiNFO' }) | Select-Object -First 1
        if (-not $cmd) { continue }
        $limit = "$(if ($t.Settings) { $t.Settings.ExecutionTimeLimit })"
        $runAs = "$(if ($t.Principal) { $t.Principal.UserId })"
        $p = @(Get-HwinfoAutostartProblem -Command $cmd -Enabled ($t.State -ne 'Disabled') -TimeLimit $limit -RunAs $runAs -ConsoleUser $ConsoleUser -InstalledPaths $InstalledPaths)
        $entries.Add([pscustomobject]@{ Source = "scheduled task $($t.TaskPath)$($t.TaskName)"; Command = $cmd; Problems = $p })
    }
    foreach ($k in 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run') {
        $item = Get-ItemProperty $k -ErrorAction SilentlyContinue
        if (-not $item) { continue }
        foreach ($prop in @($item.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' -and "$($_.Value)" -match 'HWiNFO' })) {
            $p = @(Get-HwinfoAutostartProblem -Command "$($prop.Value)" -InstalledPaths $InstalledPaths)
            $entries.Add([pscustomobject]@{ Source = "Run entry '$($prop.Name)' ($(if ($k -like 'HKCU*') { 'this user' } else { 'all users' }))"; Command = "$($prop.Value)"; Problems = $p })
        }
    }
    [pscustomobject]@{ Ok = [bool]@($entries | Where-Object { -not $_.Problems.Count }).Count; Found = [bool]$entries.Count; Entries = $entries.ToArray() }
}

function Get-HwinfoAutostartMessage {
    <# One warning line for an autostart that is missing or would not work; nothing when it is fine. #>
    param([Parameter(Mandatory)]$Autostart)
    if ($Autostart.Ok) { return }
    if (-not $Autostart.Found) { return 'HWiNFO64 does not appear to start with Windows. Enable HWiNFO Settings > "Auto Start" so metrics resume after a reboot.' }
    $why = @($Autostart.Entries | ForEach-Object { "$($_.Source): $($_.Problems -join '; ')" }) -join ' | '
    "HWiNFO's Auto Start would not bring it back after a reboot: $why"
}

function Test-WingetAvailable { [bool](Get-WingetPath) }

function Get-HwinfoHealthState {
    <#
    One state from the facts (pure, unit-tested):
    missing, waiting-for-login, not-running, shm-disabled, shm-possibly-expired, shm-stale, shm-unavailable, healthy.
    "possibly expired" is never stated as certain: closed shared memory with the setting on is also
    what a crash of the sensors window looks like.
    #>
    param([int]$Installations, [bool]$Running, [string]$SharedMemory, [string]$SensorsSM, [bool]$UserLoggedIn)
    if ($SharedMemory -eq 'fresh') { return 'healthy' }
    if (-not $Running) {
        if (-not $Installations) { return 'missing' }
        if (-not $UserLoggedIn) { return 'waiting-for-login' }
        return 'not-running'
    }
    switch ($SharedMemory) {
        'stale' { 'shm-stale' }
        'unreadable' { 'shm-unavailable' }
        default { if ($SensorsSM -eq '1') { 'shm-possibly-expired' } elseif ($SensorsSM -eq '0' -or $SensorsSM -eq '') { 'shm-disabled' } else { 'shm-unavailable' } }
    }
}

function Get-HwinfoStatus {
    <# Everything known about HWiNFO on this PC, read-only. #>
    param([string]$Path, [int]$FreshSeconds = 15)
    $inst = @(Find-HwinfoInstallation -Path $Path)
    $proc = @(Get-HwinfoProcess)
    $ctx = Get-HwinfoSessionContext
    # The INI of the running copy if we can see its path, else the first one found.
    $main = $null
    foreach ($p in $proc) { if ($p.Path) { $main = $inst | Where-Object { $_.Path -ieq $p.Path } | Select-Object -First 1 } }
    if (-not $main) { $main = $inst | Select-Object -First 1 }
    $ini = if ($main) { Read-HwinfoIni -Path $main.IniPath } else { [ordered]@{} }
    $sm = Get-HwinfoSharedMemoryState -FreshSeconds $FreshSeconds
    $smSetting = if ($ini.Contains('SensorsSM')) { "$($ini['SensorsSM'])" } elseif ($main) { '' } else { '?' }   # no INI yet (first run after installing) = HWiNFO's defaults: shared memory off
    $auto = Get-HwinfoAutostart -InstalledPaths @($inst | ForEach-Object Path) -ConsoleUser $ctx.ConsoleUser
    $state = Get-HwinfoHealthState -Installations $inst.Count -Running ([bool]$proc.Count) -SharedMemory $sm.State -SensorsSM $smSetting -UserLoggedIn $ctx.UserLoggedIn
    [pscustomobject]@{ State = $state; Installations = $inst; Main = $main; Processes = $proc; Ini = $ini; SharedMemory = $sm; Session = $ctx
        Autostart = $auto.Ok; AutostartInfo = $auto; PresentMon = $(if ($sm.State -eq 'fresh') { Get-PresentMonState -SensorNames $sm.SensorNames } else { 'unknown' })
        Winget = (Test-WingetAvailable) }
}

function Get-HwinfoStateMessage {
    <# What a state means and what to do, in plain words. #>
    param([Parameter(Mandatory)]$Status)
    $v = if ($Status.Main) { " $($Status.Main.Version)" } else { '' }
    switch ($Status.State) {
        'healthy' { "HWiNFO$v publishes fresh readings through shared memory ($($Status.SharedMemory.Readings) readings, updated $($Status.SharedMemory.AgeSeconds) s ago)" }
        'missing' { "HWiNFO64 was not found (looked in the uninstall registry, running processes and Program Files). Install it, or pass -HWiNFOPath for a portable copy. Download: $script:DownloadUrl" }
        'waiting-for-login' { 'HWiNFO is installed but nobody is logged in at the console. HWiNFO runs in the gaming user''s session: log in (with HWiNFO Auto Start on) and collection begins.' }
        'not-running' { "HWiNFO$v is installed ($($Status.Main.Path)) but not running, so no sensor readings are being collected. Start it (with Shared Memory Support on). If it was closed with the window's X: HWiNFO Settings > 'Minimize Sensors instead of closing' keeps it running." }
        'shm-disabled' { "HWiNFO$v is running but Shared Memory Support is off. Turn it on in HWiNFO: Settings > Shared Memory Support (or close HWiNFO and let the installer change the setting)." }
        'shm-possibly-expired' { ("HWiNFO$v is running and Shared Memory Support is on, but it is not publishing readings. The free version of HWiNFO stops shared memory after 12 hours; " +
            "HWiNFO Pro has no limit ($script:LicenseUrl). It can also mean the sensors window was closed. wintelefluxana does not restart HWiNFO or re-enable shared memory for you.") }
        'shm-stale' { "HWiNFO's shared memory has not been updated for $($Status.SharedMemory.AgeSeconds) s. Is the sensors window open and HWiNFO responding?" }
        default { "HWiNFO's shared memory could not be read: $($Status.SharedMemory.Message)" }
    }
}

# ------------------------------------------------------------------ changes (only with consent)
function Get-HwinfoConfigChange {
    <# Settings (from $script:IniSettings) whose values differ from -Ini: Name, Label, Required, Keys. #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Ini, [string[]]$Include = @($script:IniSettings.Keys))
    foreach ($name in $script:IniSettings.Keys) {
        if ($name -notin $Include) { continue }
        $s = $script:IniSettings[$name]
        $diff = [ordered]@{}
        foreach ($k in $s.Keys.Keys) { if ("$(if ($Ini.Contains($k)) { $Ini[$k] })" -ne $s.Keys[$k]) { $diff[$k] = $s.Keys[$k] } }
        if ($diff.Count) { [pscustomobject]@{ Name = $name; Label = $s.Label; Required = $s.Required; Keys = $diff } }
    }
}

function Install-HwinfoPackage {
    <#
    Installs HWiNFO from the official WinGet package, interactively: HWiNFO's own installer opens so
    the user reviews and accepts its license (no --accept-package-agreements, no silent install).
    Refuses when any HWiNFO is already present: an existing copy is never upgraded or reinstalled.
    Entry: the one uninstall entry that appeared during this install (what proves later that this copy
    is the one wintelefluxana installed); $null when that cannot be told (none, or more than one).
    #>
    param([object[]]$Existing = @())
    if (@($Existing).Count) { throw "HWiNFO is already present ($(@($Existing)[0].Path)); wintelefluxana never upgrades or reinstalls it." }
    if (-not (Test-WingetAvailable)) {
        return [pscustomobject]@{ Ok = $false; RebootRequired = $false; Message = "WinGet (App Installer) is not available on this PC. Install HWiNFO from $script:DownloadUrl, then run the installer again." }
    }
    $before = @(Get-HwinfoUninstallEntry | ForEach-Object { "$($_.Key)" })
    $code = Invoke-HwinfoWinget -Arguments @('install', '--id', $script:WingetId, '--exact', '--source', 'winget', '--interactive')
    $added = { $new = @(Get-HwinfoUninstallEntry | Where-Object { $_.Key -and $_.InstallLocation -and "$($_.Key)" -notin $before }); if ($new.Count -eq 1) { $new[0] } else { $null } }
    switch ($code) {
        0 { return [pscustomobject]@{ Ok = $true; RebootRequired = $false; Message = 'HWiNFO installed through WinGet'; Entry = (& $added) } }
        { $_ -in 3010, 1641 } { return [pscustomobject]@{ Ok = $true; RebootRequired = $true; Message = 'HWiNFO installed; Windows asks for a restart to finish'; Entry = (& $added) } }
        -1978335212 { return [pscustomobject]@{ Ok = $false; RebootRequired = $false; Message = "WinGet could not find the package $script:WingetId in the winget source (source unavailable or out of date: try 'winget source update'). Or install from $script:DownloadUrl." } }
        default { return [pscustomobject]@{ Ok = $false; RebootRequired = $false; Message = "WinGet exited with code 0x$('{0:X8}' -f $code): the install was cancelled or failed. Nothing else was changed. You can install from $script:DownloadUrl instead." } }
    }
}

function Uninstall-HwinfoPackage {
    <#
    Removes HWiNFO through WinGet, interactively: HWiNFO's own uninstaller opens (and asks to close
    HWiNFO if it runs). Only for the copy wintelefluxana's installer installed (uninstall.ps1 checks).
    #>
    if (-not (Test-WingetAvailable)) {
        return [pscustomobject]@{ Ok = $false; Message = 'WinGet (App Installer) is not available on this PC: remove HWiNFO in Settings > Apps > Installed apps.' }
    }
    $code = Invoke-HwinfoWinget -Arguments @('uninstall', '--id', $script:WingetId, '--exact', '--source', 'winget', '--interactive')
    if ($code -eq 0) { return [pscustomobject]@{ Ok = $true; Message = 'HWiNFO removed through WinGet' } }
    [pscustomobject]@{ Ok = $false; Message = "WinGet exited with code 0x$('{0:X8}' -f $code): HWiNFO was not removed (cancelled or failed). Remove it in Settings > Apps > Installed apps if you want." }
}

function Invoke-HwinfoWinget {
    <# Runs winget with its output on screen; returns the exit code. #>
    param([Parameter(Mandatory)][string[]]$Arguments)
    Invoke-Winget -Arguments $Arguments
}

function Start-HwinfoProcess {
    param([Parameter(Mandatory)][string]$Path)
    Start-Process -FilePath $Path -WorkingDirectory (Split-Path -Parent $Path) | Out-Null
}

function Wait-HwinfoReading {
    <# Polls shared memory until it is fresh, up to -TimeoutSec. Returns the last state. #>
    param([int]$TimeoutSec = 90, [int]$FreshSeconds = 15)
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    do {
        $s = Get-HwinfoSharedMemoryState -FreshSeconds $FreshSeconds
        if ($s.State -eq 'fresh') { return $s }
        Start-Sleep -Seconds 2
    } while ([DateTime]::UtcNow -lt $deadline)
    $s
}

function Wait-HwinfoExit {
    param([int]$TimeoutSec = 180)
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    while (@(Get-HwinfoProcess).Count) { if ([DateTime]::UtcNow -ge $deadline) { return $false }; Start-Sleep -Seconds 2 }
    $true
}

# ------------------------------------------------------------------ the installer's prerequisite step
function Invoke-HwinfoPrerequisite {
    <#
    Makes sure HWiNFO publishes fresh readings, asking before every change. Returns
    @{ Ok; State; Message; Planned (what -WhatIf would do); Changes (what was done); Backup; Status;
    Installed (the uninstall entry of the HWiNFO this run installed, when it can be told) }.
    -CanPrompt: a person answers (TUI). Without it, changes need -AllowInstall (WinGet install, still
    interactive) or -AllowConfigure (settings + starting HWiNFO). -Plan (-WhatIf) and -ReadOnly
    (-GenerateOnly) never install, start or change anything.
    #>
    param([string]$Path, [switch]$CanPrompt, [switch]$AllowInstall, [switch]$AllowConfigure, [switch]$Plan, [switch]$ReadOnly,
          [int]$TimeoutSec = 90, [int]$FreshSeconds = 15, [int]$MaxRounds = 6)
    $planned = New-Object System.Collections.Generic.List[string]
    $changes = New-Object System.Collections.Generic.List[string]
    $backup = $null; $installed = $null
    $done = { param($ok, $st, [string]$msg) [pscustomobject]@{ Ok = [bool]$ok; State = $st.State; Message = $msg; Planned = @($planned); Changes = @($changes); Backup = $backup; Status = $st; Installed = $installed } }
    $passive = $Plan -or $ReadOnly
    $st = $null
    for ($round = 1; $round -le $MaxRounds; $round++) {
        $st = Get-HwinfoStatus -Path $Path -FreshSeconds $FreshSeconds
        $msg = Get-HwinfoStateMessage -Status $st
        if ($st.State -eq 'healthy') { return (& $done $true $st $msg) }
        Write-Host "    $msg" -ForegroundColor Yellow
        if ($passive) {
            switch ($st.State) {
                'missing' { $planned.Add("install HWiNFO with WinGet ($script:WingetId, interactive), if you agree or pass -InstallHWiNFO") }
                'not-running' { $planned.Add('start HWiNFO (after asking, or with -ConfigureHWiNFO)'); foreach ($c in @(Get-HwinfoConfigChange -Ini $st.Ini)) { $planned.Add("set HWiNFO $($c.Label): $(($c.Keys.Keys | ForEach-Object { "$_=$($c.Keys[$_])" }) -join ', ')") } }
                'shm-disabled' { $planned.Add('ask you to close HWiNFO, turn on Shared Memory Support (SensorsSM=1, INI backed up) and start it again') }
            }
            return (& $done $false $st $msg)
        }
        switch ($st.State) {
            'missing' {
                $choice = if ($CanPrompt) {
                    Write-Host "    HWiNFO is proprietary software by REALiX with its own license; it is not part of wintelefluxana. HWiNFO Pro is needed for shared memory beyond the free version's 12 hours ($script:LicenseUrl)." -ForegroundColor DarkGray
                    $i = Read-TuiMenu -Title 'HWiNFO64 is needed' -Options @(
                        [pscustomobject]@{ Label = 'Install it with WinGet'; Description = "Official package $script:WingetId; HWiNFO's installer opens so you can review its license" }
                        [pscustomobject]@{ Label = 'Use a portable HWiNFO64.exe'; Description = 'Enter the path of HWiNFO64.exe or its folder' }
                        [pscustomobject]@{ Label = 'Open the official download page'; Description = "$script:DownloadUrl; then check again" }
                        [pscustomobject]@{ Label = 'Exit'; Description = 'Nothing is changed' })
                    @('install', 'locate', 'download', 'exit')[$(if ($null -eq $i) { 3 } else { $i })]
                } elseif ($AllowInstall) { 'install' } else { 'exit' }
                switch ($choice) {
                    'install' {
                        $r = Install-HwinfoPackage -Existing $st.Installations
                        if (-not $r.Ok) { if ($CanPrompt) { Write-Host "    $($r.Message)" -ForegroundColor Yellow; continue } else { return (& $done $false $st $r.Message) } }
                        $changes.Add("installed HWiNFO with WinGet ($script:WingetId)")
                        if ($r.PSObject.Properties['Entry']) { $installed = $r.Entry }
                        if ($r.RebootRequired) { return (& $done $false $st "$($r.Message). Restart Windows, then run the installer again.") }
                    }
                    'locate' { $Path = Read-TuiText -Prompt 'Path of HWiNFO64.exe (or its folder)' -Validate { param($v) if (-not (Test-Path -LiteralPath $v)) { 'Not found.' } } }
                    'download' { Start-Process $script:DownloadUrl; $null = Read-TuiConfirm 'Check again once HWiNFO is installed and running?' }
                    default { return (& $done $false $st "$msg (-InstallHWiNFO installs it through WinGet without asking first.)") }
                }
            }
            'waiting-for-login' { return (& $done $false $st $msg) }
            'not-running' {
                $exe = $st.Main
                if (-not $exe.Signed) { return (& $done $false $st "$($exe.Path) is not signed by REALiX (signature: $(Get-HwinfoFileInfo -Path $exe.Path | ForEach-Object SignatureStatus)); wintelefluxana will not start it. Start HWiNFO yourself if you trust it.") }
                if (-not $st.Session.CanLaunch) {
                    if ($st.Session.PSObject.Properties['SameUser'] -and -not $st.Session.SameUser -and $st.Session.CurrentUser) { return (& $done $false $st "$msg This installer runs as $($st.Session.CurrentUser), but $($st.Session.ConsoleUser) is signed in at the screen: HWiNFO and its Auto Start would belong to the wrong account. Sign in as $($st.Session.ConsoleUser) and run the installer from that account's elevated PowerShell, or start HWiNFO yourself as that user.") }
                    return (& $done $false $st "$msg This installer runs in another session than the console user ($($st.Session.ConsoleUser)); start HWiNFO in that user's session.")
                }
                # HWiNFO is closed, so its INI can be changed safely now (it rewrites the file on exit).
                $todo = @(Get-HwinfoConfigChange -Ini $st.Ini)
                if ($todo.Count) {
                    $pick = @(if ($CanPrompt) {
                        Write-Host "    Proposed HWiNFO settings ($($exe.IniPath); a backup is made, nothing else is changed):" -ForegroundColor DarkGray
                        $sel = Read-TuiMenu -Title 'Change these HWiNFO settings?' -Multi -Options @($todo | ForEach-Object { $c = $_; [pscustomobject]@{ Label = $c.Label; Description = (@($c.Keys.Keys | ForEach-Object { "$_=$($c.Keys[$_])" }) -join ', ') } }) -Selected ([bool[]]@($todo | ForEach-Object { $true }))
                        if ($null -eq $sel) { @() } else { @(for ($k = 0; $k -lt $todo.Count; $k++) { if ($sel[$k]) { $todo[$k] } }) }
                    } elseif ($AllowConfigure) { $todo })
                    if ($pick.Count) {
                        $vals = [ordered]@{}; foreach ($c in $pick) { foreach ($k in $c.Keys.Keys) { $vals[$k] = $c.Keys[$k] } }
                        $b = Set-HwinfoIniValue -Path $exe.IniPath -Values $vals
                        if ($b -and -not $backup) { $backup = $b }
                        $check = Read-HwinfoIni -Path $exe.IniPath
                        $bad = @($vals.Keys | Where-Object { "$(if ($check.Contains($_)) { $check[$_] })" -ne $vals[$_] })
                        if ($bad.Count) { return (& $done $false $st "Could not set $($bad -join ', ') in $($exe.IniPath).") }
                        foreach ($c in $pick) { $changes.Add("HWiNFO setting: $($c.Label) ($(($c.Keys.Keys | ForEach-Object { "$_=$($c.Keys[$_])" }) -join ', '))") }
                    }
                    if (@($todo | Where-Object Required).Count -and -not @($pick | Where-Object Required).Count) {
                        return (& $done $false $st 'Shared Memory Support must be on for collection. Turn it on in HWiNFO (Settings > Shared Memory Support), or run the installer again and accept the change.')
                    }
                }
                $go = if ($CanPrompt) { Read-TuiConfirm "Start HWiNFO now ($($exe.Path))?" } else { [bool]$AllowConfigure }
                if (-not $go) { return (& $done $false $st "$msg (-ConfigureHWiNFO starts it without asking.)") }
                Start-HwinfoProcess -Path $exe.Path
                $changes.Add("started $($exe.Path)")
                Write-Host "    Waiting up to $TimeoutSec s for HWiNFO's readings (answer any HWiNFO dialog that opens)..."
                $null = Wait-HwinfoReading -TimeoutSec $TimeoutSec -FreshSeconds $FreshSeconds
            }
            'shm-disabled' {
                if (-not $CanPrompt) { return (& $done $false $st "$msg Close HWiNFO and run the installer again with -ConfigureHWiNFO to have the setting changed.") }
                $i = Read-TuiMenu -Title 'Shared Memory Support is off' -Options @(
                    [pscustomobject]@{ Label = 'I will close HWiNFO now; then change the setting and start it'; Description = 'HWiNFO saves its settings when it exits, so it must be closed first' }
                    [pscustomobject]@{ Label = 'I turned it on in HWiNFO myself; check again'; Description = 'Settings > Shared Memory Support' }
                    [pscustomobject]@{ Label = 'Exit'; Description = 'Nothing is changed' })
                if ($i -eq 0) {
                    Write-Host '    Close HWiNFO (File > Exit, or right-click its tray icon > Exit). Waiting up to 3 minutes...'
                    if (-not (Wait-HwinfoExit -TimeoutSec 180)) { return (& $done $false $st 'HWiNFO is still running; nothing was changed.') }
                } elseif ($i -ne 1) { return (& $done $false $st $msg) }
            }
            default {
                # possibly expired / stale / unreadable: never restarted or re-enabled automatically.
                if (-not $CanPrompt -or -not (Read-TuiConfirm 'Check again (after you have looked at HWiNFO)?')) { return (& $done $false $st $msg) }
            }
        }
    }
    & $done $false $st "HWiNFO is still not publishing readings ($($st.State)). $(Get-HwinfoStateMessage -Status $st)"
}

Export-ModuleMember -Function Get-HwinfoUninstallEntry, Get-HwinfoProcess, Get-HwinfoFileInfo, Find-HwinfoInstallation, Read-HwinfoIni, Set-HwinfoIniValue,
    Get-HwinfoSharedMemoryState, Get-HwinfoSessionContext, Test-SameAccount, Get-CommandExecutable, Get-HwinfoAutostartProblem, Get-HwinfoAutostart, Get-HwinfoAutostartMessage, Test-WingetAvailable, Get-HwinfoHealthState, Get-HwinfoStatus,
    Get-HwinfoStateMessage, Get-HwinfoConfigChange, Install-HwinfoPackage, Uninstall-HwinfoPackage, Invoke-HwinfoWinget, Start-HwinfoProcess, Wait-HwinfoReading, Wait-HwinfoExit,
    Invoke-HwinfoPrerequisite
