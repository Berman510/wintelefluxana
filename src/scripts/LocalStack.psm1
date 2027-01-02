# The local stack (install.ps1 -Local: InfluxDB and Grafana on this PC) as part of the install
# transaction. Install-LocalStack.ps1 -Transactional records what existed before and keeps replaced
# program folders and configs aside; install.ps1 then either completes (deletes what was kept aside)
# or undoes it together with the Telegraf part, so a failed install leaves no half-installed stack.
#
# Both programs run as SYSTEM. So a download is unpacked in a new administrators-only folder and moved from
# there into place; a task is replaced, stopped or removed only when it is ours; and neither is started
# before everything it runs or reads can be changed by administrators only (Get-StackTrustProblem).
Set-StrictMode -Version 2
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'Uninstall.psm1')
Import-Module (Join-Path $PSScriptRoot 'PortFilter.psm1')

# The list of a program's files, written into its folder when it is installed.
$script:RecordName = 'wintelefluxana-files.txt'
$script:RecordFormat = 'wintelefluxana-files 1'
# What an install and the two programs make at the top of their data folders.
$script:DataNames = @{
    Influx  = 'influxdb.conf', 'credentials.json', 'accounts-not-checked.txt', 'meta', 'data', 'wal'
    Grafana = 'grafana.ini', 'wintelefluxana-token.txt', 'admin-password.txt', 'data', 'logs', 'plugins', 'provisioning', 'dashboards'
}
# Accounts and tokens belong to the database they were made in: they stay as long as it does, and so does the note that the
# accounts are not checked yet (Install-LocalStack.ps1).
$script:DataSecrets = @{ Influx = @{ In = 'meta'; Names = @('credentials.json', 'accounts-not-checked.txt') }; Grafana = @{ In = 'data'; Names = @('wintelefluxana-token.txt', 'admin-password.txt') } }

