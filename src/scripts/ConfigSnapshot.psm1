# Snapshot of the PC configuration that tends to explain "it started after...": drivers, BIOS,
# Windows build, GPU power limit, memory speed, scheduler and power settings, tool versions.
# Used by Watch-ConfigChanges.ps1 (change markers), the benchmark scripts (what was tested) and
# Get-IncidentReport.ps1. Values are plain strings so snapshots compare and serialise simply.
# No serial numbers or user names are collected.
Set-StrictMode -Version 2

function Add-Item($snap, [string]$Key, [string]$Category, [string]$Label, $Value) {
    if ($null -eq $Value -or "$Value".Trim() -eq '') { return }
    $snap[$Key] = [ordered]@{ Category = $Category; Label = $Label; Value = "$Value".Trim() }
}

function Get-ConfigSnapshot {
    <#
    .SYNOPSIS
    Returns an ordered dictionary: key -> @{ Category; Label; Value }. Every source is optional:
    a failing query simply leaves its items out.
    #>
    param([string]$TelegrafExe, [string]$NvidiaSmi = 'nvidia-smi.exe')
    $snap = [ordered]@{}
    try {
        $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        Add-Item $snap 'windows.build' 'windows' 'Windows build' ("$($cv.CurrentBuild).$($cv.UBR)" + $(if ($cv.PSObject.Properties['DisplayVersion']) { " ($($cv.DisplayVersion))" }))
    } catch { Write-Verbose "Windows version: $_" }
    try {
        $b = Get-CimInstance Win32_BIOS -ErrorAction Stop
        $date = if ($b.ReleaseDate) { ([datetime]$b.ReleaseDate).ToString('yyyy-MM-dd') } else { '' }
        Add-Item $snap 'bios.version' 'bios' 'BIOS version' ("$($b.SMBIOSBIOSVersion) $date".Trim())
    } catch { Write-Verbose "BIOS: $_" }
    try { Add-Item $snap 'board.model' 'hardware' 'Motherboard' ((Get-CimInstance Win32_BaseBoard -ErrorAction Stop | ForEach-Object { "$($_.Manufacturer) $($_.Product)" }) -join ', ') } catch { Write-Verbose "Board: $_" }
    try { Add-Item $snap 'cpu.model' 'hardware' 'CPU' ((Get-CimInstance Win32_Processor -ErrorAction Stop | ForEach-Object { $_.Name.Trim() }) -join ', ') } catch { Write-Verbose "CPU: $_" }
    try {
        $mods = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop)
        if ($mods.Count) {
            $gb = [math]::Round((($mods | Measure-Object Capacity -Sum).Sum) / 1GB)
            $speed = ($mods | ForEach-Object { $_.ConfiguredClockSpeed } | Where-Object { $_ } | Sort-Object -Unique) -join '/'
            Add-Item $snap 'memory.config' 'memory' 'Memory' ("$($mods.Count) modules, $gb GB" + $(if ($speed) { ", $speed MT/s" }))
        }
    } catch { Write-Verbose "Memory: $_" }
    $smi = Get-Command $NvidiaSmi -ErrorAction SilentlyContinue
    try {
        $i = 0
        foreach ($v in @(Get-CimInstance Win32_VideoController -ErrorAction Stop | Where-Object { $_.Name -notmatch 'Basic Display|Remote|Virtual|Meta|Parsec' } | Sort-Object PNPDeviceID)) {
            Add-Item $snap "gpu.$i.model" 'hardware' "GPU $i" $v.Name
            # NVIDIA drivers are recorded from nvidia-smi below (one marker per update, with the familiar version number).
            if (-not ($smi -and $v.Name -match 'NVIDIA')) { Add-Item $snap "gpu.$i.driver" 'gpu-driver' "GPU $i driver ($($v.Name))" $v.DriverVersion }
            $i++
        }
    } catch { Write-Verbose "Video controllers: $_" }
    if ($smi) {
        try {
            $rows = & $smi.Source --query-gpu=index,name,driver_version,power.limit,enforced.power.limit,vbios_version --format=csv,noheader,nounits 2>$null
            foreach ($r in @($rows)) {
                $c = @("$r" -split ',\s*')
                if ($c.Count -lt 6) { continue }
                Add-Item $snap "nvidia.$($c[0]).driver" 'gpu-driver' "NVIDIA driver (nvidia-smi GPU $($c[0]), $($c[1]))" $c[2]
                Add-Item $snap "nvidia.$($c[0]).power_limit" 'power-limit' "NVIDIA GPU $($c[0]) power limit (W)" $c[3]
                Add-Item $snap "nvidia.$($c[0]).vbios" 'bios' "NVIDIA GPU $($c[0]) VBIOS" $c[5]
            }
        } catch { Write-Verbose "nvidia-smi: $_" }
    }
    try {
        $hags = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -Name HwSchMode -ErrorAction Stop).HwSchMode
        Add-Item $snap 'windows.hags' 'windows' 'Hardware-accelerated GPU scheduling' $(switch ($hags) { 2 { 'on' } 1 { 'off' } default { "$hags" } })
    } catch { Write-Verbose 'HAGS setting not present.' }
    try {
        $plan = & powercfg.exe /getactivescheme 2>$null
        if ("$plan" -match '\(([^)]+)\)\s*$') { Add-Item $snap 'windows.power_plan' 'windows' 'Power plan' $Matches[1] }
    } catch { Write-Verbose "Power plan: $_" }
    try {
        $hw = Get-Process HWiNFO64 -ErrorAction Stop | Select-Object -First 1
        if ($hw.Path) { Add-Item $snap 'tools.hwinfo' 'software' 'HWiNFO version' (Get-Item -LiteralPath $hw.Path).VersionInfo.ProductVersion }
    } catch { Write-Verbose 'HWiNFO not running.' }
    if ($TelegrafExe -and (Test-Path -LiteralPath $TelegrafExe)) {
        Add-Item $snap 'tools.telegraf' 'software' 'Telegraf version' (Get-Item -LiteralPath $TelegrafExe).VersionInfo.ProductVersion
    }
    $snap
}

