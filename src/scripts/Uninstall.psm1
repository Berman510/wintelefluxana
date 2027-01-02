# What uninstall.ps1 may remove or keep: the optional components an install added, the user's choice
# for each, the record of what an uninstall kept (so a later uninstall can still remove it, and a later
# install takes it over), and the ownership checks every removal goes through. Planning and checks
# only: nothing here changes the PC. Needs Wtf.Common.psm1 (Find-ReparsePointInPath, Get-AdminEquivalentSid, Read-WtfManifest).
#
# Ownership rule: a name, a substring or a path alone never proves that something is wintelefluxana's.
# A task or firewall rule must point at a program inside the component's own folders, a service must run
# exactly the recorded executable, HWiNFO must still be the very uninstall entry this installer created,
# and the files that say what was installed must be writable by administrators only. When that cannot
# be shown, the thing is kept and the reason is given.

$script:KeptSchema = 1
$script:MaxRecordBytes = 4MB
$script:PlainName = '^[^\\/"*?\[\]\x00-\x1f]{1,256}\z'      # no path, no wildcard
$script:TrayTask = 'wintelefluxana-tray'
$script:ReportFolders = [ordered]@{ incidents = 'incident reports'; diagnostics = 'diagnostics exports'; captures = 'raw benchmark captures' }
$script:ComponentIds = @('frameCapture', 'localStack', 'localData', 'reports', 'hwinfo', 'pawnio')
# What an install creates directly in its data folder. Removing "all local data" removes these and nothing else.
$script:DataRootNames = '^(install-manifest\.json(\.previous)?|install-transaction\.json|grafana-token\.json|kept-components\.json|telegraf|status|influxdb|grafana|users|incidents|diagnostics|captures|output|staging-[0-9a-f]{8,32}|\..+\.tmp)$'

function Get-KeptRecordPath { param([Parameter(Mandatory)][string]$DataRoot) Join-Path $DataRoot 'kept-components.json' }

function Get-RecordValue($Object, [string]$Name) {
    if ($Object -and $Object.PSObject.Properties[$Name]) { $Object.PSObject.Properties[$Name].Value } else { $null }
}

function ConvertTo-FullPath {
    <# The absolute, normalized form of a local path, without a trailing backslash; $null if it is not one. #>
    param([AllowEmptyString()][AllowNull()][string]$Path)
    if (-not $Path) { return $null }
    $p = $Path.Trim().Trim('"')
    if ($p -notmatch '^[A-Za-z]:\\' -or $p -match '[*?]' -or $p.Substring(2).Contains(':')) { return $null }
    try { [IO.Path]::GetFullPath($p).TrimEnd('\') } catch { $null }
}

function Test-PathWithin {
    <# True when Path is one of Roots or inside one of them (whole path components, case-insensitive). #>
    param([AllowEmptyString()][AllowNull()][string]$Path, [string[]]$Roots = @())
    $full = ConvertTo-FullPath $Path
    if (-not $full) { return $false }
    foreach ($r in $Roots) {
        $root = ConvertTo-FullPath $r
        if ($root -and ($full -ieq $root -or $full.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase))) { return $true }
    }
    $false
}

function Get-ProtectedFileProblem {
    <#
    Why a file that says what wintelefluxana installed cannot be trusted ('' if it can): it and its folder
    must be owned and changeable by administrators only, no folder above may let others replace them, and it is not
    reached through a junction or link. Otherwise a standard user could write one (C:\ProgramData lets anyone create a
    folder) and point the elevated uninstaller at anything. The rule is Get-AclTrustProblem's: an administrator's own
    account does not count, because its programs that are not elevated could change the file too.
    #>
    param([Parameter(Mandatory)][string]$Path, $AdminSid = (Get-AdminEquivalentSid))
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return "$Path does not exist" }
    $link = Find-ReparsePointInPath -Path $Path
    if ($link) { return "$Path is reached through a junction or link ($link)" }
    $folder = Split-Path -Parent ([IO.Path]::GetFullPath($Path))
    foreach ($p in $Path, $folder) {
        try { $why = @(Get-AclTrustProblem -Path $p -AdminSid $AdminSid) | Select-Object -First 1 }
        catch { return "the permissions of $p cannot be read ($($_.Exception.Message))" }
        if ($why) { return "$p can be changed by non-administrators ($why)" }
    }
    try { "$(Get-AncestorTrustProblem -Path $folder -AdminSid $AdminSid)" } catch { "the permissions of the folders above $folder cannot be read ($($_.Exception.Message))" }
}

