# The PCs the canvas overview is tried on (tests/CanvasDashboard.Tests.ps1, and by hand to look at them in Grafana): made-up
# hardware from tests/Fixtures.psm1. Each returns the profile's path and the generator's options. ASCII on purpose (5.1).
Import-Module (Join-Path $PSScriptRoot 'Fixtures.psm1')
Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\scripts\SensorChoices.psm1')

$script:Scenarios = [ordered]@{
    'full' = 'A high-end PC with everything'; 'no-wireview' = 'No WireView'; 'air-cooled' = 'Air-cooled, no pump'; 'lhm' = 'LibreHardwareMonitor as the source'
    'no-vram-sensors' = 'A GPU without memory chip sensors'; 'drives' = 'Six drives'; 'high-core' = 'Intel, 8 P-cores and 16 E-cores'; 'server-cores' = '64 cores in 8 CCDs'
    'missing' = 'A third of the sensors gives nothing'; 'stale' = 'Collection stopped'; 'no-game' = 'No game running'; 'warning' = 'An uneven, overloaded connector and a hot GPU'
    'two-gpus' = 'Two graphics cards and an integrated GPU'; 'minimal' = 'CPU load and little else'; 'placed-fans' = 'A liquid cooler, and fans the owner gave names and places'
    'igpu-only' = 'Integrated graphics only'; 'no-fans' = 'No fan or pump sensors'; 'idle' = 'Idle: GPU fans stopped, uneven pins at low load'; 'paused' = 'Collection was paused'; 'no-source' = 'The data source does not answer'
    'historical' = 'A moment in the past'; 'no-data-then' = 'A moment in the past nothing was recorded for'; 'partly' = 'GPU and memory modules give nothing, the rest is current'; 'second-gpu-critical' = 'The other graphics card is critical'
    'hidden-drive-critical' = 'A drive without a place of its own is critical'; 'long-names' = 'Very long names'; 'no-letters' = 'Drives without letters'; 'benchmark' = 'A benchmark is running'
    'balanced-overload' = 'Even pins that all carry too much'; 'many-warnings' = 'Several warnings at once'; 'many-fans' = 'Twelve fans'
    'silent-drive' = 'One of six drives gives nothing'; 'silent-pin' = 'One pin of the power connector gives nothing'; 'chosen-drive' = 'The owner chose one drive, and another one is critical'
    'range-ahead' = 'A range that ends in the future, like Today'; 'capture-failed' = 'LibreHardwareMonitor, and no frame rates can be captured'
    'linux' = 'A Linux PC'; 'linux-warning' = 'A Linux PC with a hot GPU and errors on its link'; 'linux-no-game' = 'A Linux PC, no game running'
}
function Get-CanvasScenarioName { $script:Scenarios }

