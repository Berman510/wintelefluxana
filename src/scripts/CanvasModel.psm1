# What the canvas overview shows of a PC: its parts, found in the 2.0 hardware profile, the limits their colours follow, the
# conditions that make a part "Warning" or "Critical", and the owner's settings. No places or pictures here
# (New-CanvasDashboard.ps1). SensorQuery.psm1 is the generator's: imported and initialized there, with the profile and what is hidden.

# ------------------------------------------------------------------ limits
function Get-CanvasLimit([Parameter(Mandatory)][string]$CpuVendor) {
    <# The main dashboard's own limits (New-SensorDashboard.ps1; tests/CanvasDashboard.Tests.ps1 keeps them equal): from warning, from critical. #>
    $hot = if ($CpuVendor -eq 'Intel') { 100 } else { 95 }
    @{ Cpu = @(($hot - 10), $hot); Gpu = @(80, 90); Vram = @(90, 100); Dimm = @(60, 75); Drive = @(60, 70); Board = @(85, 100); Connector = @(60, 80)
        Pin = @(8.5, 9.2); Spread = @(3, 5); Ram = @(85, 95); Commit = @(80, 90)
        # Below these.
        Rail12 = @(11.6, 11.4); PinVoltage = @(11.7, 11.4); Life = @(20, 10) }
}

# ------------------------------------------------------------------ settings
$script:Positions = 'front', 'rear', 'top', 'bottom', 'side'
function New-CanvasSetting { [pscustomobject]@{ Hidden = [string[]]@(); TextSize = 'normal'; Cooling = 'auto'; Gpu = $null; Drives = [string[]]@(); Fans = @{} } }
function Read-CanvasSetting {
    <#
    The owner's canvas-settings.json (docs/canvas-dashboard.md), kept apart from the generated dashboard so that it survives
    regeneration. No such file: the defaults. Throws when it cannot be used; what names a sensor this PC no longer has is ignored.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $s = New-CanvasSetting
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $s }
    try { $doc = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path))) } catch { throw "$Path is not valid JSON: $($_.Exception.Message)" }
    $bad = { param($Why) throw "$Path cannot be used: $Why" }
    if ($doc -isnot [Management.Automation.PSCustomObject] -or "$($doc.schemaVersion)" -cne '1') { & $bad 'schemaVersion must be 1.' }
    $known = 'schemaVersion', 'hidden', 'textSize', 'cooling', 'gpu', 'drives', 'fans'
    foreach ($p in $doc.PSObject.Properties) { if ($known -cnotcontains $p.Name) { & $bad "'$($p.Name)' is not a setting." } }
    $parts = 'cooling', 'memory', 'storage', 'wireview', 'psu', 'fans', 'game', 'network', 'pcie', 'board'
    foreach ($h in $doc.hidden) { if ($parts -cnotcontains $h) { & $bad "hidden: '$h' is not one of $($parts -join ', ')." } }
    $s.Hidden = [string[]]@($doc.hidden | Where-Object { $_ })
    if ($null -ne $doc.textSize) { if ('small', 'normal', 'large', 'larger' -cnotcontains $doc.textSize) { & $bad 'textSize must be small, normal, large or larger.' }; $s.TextSize = $doc.textSize }
    if ($null -ne $doc.cooling) { if ('auto', 'liquid', 'air' -cnotcontains $doc.cooling) { & $bad 'cooling must be auto, liquid or air.' }; $s.Cooling = $doc.cooling }
    if ($null -ne $doc.gpu) { if ("$($doc.gpu)" -notmatch '^\d{1,4}\z') { & $bad 'gpu must be the number of a GPU.' }; $s.Gpu = [int]"$($doc.gpu)" }
    foreach ($d in $doc.drives) { if ($d -isnot [string] -or -not $d) { & $bad 'drives must be a list of drive names.' } }
    $s.Drives = [string[]]@($doc.drives | Where-Object { $_ })
    if ($null -ne $doc.fans) {
        if ($doc.fans -isnot [Management.Automation.PSCustomObject]) { & $bad 'fans must be an object, by sensor id.' }
        foreach ($p in $doc.fans.PSObject.Properties) {
            $f = $p.Value
            if ($f -isnot [Management.Automation.PSCustomObject]) { & $bad "fans: '$($p.Name)' is not an object." }
            foreach ($q in $f.PSObject.Properties) { if ('name', 'position', 'airflow', 'hidden' -cnotcontains $q.Name) { & $bad "fans: '$($q.Name)' is not a setting of a fan." } }
            if ($null -ne $f.name -and ($f.name -isnot [string] -or $f.name -match '\p{Cc}' -or $f.name.Length -gt 40)) { & $bad "fans: the name of '$($p.Name)' must be a short text." }
            if ($null -ne $f.position -and $script:Positions -cnotcontains $f.position) { & $bad "fans: position must be one of $($script:Positions -join ', ')." }
            if ($null -ne $f.airflow -and 'intake', 'exhaust' -cnotcontains $f.airflow) { & $bad 'fans: airflow must be intake or exhaust.' }
            if ($null -ne $f.hidden -and $f.hidden -isnot [bool]) { & $bad 'fans: hidden must be true or false.' }
            $s.Fans[$p.Name] = $f
        }
    }
    $s
}

