# The local stack (install.ps1 -Local: InfluxDB and Grafana on this PC) as part of the install
# transaction. Install-LocalStack.ps1 -Transactional records what existed before and keeps replaced
# program folders and configs aside; install.ps1 then either completes (deletes what was kept aside)
# or undoes it together with the Telegraf part, so a failed install leaves no half-installed stack.
Set-StrictMode -Version 2
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')

function Stop-StackTask {
    # Stops the task and every process running from its folders. Grafana's data-source plugins run as
    # separate processes that keep running (orphaned) if only grafana.exe is stopped.
    param([string]$Name, [string[]]$Roots)
    if (Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue) { Stop-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue }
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
        $tk = Get-ScheduledTask -TaskName $Tasks[$k] -ErrorAction SilentlyContinue | Select-Object -First 1
        $existed["$($k)Task"] = [bool]$tk
        if ($tk) {
            # "Running" also when the program runs from its folder while Task Scheduler no longer counts it as the
            # task's instance (seen after a task was registered anew over a running one).
            $state = "$($tk.State)"; $homeDir = $Paths["$($k)Home"]
            if ($state -eq 'Ready' -and $homeDir -and @(Get-StackProcess -Roots @($homeDir.TrimEnd('\') + '\')).Count) { $state = 'Running' }
            $taskBefore[$k] = [pscustomobject]@{ Xml = (Export-ScheduledTask -TaskName $tk.TaskName -TaskPath $tk.TaskPath); State = $state }
        }
    }
    [ordered]@{ InstallRoot = $InstallRoot; DataRoot = $DataRoot; Paths = $Paths; Tasks = $Tasks; FirewallRule = $FirewallRule; Existed = $existed; TaskBefore = $taskBefore
        ProgramPrevious = [ordered]@{}; ConfigPrevious = [ordered]@{}; Done = $false }
}

function Save-StackConfigBackup {
    <# Keeps an existing config file aside (once per transaction) before it is rewritten. #>
    param($Transaction, [Parameter(Mandatory)][string]$Path)
    if (-not $Transaction -or $Transaction.ConfigPrevious.Contains($Path) -or -not (Test-Path -LiteralPath $Path)) { return }
    Copy-Item -LiteralPath $Path "$Path.previous" -Force
    $Transaction.ConfigPrevious[$Path] = "$Path.previous"
}

function Undo-LocalStack {
    <#
    Puts the local stack back as it was: replaced program folders and configs are restored, what this
    run created (program and data folders, tasks, the firewall rule) is removed, and tasks that existed
    before get their previous definition and state back (enabled/disabled, running or not). An existing
    firewall rule is never changed by an install, so it needs no restore. Returns what could not be
    undone (nothing = clean).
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
                Move-Item -LiteralPath $prev $homeDir
            } elseif (-not $t.Existed["$($k)Home"] -and (Test-Path -LiteralPath $homeDir)) { Remove-SafePath -Path $homeDir -Under @($t.InstallRoot) }
        } catch { $errs.Add("$k program files: $_") }
        try {
            if (-not $t.Existed["$($k)Data"]) { if (Test-Path -LiteralPath $data) { Remove-SafePath -Path $data -Under @($t.DataRoot) } }
            else {
                foreach ($f in @($t.ConfigPrevious.Keys | Where-Object { $_.StartsWith($data.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) })) {
                    if (Test-Path -LiteralPath $t.ConfigPrevious[$f]) { Move-Item -LiteralPath $t.ConfigPrevious[$f] $f -Force }
                }
            }
        } catch { $errs.Add("$k data/config: $_") }
        try {
            if (-not $t.Existed["$($k)Task"]) { if (Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $task -Confirm:$false } }
            elseif ($t.Contains('TaskBefore') -and $t.TaskBefore.ContainsKey($k)) {
                # The definition it had (program path, arguments, account, triggers, settings) and its state:
                # disabled stays disabled, a task that was running is started, one that was stopped stays stopped.
                $b = $t.TaskBefore[$k]
                Register-ScheduledTask -TaskName $task -Xml $b.Xml -Force | Out-Null
                if ($b.State -eq 'Disabled') { Disable-ScheduledTask -TaskName $task | Out-Null }
                elseif ($b.State -eq 'Running') { Start-ScheduledTask -TaskName $task }
            }
            elseif (Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue) { Start-ScheduledTask -TaskName $task }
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
    foreach ($p in @($t.ConfigPrevious.Values)) { if (Test-Path -LiteralPath $p) { [IO.File]::Delete($p) } }
}

function Test-StackProgramCurrent {
    <#
    True when a program folder holds the pinned release already: its executable is there and its
    stamp (written when it was installed) names this version and the SHA-256 of the download it came
    from. An upgrade then leaves it alone instead of downloading and reinstalling it (Grafana: 500 MB);
    a folder without a stamp (installed before 1.6.2) is reinstalled once.
    #>
    param([Parameter(Mandatory)][string]$ProgramHome, [Parameter(Mandatory)][string]$Executable, [Parameter(Mandatory)][string]$Version, [string]$Sha256)
    $stamp = Join-Path $ProgramHome 'wintelefluxana-version.txt'
    if (-not (Test-Path -LiteralPath $Executable -PathType Leaf) -or -not (Test-Path -LiteralPath $stamp -PathType Leaf)) { return $false }
    (Get-Content -LiteralPath $stamp -Raw).Trim() -ceq "$Version $Sha256".Trim()
}
function Set-StackProgramStamp {
    param([Parameter(Mandatory)][string]$ProgramHome, [Parameter(Mandatory)][string]$Version, [string]$Sha256)
    [IO.File]::WriteAllText((Join-Path $ProgramHome 'wintelefluxana-version.txt'), "$Version $Sha256".Trim(), (New-Object Text.UTF8Encoding $false))
}

function Remove-LocalStack {
    <#
    Removes a local InfluxDB and Grafana that are no longer used (an install moved to a remote
    InfluxDB): their scheduled tasks (stopped, with every process running from their folders), their
    firewall rules and their program folders, if those are safe, project-owned folders under
    InstallRoot. Their data folder is not touched. Throws if anything is left.
    #>
    param([string[]]$Tasks = @(), [string[]]$FirewallRules = @(), [string[]]$ProgramFolders = @(), [Parameter(Mandatory)][string]$InstallRoot)
    $roots = @($ProgramFolders | Where-Object { $_ })
    foreach ($t in @($Tasks | Where-Object { $_ })) {
        Stop-StackTask -Name $t -Roots $roots
        if (Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $t -Confirm:$false }
    }
    if (-not $Tasks.Count -and $roots.Count) { Stop-StackTask -Name '' -Roots $roots }
    foreach ($rule in @($FirewallRules | Where-Object { $_ })) {
        Get-NetFirewallRule -DisplayName $rule -ErrorAction SilentlyContinue | ForEach-Object { Remove-NetFirewallRule -Name $_.Name }
    }
    foreach ($f in $roots) {
        if (-not (Test-Path -LiteralPath $f)) { continue }
        if (-not (Test-SafeRemovalPath -Path $f -Under @($InstallRoot))) { throw "Not deleting '$f': it is not a safe, project-owned folder under $InstallRoot." }
        Remove-SafePath -Path $f -Under @($InstallRoot)
    }
    $left = @($Tasks | Where-Object { $_ -and (Get-ScheduledTask -TaskName $_ -ErrorAction SilentlyContinue) }) + @($roots | Where-Object { Test-Path -LiteralPath $_ })
    if ($left.Count) { throw "Still there: $($left -join ', ')." }
}

Export-ModuleMember -Function Stop-StackTask, New-LocalStackTransaction, Save-StackConfigBackup, Undo-LocalStack, Complete-LocalStack, Remove-LocalStack, Test-StackProgramCurrent, Set-StackProgramStamp