function Compare-ConfigSnapshot {
    <# Changes between two snapshots (dictionaries or the same shape read back from JSON). #>
    param($Old, [Parameter(Mandatory)]$New)
    $toMap = {
        param($s)
        $m = [ordered]@{}
        if ($null -eq $s) { return $m }
        if ($s -is [System.Collections.IDictionary]) { foreach ($k in $s.Keys) { $m[$k] = $s[$k] } }
        else { foreach ($p in $s.PSObject.Properties) { $m[$p.Name] = $p.Value } }
        $m
    }
    $o = & $toMap $Old; $n = & $toMap $New
    foreach ($k in $n.Keys) {
        $nv = "$($n[$k].Value)"
        if (-not $o.Contains($k)) {
            [pscustomobject]@{ Key = $k; Category = $n[$k].Category; Label = $n[$k].Label; Old = $null; New = $nv; Kind = 'added' }
        } elseif ("$($o[$k].Value)" -ne $nv) {
            [pscustomobject]@{ Key = $k; Category = $n[$k].Category; Label = $n[$k].Label; Old = "$($o[$k].Value)"; New = $nv; Kind = 'changed' }
        }
    }
    foreach ($k in $o.Keys) {
        if (-not $n.Contains($k)) { [pscustomobject]@{ Key = $k; Category = $o[$k].Category; Label = $o[$k].Label; Old = "$($o[$k].Value)"; New = $null; Kind = 'removed' } }
    }
}

function ConvertTo-ProgramList {
    <#
    Installed programs as name -> version, from their uninstall entries, as Windows' installed apps lists them: no
    system components, patches or parts of another program. A version inside a name is left out of the name, so an update
    is a change and not one program removed and another added; versions installed side by side are listed together.
    HWiNFO, Telegraf and the NVIDIA driver are left to the snapshot, which has them already.
    #>
    param([object[]]$Entry = @())
    $value = { param($e, $n) if ($e.PSObject.Properties[$n]) { "$($e.$n)".Trim() } else { '' } }
    $found = @{}
    foreach ($e in $Entry) {
        if (-not $e) { continue }
        $name = & $value $e 'DisplayName'; $ver = & $value $e 'DisplayVersion'
        if (-not $name -or (& $value $e 'SystemComponent') -eq '1' -or (& $value $e 'ParentKeyName') -or (& $value $e 'ParentDisplayName')) { continue }
        if ($name -match '^HWiNFO|^Telegraf\b|^NVIDIA Graphics Driver') { continue }
        if ($name -match '\d+(\.\d+)+') { $ver = $Matches[0]; $name = $name -replace '\s*(-\s*)?\bv?\d+(\.\d+)+', '' }
        $name = ($name -replace '\s+', ' ').Trim(' ', '-'); if (-not $name) { continue }
        if (-not $found.ContainsKey($name)) { $found[$name] = @() }
        if ($ver -and $ver -notin $found[$name]) { $found[$name] += $ver }
    }
    $out = [ordered]@{}
    foreach ($n in $found.Keys | Sort-Object) { $out[$n] = @($found[$n] | Sort-Object) -join ', ' }
    $out
}