# ------------------------------------------------------------------ parts
function Get-CanvasReading {
    <# The readings of a part that had a value and are not hidden, each its own series: SR's, in the order of their numbers. #>
    param([Parameter(Mandatory)][string]$Component, [Parameter(Mandatory)][string]$Unit, [Parameter(Mandatory)][string]$Reading, [Collections.IDictionary]$Tag = @{}, [string]$Sensor)
    $items = @((SR $Component $Unit $Reading $Tag -Sensor $Sensor -AllGpus).Shown | Where-Object { $_ -and $_.HasValue })
    $keys = [string[]]@(foreach ($i in $items) { [regex]::Replace([regex]::Replace("$($i.Reading)|$($i.Tags.Values -join '|')|$($i.Id)", '(\d+)', '0000000$1'), '(?<!\d)0{1,7}(?=\d{8})', '') })
    [Array]::Sort([Array]$keys, [Array]$items, [Collections.IComparer][StringComparer]::Ordinal)
    $items
}
function Get-FirstReading([string]$Component, [string]$Unit, [string[]]$Reading, [Collections.IDictionary]$Tag = @{}, [string]$Sensor) {
    foreach ($r in $Reading) { $i = @(Get-CanvasReading $Component $Unit $r $Tag $Sensor); if ($i.Count) { return $i[0] } }
}
function Get-HardwareView {
    <# The parts of the PC with their readings; a part without any is $null or empty. #>
    param([Parameter(Mandatory)]$SensorProfile, [Parameter(Mandatory)]$Setting)
    $p = $SensorProfile
    $on = { param($Part) $Setting.Hidden -cnotcontains $Part }
    $v = @{ Limits = Get-CanvasLimit $p.Cpu.Vendor }

    # CPU. An Intel CPU's cores are p_core_<n> and e_core_<n> with HWiNFO; cpu_core_* with a coreIndex otherwise.
    $cores = @(Get-CanvasReading cpu celsius 'cpu_core_temperature|(lp_)?[pe]_core_\d+_temperature')
    $kind = 'Core'
    if (-not $cores.Count) { $cores = @(Get-CanvasReading cpu celsius 'cpu_ccd_temperature'); $kind = 'CCD' }
    # Kinds of cores only where the source names them; one or two CCDs are a line each, not a heat map.
    $groups = @(if ($kind -eq 'Core') {
        foreach ($k in @('P-cores', '^p_core_'), @('E-cores', '^e_core_'), @('LP E-cores', '^lp_e_core_')) { $c = @($cores | Where-Object { $_.Reading -cmatch $k[1] }); if ($c.Count) { @{ Name = $k[0]; Items = $c } } }
        $c = @($cores | Where-Object { $_.Reading -cnotmatch '^(lp_)?[pe]_core_' }); if ($c.Count) { @{ Name = 'Cores'; Items = $c } }
    } elseif ($cores.Count -gt 2) { @{ Name = 'CCDs'; Items = $cores } })
    $effective = Get-FirstReading cpu mhz 'cpu_average_effective_clock'
    $threads = $p.LogicalProcessors
    $physical = @(Get-CanvasReading cpu mhz 'cpu_core_clock|(lp_)?[pe]_core_\d+_clock').Count
    $sockets = @((SR cpu celsius 'cpu_package_temperature').Items | Where-Object { $_ }) | ForEach-Object { $_.Tags['cpuIndex'] } | Select-Object -Unique
    $v.Cpu = @{ Name = $p.Cpu.ShortName; Cores = $cores; CoreGroups = $groups; Ccds = @(if ($kind -eq 'CCD' -and $cores.Count -le 2) { $cores }); Sockets = @($sockets).Count
        # Cores, not logical processors; not said when the sensors do not tell them apart.
        Counts = $(if ($physical -gt 0 -and $physical -le $threads) { "$physical cores, $threads threads" } else { "$threads threads" })
        Temperature = Get-FirstReading cpu celsius 'cpu_package_temperature', 'core_max_temperature', 'cpu_ccd_temperature'
        Power = Get-FirstReading cpu watt 'cpu_package_power', 'cpu_ppt_power'; Load = Get-FirstReading cpu percent 'cpu_total_usage'
        Clock = $(if ($effective) { $effective } else { Get-FirstReading cpu mhz 'cpu_average_clock' }); ClockName = $(if ($effective) { 'Eff. clock' } else { 'Avg. clock' })
        PowerLimit = Get-FirstReading cpu percent 'cpu_ppt_limit_usage'; Thread = Get-FirstReading cpu percent 'cpu_max_thread_usage' }

    # GPUs: the chosen or primary one in full, the others in a line each.
    $gpus = @(foreach ($g in $p.Gpus) {
        $t = @{ gpuIndex = "$($g.GpuIndex)" }
        $board = Get-FirstReading gpu watt 'gpu_power' $t
        $view = @{ Index = $g.GpuIndex; Name = $g.Name -replace '^(NVIDIA|AMD|Intel)\s+|\((TM|R)\)', ''; Integrated = $g.Integrated; Vendor = $g.Vendor
            Temperature = Get-FirstReading gpu celsius 'gpu_temperature', 'gpu_vr_soc_temperature' $t
            HotSpot = Get-FirstReading gpu celsius 'gpu_hot_spot_temperature' $t; Junction = Get-FirstReading gpu celsius 'gpu_memory_junction_temperature' $t; Kind = $(if ($g.Integrated) { 'integrated' } else { 'discrete' })
            Power = $(if ($board) { $board } else { Get-FirstReading gpu watt 'gpu_core_power' $t }); PowerName = $(if ($board) { 'Board power' } else { 'Core power' })
            Load = Get-FirstReading gpu percent 'gpu_core_usage' $t; Clock = Get-FirstReading gpu mhz 'gpu_core_clock' $t
            Memory = Get-FirstReading gpu percent 'gpu_memory_usage' $t; MemoryUsed = Get-FirstReading gpu bytes 'gpu_memory_used', 'gpu_d3d_dedicated_memory_used' $t
            Fans = @(Get-CanvasReading gpu rpm 'gpu_fan_speed' $t); Duty = @(Get-CanvasReading gpu percent 'gpu_fan_duty' $t)
            Chips = @(Get-CanvasReading gpu celsius 'gpu_memory_chip_temperature' $t); Link = Get-FirstReading gpu count 'pcie_link_speed' $t }
        if ($view.Temperature -or $view.Load -or $view.Power -or $view.Clock) { $view }
    })
    $first = if ($null -ne $Setting.Gpu) { $Setting.Gpu } else { $p.Gpu.GpuIndex }
    $v.Gpu = @($gpus | Where-Object { $_.Index -eq $first }) + @($gpus | Where-Object { -not $_.Integrated }) + $gpus | Select-Object -First 1
    $v.OtherGpus = @($gpus | Where-Object { $_.Index -ne $v.Gpu.Index } | Sort-Object { $_.Integrated }, { $_.Index })
    $v.GpuCount = $gpus.Count
    # nvidia-smi counts NVIDIA cards only, in an order of its own: the only one needs no name, of several the name has to tell which. Two of a kind: not known.
    $nvidia = @($p.Gpus | Where-Object { $_.Vendor -eq 'NVIDIA' }); $v.NvidiaSmiFilter = ''; $v.NvidiaSmi = [bool]$p.Gpu.NvidiaSmi -and $v.Gpu -and $v.Gpu.Vendor -eq 'NVIDIA'
    if ($v.NvidiaSmi -and $nvidia.Count -gt 1) {
        $own = "$(@($nvidia | Where-Object { $_.GpuIndex -eq $v.Gpu.Index })[0].Name)"
        $v.NvidiaSmi = @($nvidia | Where-Object { $_.Name -eq $own }).Count -eq 1
        $v.NvidiaSmiFilter = " AND ""name"" =~ /(?i)(^| )$([regex]::Escape($v.Gpu.Name) -replace '\\ ', ' ' -replace '/', '\/')`$/"
    }

    if (& $on 'memory') {
        $v.Memory = @{ Load = Get-FirstReading system percent 'system_memory_load'; Commit = Get-FirstReading system percent 'system_virtual_memory_load'
            Clock = Get-FirstReading memory mhz 'memory_clock'
            Modules = @(foreach ($slot in @(@(Get-CanvasReading dimm celsius 'dimm_temperature') + @(Get-CanvasReading dimm bytes 'dimm_capacity') | ForEach-Object { $_.Tags['dimmSlot'] } | Where-Object { $_ } | Select-Object -Unique)) {
                    $t = @{ dimmSlot = [regex]::Escape($slot) }
                    @{ Slot = $slot; Temperature = Get-FirstReading dimm celsius 'dimm_temperature' $t; Power = Get-FirstReading dimm watt 'dimm_power' $t; Capacity = Get-FirstReading dimm bytes 'dimm_capacity' $t } }) }
    }
    if (& $on 'storage') {
        $drives = @(foreach ($g in @((SR drive celsius '.*').Shown) + @((SR drive percent '.*').Shown) | Where-Object { $_ -and $_.HasValue } | Group-Object Sensor -CaseSensitive) {
            $s = '^' + [regex]::Escape($g.Name) + '\z'
            $id = $g.Group[0].Tags['driveId']
            $name = Get-SensorDisplayName $g.Group[0].SensorName
            @{ Sensor = $g.Name; Id = $id; Letters = @([regex]::Matches("$id", '(?<![A-Za-z])[A-Z]:') | ForEach-Object Value)
                Name = ($name -replace '\s*\[[^\]]*\]$', ''); Temperature = Get-FirstReading drive celsius 'drive_temperature', 'temperature_1_temperature' @{} $s
                Life = Get-FirstReading drive percent 'drive_remaining_life' @{} $s; Active = Get-FirstReading drive percent 'drive_activity' @{ op = 'total' } $s
                Used = Get-FirstReading drive percent 'drive_used_space' @{} $s
                Read = Get-FirstReading drive bytes_per_second 'drive_rate' @{ op = 'read' } $s; Write = Get-FirstReading drive bytes_per_second 'drive_rate' @{ op = 'write' } $s }
        })
        # The owner's drives first, then the Windows drive, where the source gives drive letters. Every drive stays: one that is not drawn counts too.
        $chosen = @(foreach ($want in $Setting.Drives) { $drives | Where-Object { $_.Sensor -ceq $want -or $_.Id -ceq $want } })
        $rest = @($drives | Where-Object { $d = $_; -not @($chosen | Where-Object { $_.Sensor -ceq $d.Sensor }).Count })
        $v.Drives = $chosen + @($rest | Where-Object { $_.Letters -contains $p.SystemDrive }) + @($rest | Where-Object { $_.Letters -notcontains $p.SystemDrive })
    } else { $v.Drives = @(); $chosen = @() }
    $v.DrivesDrawn = if ($chosen.Count -and $chosen.Count -lt $v.Drives.Count) { [math]::Min(2, $chosen.Count) } elseif ($v.Drives.Count -gt 3) { 2 } else { $v.Drives.Count }

    # LibreHardwareMonitor names the board's sensor chip, not the board. Temperatures by what the source calls them; a numbered probe keeps its number, nobody knows what it measures.
    $probe = { param($Rx) @(Get-CanvasReading board celsius 'board_temperature' @{ probe = $Rx })[0] }
    $boardName = @((SR board celsius '.*').Items + (SR board rpm '.*').Items + (SR board volt '.*').Items | ForEach-Object { $_.SensorName } | Where-Object { $_ } | Sort-Object Length)[0]
    $v.Board = @{ Name = $(if ($boardName -and $boardName -notmatch '^(Nuvoton|ITE|Fintek|Winbond|SMSC)\b') { ConvertTo-PanelText ($boardName -replace '\s*\([^()]*\)$', '') }); Vrm = & $probe 'vrm|vrm_mos|mos'; Chipset = & $probe 'chipset.*|pch.*'; Board = & $probe 'motherboard|system|mainboard'
        Probes = @(Get-CanvasReading board celsius 'board_temperature' | Where-Object { $_.Tags['probe'] -cmatch '^temperature_\d+\z' } | Select-Object -First 3) }

    # Fans. Where one sits in the case is only ever what the owner says.
    $all = @(@(Get-CanvasReading board rpm '.*') + @(Get-CanvasReading addon rpm '.*' | Where-Object { $_.Sensor -notmatch '(?i)wireview' }) + @(Get-CanvasReading psu rpm '.*') | ForEach-Object {
        $f = $Setting.Fans[$_.Id]
        if ($f -and $f.hidden) { return }
        $name = "$($_.ReadingName)".Trim(); if (-not $name) { $name = "$($_.Tags['header'])$($_.Reading)" }
        @{ Item = $_; Name = ConvertTo-PanelText $(if ($f.name) { $f.name } else { $name -replace '\s*\[RPM\]$', '' }); Position = $f.position; Airflow = $f.airflow; Key = "$($_.Tags['header'])|$($_.Reading)" }
    })
    foreach ($g in $all | Group-Object { $_.Name } | Where-Object Count -gt 1) {      # "Fan #1" of the board and of a fan controller
        foreach ($f in $g.Group) { $f.Name += ', ' + $(if ($f.Item.Component -eq 'board') { 'board' } else { (ConvertTo-PanelText $f.Item.SensorName) -split ' ' | Select-Object -Last 1 }) }
    }
    $pump = @($all | Where-Object { $_.Key -match '(?i)pump|aio' })[0]
    $cpuFan = @($all | Where-Object { $_.Key -match '(?i)^cpu(_fan)?\d?\|' })[0]
    $kind = if ($Setting.Cooling -ne 'auto') { $Setting.Cooling } elseif ($pump) { 'liquid' } else { 'unknown' }      # a fan at the CPU's header alone does not say what it cools
    if ($kind -eq 'air') { $pump = $null }
    $v.Cooling = if ((& $on 'cooling') -and ($pump -or $cpuFan)) { @{ Kind = $kind; Pump = $pump; Fan = $cpuFan } }
    $v.Fans = @(if (& $on 'fans') { $all | Where-Object { -not $v.Cooling -or ($_ -ne $pump -and $_ -ne $cpuFan) } })
    $v.FanCount = $all.Count

    $wv = '(?i)wireview'
    $component = foreach ($c in 'addon', 'other') { if (@(Get-CanvasReading $c ampere 'pin_\d+_current' @{} $wv).Count) { $c; break } }
    if ($component -and (& $on 'wireview')) {
        $v.WireView = @{ Component = $component; Pins = @(Get-CanvasReading $component ampere 'pin_\d+_current' @{} $wv); Voltages = @(Get-CanvasReading $component volt 'pin_\d+_voltage' @{} $wv)
            Current = Get-FirstReading $component ampere 'total_current' @{} $wv; Power = Get-FirstReading $component watt 'total_power' @{} $wv
            In = Get-FirstReading $component celsius '(onboard_)?temperature_in_temperature' @{} $wv; Out = Get-FirstReading $component celsius '(onboard_)?temperature_out_temperature' @{} $wv }
    }
    if (& $on 'psu') {
        $rail = { param($Rx) @(Get-CanvasReading board volt 'board_voltage' @{ rail = $Rx })[0] }
        $own = @(Get-CanvasReading psu volt '.*(12v|5v|3_3v).*' | Select-Object -First 3)
        $v.Psu = @{ Rails = [bool]($own.Count -or (& $rail '12v|5v|3_3v|3vcc')); Direct = [bool]$own.Count; Own = $own; V12 = & $rail '12v'; V5 = & $rail '5v'; V33 = & $rail '3_3v|3vcc'
            # A whole-system figure only when the power supply measures it.
            Total = Get-FirstReading psu watt '(.*_)?(total|input)(_.*)?_power', 'power' }
    }
    if (& $on 'network') {
        $v.Down = @(Get-CanvasReading network bytes_per_second 'nic_rate' @{ op = 'download' }); $v.Up = @(Get-CanvasReading network bytes_per_second 'nic_rate' @{ op = 'upload' })
    }
    $v
}

