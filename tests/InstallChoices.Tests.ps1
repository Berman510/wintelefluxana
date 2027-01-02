# What is turned off (docs/sensor-choices.md) and how the app starts, as install.ps1 handles them before anything is changed: the
# real installer with -GenerateOnly and -WhatIf, its records and files in TestDrive. The transaction itself is tested by
# tests/Invoke-Lifecycle.ps1 on a build machine.

BeforeDiscovery {
    $refused = @(
        @{ Name = 'every sensor off'; Call = '-ExcludeSensor $ids'; Why = 'nothing would be collected' }
        @{ Name = 'a text with a control character'; Call = '-HideSensor "a`tb"'; Why = 'control character' }
        @{ Name = 'an entry that is too long'; Call = "-HidePanel ('p' * 513)"; Why = 'longer than 512' }
        @{ Name = 'a dashboard there is not'; Call = '-Dashboards Tablet'; Why = "does not know 'Tablet'" }
    )
}
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $script:Repo = Get-RepoRoot
    foreach ($m in 'Wtf.Common', 'SensorProfile', 'SensorChoices', 'CollectorInstall') { Import-Module (Join-Path $script:Repo "src\scripts\$m.psm1") -Force }
    $script:Shell = (Get-Process -Id $PID).Path
    $script:Setup = Join-Path $TestDrive 'setup'; $script:Temp = Join-Path $TestDrive 'temp'
    foreach ($d in $Setup, $Temp) { [void][IO.Directory]::CreateDirectory($d) }
    foreach ($f in 'install.ps1', 'dependencies.json', 'VERSION', 'scripts') { Copy-Item -LiteralPath (Join-Path $Repo "src\$f") -Destination $Setup -Recurse }
    # A generator without the choices (they are made on their own) is stood in for: it notes what it was given, and writes a catalog.
    $kit = Join-Path $Setup 'scripts\Dashboards.psm1'
    $text = [IO.File]::ReadAllText($kit)
    if ($text -notmatch 'CatalogPath') {
        [IO.File]::WriteAllText($kit, $text.Replace('function New-WtfDashboardSet {', @'
function New-WtfDashboardSet {
    param($ProfilePath, $OutputDir, $Title, $Uid, [switch]$WireView, [switch]$PresentMon, $Datasource, $Interval, $HwinfoInterval, $CaseDisplay, $HostName, $CaseUid, $CaseHostName, [switch]$LinkHistory, [switch]$FrameCapture, [switch]$DashboardOnly, [string]$ChoicesPath, [string]$CatalogPath)
    [IO.File]::WriteAllText((Join-Path $OutputDir 'dashboard.json'), (ConvertTo-Json @{ title = $Title; uid = $Uid; tags = @() }))
    if ($CatalogPath) { [IO.File]::Copy($ChoicesPath, "$OutputDir\given-choices.json", $true); [IO.File]::WriteAllText($CatalogPath, '{"schemaVersion":1,"sensors":[],"sections":[{"title":"GPU","panels":[{"key":"p301","title":"x"}]}]}') }
}
function New-WtfRealDashboardSet {
'@))
    }
    $script:Collector = New-CollectorDouble -Dir (Join-Path $TestDrive 'collector')
    if (Test-WtfElevated) { $why = Protect-ServiceTree -Path $Collector; if ($why) { throw $why } }      # as installed: an elevated scan refuses a folder an account owns
    $work = Join-Path $TestDrive 'scan'; [void][IO.Directory]::CreateDirectory($work)
    $script:Scan = New-CollectorProfile -Directory $Collector -Source lhm -WorkDirectory $work -ManifestSha256 (Get-TestManifestSha256 $Collector) -Seconds 1 -TimeoutSec 60 `
        -HostFacts ([pscustomobject]@{ ComputerName = 'TEST-PC'; SystemDrive = 'C:'; LogicalProcessors = 16; NvidiaSmiAvailable = $false })
    $script:Ids = @($Scan.Profile.Readings | ForEach-Object { Get-SensorChoiceId -Reading $_ } | Select-Object -Unique)
    function Start-Installer([string]$Call, [string]$ProgramData, [string]$In) {
        # Called as a script, not with -File: only so can a list be passed.
        $file = Join-Path $Temp "$([guid]::NewGuid().ToString('N')).ps1"; [IO.File]::WriteAllText($file, "`$ids = [IO.File]::ReadAllLines('$Temp\ids.txt')`r`n$(if ($In) { "Set-Location -LiteralPath '$In'`r`n" })& '$Setup\install.ps1' -NonInteractive $Call`r`nexit `$LASTEXITCODE", (New-Object Text.UTF8Encoding $true))
        $psi = New-Object Diagnostics.ProcessStartInfo $Shell, "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$file`""
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
        $psi.EnvironmentVariables['ProgramData'] = $ProgramData; $psi.EnvironmentVariables['TEMP'] = $Temp; $psi.EnvironmentVariables['TMP'] = $Temp
        $p = [Diagnostics.Process]::Start($psi)
        @{ Process = $p; Text = $p.StandardOutput.ReadToEndAsync(); Data = $ProgramData }
    }
    function Invoke-InstallerList([Collections.IDictionary]$Calls) {
        # Every call in a process of its own, as a person would run it, three at a time: nearly all the time goes into waiting for
        # them. No two share an output or data folder. A call: the arguments, and Choices, the text of what an install on
        # this PC has turned off. The results by name.
        $running = New-Object Collections.Queue; $results = @{}
        $wait = {
            $first = $running.Dequeue(); $text = $first.Text.Result; $first.Process.WaitForExit()
            $results[$first.Name] = [pscustomobject]@{ ExitCode = $first.Process.ExitCode; Text = $text -replace '\r?\n\s*', ' '; Data = $first.Data }
        }
        foreach ($name in $Calls.Keys) {
            $data = Join-Path $TestDrive "data $([guid]::NewGuid().ToString('N'))"; [void][IO.Directory]::CreateDirectory($data)
            if ($Calls[$name].Choices) {
                [void][IO.Directory]::CreateDirectory("$data\wintelefluxana\telegraf")
                [IO.File]::WriteAllText("$data\wintelefluxana\telegraf\sensor-choices.json", $Calls[$name].Choices)
            }
            if ($running.Count -ge 3) { & $wait }
            $started = Start-Installer $Calls[$name].Call $data $Calls[$name].In; $started.Name = $name
            $running.Enqueue($started)
        }
        while ($running.Count) { & $wait }
        $results
    }
    function Get-ChoiceText($Choice) { $f = Join-Path $Temp 'choice.json'; Write-SensorChoice -Path $f -Choice $Choice; [IO.File]::ReadAllText($f) }
    [IO.File]::WriteAllLines("$Temp\ids.txt", [string[]]$Ids)
    $script:Generate = "-GenerateOnly -InfluxUrl http://influx.example.lan:8086 -InfluxVersion 1 -SensorSource lhm -ProfilePath '$($Scan.Path)'"
}

Describe 'Choices with -GenerateOnly' -ForEach @(@{ Refused = $refused }) {
    BeforeAll {
        $calls = [ordered]@{
            lists   = @{ Call = "$Generate -OutputDir '$TestDrive\out lists' -ExcludeSensor `$ids[3], `$ids[1], `$ids[3] -HideSensor `$ids[2] -HidePanel p301" }
            nothing = @{ Call = "$Generate -OutputDir '$TestDrive\out nothing' -ExcludeSensor @() -HidePanel ''"; Choices = (Get-ChoiceText (New-SensorChoice -NotCollected 'x')) }
            games   = @{ Call = "$Generate -OutputDir '$TestDrive\out games'" }
            noGames = @{ Call = "$Generate -OutputDir '$TestDrive\out noGames' -PresentMon:`$false" }
            relative = @{ Call = "-GenerateOnly -InfluxUrl http://influx.example.lan:8086 -InfluxVersion 1 -SensorSource lhm -ProfilePath '.\$(Split-Path -Leaf $Scan.Path)' -OutputDir '.\out relative'"; In = (Split-Path -Parent $Scan.Path) }
            unknown = @{ Call = "$Generate -OutputDir '$TestDrive\out unknown' -ExcludeSensor 'gone|sensor' -HidePanel p99999" }
        }
        foreach ($c in $Refused) { $calls[$c.Name] = @{ Call = "$Generate -OutputDir '$TestDrive\out $($c.Name)' $($c.Call)" } }
        foreach ($p in 'ExcludeSensor', 'HideSensor', 'HidePanel') { $calls[$p] = @{ Call = "-GenerateOnly -InfluxUrl http://influx.example.lan:8086 -InfluxVersion 1 -ProfilePath '$Repo\examples\hardware-profile.json' -OutputDir '$TestDrive\out $p' -$p x" } }
        $script:Runs = Invoke-InstallerList $calls
    }
    It 'writes the three lists, makes the dashboard with them, and the catalog' {
        $r = $Runs.lists; $out = "$TestDrive\out lists"
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $c = Read-SensorChoice -Path "$Out\sensor-choices.json"
        $want = [string[]]@($Ids[1], $Ids[3]); [Array]::Sort($want, [StringComparer]::Ordinal)
        $c.NotCollected | Should -Be $want; $c.HiddenSensors | Should -Be @($Ids[2]); $c.HiddenPanels | Should -Be @('p301')
        "$Out\dashboard-catalog.json" | Should -Exist
        [IO.File]::ReadAllText("$Out\telegraf.conf") | Should -Match '--choices'
    }
    It 'nothing is off by default, also with choices of an install on this PC, and an empty list or text is an empty list' {
        $r = $Runs.nothing; $out = "$TestDrive\out nothing"
        (Read-SensorChoice -Path "$($r.Data)\wintelefluxana\telegraf\sensor-choices.json").NotCollected | Should -Be @('x')
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $c = Read-SensorChoice -Path "$Out\sensor-choices.json"; $c.NotCollected.Count + $c.HiddenSensors.Count + $c.HiddenPanels.Count | Should -Be 0
    }
    It 'a relative path is one in the folder the person is in, not in the one PowerShell was started in' {
        $r = $Runs.relative
        $r.ExitCode | Should -Be 0 -Because $r.Text
        Join-Path (Split-Path -Parent $Scan.Path) 'out relative\telegraf.conf' | Should -Exist
    }
    It 'game readings are on with LibreHardwareMonitor, also in the dashboard, and -PresentMon:$false leaves both out' {
        $r = $Runs.games; $out = "$TestDrive\out games"
        $r.ExitCode | Should -Be 0 -Because $r.Text
        [IO.File]::ReadAllText("$Out\telegraf.conf") | Should -Match '"--presentmon", ".*presentmon\\+PresentMon\.exe"\]'
        [IO.File]::ReadAllText("$Out\dashboard.json") | Should -Match 'framerate_presented_avg'
        $r = $Runs.noGames; $out = "$TestDrive\out noGames"
        $r.ExitCode | Should -Be 0 -Because $r.Text
        [IO.File]::ReadAllText("$Out\telegraf.conf") | Should -Not -Match 'presentmon'
        [IO.File]::ReadAllText("$Out\dashboard.json") | Should -Not -Match 'framerate_presented_avg'
    }
    It 'is refused with exit code 2 and writes nothing: <Name>' -ForEach $refused {
        $r = $Runs[$Name]
        $r.ExitCode | Should -Be 2 -Because $r.Text; $r.Text | Should -Match $Why; $r.Text | Should -Match 'Nothing was changed'
        "$TestDrive\out $Name\dashboard.json" | Should -Not -Exist
    }
    It 'is refused without the 2.0 collector: -<_>' -ForEach 'ExcludeSensor', 'HideSensor', 'HidePanel' {
        $r = $Runs[$_]
        $r.ExitCode | Should -Be 2 -Because $r.Text; $r.Text | Should -Match "-$_ needs the 2.0 collector"
    }
    It 'a name this PC does not have is kept, and said' {
        $r = $Runs.unknown; $out = "$TestDrive\out unknown"
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match '1 of the sensors given are not on this PC.*gone\|sensor'; $r.Text | Should -Match '1 of the panels given.*p99999'
        (Read-SensorChoice -Path "$Out\sensor-choices.json").NotCollected | Should -Be @('gone|sensor')
    }
}

Describe 'The plan of a 2.0 install with the app (-WhatIf)' {
    BeforeAll {
        $script:App = New-AppDouble -Dir (Join-Path $TestDrive 'app')
        # -InstallDir: a folder of the test's, so that this PC's own install and Start menu entry never count.
        $script:Plan = "-Local -WhatIf -SensorSource lhm -CollectorDir '$Collector' -AllowUntrustedCollector -AppDir '$App' -AllowUntrustedApp -InstallDir '$TestDrive\pf\telegraf' -ProfilePath '$($Scan.Path)'"
        $script:Before = @(Get-ScheduledTask -TaskName 'wintelefluxana*' -ErrorAction SilentlyContinue | ForEach-Object TaskName)
        $tray = "-Local -WhatIf -InstallDir '$TestDrive\pf\telegraf' -ProfilePath '$Repo\examples\hardware-profile.json'"
        $script:Runs = Invoke-InstallerList ([ordered]@{
            fps        = @{ Call = "$Plan -OutputDir '$TestDrive\plan7' -Tray:`$false -FrameCapture:`$false" }
            fpsCapture = @{ Call = "$Plan -OutputDir '$TestDrive\plan8' -Tray:`$false -FrameCapture" }
            relative   = @{ Call = "-Local -WhatIf -SensorSource lhm -CollectorDir '.\$(Split-Path -Leaf $Collector)' -AllowUntrustedCollector -AppDir '.\$(Split-Path -Leaf $App)' -AllowUntrustedApp -InstallDir '$TestDrive\pf\telegraf' -ProfilePath '$($Scan.Path)' -OutputDir '$TestDrive\plan10' -Tray:`$false"; In = (Split-Path -Parent $Collector) }
            noFps      = @{ Call = "$Plan -OutputDir '$TestDrive\plan9' -Tray:`$false -FrameCapture:`$false -PresentMon:`$false" }
                startup    = @{ Call = "$Plan -OutputDir '$TestDrive\plan1' -TrayAllUsers -ExcludeSensor `$ids[0]" }
                menu       = @{ Call = "$Plan -OutputDir '$TestDrive\plan2' -TrayAllUsers -TrayStartup:`$false" }
                noApp      = @{ Call = "$tray -OutputDir '$TestDrive\plan3' -TrayAllUsers -TrayStartup:`$false" }
                noAppTask  = @{ Call = "$tray -OutputDir '$TestDrive\plan4' -TrayAllUsers" }
                unreadable = @{ Call = "$Plan -OutputDir '$TestDrive\plan5' -Tray:`$false"; Choices = '{ "schemaVersion": 1, "notCollected": "x" }' }
                kept       = @{ Call = "$Plan -OutputDir '$TestDrive\plan6' -Tray:`$false -HidePanel p301"; Choices = (Get-ChoiceText (New-SensorChoice -NotCollected $Ids[0], $Ids[1] -HiddenPanels 'p1', 'p2', 'p3')) }
            })
    }
    It 'starts from the startup items, not from a task, and is in the Start menu' {
        $r = $Runs.startup
        if ($r.ExitCode -eq 6 -and $r.Text -match 'startup entry .* starts') { Set-ItResult -Skipped -Because 'this PC has a real install, whose startup entry is rightly in the way'; return }
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match "would: startup entry 'wintelefluxana' of this PC: it starts the tray at each user's sign-in"
        $r.Text | Should -Not -Match "would: task 'wintelefluxana-tray'"
        $r.Text | Should -Match '1 sensors not collected, 0 sensors and 0 panels not on the dashboard'
        $r.Text | Should -Match 'WhatIf: nothing was changed'
        Join-Path $r.Data 'wintelefluxana' | Should -Not -Exist
        @(Get-ScheduledTask -TaskName 'wintelefluxana*' -ErrorAction SilentlyContinue | ForEach-Object TaskName) | Should -Be $Before
    }
    It 'takes the packages from relative folders' {
        $r = $Runs.relative
        $r.ExitCode | Should -Be 0 -Because $r.Text; $r.Text | Should -Match 'would: copy the collector package from'; $r.Text | Should -Match 'would: copy the app from'
    }
    It 'gets PresentMon for the games'' readings, unless they are turned off' {
        $r = $Runs.fps
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'would: PresentMon for game FPS and frame times, in '; $r.Text | Should -Not -Match 'exact benchmark frame capture'
        $r = $Runs.fpsCapture
        $r.Text | Should -Match 'would: PresentMon for game FPS and frame times and exact benchmark frame capture, in '
        $r = $Runs.noFps
        $r.ExitCode | Should -Be 0 -Because $r.Text; $r.Text | Should -Not -Match 'would: PresentMon'
    }
    It '-TrayStartup:$false: installed, and started from the Start menu only' {
        $r = $Runs.menu
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'would: the tray does not start with Windows: it starts from the Start menu'; $r.Text | Should -Not -Match 'would: startup entry'
    }
    It '-TrayStartup:$false without the app is refused: nothing else could start that tray' {
        $r = $Runs.noApp
        $r.ExitCode | Should -Be 2 -Because $r.Text; $r.Text | Should -Match 'needs the app'
        $r = $Runs.noAppTask
        $r.ExitCode | Should -Be 0 -Because $r.Text; $r.Text | Should -Match "would: task 'wintelefluxana-tray': it starts the PowerShell tray"
    }
    It 'choices that cannot be read stop it: taking them for "nothing is off" would turn everything on' {
        $r = $Runs.unreadable
        if (Test-WtfElevated) { $r.ExitCode | Should -Be 2 -Because $r.Text; $r.Text | Should -Match 'cannot be used.*Nothing was changed\. Put the file right' }
        else { $r.Text | Should -Match 'cannot be used.*takes everything as turned on' }
        # Kept where nothing is given, replaced where it is.
        $r = $Runs.kept
        $r.ExitCode | Should -Be 0 -Because $r.Text; $r.Text | Should -Match '2 sensors not collected, 0 sensors and 1 panels not on the dashboard'
    }
}