function Get-ProgramSnapshot {
    <#
    Installed programs per place they are registered in: "machine", and one for each signed-in user (a hash, not the
    account). A user's list is only readable while they are signed in, hence the separate lists.
    #>
    $sub = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
    $out = [ordered]@{}
    $machine = @(Get-ItemProperty "Registry::HKEY_LOCAL_MACHINE\$sub", 'Registry::HKEY_LOCAL_MACHINE\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue)
    if ($machine.Count) { $out['machine'] = ConvertTo-ProgramList $machine }
    foreach ($sid in @([Microsoft.Win32.Registry]::Users.GetSubKeyNames() | Where-Object { $_ -match '^S-1-(5-21|12-1)-[\d-]+$' })) {
        $h = [Security.Cryptography.SHA256]::Create()
        try { $id = -join ($h.ComputeHash([Text.Encoding]::UTF8.GetBytes($sid))[0..5] | ForEach-Object { $_.ToString('x2') }) } finally { $h.Dispose() }
        $out["user-$id"] = ConvertTo-ProgramList @(Get-ItemProperty "Registry::HKEY_USERS\$sid\$sub" -ErrorAction SilentlyContinue)
    }
    $out
}

function Compare-ProgramSnapshot {
    <#
    Programs installed, updated and removed, comparing only the places both snapshots have (a new one is a baseline).
    Returns Title and Text. More than -Max at once (a big update, a new PC) become one summary.
    #>
    param($Old, $New, [int]$Max = 10)
    $map = { param($s) $m = [ordered]@{}; if ($s -is [Collections.IDictionary]) { foreach ($k in $s.Keys) { $m[$k] = $s[$k] } } elseif ($s) { foreach ($p in $s.PSObject.Properties) { $m[$p.Name] = $p.Value } }; $m }
    $o = & $map $Old; $n = & $map $New
    $all = @(foreach ($place in $n.Keys) {
        if (-not $o.Contains($place)) { continue }
        $a = & $map $o[$place]; $b = & $map $n[$place]
        foreach ($k in $b.Keys) {
            if (-not $a.Contains($k)) { [pscustomobject]@{ Title = "$k installed"; Text = "Now: $(if ($b[$k]) { $b[$k] } else { 'no version given' })" } }
            elseif ("$($a[$k])" -ne "$($b[$k])") { [pscustomobject]@{ Title = "$k updated"; Text = "$($a[$k]) -> $($b[$k])" } }
        }
        foreach ($k in $a.Keys) { if (-not $b.Contains($k)) { [pscustomobject]@{ Title = "$k removed"; Text = "Was: $($a[$k])" } } }
    })
    if ($all.Count -le $Max) { return $all }
    $text = @($all | ForEach-Object Title) -join '; '
    [pscustomobject]@{ Title = "$($all.Count) programs changed"; Text = $(if ($text.Length -gt 1000) { $text.Substring(0, 997) + '...' } else { $text }) }
}

function ConvertTo-WindowsUpdateChange {
    <#
    An installed update's title as Windows records it, as Category and Title. Defender's definitions arrive several times
    a day: category "defender", which the table shows and the graphs' markers and the incident report leave out.
    #>
    param([Parameter(Mandatory)][string]$Title)
    if ($Title -match 'KB2267602|Security Intelligence Update') { return [pscustomobject]@{ Category = 'defender'; Title = 'Microsoft Defender definitions updated'; Text = $Title } }
    if ($Title -cmatch '^9[A-Z0-9]{11}-(.+)$') { return [pscustomobject]@{ Category = 'software'; Title = "Microsoft Store app updated: $($Matches[1])"; Text = $Title } }
    [pscustomobject]@{ Category = 'windows'; Title = 'Windows update installed'; Text = $Title }
}

function Get-WindowsUpdateChange {
    <# Updates Windows Update installed after -After (System log, WindowsUpdateClient event 19), oldest first, with their Time. #>
    param([Parameter(Mandatory)][datetime]$After, [int]$Max = 200)
    $ev = @(try { Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WindowsUpdateClient'; Id = 19; StartTime = $After.ToLocalTime() } -MaxEvents $Max -ErrorAction Stop }
        catch { Write-Verbose "Windows Update events: $_" })      # none is an error for Get-WinEvent
    foreach ($e in $ev | Sort-Object TimeCreated) {
        if ($e.TimeCreated.ToUniversalTime() -le $After.ToUniversalTime() -or -not $e.Properties.Count) { continue }
        $c = ConvertTo-WindowsUpdateChange -Title "$($e.Properties[0].Value)"
        $c | Add-Member -NotePropertyName Time -NotePropertyValue $e.TimeCreated.ToUniversalTime() -PassThru
    }
}

Export-ModuleMember -Function Get-ConfigSnapshot, Compare-ConfigSnapshot, ConvertTo-ProgramList, Get-ProgramSnapshot, Compare-ProgramSnapshot, ConvertTo-WindowsUpdateChange, Get-WindowsUpdateChange