# ------------------------------------------------------------------ checks
# What makes a part "Warning" or "Critical", once: the queries (Get-CanvasStateQuery, Get-CanvasIssueQuery) and the preview
# (CanvasPreview.psm1) are both made from this list. A check belongs to a part. "Base": the readings that must have a current
# value for the part to be known at all, so that missing data never looks healthy. Throttling is a warning: the part is protecting
# itself. A power limit is neither: it is how boost works.
function Get-ConditionPair($Set, [object[]]$Limit, [int]$Rank, [string]$Text, [string]$Kind, [string]$Outline, [switch]$Below, [switch]$WarnOnly) {
    <# The two conditions of a pair of limits: from, or below, the first a warning, the second critical. #>
    if (-not $Set.HasValue -or -not $Set.Shown.Count) { return }
    $c = { param($Severity, $From, $To) @{ Set = $Set; Severity = $Severity; From = $From; To = $To; Rank = $Rank; Text = $Text; Kind = $Kind; Outline = $Outline; Below = [bool]$Below } }
    if ($WarnOnly) { return & $c 1 $Limit[1] $null }
    if ($Below) { & $c 1 $Limit[1] $Limit[0]; & $c 1000 $null $Limit[1] } else { & $c 1 $Limit[0] $Limit[1]; & $c 1000 $Limit[1] $null }
}
function Get-ConditionFlag([string]$Component, [string]$Reading, [string]$Sensor, [int]$Severity, [int]$Rank, [string]$Text, [string]$Outline, [Collections.IDictionary]$Tag = @{}, [switch]$AllGpus) {
    foreach ($unit in 'count', 'none') {
        $set = SR $Component $unit $Reading $Tag -Sensor $Sensor -AllGpus:$AllGpus
        if ($set.HasValue -and $set.Shown.Count) { @{ Set = $set; Severity = $Severity; From = 0.5; To = $null; Rank = $Rank; Text = $Text; Kind = 'flag'; Outline = $Outline; Below = $false } }
    }
}
function Get-GpuCondition($Limits, [string]$Text, [int]$Rank, [string]$Outline, [Collections.IDictionary]$Tag = @{}, [switch]$AllGpus) {
    $set = { param($Reading) SR gpu celsius $Reading $Tag -AllGpus:$AllGpus }
    Get-ConditionPair (& $set 'gpu_memory_junction_temperature|gpu_memory_chip_temperature') $Limits.Vram ($Rank + 3) "$Text memory temperature" 'celsius' $Outline
    Get-ConditionFlag gpu 'performance_limit_thermal|throttle_reason_thermal' '' 1 ($Rank + 2) "$Text thermal throttling is active" $Outline $Tag -AllGpus:$AllGpus
    Get-ConditionPair (& $set 'gpu_hot_spot_temperature') $Limits.Gpu ($Rank + 1) "$Text hot spot temperature" 'celsius' $Outline -WarnOnly
    Get-ConditionPair (& $set 'gpu_temperature') $Limits.Gpu $Rank "$Text temperature" 'celsius' $Outline -WarnOnly
}
function Get-CanvasPinMoment {
    <# The WireView's pins, one row per collection that has all that ever had a value: average a, highest h, lowest l. #>
    param([Parameter(Mandatory)]$View)
    $pins = SR $View.WireView.Component ampere 'pin_\d+_current' -Sensor '(?i)wireview'
    "(SELECT ""a"", ""h"", ""l"" FROM (SELECT mean(""value"") AS ""a"", max(""value"") AS ""h"", min(""value"") AS ""l"", count(""value"") AS ""c"" FROM ""wtf_sensor"" WHERE $($pins.Where) GROUP BY time(1s)) WHERE ""c"" >= $($View.WireView.Pins.Count))"
}
function Get-CanvasCheck {
    <#
    The checks of this PC, in the order they are listed: Part, Name, Panel (of the full dashboard), Base, Conditions, Need. Essential
    ones it has no readings for come without a Base: the PC cannot be called healthy then (Limited). Need: the sets of readings
    that decide whether the part is known, each with the readings that had a value when the PC was scanned. All of them must have a
    current one: one drive of six, or the memory of a GPU, must not go missing unseen. Flags are not needed: they come and go.
    #>
    param([Parameter(Mandatory)]$View)
    $l = $View.Limits
    $check = {
        param($Part, $Name, $Panel, [object[]]$Base, [object[]]$Conditions, [switch]$Essential, [switch]$Optional, [string]$Moment)
        $b = @($Base | Where-Object { $_ -and $_.HasValue -and $_.Shown.Count }); $c = @($Conditions | Where-Object { $_ })
        if ($b.Count -and $c.Count) {
            $seen = @(); $need = @(foreach ($set in @($c | Where-Object { $_.Kind -ne 'flag' -and -not $_.Loose } | ForEach-Object { $_.Set }) + $b[0]) {
                    $items = @($set.Shown | Where-Object { $_.HasValue -and (-not $set.PerGpu -or $_.Tags['gpuIndex'] -eq "$($View.Gpu.Index)") })
                    # The base only where no condition is about one of its readings.
                    if (-not $items.Count -or @($items | Where-Object { $seen -ccontains $_.Id }).Count) { continue }
                    $seen += $items.Id; @{ Set = $set; Items = $items } })
            @{ Part = $Part; Name = $Name; Panel = $Panel; Base = $(if (-not $Optional) { $b[0] }); Conditions = $c; Measured = $true; Need = $need; Moment = $Moment }
        } elseif ($Essential) { @{ Part = $Part; Name = $Name; Panel = 0; Base = $null; Conditions = @(); Measured = $false; Need = @(); Moment = '' } }
    }
    $t = SR cpu celsius 'cpu_package_temperature|core_max_temperature'
    if (-not $t.HasValue -or -not $t.Shown.Count) { $t = SR cpu celsius 'cpu_ccd_temperature' }
    & $check 'cpu' 'CPU thermals' 401 $t @(Get-ConditionPair $t $l.Cpu 50 'CPU temperature' 'celsius' 'cpu'
        Get-ConditionFlag cpu 'thermal_throttling_(htc|prochot_cpu|prochot_ext)|core_thermal_throttling|(lp_)?[pe]_core_\d+_thermal_throttling|package_ring_thermal_throttling' '' 1 51 'CPU thermal throttling is active' 'cpu') -Essential
    if ($View.Gpu) {      # the GPU ${gpu} names. One that shares the CPU's chip and cooler has no temperature of its own to miss.
        & $check 'gpu' 'GPU thermals' 301 (SR gpu celsius 'gpu_temperature|gpu_vr_soc_temperature') @(Get-GpuCondition $l 'GPU' 60 'gpu') -Essential:(-not $View.Gpu.Integrated)
        # The others count too, whichever is drawn. An integrated GPU nobody uses may report nothing: that is not a gap.
        if ($View.OtherGpus.Count) {
            $index = { param($Gpus) @{ gpuIndex = (@($Gpus | ForEach-Object { $_.Index }) -join '|') } }
            $discrete = @($View.OtherGpus | Where-Object { -not $_.Integrated }); $conditions = @(foreach ($g in $View.OtherGpus) { Get-GpuCondition $l 'Other GPU:' 56 "gpu$($g.Index)" (& $index @($g)) -AllGpus | ForEach-Object { $_.Loose = $g.Integrated; $_ } })
            & $check 'othergpus' 'Other GPU thermals' 301 (SR gpu celsius 'gpu_temperature|gpu_vr_soc_temperature' (& $index $(if ($discrete.Count) { $discrete } else { $View.OtherGpus })) -AllGpus) $conditions -Optional:(-not $discrete.Count)
        }
    }
    if ($View.WireView) {
        $c = $View.WireView.Component; $wv = '(?i)wireview'
        $pins = SR $c ampere 'pin_\d+_current' -Sensor $wv
        & $check 'wireview' 'GPU power connector' 361 $pins @(Get-ConditionPair $pins $l.Pin 80 'Connector pin current is high' 'ampere' 'wireview'
            Get-ConditionPair (SR $c celsius '(?!.*(limit|threshold)).+' -Sensor $wv) $l.Connector 79 'Connector temperature is high' 'celsius' 'wireview'
            Get-ConditionPair (SR $c volt 'pin_\d+_voltage' -Sensor $wv) $l.PinVoltage 78 'Connector pin voltage is low' 'volt' 'wireview' -Below
            Get-ConditionFlag $c '.*(fault|alarm|warn|over|exceed).*' $wv 1000 77 'The WireView reports a fault' 'wireview')
        # How evenly the pins share the current is a question of its own: even pins can all carry too much. In ampere, not in percent: at low load a small difference is a large percentage.
        $spread = { param($Severity, $From, $To) @{ Set = $pins; Moment = Get-CanvasPinMoment $View; Severity = $Severity; From = $From; To = $To; Rank = 70; Text = 'Connector pins share the current unevenly'; Kind = 'ampere'; Outline = ''; Below = $false } }
        & $check 'balance' 'Connector pin balance' 362 $pins @(& $spread 1 $l.Spread[0] $l.Spread[1]; & $spread 1000 $l.Spread[1] $null
            Get-ConditionFlag $c '.*imbalance.*' $wv 1 69 'The WireView reports an imbalance' '') -Moment (Get-CanvasPinMoment $View)
    }
    if ($View.Memory) {
        $t = SR system percent 'system_memory_load'
        & $check 'memory' 'Memory' 501 $t @(Get-ConditionPair $t $l.Ram 31 'Memory is nearly full' 'percent' 'memory'
            Get-ConditionPair (SR system percent 'system_virtual_memory_load') $l.Commit 30 'Commit charge is nearly full' 'percent' 'memory'
            Get-ConditionPair (SR dimm celsius 'dimm_temperature') $l.Dimm 33 'Memory module temperature' 'celsius' 'memory'
            Get-ConditionFlag dimm 'pmic_(high_temperature|over_voltage|under_voltage)' '' 1000 34 'A memory module reports a power fault' 'memory')
    }
    if ($View.Drives.Count) {
        # Each drive that has a place of its own, then the rest together: none of them can be in trouble unseen.
        $groups = @(for ($i = 0; $i -lt $View.DrivesDrawn; $i++) { , @("drive$i", @($View.Drives[$i])) }) + @(if ($View.Drives.Count -gt $View.DrivesDrawn) { , @('drives.more', @($View.Drives | Select-Object -Skip $View.DrivesDrawn)) })
        $conditions = @(foreach ($g in $groups) {
            $s = '^(?:' + (@($g[1] | ForEach-Object { [regex]::Escape($_.Sensor) }) -join '|') + ')\z'
            Get-ConditionFlag drive 'drive_failure|drive_warning' $s 1000 47 'A drive reports a fault' $g[0]
            Get-ConditionPair (SR drive percent 'drive_remaining_life' -Sensor $s) $l.Life 45 'A drive is near the end of its rated life' 'percent' $g[0] -Below
            foreach ($r in $g[1] | Where-Object { $_.Temperature } | Group-Object { $_.Temperature.Reading }) {      # the temperature that is shown
                Get-ConditionPair (SR drive celsius ([regex]::Escape($r.Name)) -Sensor ('^(?:' + (@($r.Group | ForEach-Object { [regex]::Escape($_.Sensor) }) -join '|') + ')\z')) $l.Drive 46 'Drive temperature' 'celsius' $g[0]
            }
        })
        & $check 'storage' 'Storage' 701 @((SR drive celsius 'drive_temperature|temperature_1_temperature'), (SR drive percent 'drive_remaining_life') | Where-Object { $_.HasValue -and $_.Shown.Count }) $conditions
    }
    $vrm = SR board celsius 'board_temperature' @{ probe = 'vrm|vrm_mos|mos' }; $rest = SR board celsius 'board_temperature' @{ probe = 'chipset.*|pch.*|motherboard|system|mainboard' }
    & $check 'board' 'Motherboard thermals' 604 (SR board celsius 'board_temperature' @{ probe = 'vrm|vrm_mos|mos|chipset.*|pch.*|motherboard|system|mainboard' }) @(Get-ConditionPair $vrm $l.Board 41 'CPU voltage regulator temperature' 'celsius' 'vrm'
        Get-ConditionPair $rest $l.Board 40 'Motherboard temperature' 'celsius' 'boardInfo')
    if ($View.Psu -and $View.Psu.V12) { $t = SR board volt 'board_voltage' @{ rail = '12v' }; & $check 'power' '12 V supply' 601 $t @(Get-ConditionPair $t $l.Rail12 65 'The motherboard measures a low 12 V' 'volt' 'power' -Below) }
}