function Read-KeptRecord {
    <#
    The record an earlier uninstall left of what it kept, or $null. Refused (throws) when it is not a
    wintelefluxana record, was written by a newer version, or names folders it cannot own: its data
    folder must be the folder it is in, and the local InfluxDB and Grafana must be the influxdb and
    grafana folders inside its install folder.
    #>
    param([Parameter(Mandatory)][string]$Path, [string]$Json)      # -Json: its text, when the caller has read the file already
    if (-not $PSBoundParameters.ContainsKey('Json')) {
        if (-not (Test-Path -LiteralPath $Path)) { return $null }
        $Json = Get-Content -LiteralPath $Path -Raw
    }
    $r = $Json | ConvertFrom-Json
    if ($r.product -ne 'wintelefluxana') { throw "$Path is not a wintelefluxana record." }
    if ([int]$r.schemaVersion -gt $script:KeptSchema) { throw "$Path was written by a newer wintelefluxana (schema $($r.schemaVersion)); use that version's uninstall.ps1." }
    $here = ConvertTo-FullPath (Split-Path -Parent ([IO.Path]::GetFullPath($Path)))
    if ((ConvertTo-FullPath "$(Get-RecordValue $r 'dataRoot')") -ine $here) { throw "$Path names another data folder ($(Get-RecordValue $r 'dataRoot')) than the one it is in; it is not used." }
    $installRoot = ConvertTo-FullPath "$(Get-RecordValue $r 'installRoot')"
    if (-not $installRoot) { throw "$Path has no valid install folder; it is not used." }
    $unknown = @(@(Get-RecordValue $r 'kept') | Where-Object { $_ -notin $script:ComponentIds })
    if ($unknown.Count) { throw "$Path lists parts this version does not know ($($unknown -join ', ')); it is not used." }
    $ls = Get-RecordValue $r 'localStack'
    if ($ls) {
        foreach ($k in @{ influxHome = 'influxdb'; grafanaHome = 'grafana' }.GetEnumerator()) {
            $v = "$(Get-RecordValue $ls $k.Key)"
            if ($v -and (ConvertTo-FullPath $v) -ine (Join-Path $installRoot $k.Value)) { throw "$Path names $v as the local $($k.Value), not $installRoot\$($k.Value); it is not used." }
        }
        $why = Get-RecordNameProblem -Tasks @(Get-RecordValue $ls 'tasks') -Rules @(Get-RecordValue $ls 'firewallRules')
        if ($why) { throw "$Path is not used: $why." }
    }
    $r
}

function Get-RecordNameProblem {
    <# Why the tasks and firewall rules a record lists cannot be those of the local InfluxDB and Grafana ('' if they can). #>
    param([object[]]$Tasks = @(), [object[]]$Rules = @())
    foreach ($t in @($Tasks | Where-Object { $_ })) {
        if ("$t" -notmatch $script:PlainName -or "$t" -notmatch ' (InfluxDB|Grafana)\z') { return "it names a scheduled task '$t', which is none of wintelefluxana's" }
    }
    foreach ($f in @($Rules | Where-Object { $_ })) {
        if ("$f" -notmatch $script:PlainName -or "$f" -notmatch ' Grafana \(TCP \d{1,5}\)\z') { return "it names a firewall rule '$f', which is none of wintelefluxana's" }
    }
    ''
}