function Get-NamedCpuReading([string]$Name, [string[]]$Core, [string]$Prefix = 'CPU [#0]: ') {
    $sensor = $Prefix + $Name
    New-SensorReading cpu cpu 'cpu_package_temperature' celsius @{ cpuIndex = 0 } $sensor 'CPU Package' 'hwinfo'
    New-SensorReading cpu cpu 'cpu_package_power' watt @{ cpuIndex = 0 } $sensor 'CPU Package Power' 'hwinfo'
    New-SensorReading cpu cpu 'cpu_total_usage' percent @{ cpuIndex = 0 } $sensor 'Total CPU Usage' 'hwinfo'
    New-SensorReading cpu cpu 'cpu_average_effective_clock' mhz @{ cpuIndex = 0 } $sensor 'Average Effective Clock' 'hwinfo'
    foreach ($c in $Core) {
        if ($c -match '^\d+$') { New-SensorReading cpu cpu 'cpu_core_temperature' celsius @{ cpuIndex = 0; coreIndex = $c } $sensor "Core $c" 'hwinfo'; New-SensorReading cpu cpu 'cpu_core_clock' mhz @{ cpuIndex = 0; coreIndex = $c } $sensor "Core $c Clock" 'hwinfo' }
        else { New-SensorReading cpu cpu "${c}_temperature" celsius @{ cpuIndex = 0 } $sensor "$c" 'hwinfo'; New-SensorReading cpu cpu "${c}_clock" mhz @{ cpuIndex = 0 } $sensor "$c Clock" 'hwinfo' }
    }
}
function Get-DriveReading([string]$Letter, [string]$Name) {
    $id = "${Letter}:"
    New-SensorReading drive "drive[$id]" 'drive_temperature' celsius @{ driveId = $id } "S.M.A.R.T.: $Name (XXXX) [$id]" 'Drive Temperature' 'hwinfo'
    New-SensorReading drive "drive[$id]" 'drive_remaining_life' percent @{ driveId = $id } "S.M.A.R.T.: $Name (XXXX) [$id]" 'Drive Remaining Life' 'hwinfo'
    New-SensorReading drive "drive[$id]" 'drive_activity' percent @{ driveId = $id; op = 'total' } "Drive: $Name (XXXX) [$id]" 'Total Activity' 'hwinfo'
}
function New-CanvasScenario {
    <# Writes the scenario's profile (and settings) into -Folder: @{ ProfilePath; Options } for New-CanvasDashboard.ps1. #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Folder)
    if (-not $script:Scenarios.Contains($Name)) { throw "No canvas scenario '$Name'" }
    $all = @(Get-HwinfoSensorReading); $smi = $true; $threads = 16; $options = @{}
    $isWireView = { $_.sourceSensorName -match 'WireView' }
    $like = switch ($Name) { 'second-gpu-critical' { 'two-gpus' } { $_ -in 'hidden-drive-critical', 'silent-drive', 'chosen-drive' } { 'drives' } default { $Name } }
    switch ($like) {
        'igpu-only' { $smi = $false; $all = @($all | Where-Object { -not (& $isWireView) -and ($_.component -ne 'gpu' -or $_.tags.gpuKind -eq 'integrated') }) }
        'no-fans' { $all = @($all | Where-Object { $_.unit -ne 'rpm' -and $_.reading -ne 'gpu_fan_duty' }) }
        'many-fans' { $all += foreach ($n in 5..14) { New-SensorReading board board 'board_fan_speed' rpm @{ header = "chassis$n" } 'ASUS ROG STRIX B850-F GAMING WIFI (Nuvoton NCT6701D)' "Chassis Fan $n" 'hwinfo' } }
        'no-letters' {
            $all = @($all | Where-Object { $_.component -ne 'drive' }) + @(foreach ($n in 'Example NVMe 2TB', 'Example SATA 8TB') {
                    New-SensorReading drive "drive[$n]" 'drive_temperature' celsius @{ driveId = $n } "S.M.A.R.T.: $n (XXXX)" 'Drive Temperature' 'hwinfo'; New-SensorReading drive "drive[$n]" 'drive_remaining_life' percent @{ driveId = $n } "S.M.A.R.T.: $n (XXXX)" 'Drive Remaining Life' 'hwinfo' })
        }
        'long-names' {
            $board = 'EXAMPLE MANUFACTURER ULTRA GAMING CARBON WIFI SEVEN MAX EDITION X870E (Nuvoton NCT6799D)'
            $all = @($all | Where-Object { $_.component -notin 'board' }) + @(foreach ($n in 1..3) { New-SensorReading board board 'board_fan_speed' rpm @{ header = "chassis$n" } $board "Front radiator push-pull intake fan number $n" 'hwinfo' }) +
                @(New-SensorReading board board 'board_temperature' celsius @{ probe = 'motherboard' } $board 'Motherboard' 'hwinfo') + @(Get-DriveReading 'D' 'Example Extraordinarily Long Drive Name PRO PLUS Heatsink Edition 8TB')
        }
        'no-wireview' { $all = @($all | Where-Object { -not (& $isWireView) }) }
        'air-cooled' { $all = @($all | Where-Object { $_.unit -ne 'rpm' -or $_.component -ne 'board' -and $_.component -ne 'addon' }) + @(foreach ($h in 'cpu', 'chassis1', 'chassis2') { New-SensorReading board board 'board_fan_speed' rpm @{ header = $h } 'ASUS ROG STRIX B850-F GAMING WIFI (Nuvoton NCT6701D)' $h 'hwinfo' }) }
        'no-vram-sensors' { $all = @($all | Where-Object { $_.reading -notmatch 'gpu_memory_(chip|junction)_temperature|gpu_hot_spot_temperature' }) }
        'drives' { $all += foreach ($d in 'D', 'E', 'F', 'G', 'H') { Get-DriveReading $d "Example Drive $d 4TB" } }
        'high-core' { $threads = 32; $all = @($all | Where-Object { $_.component -ne 'cpu' }) + @(Get-NamedCpuReading 'Intel Core Ultra 9 285K' (@(0..7 | ForEach-Object { "p_core_$_" }) + @(8..23 | ForEach-Object { "e_core_$_" }))) }
        'server-cores' { $threads = 128; $all = @($all | Where-Object { $_.component -ne 'cpu' }) + @(Get-NamedCpuReading 'AMD Ryzen Threadripper 7980X' @(0..63)) }
        'two-gpus' {
            foreach ($r in @($all | Where-Object { $_.sensor -ceq 'gpu[0]' })) {
                $t = @{}; foreach ($p in $r.tags.PSObject.Properties) { $t[$p.Name] = $p.Value }; $t.gpuIndex = 2
                $all += New-SensorReading gpu 'gpu[2]' $r.reading $r.unit $t 'dGPU [#2]: NVIDIA GeForce RTX 4070' $r.sourceReadingName 'hwinfo'
            }
        }
        'placed-fans' {
            $all = @($all | Where-Object { $_.unit -ne 'rpm' -or $_.component -notin 'board', 'addon' })
            $place = [ordered]@{ aio_pump = $null; cpu = $null; chassis1 = @('Rear exhaust', 'rear', 'exhaust'); chassis2 = @('Front top', 'front', 'intake'); chassis3 = @('Front bottom', 'front', 'intake'); chassis4 = @('Spare', $null, $null) }
            $fans = [ordered]@{}
            foreach ($h in $place.Keys) {
                $r = New-SensorReading board board 'board_fan_speed' rpm @{ header = $h } 'ASUS ROG STRIX B850-F GAMING WIFI (Nuvoton NCT6701D)' $h 'hwinfo'; $all += $r
                if ($place[$h]) { $f = [ordered]@{ name = $place[$h][0] }; if ($place[$h][1]) { $f.position = $place[$h][1]; $f.airflow = $place[$h][2] } else { $f.hidden = $true }; $fans[(Get-SensorChoiceId -Reading $r)] = $f }
            }
            $options.SettingsPath = Join-Path $Folder 'canvas-placed-fans-settings.txt'
            [IO.File]::WriteAllText($options.SettingsPath, (ConvertTo-Json ([ordered]@{ schemaVersion = 1; fans = $fans }) -Depth 5))
        }
        'minimal' { $smi = $false; $all = @(New-SensorReading cpu cpu 'cpu_total_usage' percent @{ cpuIndex = 0 } 'AMD Ryzen 5 3600' 'CPU Total' 'lhm'; New-SensorReading system system 'system_memory_load' percent @{} 'Total Memory' 'Memory' 'lhm') }
    }
    switch ($Name) { 'missing' { $options.PreviewState = 'Missing' } 'stale' { $options.PreviewState = 'Stale' } 'no-game' { $options.PreviewState = 'NoGame' } 'warning' { $options.PreviewState = 'Warning' }
        'idle' { $options.PreviewState = 'Idle' } 'paused' { $options.PreviewState = 'Paused' } 'no-source' { $options.PreviewState = 'NoSource' } 'historical' { $options.PreviewState = 'Historical' } 'no-data-then' { $options.PreviewState = 'NoDataThen' }
        'partly' { $options.PreviewState = 'Part' } 'second-gpu-critical' { $options.PreviewState = 'SecondGpu' } 'hidden-drive-critical' { $options.PreviewState = 'HiddenDrive' } 'long-names' { $options.PreviewState = 'LongNames' }
        'benchmark' { $options.PreviewState = 'Benchmark' } 'balanced-overload' { $options.PreviewState = 'Balanced' } 'many-warnings' { $options.PreviewState = 'Many' }
        'silent-drive' { $options.PreviewState = 'SilentDrive' } 'silent-pin' { $options.PreviewState = 'SilentPin' } 'chosen-drive' { $options.PreviewState = 'HiddenDrive' }
        'range-ahead' { $options.PreviewState = 'Ahead' } 'capture-failed' { $options.PreviewState = 'CaptureFailed' } 'linux-warning' { $options.PreviewState = 'Warning' } 'linux-no-game' { $options.PreviewState = 'NoGame' } }
    if ($Name -eq 'chosen-drive') { $options.SettingsPath = Join-Path $Folder 'canvas-chosen-drive-settings.txt'; [IO.File]::WriteAllText($options.SettingsPath, '{"schemaVersion":1,"drives":["drive[E:]","drive[Z:]"]}') }
    if ($Name -in 'lhm', 'capture-failed') { return @{ ProfilePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'examples\sensor-profile-lhm.json'; Options = $options } }
    if ($Name -cmatch '^linux') { return @{ ProfilePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'examples\sensor-profile-kernel.json'; Options = $options } }
    if ($Name -eq 'air-cooled') { $options.SettingsPath = Join-Path $Folder 'canvas-air-cooled-settings.txt'; [IO.File]::WriteAllText($options.SettingsPath, '{"schemaVersion":1,"cooling":"air"}') }
    $path = Join-Path $Folder "canvas-$Name.json"
    New-SensorFixtureProfile -Path $path -Readings $all -NvidiaSmi $smi -LogicalProcessors $threads | Out-Null
    @{ ProfilePath = $path; Options = $options }
}
Export-ModuleMember -Function Get-CanvasScenarioName, New-CanvasScenario
