# What uninstall.ps1 may remove or keep: the optional components an install added, the user's choice
# for each, and the record of what an uninstall kept (so a later uninstall can still remove it, and a
# later install takes it over). Planning only: nothing here changes the PC except Write-KeptRecord.

$script:KeptSchema = 1
$script:TrayTask = 'wintelefluxana-tray'
$script:ReportFolders = [ordered]@{ incidents = 'incident reports'; diagnostics = 'diagnostics exports'; captures = 'raw benchmark captures' }

function Get-KeptRecordPath { param([Parameter(Mandatory)][string]$DataRoot) Join-Path $DataRoot 'kept-components.json' }

function Read-KeptRecord {
    <# The record an earlier uninstall left of what it kept, or $null. #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $r = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    if ($r.product -ne 'wintelefluxana') { throw "$Path is not a wintelefluxana record." }
    if ([int]$r.schemaVersion -gt $script:KeptSchema) { throw "$Path was written by a newer wintelefluxana (schema $($r.schemaVersion)); use that version's uninstall.ps1." }
    $r
}

function Get-RecordValue($Object, [string]$Name) {
    if ($Object -and $Object.PSObject.Properties[$Name]) { $Object.PSObject.Properties[$Name].Value } else { $null }
}

function Test-HwinfoStillInstalled {
    <# The HWiNFO the installer installed is still there: an uninstall entry whose folder is the recorded one. #>
    param($Record, [object[]]$Entries)
    $dir = "$(Get-RecordValue $Record 'installLocation')".TrimEnd('\')
    if (-not $dir) { return $false }
    [bool](@($Entries | Where-Object { "$($_.InstallLocation)".TrimEnd('\') -ieq $dir }).Count)
}

function Get-UninstallComponent {
    <#
    The optional components this install added and that are still on the PC, from the install manifest,
    or from the kept record when an earlier uninstall kept some. Each: Id, Label, Description, Default
    (remove or keep), and what to act on (Folders, Tasks, FirewallRules, Hwinfo). The rest of the install
    (collector service, Telegraf and its config with the credentials, tray, setup copy) is not optional:
    it is always removed. A component that was on the PC before the install is never listed.
    #>
    param($Manifest, $Kept, [object[]]$HwinfoEntries = @())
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

    # The local InfluxDB and Grafana programs, their logon tasks and firewall rule.
    if ($Manifest) {
        $homes = @((Get-RecordValue $paths 'localInfluxDb'), (Get-RecordValue $paths 'localGrafana') | Where-Object { $_ })
        $tasks = @(@($Manifest.scheduledTasks) | Where-Object { $_ -and $_ -ne $script:TrayTask })
        $rules = @(@($Manifest.firewallRules) | Where-Object { $_ })
    } else {
        $ls = Get-RecordValue $Kept 'localStack'
        $homes = @((Get-RecordValue $ls 'influxHome'), (Get-RecordValue $ls 'grafanaHome') | Where-Object { $_ })
        $tasks = @(@(Get-RecordValue $ls 'tasks') | Where-Object { $_ })
        $rules = @(@(Get-RecordValue $ls 'firewallRules') | Where-Object { $_ })
    }
    if ($homes.Count) {
        $out.Add([pscustomobject]@{ Id = 'localStack'; Label = 'Local InfluxDB and Grafana'; Description = 'the programs, their logon tasks and firewall rule (kept: they keep running)'
            Default = 'remove'; Folders = $homes; Tasks = $tasks; FirewallRules = $rules; Hwinfo = $null })
    }

    # Their data: the collected history, accounts and Grafana settings and dashboards.
    if ($dataRoot) {
        $data = & $existing @((Join-Path $dataRoot 'influxdb'), (Join-Path $dataRoot 'grafana'))
        if ($data.Count) {
            $out.Add([pscustomobject]@{ Id = 'localData'; Label = 'Local history'; Description = 'the InfluxDB data and the Grafana settings and dashboards on this PC'
                Default = 'keep'; Folders = $data; Tasks = @(); FirewallRules = @(); Hwinfo = $null })
        }
        $rep = & $existing @($script:ReportFolders.Keys | ForEach-Object { Join-Path $dataRoot $_ })
        if ($rep.Count) {
            $names = @($rep | ForEach-Object { $script:ReportFolders[(Split-Path -Leaf $_)] }) -join ', '
            $out.Add([pscustomobject]@{ Id = 'reports'; Label = 'Reports'; Description = "$names in $dataRoot"
                Default = 'remove'; Folders = $rep; Tasks = @(); FirewallRules = @(); Hwinfo = $null })
        }
    }

    # HWiNFO: only the copy the installer itself installed (WinGet), and only while it is still that install.
    $hw = if ($Manifest) { Get-RecordValue (Get-RecordValue $Manifest 'settings') 'hwinfoInstalled' } else { $null }
    if ($hw -and (Test-HwinfoStillInstalled -Record $hw -Entries $HwinfoEntries)) {
        $out.Add([pscustomobject]@{ Id = 'hwinfo'; Label = 'HWiNFO'; Description = "installed by the wintelefluxana installer (WinGet $($hw.id)); other programs may use it too"
            Default = 'keep'; Folders = @(); Tasks = @(); FirewallRules = @(); Hwinfo = $hw })
    }
    $out.ToArray()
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
    $null when nothing of that is kept. HWiNFO is not recorded: once kept, it is a program like any other.
    #>
    param([object[]]$Components = @(), [System.Collections.IDictionary]$Choice, [string]$InstallRoot, [string]$DataRoot, [string]$Version)
    $kept = @($Components | Where-Object { $Choice[$_.Id] -eq 'keep' -and $_.Id -ne 'hwinfo' })
    if (-not $kept.Count) { return $null }
    $rec = [ordered]@{ schemaVersion = $script:KeptSchema; product = 'wintelefluxana'; version = $Version; keptAt = [DateTime]::UtcNow.ToString('o')
        installRoot = $InstallRoot; dataRoot = $DataRoot; kept = @($kept | ForEach-Object { $_.Id }); localStack = $null }
    $ls = $kept | Where-Object Id -eq 'localStack'
    if ($ls) {
        $rec.localStack = [ordered]@{ influxHome = @($ls.Folders | Where-Object { (Split-Path -Leaf $_) -eq 'influxdb' })[0]
            grafanaHome = @($ls.Folders | Where-Object { (Split-Path -Leaf $_) -eq 'grafana' })[0]; tasks = @($ls.Tasks); firewallRules = @($ls.FirewallRules) }
    }
    $rec
}

function Get-KeptStack {
    <# The local InfluxDB and Grafana a kept record holds, in the shape install.ps1 uses for a stack it keeps. #>
    param($Kept)
    $ls = Get-RecordValue $Kept 'localStack'
    if (-not $ls) { return $null }
    [ordered]@{ Tasks = @(@(Get-RecordValue $ls 'tasks') | Where-Object { $_ }); Rules = @(@(Get-RecordValue $ls 'firewallRules') | Where-Object { $_ })
        InfluxHome = Get-RecordValue $ls 'influxHome'; GrafanaHome = Get-RecordValue $ls 'grafanaHome'; DataRoot = Get-RecordValue $Kept 'dataRoot'; Remove = $false }
}

Export-ModuleMember -Function Get-KeptRecordPath, Read-KeptRecord, Get-UninstallComponent, Resolve-UninstallChoice, New-KeptRecord, Get-KeptStack, Test-HwinfoStillInstalled