# ------------------------------------------------------------------ the checks as queries
# A condition's number in the list of problems: a million for a critical one more than for a warning, then its rank.
function Get-CanvasIssueCode([Parameter(Mandatory)]$Condition) { 1000000 * $(if ($Condition.Severity -ge 1000) { 2 } else { 1 }) + $Condition.Rank }
function ConvertTo-QueryNumber($Number) { ([double]$Number).ToString([Globalization.CultureInfo]::InvariantCulture) }
function Get-ConditionSource($Condition) {
    <# Its readings' last values, as "v", and the test. #>
    $by = '"sensor", "reading"'
    $inner = if ($Condition.Moment) { "SELECT last(""x"") AS ""v"" FROM (SELECT ""h"" - ""l"" AS ""x"" FROM $($Condition.Moment))" }
        else { $by = (@('sensor', 'reading') + $Condition.Set.Keys | Select-Object -Unique | ForEach-Object { """$_""" }) -join ', '; "SELECT last(""value"") AS ""v"" FROM ""wtf_sensor"" WHERE $($Condition.Set.Where) GROUP BY $by" }
    $test = @(if ($null -ne $Condition.From) { """v"" >= $(ConvertTo-QueryNumber $Condition.From)" }; if ($null -ne $Condition.To) { """v"" < $(ConvertTo-QueryNumber $Condition.To)" }) -join ' AND '
    @{ From = "($inner)"; Test = $test; By = $by }
}
function Get-CanvasStateSource {
    <#
    The FROM of one query for all states: a row per part that has all its current values ("c" = 1) and a row per reading for which a
    condition holds: its severity (1 or 1000) as "n", "state|<part>" and "outline|<what is drawn>", and 1 as "k". Summed up, each is an answer.
    #>
    param([Parameter(Mandatory)][object[]]$Check)
    foreach ($c in $Check | Where-Object Measured) {
        $own = @($c.Conditions | ForEach-Object { if ($_.Outline) { "outline|$($_.Outline)" } } | Select-Object -Unique)
        # Without a base (an optional part) the part is shown when it has values, and not missed when it has none.
        $base = if ($c.Base) { $c.Base } else { $c.Conditions[0].Set }
        $zero = @('n') + $own | ForEach-Object { "last(""value"") * 0 AS ""$_""" } | Join-Text ', '
        # 1/1024 until all its values are there: some are, and not every one. A power of two, so that sums with it are exact.
        "(SELECT $zero, last(""value"") * 0 + $(if ($c.Base) { '0.0009765625' } else { '0' }) AS ""state|$($c.Part)"", last(""value"") * 0 AS ""c"" FROM ""wtf_sensor"" WHERE $($base.Where))"
        if ($c.Base) {
            $count = 1; $from = "SELECT last(""a"") AS ""v"" FROM $($c.Moment)"
            if (-not $c.Moment) {
                $count = 0; $from = @(foreach ($s in $c.Need) { $count += $s.Items.Count; (Get-ConditionSource @{ Set = $s.Set; Moment = $null; From = $null; To = $null }).From }) -join ', '
            } else { $from = "($from)" }
            "(SELECT ""k"" * 0 - 0.0009765625 AS ""state|$($c.Part)"", ""k"" * 0 + 1 AS ""c"" FROM (SELECT count(""v"") AS ""k"" FROM $from) WHERE ""k"" >= $count)"
        }
        foreach ($x in $c.Conditions) {
            $s = Get-ConditionSource $x
            $names = @('n', "state|$($c.Part)") + @(if ($x.Outline) { "outline|$($x.Outline)" }) | ForEach-Object { """v"" * 0 + $($x.Severity) AS ""$_""" } | Join-Text ', '
            "(SELECT $names, ""v"" * 0 + 1 AS ""k"", ""v"" * 0 AS ""c"" FROM $($s.From) WHERE $($s.Test))"
        }
    }
}
function Join-Text([string]$Separator) { begin { $all = @() } process { $all += $_ } end { $all -join $Separator } }
function Get-CanvasIssueQuery {
    <# A row for each reading for which a condition holds: what ("issue"), its value by kind of quantity, sensor and reading. The one with the highest number is shown. #>
    param([Parameter(Mandatory)][object[]]$Check)
    $all = @($Check | ForEach-Object { $_.Conditions } | Where-Object { $_ })
    if (-not $all.Count) { return }
    $kinds = @($all | ForEach-Object { $_.Kind } | Where-Object { $_ -ne 'flag' } | Sort-Object -Unique)
    # The value moves the number a little, so that of two pins the worse one comes first.
    $from = foreach ($x in $all) {
        $s = Get-ConditionSource $x
        $columns = "(""v"" * $(if ($x.Below) { '-0.001' } else { '0.001' })) + $(Get-CanvasIssueCode $x) AS ""issue"""
        if ($x.Kind -ne 'flag') { $columns += ", ""v"" AS ""issue $($x.Kind)""" }
        "(SELECT $columns FROM $($s.From) WHERE $($s.Test) GROUP BY ""sensor"", ""reading"")"
    }
    $values = @('issue') + @($kinds | ForEach-Object { "issue $_" }) | ForEach-Object { """$_""" } | Join-Text ', '
    "SELECT $values FROM $($from -join ', ') GROUP BY ""sensor"", ""reading"""
}

Export-ModuleMember -Function Get-CanvasLimit, New-CanvasSetting, Read-CanvasSetting, Get-HardwareView, Get-CanvasPinMoment, Get-CanvasCheck, Get-CanvasIssueCode, Get-CanvasStateSource, Get-CanvasIssueQuery, Get-CanvasReading