function Get-ManifestProblem {
    <#
    Why an install manifest cannot be one install.ps1 wrote in the folder it is in ('' if it can). Its paths say what an
    upgrade replaces and an uninstall removes, so they must be local, fit together as every version since 1.0.0 recorded
    them, and name the folder the manifest is in as the data folder. Its service, task and firewall rule names must be plain names.
    #>
    param([Parameter(Mandatory)]$Manifest, [Parameter(Mandatory)][string]$Path)
    $schema = Get-RecordValue $Manifest 'schemaVersion'
    if (($schema -isnot [int] -and $schema -isnot [long]) -or $schema -lt 1) { return 'it has no valid schema version' }
    if ("$(Get-RecordValue $Manifest 'mode')" -notin 'local', 'remote') { return "its mode is '$(Get-RecordValue $Manifest 'mode')', not local or remote" }
    $paths = Get-RecordValue $Manifest 'paths'; $settings = Get-RecordValue $Manifest 'settings'
    if ($paths -isnot [Management.Automation.PSCustomObject]) { return 'it lists no folders' }
    if ($settings -isnot [Management.Automation.PSCustomObject]) { return 'it has no settings' }
    $full = @{}
    foreach ($k in 'installRoot', 'dataRoot', 'installDir', 'dataDir', 'config', 'trayDir', 'statusDir', 'appDir', 'localInfluxDb', 'localGrafana', 'localData') {
        $v = Get-RecordValue $paths $k
        if ($null -eq $v -or "$v" -eq '') { if ($k -in 'installRoot', 'dataRoot', 'installDir', 'dataDir') { return "it does not say what its $k is" }; continue }
        $full[$k] = if ($v -is [string]) { ConvertTo-FullPath $v.Replace('/', '\') }
        if (-not $full[$k]) { return "its $k '$v' is not a full path on this PC" }
    }
    $here = ConvertTo-FullPath (Split-Path -Parent $Path)
    if ($full.dataRoot -ine $here) { return "it names another data folder ($($full.dataRoot)) than the one it is in" }
    if ((Split-Path -Parent $full.dataDir) -ine $full.dataRoot) { return "its dataDir $($full.dataDir) is not a folder in $($full.dataRoot)" }
    if ((Split-Path -Parent $full.installDir) -ine $full.installRoot) { return "its installDir $($full.installDir) is not a folder in $($full.installRoot)" }
    $want = @{ config = (Join-Path $full.dataDir 'telegraf.conf'); trayDir = (Join-Path $full.installRoot 'tray'); appDir = (Join-Path $full.installRoot 'app')
        statusDir = (Join-Path $full.dataRoot 'status'); localData = $full.dataRoot }
    foreach ($k in $want.Keys) { if ($full[$k] -and $full[$k] -ine $want[$k]) { return "its $k is $($full[$k]), not $($want[$k])" } }
    # The install root can have changed since (-InstallDir), while an InfluxDB and Grafana that were kept stay where they are.
    foreach ($k in @{ localInfluxDb = 'influxdb'; localGrafana = 'grafana' }.GetEnumerator()) {
        if ($full[$k.Key] -and (Split-Path -Leaf $full[$k.Key]) -ine $k.Value) { return "its $($k.Key) $($full[$k.Key]) is not a folder named $($k.Value)" }
    }
    # -Upgrade takes the folders from the settings, uninstall from the paths: the same ones.
    foreach ($k in 'installDir', 'dataDir') {
        $v = "$(Get-RecordValue $settings $k)"
        if ($v -and (ConvertTo-FullPath $v.Replace('/', '\')) -ine $full[$k]) { return "its settings name another $k ($v) than its paths ($($full[$k]))" }
    }
    $ca = "$(Get-RecordValue $settings 'caCertificate')"
    if ($ca -and -not (Test-PathWithin -Path $ca.Replace('/', '\') -Roots $full.dataDir)) { return "its CA certificate $ca is not in $($full.dataDir)" }
    $services = @(@(Get-RecordValue $Manifest 'services') | Where-Object { $_ })
    foreach ($s in $services) {
        if ("$(Get-RecordValue $s 'name')" -notmatch $script:PlainName) { return "it names a service '$(Get-RecordValue $s 'name')'" }
        $exe = "$(Get-RecordValue $s 'binary')"
        if ((ConvertTo-FullPath $exe.Replace('/', '\')) -ine (Join-Path $full.installDir 'telegraf.exe')) { return "its service '$($s.name)' runs '$exe', not the telegraf.exe in $($full.installDir)" }
    }
    $name = "$(Get-RecordValue $settings 'serviceName')"
    if ($name -and $name -notin @($services | ForEach-Object { "$($_.name)" })) { return "its settings name a service '$name' that it does not list" }
    Get-RecordNameProblem -Tasks @(@(Get-RecordValue $Manifest 'scheduledTasks') | Where-Object { $_ -cne $script:TrayTask }) -Rules @(Get-RecordValue $Manifest 'firewallRules')
}

function Read-InstallRecord {
    <#
    What a file in the data folder says about an install: the manifest, what an uninstall kept, or the journal of an
    install that did not finish. $null when there is no such file, else Path, Record and Problem: why somebody who is not
    an administrator could have written it (Get-ProtectedFileProblem; '' when only administrators could).
    The file is opened once: while it is open nobody can change, replace or move it, so what is checked is what is
    used. Do not read it again. -TrustedOnly: with a Problem nothing in it is looked at, and Record stays $null.
    Throws when it cannot be read (an UnauthorizedAccessException when this account may not), or says what no install of this folder can have recorded.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][ValidateSet('manifest', 'kept', 'journal')][string]$Kind, [switch]$TrustedOnly,
          [scriptblock]$TrustProblem = { param($file) Get-ProtectedFileProblem -Path $file })
    $full = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path))
    $r = [pscustomobject]@{ Path = $full; Record = $null; Problem = '' }
    try { $file = [IO.File]::Open($full, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read) }
    catch {
        $e = $_.Exception.GetBaseException()
        if ($e -is [IO.FileNotFoundException] -or $e -is [IO.DirectoryNotFoundException]) { return $null }
        $text = "$full cannot be read ($($e.Message.TrimEnd('.')))."
        if ($e -is [UnauthorizedAccessException]) { throw (New-Object UnauthorizedAccessException $text) }
        throw $text
    }
    try {
        $r.Problem = "$(& $TrustProblem $full)"
        if ($r.Problem -and $TrustedOnly) { return $r }
        if ($file.Length -gt $script:MaxRecordBytes) { throw "$full is larger than $script:MaxRecordBytes bytes; it is not used." }
        $text = (New-Object IO.StreamReader($file, (New-Object Text.UTF8Encoding $false), $true)).ReadToEnd()
    } finally { $file.Dispose() }
    try { $json = $text | ConvertFrom-Json } catch { throw "$full is damaged: it is not valid JSON ($($_.Exception.Message)). It is not used." }
    if ($json -isnot [Management.Automation.PSCustomObject]) { throw "$full is damaged: it holds no record. It is not used." }
    switch ($Kind) {
        'manifest' {
            $r.Record = Read-WtfManifest -Path $full -Json $text
            $why = Get-ManifestProblem -Manifest $r.Record -Path $full
            if ($why) { throw "$full is not a manifest this install can have written: $why. It is not used." }
        }
        'kept' { $r.Record = Read-KeptRecord -Path $full -Json $text }
        'journal' { $r.Record = $json }
    }
    $r
}

function Get-ServiceExecutablePath {
    <# The program a service command line runs (quoted or not), as a full path; $null if it cannot be read. #>
    param([AllowEmptyString()][AllowNull()][string]$CommandLine)
    if (-not $CommandLine) { return $null }
    $c = $CommandLine.Trim()
    if ($c.StartsWith('"')) { $end = $c.IndexOf('"', 1); if ($end -lt 0) { return $null }; return ConvertTo-FullPath $c.Substring(1, $end - 1) }
    # Unquoted: the shortest prefix ending in .exe (how Windows resolves an unquoted path with spaces).
    if ($c -match '^(.+?\.exe)(\s|$)') { return ConvertTo-FullPath $Matches[1] }
    ConvertTo-FullPath ($c -split '\s+')[0]
}

function Test-OwnedServiceBinary {
    <# True only when the service runs exactly the recorded executable (not a path that merely contains it). #>
    param([AllowEmptyString()][AllowNull()][string]$CommandLine, [Parameter(Mandatory)][string]$Binary)
    $exe = Get-ServiceExecutablePath $CommandLine
    [bool]($exe -and $exe -ieq (ConvertTo-FullPath $Binary))
}

function Get-TaskActionTarget {
    <#
    What each action of a scheduled task runs: the program, or for a PowerShell (also through conhost
    --headless) the script given to -File. Environment variables are expanded. A target that cannot be
    read is returned as '' (so the task is not treated as owned).
    #>
    param([Parameter(Mandatory)]$Task)
    foreach ($a in @($Task.Actions)) {
        $exe = [Environment]::ExpandEnvironmentVariables("$($a.Execute)").Trim().Trim('"')
        $leaf = [IO.Path]::GetFileName($exe)
        if ($leaf -in 'powershell.exe', 'pwsh.exe', 'conhost.exe') {
            $argLine = [Environment]::ExpandEnvironmentVariables("$($a.Arguments)")
            if ($argLine -match '(?i)(?:^|\s)-File\s+"([^"]+)"') { $Matches[1] }
            elseif ($argLine -match '(?i)(?:^|\s)-File\s+(\S+)') { $Matches[1] }
            else { '' }
        } else { $exe }
    }
}

function Get-TaskOwnershipProblem {
    <#
    Why a scheduled task cannot be shown to be one of ours ('' when it can, or when it no longer exists):
    every action must run a program or script inside Roots.
    #>
    param([Parameter(Mandatory)][string]$Name, [string[]]$Roots = @(), $Task)
    if (-not $PSBoundParameters.ContainsKey('Task')) { $Task = Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue }
    if (-not $Task) { return '' }
    $targets = @(Get-TaskActionTarget -Task $Task)
    if (-not $targets.Count) { return "scheduled task '$Name' has no action to check" }
    $foreign = @($targets | Where-Object { -not (Test-PathWithin -Path $_ -Roots $Roots) })
    if ($foreign.Count) { return "scheduled task '$Name' runs $(($foreign | ForEach-Object { if ($_) { $_ } else { '(unreadable)' } }) -join ', '), not wintelefluxana's program" }
    ''
}

function Get-FirewallRuleOwnershipProblem {
    <#
    Why the firewall rules with this display name cannot be shown to be ours ('' when they can, or when
    there are none): each must allow only a program inside Roots.
    #>
    param([Parameter(Mandatory)][string]$DisplayName, [string[]]$Roots = @(), [object[]]$Programs)
    if (-not $PSBoundParameters.ContainsKey('Programs')) {
        $rules = @(Get-NetFirewallRule -DisplayName $DisplayName -ErrorAction SilentlyContinue)
        if (-not $rules.Count) { return '' }
        $Programs = @($rules | ForEach-Object { "$(($_ | Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue).Program)" })
    }
    $foreign = @($Programs | ForEach-Object { [Environment]::ExpandEnvironmentVariables("$_") } | Where-Object { -not (Test-PathWithin -Path $_ -Roots $Roots) })
    if ($foreign.Count) { return "firewall rule '$DisplayName' allows $(($foreign | ForEach-Object { if ($_ -and $_ -ne 'Any') { $_ } else { 'any program' } }) -join ', '), not wintelefluxana's Grafana" }
    ''
}

function Get-HwinfoOwnership {
    <#
    Whether the HWiNFO (or, with -Name, the PawnIO driver) the installer recorded is still that install: the same uninstall registry entry,
    in the same folder, at the same version. Anything else (updated, reinstalled, moved, or a record
    from 1.12.0 without the entry) is not offered for removal, with the reason. Returns Owned and Reason.
    #>
    param($Record, [object[]]$Entries = @(), [string]$Name = 'HWiNFO')
    $no = { param([string]$why) [pscustomobject]@{ Owned = $false; Reason = $why } }
    if (-not $Record) { return (& $no "the installer did not install $Name") }
    $key = "$(Get-RecordValue $Record 'key')"; $dir = "$(Get-RecordValue $Record 'installLocation')".TrimEnd('\'); $ver = "$(Get-RecordValue $Record 'version')"
    if (-not $key -or -not $dir -or -not $ver) { return (& $no 'it was recorded by wintelefluxana 1.12, without enough to tell whether it is still the copy the installer added') }
    $e = @($Entries | Where-Object { "$($_.Key)" -ieq $key }) | Select-Object -First 1
    if (-not $e) { return (& $no "the uninstall entry the installer created is gone ($Name was removed, or reinstalled differently)") }
    if ("$($e.InstallLocation)".TrimEnd('\') -ine $dir) { return (& $no "it is now in $($e.InstallLocation), not in $dir where the installer put it") }
    if ("$($e.Version)" -ne $ver) { return (& $no "it was updated or reinstalled since (the installer added $ver, now $($e.Version))") }
    [pscustomobject]@{ Owned = $true; Reason = '' }
}

function Get-UninstallOptionProblem {
    <# Why uninstall.ps1's options cannot be used together ('' when they can). -NonInteractive promises that nothing asks. #>
    param([switch]$NonInteractive, [switch]$Interactive, [switch]$RemoveHWiNFO, [switch]$RemovePawnIO, [switch]$ConfirmEachStep)
    if (-not $NonInteractive) { return '' }
    if ($Interactive) { return 'Use either -Interactive or -NonInteractive.' }
    if ($ConfirmEachStep) { return '-Confirm asks before each step, so it cannot be combined with -NonInteractive.' }
    if ($RemoveHWiNFO) { return "HWiNFO's own uninstaller opens and asks, so -RemoveHWiNFO cannot be combined with -NonInteractive. Remove HWiNFO in Settings > Apps > Installed apps, or run this without -NonInteractive." }
    if ($RemovePawnIO) { return "PawnIO's own uninstaller opens and asks, so -RemovePawnIO cannot be combined with -NonInteractive. Remove PawnIO in Settings > Apps > Installed apps, or run this without -NonInteractive." }
    ''
}

function Test-UninstallMenu {
    <# Whether uninstall.ps1 shows its menu: asked for, or run without any option from a console; never with -NonInteractive. #>
    param([switch]$NonInteractive, [switch]$Interactive, [int]$OptionCount, [bool]$Console)
    -not $NonInteractive -and ($Interactive -or ($OptionCount -eq 0 -and $Console))
}

function Get-UninstallComponent {
    <#
    The optional components this install added and that are still on the PC, from the install manifest,
    or from the kept record when an earlier uninstall kept some. Each: Id, Label, Description, Default
    (remove or keep), and what to act on (Folders, Tasks, FirewallRules, Hwinfo; PortFilter of localStack). The rest of the install
    (collector service, Telegraf and its config with the credentials, tray, setup copy) is not optional:
    it is always removed. A component that was on the PC before the install is never listed. HWiNFO and PawnIO
    that cannot be shown to be the installer's is left out; -Notes collects why.
    #>
    param($Manifest, $Kept, [object[]]$HwinfoEntries = @(), [object[]]$PawnIOEntries = @(), [System.Collections.Generic.List[string]]$Notes)
    $src = if ($Manifest) { $Manifest } else { $Kept }
    if (-not $src) { return @() }
    $paths = Get-RecordValue $src 'paths'
    $installRoot = "$(if ($paths) { Get-RecordValue $paths 'installRoot' } else { Get-RecordValue $src 'installRoot' })"
    $dataRoot = "$(if ($paths) { Get-RecordValue $paths 'dataRoot' } else { Get-RecordValue $src 'dataRoot' })"
    $out = New-Object System.Collections.Generic.List[object]
    $existing = { param([string[]]$p) @($p | Where-Object { $_ -and (Test-Path -LiteralPath $_) }) }

    # Frame capture: only the PresentMon copy in our own folder (a PresentMon that was on the PC stays where it is).
    if ($installRoot) {
        $fc = & $existing @((Join-Path $installRoot 'presentmon'), (Join-Path $installRoot 'presentmon.previous'))
        if ($fc.Count) {
            $out.Add([pscustomobject]@{ Id = 'frameCapture'; Label = 'Frame capture'; Description = "the PresentMon copy in $(Join-Path $installRoot 'presentmon')"
                Default = 'remove'; Folders = $fc; Tasks = @(); FirewallRules = @(); Hwinfo = $null })
        }
    }

    # The local InfluxDB and Grafana programs, their startup tasks and firewall rule.
    if ($Manifest) {
        $homes = @((Get-RecordValue $paths 'localInfluxDb'), (Get-RecordValue $paths 'localGrafana') | Where-Object { $_ })
        $tasks = @(@($Manifest.scheduledTasks) | Where-Object { $_ -and $_ -ne $script:TrayTask })
        $rules = @(@($Manifest.firewallRules) | Where-Object { $_ })
        $port = [int](Get-RecordValue $Manifest 'portFilter')
    } else {
        $ls = Get-RecordValue $Kept 'localStack'
        $homes = @((Get-RecordValue $ls 'influxHome'), (Get-RecordValue $ls 'grafanaHome') | Where-Object { $_ })
        $tasks = @(@(Get-RecordValue $ls 'tasks') | Where-Object { $_ })
        $rules = @(@(Get-RecordValue $ls 'firewallRules') | Where-Object { $_ })
        $port = [int](Get-RecordValue $ls 'portFilter')
    }
    if ($homes.Count) {
        $out.Add([pscustomobject]@{ Id = 'localStack'; Label = 'Local InfluxDB and Grafana'; Description = 'the programs, their startup tasks and firewall rule'
            Default = 'remove'; Folders = $homes; Tasks = $tasks; FirewallRules = $rules; PortFilter = $port; Hwinfo = $null })
    }

    # What was collected: InfluxDB's history and accounts, Grafana's settings and dashboards, and the benchmark sessions
    # kept here (Get-TrayUserStore), which any install can have.
    if ($dataRoot) {
        $data = @(& $existing @((Join-Path $dataRoot 'influxdb'), (Join-Path $dataRoot 'grafana')))
        $sessions = @(& $existing @((Join-Path $dataRoot 'users')))
        $what = @($(if ($data.Count) { 'the InfluxDB data, the Grafana settings and dashboards' }), $(if ($sessions.Count) { 'the benchmark sessions' })) | Where-Object { $_ }
        $data += $sessions
        if ($data.Count) {
            $out.Add([pscustomobject]@{ Id = 'localData'; Label = 'Local history'; Description = "$($what -join ' and ') on this PC"
                Default = 'keep'; Folders = $data; Tasks = @(); FirewallRules = @(); Hwinfo = $null })
        }
        $rep = & $existing @($script:ReportFolders.Keys | ForEach-Object { Join-Path $dataRoot $_ })
        if ($rep.Count) {
            $names = @($rep | ForEach-Object { $script:ReportFolders[(Split-Path -Leaf $_)] }) -join ', '
            $out.Add([pscustomobject]@{ Id = 'reports'; Label = 'Reports'; Description = "$names in $dataRoot"
                Default = 'remove'; Folders = $rep; Tasks = @(); FirewallRules = @(); Hwinfo = $null })
        }
    }

    # HWiNFO: only the copy the installer itself installed (WinGet), and only while it is still exactly that install.
    $hw = if ($Manifest) { Get-RecordValue (Get-RecordValue $Manifest 'settings') 'hwinfoInstalled' } else { Get-RecordValue $Kept 'hwinfo' }
    if ($hw) {
        $own = Get-HwinfoOwnership -Record $hw -Entries $HwinfoEntries
        if ($own.Owned) {
            $out.Add([pscustomobject]@{ Id = 'hwinfo'; Label = 'HWiNFO'; Description = "installed by the wintelefluxana installer (WinGet $($hw.id) $($hw.version)); other programs may use it too"
                Default = 'keep'; Folders = @(); Tasks = @(); FirewallRules = @(); Hwinfo = $hw })
        } elseif ($null -ne $Notes) { $Notes.Add("HWiNFO is not offered for removal: $($own.Reason). Remove it in Settings > Apps > Installed apps if you want to.") }
    }
    # The PawnIO driver (2.0 on LibreHardwareMonitor): the same rule. Its record is in Hwinfo, as the program to remove last.
    $pw = if ($Manifest) { Get-RecordValue (Get-RecordValue $Manifest 'settings') 'pawnIOInstalled' } else { Get-RecordValue $Kept 'pawnio' }
    if ($pw) {
        $own = Get-HwinfoOwnership -Record $pw -Entries $PawnIOEntries -Name 'PawnIO'
        if ($own.Owned) {
            $out.Add([pscustomobject]@{ Id = 'pawnio'; Label = 'PawnIO driver'; Description = "installed by the wintelefluxana installer (WinGet $($pw.id) $($pw.version)); other hardware tools may use it too"
                Default = 'keep'; Folders = @(); Tasks = @(); FirewallRules = @(); Hwinfo = $pw })
        } elseif ($null -ne $Notes) { $Notes.Add("PawnIO is not offered for removal: $($own.Reason). Remove it in Settings > Apps > Installed apps if you want to.") }
    }
    $out.ToArray()
}

function Get-UninstallComponentLine {
    <# One component and what happens to it, for the plan: "Keep    <label>: <what it is>". #>
    param([Parameter(Mandatory)]$Component, [Parameter(Mandatory)][ValidateSet('keep', 'remove')][string]$Choice)
    $also = if ($Choice -eq 'keep' -and $Component.Id -eq 'localStack') { '. They keep running' }
    "$(if ($Choice -eq 'keep') { 'Keep  ' } else { 'Remove' })  $($Component.Label): $($Component.Description)$also"
}

function Resolve-UninstallChoice {
    <#
    Remove or keep for each component: the explicit choice where given (Choices: Id -> 'remove'/'keep'),
    else its default. The local InfluxDB and Grafana cannot run without their data: keeping them keeps
    it, and asking for both "keep the programs" and "remove the data" is refused.
    #>
    param([object[]]$Components = @(), [hashtable]$Choices = @{})
    $r = [ordered]@{}
    foreach ($c in $Components) { $r[$c.Id] = $(if ($Choices.ContainsKey($c.Id)) { $Choices[$c.Id] } else { $c.Default }) }
    if ($r.Contains('localStack') -and $r['localStack'] -eq 'keep' -and $r.Contains('localData')) {
        if ($Choices.ContainsKey('localData') -and $Choices['localData'] -eq 'remove') {
            throw 'The local InfluxDB and Grafana cannot be kept without their data: choose either -KeepLocalStack or -RemoveData.'
        }
        $r['localData'] = 'keep'
    }
    $r
}

function New-KeptRecord {
    <#
    What an uninstall leaves of the install that wintelefluxana should still be able to remove: the local
    InfluxDB and Grafana, the frame capture folder, data and reports (found again in the data folder).
    $null when nothing of that is kept. HWiNFO and PawnIO are recorded only with -HwinfoPending and -PawnIOPending (removal was asked
    for and did not happen, so a later uninstall can try again); kept on purpose, it is a program like any other.
    #>
    param([object[]]$Components = @(), [System.Collections.IDictionary]$Choice, [string]$InstallRoot, [string]$DataRoot, [string]$Version, $HwinfoPending, $PawnIOPending)
    $kept = @($Components | Where-Object { $Choice[$_.Id] -eq 'keep' -and $_.Id -notin 'hwinfo', 'pawnio' })
    if (-not $kept.Count -and -not $HwinfoPending -and -not $PawnIOPending) { return $null }
    $rec = [ordered]@{ schemaVersion = $script:KeptSchema; product = 'wintelefluxana'; version = $Version; keptAt = [DateTime]::UtcNow.ToString('o')
        installRoot = $InstallRoot; dataRoot = $DataRoot; kept = @($kept | ForEach-Object { $_.Id }); localStack = $null; hwinfo = $null; pawnio = $null }
    $ls = $kept | Where-Object Id -eq 'localStack'
    if ($ls) {
        $rec.localStack = [ordered]@{ influxHome = @($ls.Folders | Where-Object { (Split-Path -Leaf $_) -eq 'influxdb' })[0]
            grafanaHome = @($ls.Folders | Where-Object { (Split-Path -Leaf $_) -eq 'grafana' })[0]; tasks = @($ls.Tasks); firewallRules = @($ls.FirewallRules); portFilter = $ls.PortFilter }
    }
    if ($HwinfoPending) { $rec.hwinfo = $HwinfoPending; $rec.kept = @($rec.kept) + 'hwinfo' }
    if ($PawnIOPending) { $rec.pawnio = $PawnIOPending; $rec.kept = @($rec.kept) + 'pawnio' }
    $rec
}

function Get-KeptStack {
    <# The local InfluxDB and Grafana a kept record holds, in the shape install.ps1 uses for a stack it keeps. #>
    param($Kept)
    $ls = Get-RecordValue $Kept 'localStack'
    if (-not $ls) { return $null }
    [ordered]@{ Tasks = @(@(Get-RecordValue $ls 'tasks') | Where-Object { $_ }); Rules = @(@(Get-RecordValue $ls 'firewallRules') | Where-Object { $_ }); PortFilter = [int](Get-RecordValue $ls 'portFilter')
        InfluxHome = Get-RecordValue $ls 'influxHome'; GrafanaHome = Get-RecordValue $ls 'grafanaHome'; DataRoot = Get-RecordValue $Kept 'dataRoot'; Remove = $false }
}

function Get-DataRootEntry {
    <#
    The entries of a data folder, split into Owned (names an install creates there) and Foreign (anything
    else, which "remove all local data" leaves in place). -Exclude: owned names to leave out (the manifest
    and the record, which go last).
    #>
    param([Parameter(Mandatory)][string]$DataRoot, [string[]]$Exclude = @())
    $owned = New-Object System.Collections.Generic.List[string]; $foreign = New-Object System.Collections.Generic.List[string]
    if ([IO.Directory]::Exists($DataRoot)) {
        foreach ($e in Get-ChildItem -LiteralPath $DataRoot -Force) {
            if ($e.Name -in $Exclude) { continue }
            if ($e.Name -match $script:DataRootNames) { $owned.Add($e.FullName) } else { $foreign.Add($e.Name) }
        }
    }
    [pscustomobject]@{ Owned = $owned.ToArray(); Foreign = $foreign.ToArray() }
}

Export-ModuleMember -Function Get-UninstallOptionProblem, Test-UninstallMenu, Get-KeptRecordPath, Read-KeptRecord, Read-InstallRecord, Get-ManifestProblem, Get-UninstallComponent, Get-UninstallComponentLine, Resolve-UninstallChoice, New-KeptRecord, Get-KeptStack,
    Get-HwinfoOwnership, Get-ProtectedFileProblem, Test-PathWithin, Get-ServiceExecutablePath, Test-OwnedServiceBinary, Get-TaskActionTarget,
    Get-TaskOwnershipProblem, Get-FirewallRuleOwnershipProblem, Get-DataRootEntry