function Get-StackTask([string]$Name) {
    # Only in Task Scheduler's root folder, where the installer registers them.
    if ($Name) { Get-ScheduledTask -TaskPath '\' -TaskName $Name -ErrorAction SilentlyContinue | Select-Object -First 1 }
}

function Get-StackTaskProblem {
    <#
    Why a scheduled task with one of our names cannot be shown to be ours ('' when it can, or when there is none): it
    must run a program inside Roots, as SYSTEM. Anyone may register a task under a free name, but not one for SYSTEM.
    #>
    param([Parameter(Mandatory)][string]$Name, [string[]]$Roots = @())
    $t = Get-StackTask $Name
    if (-not $t) { return '' }
    $why = Get-TaskOwnershipProblem -Name $Name -Roots $Roots -Task $t
    if ($why) { return $why }
    $user = "$($t.Principal.UserId)"
    $sid = if ($user -match '^S-1-') { $user } else { try { (New-Object Security.Principal.NTAccount $user).Translate([Security.Principal.SecurityIdentifier]).Value } catch { '' } }
    if ($sid -ne 'S-1-5-18') { return "scheduled task '$Name' runs as '$user', not as SYSTEM, so it is not the one wintelefluxana made" }
    ''
}

function Stop-StackTask {
    # Stops the task (refused when it is not ours) and every process running from its folders. Grafana's data-source
    # plugins run as separate processes that keep running (orphaned) if only grafana.exe is stopped.
    param([string]$Name, [string[]]$Roots)
    if (Get-StackTask $Name) {
        $why = Get-StackTaskProblem -Name $Name -Roots $Roots
        if ($why) { throw "Not stopped: $why." }
        Stop-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue
    }
    $r = @($Roots | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') + '\' })
    # Repeat until none is left: a plugin can be started by Grafana while it shuts down, and a
    # stopped process keeps its exe locked until it has really exited (seen: rollback could not
    # delete gpx_grafana_influxdb_datasource_windows_amd64.exe).
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    do {
        $left = @(Get-StackProcess -Roots $r)
        foreach ($p in $left) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
        foreach ($p in $left) { Wait-Process -Id $p.ProcessId -Timeout 10 -ErrorAction SilentlyContinue }
        if ($left.Count) { Start-Sleep -Milliseconds 500 }
    } while ($left.Count -and [DateTime]::UtcNow -lt $deadline)
    $still = @(Get-StackProcess -Roots $r)
    if ($still.Count) { throw "Could not stop $(@($still | ForEach-Object { "$($_.Name) ($($_.ProcessId))" }) -join ', ')." }
}

function Get-StackProcess {
    param([string[]]$Roots)
    Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $p = $_.ExecutablePath; $p -and @($Roots | Where-Object { $p.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }).Count
    }
}

function New-LocalStackTransaction {
    <# What exists before Install-LocalStack.ps1 changes anything. #>
    param([Parameter(Mandatory)][string]$InstallRoot, [Parameter(Mandatory)][string]$DataRoot,
          [Parameter(Mandatory)][hashtable]$Paths, [Parameter(Mandatory)][hashtable]$Tasks, [string]$FirewallRule)
    $existed = [ordered]@{ InstallRoot = (Test-Path -LiteralPath $InstallRoot); DataRoot = (Test-Path -LiteralPath $DataRoot)
        FirewallRule = [bool]($FirewallRule -and (Get-NetFirewallRule -DisplayName $FirewallRule -ErrorAction SilentlyContinue)) }
    foreach ($k in $Paths.Keys) { $existed[$k] = Test-Path -LiteralPath $Paths[$k] }
    # Existing tasks: their whole definition and state, because an upgrade registers them anew (Undo puts them back as they were).
    $taskBefore = @{}
    foreach ($k in $Tasks.Keys) {
        $tk = Get-StackTask $Tasks[$k]
        $existed["$($k)Task"] = [bool]$tk
        if ($tk) {
            # "Running" also when the program runs from its folder while Task Scheduler no longer counts it as the
            # task's instance (seen after a task was registered anew over a running one).
            $state = "$($tk.State)"; $homeDir = $Paths["$($k)Home"]
            if ($state -eq 'Ready' -and $homeDir -and @(Get-StackProcess -Roots @($homeDir.TrimEnd('\') + '\')).Count) { $state = 'Running' }
            $taskBefore[$k] = [pscustomobject]@{ Xml = (Export-ScheduledTask -TaskName $tk.TaskName -TaskPath $tk.TaskPath); State = $state }
        }
    }
    # What was in the data folders: Undo deletes what this install added to them.
    $dataBefore = @{}
    foreach ($k in $script:DataNames.Keys) { $dir = $Paths["$($k)Data"]; $dataBefore[$k] = @($script:DataNames[$k] | Where-Object { $dir -and (Test-Path -LiteralPath (Join-Path $dir $_)) }) }
    [ordered]@{ InstallRoot = $InstallRoot; DataRoot = $DataRoot; Paths = $Paths; Tasks = $Tasks; FirewallRule = $FirewallRule; Existed = $existed; TaskBefore = $taskBefore; DataBefore = $dataBefore
        ProgramPrevious = [ordered]@{}; ConfigPrevious = [ordered]@{}; Done = $false }
}

function Save-StackConfigBackup {
    <#
    Keeps an existing config file aside (once per transaction) before it is rewritten; one that is not there yet is
    noted, and Undo deletes it. The copy is administrators-only and theirs (a plain copy would belong to the account
    that runs this): a rollback makes it the config of a SYSTEM task again.
    #>
    param($Transaction, [Parameter(Mandatory)][string]$Path)
    if (-not $Transaction -or $Transaction.ConfigPrevious.Contains($Path)) { return }
    if (-not (Test-Path -LiteralPath $Path)) { $Transaction.ConfigPrevious[$Path] = $null; return }
    $sec = if (Test-WtfElevated) { New-AdminOnlySecurity }       # not elevated only in tests
    Write-AtomicBytes -Path "$Path.previous" -Bytes ([IO.File]::ReadAllBytes($Path)) -Security $sec
    $Transaction.ConfigPrevious[$Path] = "$Path.previous"
}

function Undo-LocalStack {
    <#
    Puts the local stack back as it was: replaced program folders and configs are restored, what this
    run created (program and data folders, tasks, the firewall rule) is removed, and tasks that existed
    before get their previous definition and state back (enabled/disabled, running or not). An existing
    firewall rule is never changed by an install, so it needs no restore. The port that was closed is closed again, and
    one this run closed is open again. In data folders that were there, collected
    data stays, and what this run added goes, except the accounts and tokens of a database that stays. Permissions
    that were tightened stay so. Returns what could not be undone (nothing = clean).
    #>
    param($Transaction)
    $t = $Transaction
    if (-not $t -or $t.Done) { return }
    $t.Done = $true
    $errs = New-Object System.Collections.Generic.List[string]
    foreach ($k in 'Influx', 'Grafana') {
        $homeDir = $t.Paths["$($k)Home"]; $data = $t.Paths["$($k)Data"]; $task = $t.Tasks[$k]
        try { Stop-StackTask $task @($homeDir, $data) } catch { $errs.Add("stop ${k}: $_") }
        try {
            $prev = if ($t.ProgramPrevious.Contains($homeDir)) { $t.ProgramPrevious[$homeDir] }
            if ($prev -and (Test-Path -LiteralPath $prev)) {
                if (Test-Path -LiteralPath $homeDir) { Remove-SafePath -Path $homeDir -Under @($t.InstallRoot) }
                Move-FolderPatiently -From $prev -To $homeDir
            } elseif (-not $t.Existed["$($k)Home"] -and (Test-Path -LiteralPath $homeDir)) { Remove-SafePath -Path $homeDir -Under @($t.InstallRoot) }
        } catch { $errs.Add("$k program files: $_") }
        try {
            if (-not $t.Existed["$($k)Data"]) { if (Test-Path -LiteralPath $data) { Remove-SafePath -Path $data -Under @($t.DataRoot) } }
            else {
                foreach ($f in @($t.ConfigPrevious.Keys | Where-Object { $_.StartsWith($data.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) })) {
                    if (-not $t.ConfigPrevious[$f]) { if (Test-Path -LiteralPath $f) { [IO.File]::Delete($f) } }
                    elseif (Test-Path -LiteralPath $t.ConfigPrevious[$f]) { Move-Item -LiteralPath $t.ConfigPrevious[$f] $f -Force }
                }
                $before = @($t.DataBefore[$k]); $secrets = $script:DataSecrets[$k]
                $stay = @($before) + @(if ($before -contains $secrets.In) { $secrets.Names })
                foreach ($n in @($script:DataNames[$k] | Where-Object { $_ -notin $stay })) {
                    $p = Join-Path $data $n
                    if (Test-Path -LiteralPath $p) { Remove-SafePath -Path $p -Under @($data) }
                }
            }
        } catch { $errs.Add("$k data/config: $_") }
        if ($k -eq 'Influx' -and $t.Contains('PortBefore')) {       # before the task starts it again
            try { if ($t.PortBefore -gt 0) { $null = Set-PortFilter -Port $t.PortBefore } else { $null = Remove-PortFilter } }
            catch { $errs.Add("the port filter of InfluxDB: $($_.Exception.GetBaseException().Message)") }
        }
        try {
            $foreign = Get-StackTaskProblem -Name $task -Roots @($homeDir)
            if ($foreign) { $errs.Add("$k task: left as it is, $foreign") }
            elseif (-not $t.Existed["$($k)Task"]) { if (Get-StackTask $task) { Unregister-ScheduledTask -TaskName $task -Confirm:$false } }
            elseif ($t.Contains('TaskBefore') -and $t.TaskBefore.ContainsKey($k)) {
                # The definition it had (program path, arguments, account, triggers, settings) and its state:
                # disabled stays disabled, a task that was running is started, one that was stopped stays stopped.
                $b = $t.TaskBefore[$k]
                # What would not pass before an install does not run after a rollback, now or at the next start of Windows;
                # nor does what cannot be checked.
                $why = if ($b.State -ne 'Disabled') { try { Get-StackStartProblem -ProgramHome $homeDir -DataRoot $t.DataRoot } catch { "it could not be checked: $_" } }
                Register-ScheduledTask -TaskName $task -Xml $b.Xml -Force | Out-Null
                if ($b.State -eq 'Disabled' -or $why) { Disable-ScheduledTask -TaskName $task | Out-Null }
                elseif ($b.State -eq 'Running') { Start-ScheduledTask -TaskName $task }
                if ($why) { $errs.Add("$k was put back, but not started, and its task is disabled: $why") }
            }
        } catch { $errs.Add("$k task: $_") }
    }
    try {
        if ($t.FirewallRule -and -not $t.Existed.FirewallRule) { Get-NetFirewallRule -DisplayName $t.FirewallRule -ErrorAction SilentlyContinue | ForEach-Object { Remove-NetFirewallRule -Name $_.Name } }
    } catch { $errs.Add("firewall rule: $_") }
    # Root folders this run created, if nothing else is in them now (the Telegraf part may share them).
    foreach ($k in 'InstallRoot', 'DataRoot') {
        $root = $t[$k]
        try { if (-not $t.Existed[$k] -and (Test-Path -LiteralPath $root) -and -not @(Get-ChildItem -LiteralPath $root -Force).Count) { Remove-Item -LiteralPath $root -Force } }
        catch { $errs.Add("${k}: $_") }
    }
    @($errs)
}

function Complete-LocalStack {
    <# The install succeeded: delete what was kept aside for a rollback. #>
    param($Transaction)
    $t = $Transaction
    if (-not $t -or $t.Done) { return }
    $t.Done = $true
    foreach ($p in @($t.ProgramPrevious.Values)) { if (Test-Path -LiteralPath $p) { Remove-SafePath -Path $p -Under @($t.InstallRoot) } }
    foreach ($p in @($t.ConfigPrevious.Values | Where-Object { $_ })) { if (Test-Path -LiteralPath $p) { [IO.File]::Delete($p) } }
}

# ------------------------------------------------------------------ what the SYSTEM tasks run and read
function Find-StackAclProblem {
    <#
    Links in a folder, and every file and folder in it that someone other than an administrator could change, or with
    -Data read, and files with a second name (a hard link): "<path>: <why>" strings, none when it is safe. Find-ServiceTrustProblem's answer by the same rule
    (Get-AclTrustProblem), but the rule is asked once for each different set of permissions and owner: Grafana's 16,000
    files have one or two, which takes a second instead of 15. A file that disappears meanwhile (InfluxDB and
    Grafana may be running) does not count.
    #>
    param([Parameter(Mandatory)][string]$Path, [switch]$Data)
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $core = $PSVersionTable.PSEdition -eq 'Core'
    $what = [Security.AccessControl.AccessControlSections]'Owner, Access'
    $known = @{}
    $stack = New-Object 'Collections.Generic.Stack[string]'; $stack.Push($full)
    while ($stack.Count) {
        $p = $stack.Pop()
        try {
            $a = [IO.File]::GetAttributes($p)
            if ($a -band [IO.FileAttributes]::ReparsePoint) { "${p}: is a link or junction"; continue }
            if ($a -band [IO.FileAttributes]::Directory) {
                $acl = if ($core) { [IO.FileSystemAclExtensions]::GetAccessControl([IO.DirectoryInfo]$p, $what) } else { [IO.Directory]::GetAccessControl($p, $what) }
                foreach ($c in [IO.Directory]::GetFileSystemEntries($p)) { $stack.Push($c) }
            } else { $acl = if ($core) { [IO.FileSystemAclExtensions]::GetAccessControl([IO.FileInfo]$p, $what) } else { [IO.File]::GetAccessControl($p, $what) } }
            $key = $acl.GetSecurityDescriptorSddlForm($what)
            if (-not $known.ContainsKey($key)) {
                $why = "$(@(Get-AclTrustProblem -Path $p) | Select-Object -First 1)"
                if (-not $why -and $Data -and -not (Test-AdminOnlyRead $p)) { $why = 'others can read it' }
                $known[$key] = $why
            }
            if ($known[$key]) { "${p}: $($known[$key])" }
            if ($Data -and -not ($a -band [IO.FileAttributes]::Directory) -and [Wtf.NativeFile]::LinkCount($p) -gt 1) { "${p}: has a second name elsewhere (a hard link)" }
        } catch { if (Test-Path -LiteralPath $p) { throw } }
    }
}

function Get-StackTrustProblem {
    <#
    Why the folders a SYSTEM task runs or reads could be changed by someone other than an administrator, or $null: a
    folder above them, a link, or anything in them (Get-AncestorTrustProblem, Find-StackAclProblem).
    #>
    param([Parameter(Mandatory)][string[]]$Path)
    foreach ($p in $Path) {
        $why = Get-AncestorTrustProblem -Path $p
        if (-not $why) { $why = Find-StackAclProblem -Path $p | Select-Object -First 1 }
        if ($why) { return $why }
    }
    $null
}

function Get-StackFolderProblem {
    <#
    Why a program folder that is there already cannot be taken for ours and replaced, or $null: a link, a file, or a
    folder with something in it but neither the program nor what an install writes next to it.
    #>
    param([Parameter(Mandatory)][string]$ProgramHome, [Parameter(Mandatory)][string]$Executable)
    $link = Find-ReparsePointInPath -Path $ProgramHome
    if ($link) { return "$link is a link or junction" }
    if (-not (Test-Path -LiteralPath $ProgramHome)) { return $null }
    if (-not [IO.Directory]::Exists($ProgramHome)) { return "$ProgramHome is a file, not a folder" }
    if (-not @([IO.Directory]::GetFileSystemEntries($ProgramHome)).Count) { return $null }
    # The version file: what installs up to 2.0.0 wrote.
    foreach ($f in $Executable, (Join-Path $ProgramHome $script:RecordName), (Join-Path $ProgramHome 'wintelefluxana-version.txt')) { if (Test-Path -LiteralPath $f -PathType Leaf) { return $null } }
    "$ProgramHome is not empty and has no $(Split-Path -Leaf $Executable) in it, so it does not look like one the installer made"
}

function Get-StackFileHash([string[]]$Path) {
    # SHA-256 of each file, several at a time: a virus scanner takes a few ms for each file it has not seen
    # (Grafana's 16,000: 65 s one after the other, 10 s this way, 1 s once they are known).
    if (-not ('Wtf.FileHashes' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Security.Cryptography;
using System.Threading.Tasks;
namespace Wtf {
    public static class FileHashes {
        public static string[] Compute(string[] files) {
            var r = new string[files.Length];
            var o = new ParallelOptions { MaxDegreeOfParallelism = Math.Min(8, Environment.ProcessorCount) };
            Parallel.For(0, files.Length, o, () => SHA256.Create(), (i, state, sha) => {
                using (var f = new FileStream(files[i], FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete)) r[i] = BitConverter.ToString(sha.ComputeHash(f)).Replace("-", "");
                return sha;
            }, sha => sha.Dispose());
            return r;
        }
    }
}
'@
    }
    , [Wtf.FileHashes]::Compute($Path)
}

function Write-StackProgramRecord {
    <#
    Lists every file of an unpacked program with its size and SHA-256 in the program's folder, with the version and the
    SHA-256 of the pinned download it came from. Written while the program is still in the administrators-only staging
    folder, so the list describes what was in the verified download.
    #>
    param([Parameter(Mandatory)][string]$ProgramHome, [Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][string]$Sha256)
    $root = [IO.Path]::GetFullPath($ProgramHome).TrimEnd('\')
    $files = [IO.Directory]::GetFiles($root, '*', 'AllDirectories')
    $hashes = Get-StackFileHash $files
    $out = New-Object Text.StringBuilder
    [void]$out.Append("$script:RecordFormat $Version $Sha256`n")
    for ($i = 0; $i -lt $files.Length; $i++) { [void]$out.Append("$($hashes[$i]) $((New-Object IO.FileInfo $files[$i]).Length) $($files[$i].Substring($root.Length + 1))`n") }
    $sec = if (Test-WtfElevated) { New-AdminOnlySecurity }       # not elevated: -ConfigOnly, tests
    Write-AtomicBytes -Path (Join-Path $root $script:RecordName) -Bytes ((New-Object Text.UTF8Encoding $false).GetBytes($out.ToString())) -Security $sec
}

function Get-StackProgramProblem {
    <#
    Why an installed program cannot be kept, or $null when it is the pinned release, whole and unchanged. Then an
    upgrade leaves it alone instead of downloading it again (Grafana: 500 MB). Needs both:
    - nobody but administrators can change the folder, anything in it, or replace it from above (not with -SkipAcl);
    - its files are exactly the ones listed when it was installed, by name, size and SHA-256.
    The list is as safe as the files: whoever could rewrite both had administrator rights already. A version file as
    installs up to 2.0.0 wrote says nothing about the files, so such a program is installed once more.
    #>
    param([Parameter(Mandatory)][string]$ProgramHome, [Parameter(Mandatory)][string]$Executable, [Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][string]$Sha256, [switch]$SkipAcl)
    $root = [IO.Path]::GetFullPath($ProgramHome).TrimEnd('\')
    if (-not (Test-Path -LiteralPath $Executable -PathType Leaf)) { return 'it is not installed' }
    $record = Join-Path $root $script:RecordName
    if (-not (Test-Path -LiteralPath $record -PathType Leaf)) { return 'it was installed without a list of its files, so they cannot be checked' }
    if (-not $SkipAcl) { $why = Get-StackTrustProblem -Path $root; if ($why) { return "it can be changed by non-administrators ($why)" } }
    $lines = [IO.File]::ReadAllLines($record)
    if (-not $lines.Length -or $lines[0] -cne "$script:RecordFormat $Version $Sha256") { return 'it is another version' }
    $listed = New-Object 'Collections.Generic.Dictionary[string,string[]]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($l in $lines | Select-Object -Skip 1) {
        $f = $l.Split([char[]]' ', 3)
        if ($f.Length -ne 3) { return 'the list of its files is damaged' }
        $listed[$f[2]] = $f
    }
    $files = @([IO.Directory]::GetFiles($root, '*', 'AllDirectories') | Where-Object { $_ -ine $record })
    foreach ($p in $files) {
        $n = $p.Substring($root.Length + 1)
        if (-not $listed.ContainsKey($n)) { return "$n in it is not part of the release" }
        if ("$((New-Object IO.FileInfo $p).Length)" -ne $listed[$n][1]) { return "$n in it was changed" }
    }
    if ($files.Count -ne $listed.Count) { return "$($listed.Count - $files.Count) of its files are missing" }
    try { $hashes = Get-StackFileHash $files } catch { return "its files cannot be read ($($_.Exception.GetBaseException().Message))" }
    for ($i = 0; $i -lt $files.Count; $i++) { $n = $files[$i].Substring($root.Length + 1); if ($hashes[$i] -ne $listed[$n][0]) { return "$n in it was changed" } }
    $null
}

function Set-NewFileOwner {
    <#
    Who owns the files and folders this process makes from now on; returns who did until now (SIDs). It depends on
    Windows' settings and on what started PowerShell (Git Bash changes it): Administrators, or the account. An account
    that owns a file can always change its permissions, also from a program that is not elevated, so what is unpacked
    for SYSTEM must not be its for a moment.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It changes this process only.')]
    param([string]$Sid = 'S-1-5-32-544')
    if (-not ('Wtf.NewFileOwner' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
namespace Wtf {
    public static class NewFileOwner {
        [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
        [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
        [DllImport("advapi32.dll", SetLastError = true)] static extern bool SetTokenInformation(IntPtr token, int kind, ref IntPtr owner, int length);
        public static void Set(string sid) {
            var s = new SecurityIdentifier(sid); var bytes = new byte[s.BinaryLength]; s.GetBinaryForm(bytes, 0);
            var pin = GCHandle.Alloc(bytes, GCHandleType.Pinned); IntPtr token = IntPtr.Zero;
            try {
                IntPtr owner = pin.AddrOfPinnedObject();
                // TOKEN_ADJUST_DEFAULT; TokenOwner
                if (!OpenProcessToken(GetCurrentProcess(), 0x80, out token) || !SetTokenInformation(token, 4, ref owner, IntPtr.Size)) throw new Win32Exception(Marshal.GetLastWin32Error());
            } finally { pin.Free(); if (token != IntPtr.Zero) CloseHandle(token); }
        }
    }
}
'@
    }
    $was = [Security.Principal.WindowsIdentity]::GetCurrent().Owner.Value
    if ($was -ne $Sid) { [Wtf.NewFileOwner]::Set($Sid) }
    $was
}

function New-StackStagingDirectory {
    <#
    A new, empty folder in <InstallRoot> for the downloads, administrators-only from the moment it exists (not with
    -SkipAcl), so nobody can change them between the check and the start. Deletes the ones an interrupted install left.
    The name is short: Grafana has paths of 150 characters, and Windows PowerShell may be limited to 259.
    #>
    param([Parameter(Mandatory)][string]$InstallRoot, [switch]$SkipAcl)
    $root = [IO.Path]::GetFullPath($InstallRoot).TrimEnd('\')
    $dir = Join-Path $root ('stack-' + [guid]::NewGuid().ToString('N').Substring(0, 12))
    if ($SkipAcl) { [void][IO.Directory]::CreateDirectory($dir); return $dir }
    $why = if (-not (Test-Path -LiteralPath $root)) { Initialize-InstallRoot -Path $root }
    if (-not $why) { $why = Get-AncestorTrustProblem -Path $dir }
    if (-not $why -and (Test-Path -LiteralPath $dir)) { $why = 'it exists already' }
    if (-not $why) { $why = New-ProtectedInstallDirectory -Path $dir }
    if ($why) { throw "Cannot make a protected folder for the downloads in ${root}: $why." }
    foreach ($d in @(Get-ChildItem -LiteralPath $root -Directory -Force | Where-Object { $_.Name -match '^stack-[0-9a-f]{12}$' -and $_.FullName -ine $dir })) {
        try { Remove-SafePath -Path $d.FullName -Under @($root) } catch { Write-Warning "Could not delete $($d.FullName), left by an unfinished install: $($_.Exception.Message)" }
    }
    $dir
}

function Install-StackProgram {
    <#
    Puts a program unpacked in the staging folder into place by renaming it, so what was checked is what is installed.
    The folder it replaces is kept as <ProgramHome>.previous for Undo-LocalStack. Its task must be stopped.
    #>
    param([Parameter(Mandatory)][string]$Staged, [Parameter(Mandatory)][string]$ProgramHome, [Parameter(Mandatory)][string]$InstallRoot, $Transaction, [switch]$SkipAcl)
    if (-not $SkipAcl) {
        Set-Acl -LiteralPath $Staged -AclObject (New-AdminOnlySecurity -Directory)      # its own from here on, not the staging folder's
        $why = Find-StackAclProblem -Path $Staged -Data | Select-Object -First 1
        if ($why) { throw "Not installed: $why." }
    }
    if (Test-Path -LiteralPath $ProgramHome) {
        $old = "$ProgramHome.previous"
        if (Test-Path -LiteralPath $old) { Remove-SafePath -Path $old -Under @($InstallRoot) }
        Move-FolderPatiently -From $ProgramHome -To $old
        if ($Transaction) { $Transaction.ProgramPrevious[$ProgramHome] = $old }
    }
    Move-FolderPatiently -From $Staged -To $ProgramHome
}

function Restore-InterruptedStackProgram {
    <# An install that was killed between the two renames of Install-StackProgram left only the previous program: it goes back. #>
    param([Parameter(Mandatory)][string]$ProgramHome)
    $old = "$ProgramHome.previous"
    if ((Test-Path -LiteralPath $ProgramHome) -or -not (Test-Path -LiteralPath $old)) { return $false }
    $link = Find-ReparsePointInPath -Path $old
    if ($link) { throw "$link is a link or junction, not a folder the installer made. Move it away and run this again." }
    Move-FolderPatiently -From $old -To $ProgramHome
    $true
}

function Get-StackDataProblem {
    <#
    Why the data of the local InfluxDB and Grafana cannot be used, with what to do, or $null: something in it, or a
    folder above it, that someone other than an administrator could have changed or can read, a link, or a file with a
    second name (Find-StackAclProblem). Both run as SYSTEM and obey what is in there, and nothing shows which file was
    changed, so nothing is repaired or picked out: all of it is right, or none of it is used. Changes nothing.
    #>
    param([Parameter(Mandatory)][string]$DataRoot)
    $root = [IO.Path]::GetFullPath($DataRoot).TrimEnd('\')
    $say = {
        param([string]$Problem, [string]$Next)
        "The local InfluxDB and Grafana run as SYSTEM, and someone other than an administrator could have changed their data: $Problem. $Next (docs/troubleshooting.md)"
    }
    $why = Get-AncestorTrustProblem -Path $root
    if ($why) { return (& $say $why "Restrict that folder's permissions, or choose another data folder.") }
    if (-not (Test-Path -LiteralPath $root)) { return $null }
    if ([IO.File]::GetAttributes($root) -band [IO.FileAttributes]::ReparsePoint) { return (& $say "$root is a link or junction" 'Move it away, or delete it yourself first; then run this again.') }
    # When others could change the data root, everything in it is in doubt, whatever its own permissions say by now, and
    # they can go on changing it while it is being closed. So no commands to repair it: it is moved away as a whole.
    $open = Get-AclTrustProblem -Path $root | Select-Object -First 1
    if ($open) { return (& $say "${root}: $open" "Everything in $root is in doubt. Move the whole folder away and run this again: the installer makes a new one, and starts with an empty InfluxDB and Grafana.") }
    $bad = @(); $folders = @()
    foreach ($n in 'influxdb', 'grafana') {
        $folder = Join-Path $root $n
        if (-not (Test-Path -LiteralPath $folder)) { continue }
        $found = @(Find-StackAclProblem -Path $folder -Data)
        # icacls goes through links, also with /L, and permissions belong to a file and not to its name: with one of these
        # in the folder the commands would change files somewhere else.
        $link = $found | Where-Object { $_ -match ': (is a link or junction|has a second name)' } | Select-Object -First 1
        if ($link) { return (& $say $link "Move $folder away and start with an empty one, or delete that link yourself first; then run this again.") }
        if ($found.Count) { $bad += $found; $folders += $folder }
    }
    if (-not $bad.Count) { return $null }
    $commands = foreach ($f in $folders) { "icacls `"$f`" /setowner *S-1-5-32-544 /T /C"; "icacls `"$f`" /reset /T /C"; "icacls `"$f`" /inheritance:r /grant:r `"*S-1-5-18:(OI)(CI)F`" `"*S-1-5-32-544:(OI)(CI)F`"" }
    $what = $folders -join ' and '
    & $say $bad[0] ("If other people use this PC, or you do not know that everything in $what is yours, move it away and start with an empty one. " +
        "Otherwise hand it to Administrators in an elevated window, then run this again: $($commands -join '; ').")
}

function Get-StackStartProblem {
    <# The last look before SYSTEM runs one of the two, in an install and in a rollback: why it must not, or $null. #>
    param([Parameter(Mandatory)][string]$ProgramHome, [Parameter(Mandatory)][string]$DataRoot)
    $why = Get-StackTrustProblem -Path $ProgramHome
    if (-not $why) { $why = Get-StackDataProblem -DataRoot $DataRoot }
    $why
}

function Read-StackCredential {
    <#
    InfluxDB's accounts from credentials.json: exactly the three the installer makes, with passwords of letters and
    digits as every version generated them (New-StackSecret). They go into InfluxQL and YAML as they are, so anything
    else is refused. $null when the file is not there.
    #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { $c = [IO.File]::ReadAllText($Path) | ConvertFrom-Json } catch { throw "Cannot read $Path (run elevated): $($_.Exception.Message)" }
    $out = [ordered]@{}
    foreach ($a in @{ Name = 'admin'; User = 'wtf_admin' }, @{ Name = 'telegraf'; User = 'telegraf' }, @{ Name = 'grafana'; User = 'grafana' }) {
        $v = if ($c -is [pscustomobject] -and $c.PSObject.Properties[$a.Name]) { $c.PSObject.Properties[$a.Name].Value }
        $user = if ($v -is [pscustomobject] -and $v.PSObject.Properties['user']) { $v.user }
        $password = if ($v -is [pscustomobject] -and $v.PSObject.Properties['password']) { $v.password }
        if ($user -isnot [string] -or $user -cne $a.User -or $password -isnot [string] -or $password -cnotmatch '\A[A-Za-z0-9]{8,128}\z') {
            throw "$Path is not one the installer wrote: the account '$($a.Name)' in it has another user name, or a password that is not 8 to 128 letters and digits. Nothing was changed. Restore the file from a backup, then run this again."
        }
        $out[$a.Name] = [pscustomobject]@{ user = $user; password = $password }
    }
    [pscustomobject]$out
}

function Get-FirstStartProblem {
    <#
    Called when setup has made the first accounts of an InfluxDB (in this run, or in one that could not check them): what
    is in there that setup did not make, or $null.
    That is another administrator, and in a new one also any other account and any database.
    #>
    param([string[]]$User = @(), [bool[]]$Admin = @(), [string[]]$Database = @(), [switch]$NewServer)
    for ($i = 0; $i -lt $User.Count; $i++) { if ($Admin[$i] -and $User[$i] -cne 'wtf_admin') { return "the administrator $($User[$i])" } }
    if (-not $NewServer) { return $null }
    foreach ($u in $User) { if ($u -cnotin 'wtf_admin', 'telegraf', 'grafana') { return "the account $u" } }
    if ($Database.Count) { return "the database $($Database[0])" }
}

function Close-InfluxPort {
    <#
    Closes the port InfluxDB uses for backup and restore (PortFilter.psm1), which WTFA does not need, and returns it. When it
    cannot be closed, or another program uses it too, setup goes on: a warning, and 0 is returned. -Transaction gets
    the port that was closed before, for Undo-LocalStack.
    #>
    param([Parameter(Mandatory)][int]$Port, [Parameter(Mandatory)][string]$InfluxHome, $Transaction)
    try {
        $before = Get-PortFilter
        if ($Transaction) { $Transaction.PortBefore = $before }
        # A program that takes connections to 127.0.0.1 on this port would be closed off as well.
        $other = Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue | Where-Object { $_.LocalAddress -in '127.0.0.1', '0.0.0.0', '::' } |
            ForEach-Object { $path = (Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue).Path; if ($path) { $path } else { "process $($_.OwningProcess)" } } | Where-Object { $_ -ine (Join-Path $InfluxHome 'influxd.exe') } | Select-Object -First 1
        if (-not $other) { $null = Set-PortFilter -Port $Port; return $Port }
        if ($before) { $null = Remove-PortFilter }
        $why = "$other also uses it"
    } catch { $why = $_.Exception.GetBaseException().Message }
    Write-Warning "Port $Port, which InfluxDB uses for backup and restore, stays open to the programs on this PC: $why. Everything else works. What to do: docs/troubleshooting.md, 'The port of InfluxDB that setup closes'."
    0
}

function Confirm-InfluxPortClosed {
    <# A warning when a port that Close-InfluxPort closed answers while InfluxDB runs. #>
    param([Parameter(Mandatory)][int]$Port)
    if (Test-LocalPort -Port $Port) { Write-Warning "Port $Port, which setup closed, still answers. Another program that filters connections may permit it. What to do: docs/troubleshooting.md, 'The port of InfluxDB that setup closes'." }
}

function Set-KeptInfluxPort {
    <# Closes the port of a local InfluxDB that stays while this install does not change it; its configuration says which. Returns the port that is closed, or 0. #>
    param([Parameter(Mandatory)]$Stack)
    $conf = if ($Stack['DataRoot'] -and $Stack['InfluxHome']) { Join-Path $Stack['DataRoot'] 'influxdb\influxdb.conf' }
    if (-not $conf -or -not (Test-Path -LiteralPath $conf) -or [IO.File]::ReadAllText($conf) -notmatch '(?m)^bind-address = "127\.0\.0\.1:(\d{1,5})"') { return 0 }
    $port = Close-InfluxPort -Port $Matches[1] -InfluxHome $Stack['InfluxHome']
    if ($port) { Confirm-InfluxPortClosed -Port $port }
    $port
}

function Remove-LocalStack {
    <#
    Removes a local InfluxDB and Grafana that are no longer used (an install moved to a remote
    InfluxDB): their scheduled tasks (stopped, with every process running from their folders), their
    firewall rules, the filter that closes a port of InfluxDB and their program folders, if those are safe, project-owned folders under
    InstallRoot. Their data folder is not touched. Throws if anything is left, and before anything is removed when a
    task or a firewall rule with one of the names is not ours.
    #>
    param([string[]]$Tasks = @(), [string[]]$FirewallRules = @(), [string[]]$ProgramFolders = @(), [int]$PortFilter, [Parameter(Mandatory)][string]$InstallRoot)
    $roots = @($ProgramFolders | Where-Object { $_ })
    $ours = @($roots) + @((Join-Path $InstallRoot 'influxdb'), (Join-Path $InstallRoot 'grafana'))
    $foreign = @(@($Tasks | Where-Object { $_ } | ForEach-Object { Get-StackTaskProblem -Name $_ -Roots $ours }) +
        @($FirewallRules | Where-Object { $_ } | ForEach-Object { Get-FirewallRuleOwnershipProblem -DisplayName $_ -Roots $ours }) | Where-Object { $_ })
    if ($foreign.Count) { throw "Nothing was removed: $($foreign -join '; ')." }
    foreach ($t in @($Tasks | Where-Object { $_ })) {
        Stop-StackTask -Name $t -Roots $ours
        if (Get-StackTask $t) { Unregister-ScheduledTask -TaskName $t -Confirm:$false }
    }
    if (-not $Tasks.Count -and $roots.Count) { Stop-StackTask -Name '' -Roots $roots }
    foreach ($rule in @($FirewallRules | Where-Object { $_ })) {
        Get-NetFirewallRule -DisplayName $rule -ErrorAction SilentlyContinue | ForEach-Object { Remove-NetFirewallRule -Name $_.Name }
    }
    # Also one that is not recorded: it is ours by its GUID.
    $closed = try { $null = Remove-PortFilter } catch { if ($PortFilter) { "the filter that closes port $PortFilter ($($_.Exception.GetBaseException().Message))" } }
    foreach ($f in $roots) {
        if (-not (Test-Path -LiteralPath $f)) { continue }
        if (-not (Test-SafeRemovalPath -Path $f -Under @($InstallRoot))) { throw "Not deleting '$f': it is not a safe, project-owned folder under $InstallRoot." }
        Remove-SafePath -Path $f -Under @($InstallRoot)
    }
    $left = @($Tasks | Where-Object { $_ -and (Get-StackTask $_) }) + @($roots | Where-Object { Test-Path -LiteralPath $_ }) + @($closed | Where-Object { $_ })
    if ($left.Count) { throw "Still there: $($left -join ', ')." }
}

Export-ModuleMember -Function Stop-StackTask, Get-StackTask, Get-StackTaskProblem, New-LocalStackTransaction, Save-StackConfigBackup, Undo-LocalStack, Complete-LocalStack, Remove-LocalStack,
    Close-InfluxPort, Confirm-InfluxPortClosed, Set-KeptInfluxPort,
    Find-StackAclProblem, Get-StackTrustProblem, Get-StackFolderProblem, Get-StackProgramProblem, Write-StackProgramRecord, New-StackStagingDirectory, Set-NewFileOwner, Install-StackProgram,
    Restore-InterruptedStackProgram, Get-StackDataProblem, Get-StackStartProblem, Read-StackCredential, Get-FirstStartProblem
