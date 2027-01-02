<#
.SYNOPSIS
Generates the canvas overview of a PC: its parts drawn as a schematic with live values, from its 2.0 hardware profile.

.DESCRIPTION
A dashboard of its own (its own uid) next to the full one, which it links to; it replaces nothing. An install with the 2.0
collector makes it (New-WtfDashboardSet, docs/canvas-dashboard.md). It needs only Grafana's built-in Canvas panel; the artwork is in the dashboard itself.

The parts come from the readings the profile lists (CanvasModel.psm1). What the PC does not have is left out and its place
is used by the rest. The values are the ones at the end of the selected time range; what is older than a few collection
intervals is not shown as current. Colours and states follow the full dashboard's limits.

-Phone makes the phone overview instead: the same values in one column (CanvasPhone.psm1), a dashboard with a uid of its own.

-SettingsPath (canvas-settings.json) holds the owner's choices: fan names and places, the GPU, drives, hidden parts.
-Preview makes the same dashboard with made-up example values and says so; -PreviewState picks what they show.

.EXAMPLE
.\New-CanvasDashboard.ps1 -ProfilePath ..\output\hardware-profile.json -OutFile ..\output\canvas.json -HostName MY-GAMING-PC
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ProfilePath,
    [Parameter(Mandatory)][string]$OutFile,
    [Parameter(Mandatory)][string]$HostName,       # the PC's Telegraf host tag
    [string]$Title,                                # default: 'Canvas Overview' or 'Phone Overview'
    [string]$Uid,                                  # default: from the host name
    [string]$MainUid,                              # the full dashboard the parts link to; default: this PC's own 2.0 one
    [switch]$NoFullDashboard,                      # there is no full dashboard: no links to it
    [switch]$Phone,
    [string]$OtherUid,                             # the phone overview to link to; with -Phone the canvas overview. Default: no link
    [string]$Datasource = 'PC Metrics',
    [ValidateRange(0.001, 3600)][double]$CollectionIntervalSeconds = 10,
    [string]$ChoicesPath,                          # sensor-choices.json: sensors not collected or hidden are left out here too
    [string]$SettingsPath,
    [switch]$Preview,
    [string]$PreviewState = 'Normal'               # one of Get-CanvasSceneName (CanvasPreview.psm1)
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'HardwareProfile.psm1') -Force -Global
Import-Module (Join-Path $PSScriptRoot 'DashboardKit.psm1') -Force -Global
Import-Module (Join-Path $PSScriptRoot 'SharedPanels.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'SensorQuery.psm1') -Force -Global      # CanvasModel uses it too: one copy, one state
Import-Module (Join-Path $PSScriptRoot 'SensorProfile.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'SensorChoices.psm1')
Import-Module (Join-Path $PSScriptRoot 'CanvasKit.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'CanvasModel.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'CanvasPhone.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'CanvasPreview.psm1') -Force

$pc = Read-SensorProfile -Path $ProfilePath
$KERNEL = Test-KernelProfile $pc      # a Linux PC: what only Windows records is not asked for
$setting = if ($SettingsPath) { Read-CanvasSetting -Path $SettingsPath } else { New-CanvasSetting }
$choices = if ($ChoicesPath) { Read-SensorChoice -Path $ChoicesPath } else { New-SensorChoice }
$hide = @($choices.NotCollected) + @($choices.HiddenSensors)
if (-not $Title) { $Title = if ($Phone) { 'Phone Overview' } else { 'Canvas Overview' } }
if (-not $Uid) { $Uid = if ($Phone) { Get-PcPhoneUid $HostName } else { Get-PcCanvasUid $HostName } }
if (-not $MainUid) { $MainUid = Get-PcDashboardUid $HostName -Sensor }
$HOSTF = '"host" =~ /^$host$/'
$RANGE = '$timeFilter AND ' + $HOSTF
# "Now" is the end of the selected range, so a moment in the past can be looked at too. Five seconds for a clock that runs ahead.
$window = [int][math]::Ceiling([math]::Max(45, 3.5 * $CollectionIntervalSeconds))
$NOW = "time > `${__to}ms - ${window}s AND time <= `${__to}ms + 5s AND $HOSTF"
$DASH = [string][char]0x2013; $DEG = "$([char]0xB0)"

Initialize-DashboardKit -TimeFilter $RANGE -IntervalSeconds $CollectionIntervalSeconds
Initialize-SensorQuery -SensorProfile $pc -TimeFilter $NOW -Hide $hide
$view = Get-HardwareView -SensorProfile $pc -Setting $setting
$limits = $view.Limits
$cpu = $view.Cpu; $gpu = $view.Gpu

# ======================================================================== sizes
# A design pixel is a pixel of a 1500 wide canvas; the canvas fills the panel's width, text keeps its size. textSize is for
# small windows, and for large or far-away screens: the canvas gets lower or higher with the text.
$scale = switch ($setting.TextSize) { 'small' { 0.8 } 'large' { 1.25 } 'larger' { 1.6 } default { 1.0 } }
if ($Phone) { $scale = 1.0 }      # textSize is for the screen of the canvas overview
$FONT = @{ hero = 36; state = 26; big = 20; title = 15; value = 15; label = 13; note = 12; small = 11 }      # text sizes, all of them
$LINE = 22; $PAD = 14; $GAP = 12
$W = 1500; $caseW = 1152
Initialize-Canvas -Width $W -Height 4000 -TextScale $scale      # the height is known at the end

# ======================================================================== formats: one per kind of value
$levels = { param($Limit) @('text', $Limit[0], 'warning', $Limit[1], 'critical') }
$below = { param($Limit) @('critical', $Limit[1], 'warning', $Limit[0], 'text') }
$heat = { param($Limit) @('heat0', ($Limit[0] - 45), 'heat1', ($Limit[0] - 30), 'heat2', ($Limit[0] - 15), 'heat3', $Limit[0], 'warning', $Limit[1], 'critical') }      # one hue up to the first limit: a warm part is not a problem
$word = { param([Collections.IDictionary]$Words) [ordered]@{ type = 'value'; options = $Words } }
$is = { param($Text, $Color, $Index = 0) [ordered]@{ text = $Text; color = Get-CanvasColor $Color; index = $Index } }
foreach ($k in 'Cpu', 'Vram', 'Dimm', 'Drive', 'Board', 'Connector') { Add-CanvasFormat "temp$k" 'celsius' 0 (& $levels $limits[$k]) }
Add-CanvasFormat 'tempGpu' 'celsius' 0 @('text', $limits.Gpu[0], 'elevated', $limits.Gpu[1], 'warning')      # general guidance, not a limit of the card
Add-CanvasFormat 'temp' 'celsius' 0
Add-CanvasFormat 'cellCpu' 'none' 0 (& $heat $limits.Cpu); Add-CanvasFormat 'cellVram' 'none' 0 (& $heat $limits.Vram)
Add-CanvasFormat 'pin' 'none' 1 @('heat1', $limits.Pin[0], 'warning', $limits.Pin[1], 'critical')
Add-CanvasFormat 'watt' 'suffix: W' 0; Add-CanvasFormat 'watt1' 'suffix: W' 1; Add-CanvasFormat 'amp' 'suffix: A' 1; Add-CanvasFormat 'amp2' 'suffix: A' 2
Add-CanvasFormat 'spread' 'suffix: A' 2 (& $levels $limits.Spread)
Add-CanvasFormat 'percent' 'percent' 0; Add-CanvasFormat 'ram' 'percent' 0 (& $levels $limits.Ram); Add-CanvasFormat 'commit' 'percent' 0 (& $levels $limits.Commit); Add-CanvasFormat 'life' 'percent' 0 (& $below $limits.Life)
Add-CanvasFormat 'deviation' 'percent' 0 @('text') @(& $word ([ordered]@{ '-1' = & $is 'Low load' 'none' }))
Add-CanvasFormat 'mhz' 'suffix: MHz' 0; Add-CanvasFormat 'bytes' 'bytes' 1; Add-CanvasFormat 'rate' 'Bps' 1; Add-CanvasFormat 'volt' 'suffix: V' 2
Add-CanvasFormat 'rail12' 'suffix: V' 2 (& $below $limits.Rail12); Add-CanvasFormat 'pinVolt' 'suffix: V' 2 (& $below $limits.PinVoltage)
Add-CanvasFormat 'rpm' 'none' 0 @('text') @(& $word ([ordered]@{ '0' = & $is 'Stopped' 'none' }))      # not a fault: many fans stop when cool
Add-CanvasFormat 'fps' 'none' 0; Add-CanvasFormat 'ms' 'suffix: ms' 1
Add-CanvasFormat 'fpsAverage' 'suffix: FPS average' 0; Add-CanvasFormat 'fpsLow' 'suffix: FPS sampled 1% low' 0
Add-CanvasFormat 'game' 'none' $null @('text') @((& $word ([ordered]@{ '-1' = & $is 'No game recorded' 'label' 0; '0' = & $is 'No game running' 'label' 1 })), [ordered]@{ type = 'regex'; options = [ordered]@{ pattern = $(if ($KERNEL) { '^(?:(.{1,28}?)(?:\.exe)?|(.{28}).+)$' } else { '^(.{1,28})(.*)\.exe$' }); result = [ordered]@{ text = $(if ($KERNEL) { '$1$2' } else { '$1' }); index = 0 } } })
Add-CanvasFormat 'games' 'suffix: games' 0 @('label') @(& $word ([ordered]@{ '1' = & $is '1 game' 'label' }))
Add-CanvasFormat 'text' 'none'
Add-CanvasFormat 'link' 'suffix:  GT/s' 1 @('text') @($i = 0; foreach ($g in @('2.5', 1), @('5', 2), @('8', 3), @('16', 4), @('32', 5), @('64', 6)) { & $word ([ordered]@{ $g[0] = [ordered]@{ text = "Gen $($g[1]) ($($g[0]) GT/s)"; index = $i++ } }) })
Add-CanvasFormat 'gen' 'prefix:Gen ' 0; Add-CanvasFormat 'lanes' 'prefix:x' 0
Add-CanvasFormat 'uptime' 's' 1

# ------------------------------------------------------------------ states: docs/canvas-dashboard.md, "What the states mean"
$checks = @(Get-CanvasCheck -View $view)
$measured = @($checks | Where-Object Measured); $needed = @($measured | Where-Object { $_.Base }); $unmeasured = @($checks | Where-Object { -not $_.Measured })
$outlines = @($measured | ForEach-Object { $_.Conditions } | ForEach-Object { $_.Outline } | Where-Object { $_ } | Select-Object -Unique)
Add-CanvasFormat 'state' 'none' 0 @('text') @(Get-CanvasStateMap @{ '0' = @('Healthy', 'healthy'); '0.0005' = @('Incomplete', 'stale'); '1' = @('Warning', 'warning'); '1000' = @('Critical', 'critical') })
Add-CanvasFormat 'balance' 'none' 0 @('text') @(Get-CanvasStateMap @{ '0' = @('Within limits', 'healthy'); '0.0005' = @('Incomplete', 'stale'); '1' = @('Uneven', 'warning'); '1000' = @('Very uneven', 'critical') })
Add-CanvasFormat 'outline' 'none' 0 @('outline', 1, 'warning', 1000, 'critical')
# One telemetry code has three texts: the short word, what stands in place of the PC's state, and the sentence.
$codes = @(-64..-1)      # the last one is only ever alone
$codeMap = { param([int]$Text) $o = [ordered]@{}; foreach ($c in $codes) { $t = Get-CanvasTelemetryWord $c; $o["$c"] = & $is $t[$Text] $(if ($Text -eq 1) { $t[1] } elseif ($Text -eq 0) { $t[1] } elseif ($Text -eq 2) { 'stale' } else { 'text' }) ($c + 100) }; & $word $o }
$answers = { param($Text, $Color) [ordered]@{ type = 'regex'; options = [ordered]@{ pattern = '^.+$'; result = & $is $Text $Color } } }      # the name of any measurement: the database answers, and holds nothing about this moment
# Healthy means: every check has current values, none is over a limit, and nothing essential is without a sensor.
$quiet = if ($unmeasured.Count) { @('Limited visibility', 'stale') } else { @('Healthy', 'healthy') }
Add-CanvasFormat 'overall' 'none' 1 @('text') (@(Get-CanvasStateMap @{ '0' = $quiet; '0.0005' = @('Partly unknown', 'stale'); '1' = @('Warning', 'warning'); '1000' = @('Critical', 'critical') }) + (& $codeMap 2) + (& $answers 'No current data' 'stale'))
Add-CanvasFormat 'telemetry' 'none' 0 @('text') @((& $codeMap 0), (& $answers 'Stale' 'stale'))
# The sentence under the state: the most important condition that holds, else why there is none, else what is known of the telemetry.
$sentences = @{ '0' = @($(if ($unmeasured.Count) { "Not measured on this PC: $((@($unmeasured | ForEach-Object { $_.Name -creplace ' thermals', ' temperature' }) -join ', '))." } else { 'All checked parts are within their limits.' }), 'label'); '1' = @($(if ($Phone) { 'Some sensors give no current values: look for a dash below.' } else { 'Some sensors give no current values: see "Health" below.' }), 'text') }
foreach ($c in $measured | ForEach-Object { $_.Conditions }) { $sentences["$((Get-CanvasIssueCode $c) - 0.9)"] = @($c.Text, $(if ($c.Severity -ge 1000) { 'critical' } else { 'warning' })) }
Add-CanvasFormat 'issue' 'none' 0 @('text') (@(Get-CanvasStateMap $sentences) + (& $codeMap 3) + (& $answers 'Nothing received: PC off, collection paused or stopped, or no connection.' 'text'))
$kinds = @($measured | ForEach-Object { $_.Conditions } | ForEach-Object { $_.Kind } | Where-Object { $_ -ne 'flag' } | Sort-Object -Unique)
foreach ($k in $kinds) { Add-CanvasFormat "issue $k" $(switch ($k) { 'ampere' { 'suffix: A' } 'volt' { 'suffix: V' } default { $_ } }) $(switch ($k) { 'ampere' { 1 } 'volt' { 2 } default { 0 } }) }
$places = [ordered]@{}; $n = 0      # where the condition holds: the sensors that need a name, and a pin's number
foreach ($i in $measured | ForEach-Object { $_.Conditions } | ForEach-Object { $_.Set.Shown } | Where-Object { $_ }) {
    if ($places.Contains($i.Sensor)) { continue }
    $t = switch ($i.Component) {
        'drive' { $d = @($view.Drives | Where-Object { $_.Sensor -ceq $i.Sensor })[0]; if ($d) { "$($d.Letters -join ' ') $(ConvertTo-PanelText $d.Name)".Trim() } }
        'dimm' { if ($i.Tags['dimmSlot']) { "DIMM $(ConvertTo-PanelText $i.Tags['dimmSlot'])" } }
        'gpu' { $g = @(@($view.Gpu) + $view.OtherGpus | Where-Object { "$($_.Index)" -eq $i.Tags['gpuIndex'] })[0]; if ($g) { ConvertTo-PanelText $g.Name } }
    }
    $places[$i.Sensor] = [ordered]@{ text = $(if ($t) { $t } else { ' ' }); index = $n++ }
}
Add-CanvasFormat 'issueSensor' 'none' $null @('text') @(& $word $places)
Add-CanvasFormat 'issueReading' 'none' $null @('text') @([ordered]@{ type = 'regex'; options = [ordered]@{ pattern = '^pin_(\d+)_.*$'; result = [ordered]@{ text = 'Pin $1'; index = 0 } } }, [ordered]@{ type = 'regex'; options = [ordered]@{ pattern = '^(?!pin_\d).+$'; result = [ordered]@{ text = ' '; index = 1 } } })
Add-CanvasFormat 'issues' 'suffix: more' 0 @('label') @(& $word ([ordered]@{ '0' = & $is ' ' 'label' }))
Add-CanvasFormat 'checks' "suffix: of $($needed.Count + $unmeasured.Count)" 0 @('stale', ($needed.Count + $unmeasured.Count), 'text')
Add-CanvasFormat 'thermalLimit' 'none' 0 @('text') @(Get-CanvasStateMap @{ 0 = @('None', 'healthy'); 1 = @('Active', 'warning') })
Add-CanvasFormat 'powerLimit' 'none' 0 @('text') @(Get-CanvasStateMap @{ 0 = @('Inactive', 'label'); 1 = @('Active (normal)', 'text') })
Add-CanvasFormat 'events' 'none' 0 @('label', 1, 'warning') @(& $word ([ordered]@{ '0' = & $is 'None recorded' 'label' }))
Add-CanvasFormat 'coverage' 'percent' 0 @('critical', 50, 'warning', 95, 'text') @([ordered]@{ type = 'range'; options = [ordered]@{ from = 100; to = 1000000; result = & $is '100%' 'text' } })
Add-CanvasFormat 'benchmark' 'suffix: finished' 0 @('text') @(& $word ([ordered]@{ '-1' = & $is 'Running' 'healthy' 0; '0' = & $is 'None' 'label' 1 }))
Add-CanvasFormat 'since' 'dateTimeFromNow'
Add-CanvasFormat 'count' 'none' 0

# ======================================================================== readings: all of them in one query
# A field is a reading's whole identity, so two readings can never share one.
$used = New-Object 'Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
$tagKeys = @($pc.Readings | ForEach-Object { $_.tags.PSObject.Properties.Name } | Where-Object { $_ -and $_ -cnotin 'gpuKind', 'addonVendor' } | Sort-Object -Unique)
function V($Item, [string]$Format, [string]$MissingColor = 'none') {
    $name = (@($Item.Sensor, $Item.Reading, $Item.Unit) + @($tagKeys | ForEach-Object { $Item.Tags[$_] })) -join '|'
    $used[$name] = $Item
    Set-CanvasField $name $Format -MissingColor $MissingColor
}
$peaks = [ordered]@{}
function Peak($Item, [string]$Format) { $name = "peak|$($Item.Sensor)|$($Item.Reading)"; $peaks[$name] = $Item; Set-CanvasField $name $Format }

# ======================================================================== links into the full dashboard
function Link([int]$Panel, [string]$Text, [string]$OfGpu = '${gpu}') {
    $vars = '&var-ds=${ds}' + $(if ($gpu) { "&var-gpu=$OfGpu" })
    , @([ordered]@{ title = $Text; url = "/d/${MainUid}?viewPanel=$Panel&`${__url_time_range}$vars"; targetBlank = $false; oneClick = $true })
}
$hits = New-Object 'Collections.Generic.List[object]'
function Hit([string]$Name, [double]$X, [double]$Y, [double]$Width, [double]$Height, [int]$Panel, [string]$Text, [string]$OfGpu = '${gpu}') {
    <# A part's click area: laid over everything at the end, larger ones first. #>
    if ($NoFullDashboard) { return }
    $hits.Add(@{ Name = "$Name.link"; X = $X; Y = $Y; W = $Width; H = $Height; Links = Link $Panel $Text $OfGpu })
}

# ======================================================================== drawing helpers: one look for every card
function StateField([string]$Name) { Set-CanvasField "state|$Name" $(if ($Name -eq 'balance') { 'balance' } else { 'state' }) 'No data' }
function Card([string]$Name, [double]$X, [double]$Y, [double]$Width, [double]$Height, [string]$Fill = 'card', [string]$Art, [string]$State) {
    $line = if ($State -and $outlines -ccontains $State) { @{ Field = (Set-CanvasField "outline|$State" 'outline' ([string][char]0x2013) 'outline'); Fixed = 'outline' } } else { 'outline' }
    Add-CanvasElement $Name $X $Y $Width $Height -Fill $Fill -Art $Art -Line $line -LineWidth 2 -Radius 8
}
function Label([string]$Name, [double]$X, [double]$Y, [double]$Width, [string]$Text, [int]$Size = $FONT.label, [string]$Color = 'label', [string]$Align = 'left', [double]$Height = 20) { Add-CanvasElement $Name $X $Y $Width $Height -Text $Text -FontSize $Size -Color $Color -Align $Align }
function Value([string]$Name, [double]$X, [double]$Y, [double]$Width, [string]$Field, [int]$Size = $FONT.value, [string]$Align = 'right', [double]$Height = 20) { Add-CanvasElement $Name $X $Y $Width $Height -Field $Field -FontSize $Size -Color @{ Field = $Field; Fixed = 'none' } -Align $Align }
function Row([string]$Name, [double]$X, [double]$Y, [double]$Width, [string]$Text, [string]$Field, [double]$Share = 0.55) {
    Label "$Name.label" $X $Y ($Width * $Share) $Text; Value $Name ($X + $Width * $Share) $Y ($Width * (1 - $Share)) $Field
}
function Header([string]$Name, [double]$X, [double]$Y, [double]$Width, [string]$Text, [string]$State) {
    $w = if ($State -and $measured.Part -ccontains $State) { 70 } else { 0 }
    Label "$Name.title" $X $Y ($Width - $w) (Fit $Text ($Width - $w) $FONT.title) $FONT.title 'text'
    if ($w) { Value "$Name.state" ($X + $Width - $w) $Y $w (StateField $State) $FONT.label }
}
function Short([string]$Text, [int]$Length) { if ($Text.Length -gt $Length) { $Text.Substring(0, [math]::Max(1, $Length - 1)).TrimEnd() + [char]0x2026 } else { $Text } }
function Fit([string]$Text, [double]$Width, [int]$Size) { Short $Text ([int][math]::Floor($Width * 1.25 / ($Size * 0.6))) }      # for a 1920 wide screen, the narrowest one this is made for
function Fan([string]$Name, [double]$X, [double]$Y, [double]$Size, [double]$Width, $Item, [string]$Text, [string]$Airflow) {
    Add-CanvasElement "$Name.art" ($X + ($Width - $Size) / 2) $Y $Size $Size -Art 'fan'
    Value $Name ($X + ($Width - $Size) / 2) ($Y + $Size / 2 - 14) $Size (V $Item 'rpm') $(if ($Size -lt 66) { 13 } else { 16 }) 'center'
    Label "$Name.unit" ($X + ($Width - $Size) / 2) ($Y + $Size / 2 + 4) $Size 'RPM' 10 'label' 'center' 12
    Label "$Name.label" $X ($Y + $Size + 1) $Width (Fit $Text $Width $FONT.note) $FONT.note 'label' 'center' 16
    if ($Airflow) { Add-CanvasElement "$Name.airflow" ($X + $Width - 26) $Y 24 20 -Art $(if ($Airflow -eq 'intake') { 'airflow-in' } else { 'airflow-out' }) }
}
function Cells([string]$Name, [double]$X, [double]$Y, [double]$Width, [double]$RowHeight, [object[]]$Items, [string]$Format, [int]$PerRow, [int]$First = 0) {
    $cw = $Width / $PerRow
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $f = V $Items[$i] $Format 'absent'
        Add-CanvasElement "$Name.$($First + $i)" ($X + ($i % $PerRow) * $cw) ($Y + [math]::Floor($i / $PerRow) * $RowHeight) ($cw - 3) ($RowHeight - 3) -Field $f -FontSize $(if ($cw -lt 26) { 11 } elseif ($cw -lt 36) { 12 } else { 14 }) -Align 'center' -Fill @{ Field = $f; Fixed = 'inset' } -Radius 4
    }
}

# ======================================================================== the side: status, game, health, range, activity
$sx = $caseW + 14; $sw = $W - $sx
$script:SideY = 0
function Side([string]$Name, [double]$Height, [string]$Text, [string]$Note) {
    $y = $script:SideY; $script:SideY += $Height + 10
    Card $Name $sx $y $sw $Height
    if ($Text) { Label "$Name.title" ($sx + $PAD) ($y + 8) 190 $Text $FONT.title 'text' }
    if ($Note) { Label "$Name.note" ($sx + 180) ($y + 8) ($sw - 194) $Note $FONT.note 'label' 'right' }
    $y
}
$y = Side 'status' 136 '' ''
$tx = $sx + $PAD; $tw = $sw - 2 * $PAD
Label 'status.label' $tx ($y + 8) 120 'System status'
Value 'status.value' $tx ($y + 28) 220 (Set-CanvasField 'state|all' 'overall' 'No answer' 'stale') $FONT.state 'left' 32
Label 'telemetry.label' ($tx + 200) ($y + 8) ($tw - 200) 'Telemetry' $FONT.label 'label' 'right'
Value 'telemetry' ($tx + 200) ($y + 34) ($tw - 200) (Set-CanvasField 'telemetry' 'telemetry' 'No answer' 'stale')
Value 'status.issue' $tx ($y + 64) $tw (Set-CanvasField 'issue' 'issue' 'The database gives no answer. Check the data source.' 'text') $FONT.label 'left' 38      # up to two lines, when no reading is below
if ($kinds.Count) {      # of the names, and of the values, one at most has a text
    Value 'status.sensor' $tx ($y + 96) 180 (Set-CanvasField 'issue sensor' 'issueSensor' ' ') $FONT.label 'left'; Value 'status.reading' $tx ($y + 96) 180 (Set-CanvasField 'issue reading' 'issueReading' ' ') $FONT.label 'left'
    foreach ($k in $kinds) { Value "status.value.$k" ($tx + 180) ($y + 96) 60 (Set-CanvasField "issue $k" "issue $k" ' ') }
    Value 'status.more' ($tx + 244) ($y + 96) ($tw - 244) (Set-CanvasField 'issues more' 'issues' ' ') $FONT.note
}
Label 'telemetry.seen.label' $tx ($y + 116) 160 'Last values received' $FONT.small 'label' 'left' 16
Value 'telemetry.seen' ($tx + 160) ($y + 116) ($tw - 160) (Set-CanvasField 'last seen' 'since' $(if ($Preview) { 'example' } else { 'not known' })) $FONT.small 'right' 16
Hit 'status' $sx $y $sw 136 1002 'Collector health: last seen'

$gameKinds = @(Get-ProfileGameReading $pc)
$gameItem = { param($Unit, $Reading) @($gameKinds | Where-Object { $_.component -ceq 'other' -and $_.unit -ceq $Unit -and $_.reading -ceq $Reading }) }
$hasGame = { param($Unit, $Reading) @(& $gameItem $Unit $Reading | Where-Object { $hide -cnotcontains (Get-SensorChoiceId -Reading $_) }).Count -gt 0 }
$hasFps = & $hasGame 'fps' 'framerate_presented_avg'; $hasLow = $hasFps -and (& $hasGame 'fps' 'framerate_presented_1_low'); $hasTime = $hasFps -and (& $hasGame 'ms' 'frame_time_presented_avg')
if ($setting.Hidden -cnotcontains 'game') {
    $y = Side 'game' $(if ($hasFps) { 164 } else { 60 }) 'Game' ''
    if ($hasFps) {
        Value 'game.name' ($tx + 60) ($y + 8) ($tw - 60) (Set-CanvasField 'game' 'game' 'Not known') $FONT.label
        $k = 0; $cw = $tw / 3
        foreach ($c in @(@('now', 'FPS', 'fps now', 'fps', 28, $true), @('low', 'Sampled 1% low', 'fps low now', 'fps', $FONT.big, $hasLow), @('time', 'Frame time', 'frame time now', 'ms', $FONT.big, $hasTime)) | Where-Object { $_[5] }) {
            Value "game.$($c[0])" ($tx + $k * $cw) ($y + 32) $cw (Set-CanvasField $c[2] $c[3]) $c[4] 'left' 34
            Label "game.$($c[0]).label" ($tx + $k * $cw) ($y + 66) $cw $c[1] $FONT.note 'label' 'left' 16; $k++
        }
        Label 'game.range.label' $tx ($y + 96) ($tw - 90) 'Most played in the range' $FONT.label
        Value 'game.range.count' ($tx + $tw - 90) ($y + 96) 90 (Set-CanvasField 'range games' 'games' ' ') $FONT.note
        Value 'game.range.name' $tx ($y + 116) $tw (Set-CanvasField 'range game' 'game' 'Not known') $FONT.value 'left'
        Value 'game.range.fps' $tx ($y + 138) 124 (Set-CanvasField 'range fps' 'fpsAverage' ' ') $FONT.label 'left'
        if ($hasLow) { Value 'game.range.low' ($tx + 124) ($y + 138) ($tw - 124) (Set-CanvasField 'range low' 'fpsLow' ' ') $FONT.label 'left' }
        Hit 'game' $sx $y $sw 90 201 'Frame rates'; Hit 'game.range' $sx ($y + 90) $sw 74 204 'Games in this range'
    } else { Label 'game.off' $tx ($y + 32) $tw $(if (@(& $gameItem 'fps' 'framerate_presented_avg').Count) { 'Frame rates are turned off in this PC''s sensor list.' } else { 'Frame rates are not collected on this PC.' }) }
}

function SideRows([string]$Name, [string]$Text, [string]$Note, [object[]]$Rows) {
    <# Rows of a name and a field (without one: "Not measured"), each with its link. #>
    if (-not $Rows.Count) { return }
    $y = Side $Name (38 + $LINE * $Rows.Count) $Text $Note; $ry = $y + 32
    foreach ($r in $Rows) {
        if ($r[2]) { Row "$Name.$($r[0])" $tx $ry $tw $r[1] $r[2] 0.62 } else { Label "$Name.$($r[0]).label" $tx $ry ($tw * 0.62) $r[1]; Label "$Name.$($r[0])" ($tx + $tw * 0.62) $ry ($tw * 0.38) 'Not measured' $FONT.value 'stale' 'right' }
        if ($r[3]) { $of = if ($r[4]) { @{ OfGpu = $r[4] } } else { @{} }; Hit "$Name.$($r[0])" $sx $ry $sw $LINE $r[3] $r[1] @of }
        $ry += $LINE
    }
}
$turning = @($view.Fans | ForEach-Object { $_.Item }) + @(if ($view.Cooling) { foreach ($k in 'Pump', 'Fan') { if ($view.Cooling[$k]) { $view.Cooling[$k].Item } } })
$gpuFlag = { param($Reading) foreach ($u in 'count', 'none') { $s = SR gpu $u $Reading; if ($s.HasValue -and $s.Shown.Count) { return $s } } }
$thermal = if ($gpu) { & $gpuFlag 'performance_limit_thermal|throttle_reason_thermal' }; $powerLimit = if ($gpu) { & $gpuFlag 'performance_limit_power|throttle_reason_power' }
SideRows 'health' 'Health' 'latest' @(
    $otherFirst = @($view.OtherGpus | Sort-Object { [bool]$_.Integrated }, { $_.Index })[0]      # whose history the row for the others opens
    foreach ($c in $checks) { , @($c.Part, $c.Name, $(if ($c.Measured) { StateField $c.Part }), $c.Panel, $(if ($c.Part -eq 'othergpus' -and $otherFirst) { "$($otherFirst.Index)" })) }
    if ($thermal) { , @('gpuThermal', 'GPU thermal throttling', (Set-CanvasField 'gpu thermal limit' 'thermalLimit' 'No data'), 307) }
    if ($powerLimit) { , @('gpuPower', 'GPU power limiting', (Set-CanvasField 'gpu power limit' 'powerLimit' 'No data'), 307) }
    if ($turning.Count) { , @('fans', "Fans turning (of $($turning.Count))", (Set-CanvasField 'fans turning' 'count'), 605) }
    if ($needed.Count) { , @('known', 'Checks with current values', (Set-CanvasField 'checks known' 'checks'), 1002) })
$events = [ordered]@{ 'gpu faults' = @(103, 'GPU driver faults'); 'whea' = @(104, 'Hardware errors (WHEA)'); 'crashes' = @(105, 'Crashes and power losses') }
$linkErrors = if ($KERNEL) { Get-LinkErrorQuery }
if ($KERNEL) { $events = [ordered]@{}; if ($linkErrors.Need) { $events['pcie errors'] = @(104, 'PCIe errors (GPU link)') } }
$peak = @(
    if ($gpu -and $gpu.Junction) { , @('vramPeak', 'Peak GPU memory temp.', (Peak $gpu.Junction 'temp'), 301) }
    if ($cpu.Power) { , @('cpuPeak', 'Peak CPU power', (Peak $cpu.Power 'watt'), 402) }
    if ($gpu -and $gpu.Power) { , @('gpuPeak', "Peak GPU $($gpu.PowerName.ToLowerInvariant())", (Peak $gpu.Power 'watt'), 302) })
SideRows 'range' 'In the selected range' '' (@(
    foreach ($k in $events.Keys) { , @(($k -replace ' ', '-'), $events[$k][1], (Set-CanvasField $k 'events' 'Not known'), $(if ($KERNEL) { $events[$k][0] } else { 801 })) }
    if (-not $KERNEL) { , @('benchmark', 'Benchmarks', (Set-CanvasField 'benchmark' 'benchmark' 'Not known'), 803) }
    , @('coverage', 'Collection coverage', (Set-CanvasField 'coverage' 'coverage' 'No data'), 1003)) + $peak)
$system = if ($view.Drives.Count) { $view.Drives[0] }
$activity = @(
    if ($view.Down.Count) { , @('down', 'Network received', (Set-CanvasField 'net down' 'rate'), 1101); , @('up', 'Network sent', (Set-CanvasField 'net up' 'rate'), 1101) }
    if ($system -and $system.Read) { , @('read', 'Disk read', (V $system.Read 'rate'), 702); , @('write', 'Disk write', (V $system.Write 'rate'), 702) }
    if ($gpu -and $gpu.MemoryUsed) { , @('vram', 'VRAM used', (V $gpu.MemoryUsed 'bytes'), 305) }
    if ($cpu.PowerLimit -and $cpu.Cores.Count -gt 1) { , @('ppt', 'CPU power limit used', (V $cpu.PowerLimit 'percent'), 403) }
    if ($cpu.Thread -and $cpu.Cores.Count -gt 1) { , @('thread', 'Busiest CPU thread', (V $cpu.Thread 'percent'), 404) })

# ======================================================================== the schematic: how much room everything needs
$rear = @($view.Fans | Where-Object { $_.Position -eq 'rear' } | Select-Object -First 3)
$others = @($view.Fans | Where-Object { $rear -notcontains $_ })
$leftW = if ($cpu.Power -or $rear.Count) { 104 } else { 0 }
$fanColumns = if ($others.Count -gt 8 -or $view.WireView) { if ($others.Count -gt 12) { 3 } elseif ($others.Count -gt 8 -or $others.Count -le 4) { 2 } else { 3 } } elseif ($others.Count -gt 4) { 2 } else { 1 }
$rightW = if ($view.WireView -or $others.Count -gt 8) { 264 } elseif ($others.Count) { 28 + 110 * $fanColumns } else { 0 }
$idH = 24; $topY = $PAD + $idH + 6
$topH = if ($view.Cooling) { 64 } else { 0 }
$boardX = $PAD + $(if ($leftW) { $leftW + $GAP } else { 0 }); $rightX = $caseW - $PAD - $rightW
$boardW = $rightX - $(if ($rightW) { $GAP } else { 0 }) - $boardX
$boardY = $topY + $(if ($topH) { $topH + $PAD } else { 0 })
$inner = $boardW - 2 * $GAP; $ix = $boardX + $GAP

# CPU: the temperature, or without one the load, in large; then the other values; then its cores.
$cpuRows = @(@('power', $cpu.Power, 'Power', 'watt'), @('load', $cpu.Load, 'Load', 'percent'), @('clock', $cpu.Clock, $cpu.ClockName, 'mhz') | Where-Object { $_[1] })
$cpuRows += @($n = 1; foreach ($c in $cpu.Ccds) { , @("ccd$n", $c, "CCD $n", 'tempCpu'); $n++ })
$cpuHero = if ($cpu.Temperature) { @('temperature', $cpu.Temperature, 'tempCpu') } elseif ($cpu.Load) { @('load', $cpu.Load, 'percent') }
if (-not $cpu.Temperature) { $cpuRows = @($cpuRows | Where-Object { $_[0] -ne 'load' }) }
$coreGroups = @(if ($cpu.Cores.Count -gt 1) { $cpu.CoreGroups })
$perRow = if ($cpu.Cores.Count -le 8) { 4 } elseif ($cpu.Cores.Count -le 24) { 8 } elseif ($cpu.Cores.Count -le 64) { 11 } else { 16 }
if (-not $coreGroups.Count) { $cpuRows += @(@('ppt', $cpu.PowerLimit, 'Power limit used', 'percent'), @('thread', $cpu.Thread, 'Busiest thread', 'percent') | Where-Object { $_[1] }) }
$coreRows = 0; foreach ($g in $coreGroups) { $coreRows += [math]::Ceiling($g.Items.Count / $perRow) }
$cpuTop = 54 + [math]::Max(70, $LINE * $cpuRows.Count); $cpuNeed = $cpuTop + 20 * $coreGroups.Count + 24 * $coreRows + 10
$memRows = 0; $modules = @()
if ($view.Memory) { $memRows = 2 + [int][bool]$view.Memory.Load + [int][bool]$view.Memory.Commit; $modules = @($view.Memory.Modules) }
$dimmLines = [int][math]::Ceiling($modules.Count / 4)
$upperNeed = [math]::Max($cpuNeed, $(if ($view.Memory) { 38 + $LINE * $memRows + 92 * $dimmLines + 14 } else { 0 }))
$hasLink = $gpu -and ($gpu.Link -or $view.NvidiaSmi) -and $setting.Hidden -cnotcontains 'pcie'
$driveH = if ($view.Drives.Count -or $hasLink) { 72 } else { 0 }
$gpuFans = if ($gpu) { @($gpu.Fans | Select-Object -First 3) } else { @() }
$chipRows = if ($gpu) { [math]::Ceiling($gpu.Chips.Count / 16) } else { 0 }
$gpuNeed = if ($gpu) { $(if ($gpuFans.Count) { 146 } else { 116 }) + $(if ($chipRows) { 22 + 34 * $chipRows + 6 } else { 0 }) } else { 0 }
$otherH = if ($view.OtherGpus.Count) { 58 } else { 0 }
$b = $view.Board
$stripH = if ($setting.Hidden -ccontains 'board' -or -not ($b.Name -or $b.Board -or $b.Chipset -or $b.Probes.Count)) { 0 } else { 50 }
$psuH = if ($view.Psu -and ($view.Psu.Rails -or $view.Psu.Total -or $cpu.Power -or ($gpu -and $gpu.Power))) { 60 } else { 0 }
# A PC that measures little says so, instead of leaving the place empty.
$notMeasured = @(if (-not $cpu.Temperature) { 'CPU temperature' }; if (-not $cpu.Power) { 'CPU power' }; if (-not $gpu) { 'graphics card' }; if (-not $view.FanCount) { 'fans and pumps' }; if (-not $view.Drives.Count -and $setting.Hidden -cnotcontains 'storage') { 'drives' }; if (-not $psuH -and $setting.Hidden -cnotcontains 'psu') { 'voltages' })
$noteH = if ($notMeasured.Count -ge 3) { 78 + 34 * [int][math]::Ceiling($notMeasured.Count / 3) } else { 0 }
$bands = @($driveH, $gpuNeed, $otherH, $stripH, $noteH | Where-Object { $_ })
$boardNeed = $upperNeed + 2 * $GAP; foreach ($x in $bands) { $boardNeed += $x + $GAP }
$fanNeed = 0
if ($others.Count) { $fanLines = [int][math]::Ceiling($others.Count / $fanColumns); $fanNeed = 44 + $(if ($others.Count -gt 8) { 38 } else { 88 }) * $fanLines }
$wireH = if ($view.WireView) { 52 + 66 + $LINE * 8 + $LINE * ([int][bool]$view.WireView.In + [int][bool]$view.WireView.Out) + 10 } else { 0 }
$rightNeed = $fanNeed + $wireH + $(if ($fanNeed -and $wireH) { $GAP } else { 0 })
$boardNeed = [math]::Max($boardNeed, $rightNeed)
$need = $boardY + $boardNeed + $PAD + $(if ($psuH) { $psuH + $PAD } else { 0 })
$H = [math]::Max($need, $script:SideY - 10)
# What is left over goes to the CPU and memory, and to the graphics card's chips.
$psuY = $H - $PAD - $psuH
$boardH = $psuY - $(if ($psuH) { $PAD } else { 0 }) - $boardY
$spare = $boardH - $upperNeed - 2 * $GAP; foreach ($x in $bands) { $spare -= $x + $GAP }
$toGpu = if ($chipRows) { [math]::Min(12 * $chipRows, $spare * 0.4) } else { 0 }
$toGpu = [math]::Floor($toGpu); $toUpper = $spare - $toGpu
# Without cores, modules or a graphics card there is little to draw larger.
if ($noteH -and -not $coreRows -and -not $dimmLines) { $toUpper = [math]::Min($toUpper, 40); $noteH += $spare - $toUpper }
$gpuH = $gpuNeed + $toGpu; $upperH = $upperNeed + $toUpper
Set-CanvasHeight $H
# The rest of the side takes the activity rows that fit.
SideRows 'activity' 'Activity' 'latest' @($activity | Select-Object -First ([math]::Max(0, [int][math]::Floor(($H - $script:SideY - 38) / $LINE))))
$next = $boardY + $GAP
$band = { param($Height) $at = $script:next; if ($Height) { $script:next += $Height + $GAP }; $at }
$upperY = & $band $upperH; $driveY = & $band $driveH; $gpuY = & $band $gpuH; $otherY = & $band $otherH; $noteY = & $band $noteH; $stripY = & $band $stripH

Add-CanvasElement 'case' 0 0 $caseW $H -Fill 'case' -Line 'outline' -LineWidth 2 -Radius 12
Add-CanvasElement 'board' $boardX $boardY $boardW $boardH -Fill 'board' -Art 'board' -Line '#2b4238' -LineWidth 1 -Radius 8

# ------------------------------------------------------------------ which PC this is
$parts = @(if ($cpu.Name) { $cpu.Name -creplace '^(AMD|Intel( Core)?) ' }; if ($gpu) { $gpu.Name -creplace '^GeForce ' }; if ($view.OtherGpus.Count) { "$($view.GpuCount) GPUs" }) | ForEach-Object { ConvertTo-PanelText $_ }
Label 'id.brand' $PAD ($PAD - 4) 44 $(if ($KERNEL) { 'LTFA' } else { 'WTFA' }) $FONT.title 'cooling'
Label 'id.host' ($PAD + 48) ($PAD - 4) 280 (Fit (ConvertTo-PanelText $HostName) 280 $FONT.title) $FONT.title 'text'
Label 'id.parts' ($PAD + 336) ($PAD - 4) 480 (Fit ($parts -join " $([char]0xB7) ") 480 $FONT.label) $FONT.label 'label' 'center'
Label 'id.source' ($caseW - $PAD - 300) ($PAD - 4) 160 $(switch -CaseSensitive ($pc.Source) { 'lhm' { 'LibreHardwareMonitor' } 'kernel' { 'Linux kernel' } default { 'HWiNFO' } }) $FONT.note 'label' 'right'
Label 'id.uptime.label' ($caseW - $PAD - 126) ($PAD - 4) 56 'Uptime' $FONT.note 'label' 'right'
Value 'id.uptime' ($caseW - $PAD - 68) ($PAD - 4) 68 (Set-CanvasField 'uptime' 'uptime' ' ') $FONT.note
Hit 'id' ($caseW - $PAD - 126) ($PAD - 4) 126 20 1005 'Uptime'

# ------------------------------------------------------------------ cooling of the CPU
$vrmW = if ($b.Vrm) { 104 } else { 0 }
$cpuX = $ix + $vrmW
$cpuW = if (-not $view.Memory) { $inner - $vrmW } else { [math]::Round(($inner - $vrmW - $GAP) * $(if ($cpu.Cores.Count -gt 24) { 0.6 } else { 0.51 })) }
if ($view.Cooling) {
    $c = $view.Cooling; $cw = $boardW - 80
    Card 'cooling' ($boardX + 40) $topY $cw $topH 'card' $(switch ($c.Kind) { 'liquid' { 'radiator' } 'air' { 'cooler' } default { '' } })
    Add-CanvasElement 'cooling.plate' ($boardX + 46) ($topY + 10) 150 ($topH - 20) -Fill 'card' -Radius 4
    Label 'cooling.title' ($boardX + 56) ($topY + 22) 140 $(switch ($c.Kind) { 'liquid' { 'Liquid cooler' } 'air' { 'Air cooler' } default { 'CPU cooler' } }) $FONT.title 'text'
    $x = $boardX + 40 + $cw - 16
    foreach ($part in @(@('fan', $c.Fan, 'CPU fan'), @('pump', $c.Pump, 'Pump')) | Where-Object { $_[1] }) {
        $x -= 124
        Add-CanvasElement "cooling.$($part[0]).plate" ($x - 10) ($topY + 8) 114 ($topH - 16) -Fill 'card' -Radius 4
        Label "cooling.$($part[0]).label" $x ($topY + 10) 110 "$($part[2]), RPM" $FONT.note
        Value "cooling.$($part[0])" $x ($topY + 28) 110 (V $part[1].Item 'rpm') $FONT.big 'left' 24
    }
    Hit 'cooling' ($boardX + 40) $topY $cw $topH 605 'Fans and pumps'
}

# ------------------------------------------------------------------ CPU and its power
Card 'cpu' $cpuX $upperY $cpuW $upperH 'card' 'cpu' 'cpu'
Header 'cpu' ($cpuX + 16) ($upperY + 10) ($cpuW - 32) $(if ($cpu.Name) { ConvertTo-PanelText $cpu.Name } else { 'CPU' }) 'cpu'
Label 'cpu.counts' ($cpuX + 16) ($upperY + 30) ($cpuW - 32) ($cpu.Counts + $(if ($cpu.Sockets -gt 1) { "; $($cpu.Sockets) CPUs, the first is shown" })) $FONT.note 'label' 'left' 16
if ($cpuHero) {
    Value "cpu.$($cpuHero[0])" ($cpuX + 16) ($upperY + 50) 124 (V $cpuHero[1] $cpuHero[2]) $FONT.hero 'left' 48
    Label 'cpu.hero.label' ($cpuX + 16) ($upperY + 98) 74 $(if ($cpu.Temperature) { 'range peak' } else { 'load' }) $FONT.note 'label' 'left' 16
    if ($cpu.Temperature) { Value 'cpu.peak' ($cpuX + 90) ($upperY + 98) 44 (Peak $cpu.Temperature 'temp') $FONT.note 'left' 16 }
}
$y = $upperY + 54
foreach ($r in $cpuRows) { Row "cpu.$($r[0])" ($cpuX + 144) $y ($cpuW - 160) $r[2] (V $r[1] $r[3]) $(if ($r[0] -eq 'clock') { 0.42 } else { 0.5 }); $y += $LINE }
if ($coreRows) {
    $ch = [math]::Min(44, ($upperH - $cpuTop - 20 * $coreGroups.Count - 10) / $coreRows); $y = $upperY + $cpuTop; $first = 0
    foreach ($g in $coreGroups) {
        $n = if ($coreGroups.Count -eq 1 -and $g.Items.Count -lt $perRow) { $g.Items.Count } else { $perRow }
        Label "cpu.cores$first.label" ($cpuX + 16) $y ($cpuW - 32) "$($g.Name), ${DEG}C" $FONT.note 'label' 'left' 18
        Cells 'cpu.core' ($cpuX + 16) ($y + 19) ($cpuW - 29) $ch $g.Items 'cellCpu' $n $first
        $first += $g.Items.Count; $y += 20 + $ch * [math]::Ceiling($g.Items.Count / $n)
    }
}
if ($cpu.Temperature) { Hit 'cpu' $cpuX $upperY $cpuW $upperH 401 'CPU temperatures' } elseif ($cpu.Load) { Hit 'cpu' $cpuX $upperY $cpuW $upperH 404 'CPU load' }

if ($vrmW) {
    Card 'vrm' $ix $upperY 92 $upperH 'card' '' 'vrm'
    Label 'vrm.title' $ix ($upperY + 10) 92 'VRM' $FONT.title 'text' 'center'
    Value 'vrm.temperature' $ix ($upperY + $upperH / 2 - 26) 92 (V $b.Vrm 'tempBoard') 24 'center' 32
    Label 'vrm.note' $ix ($upperY + $upperH / 2 + 8) 92 'CPU supply' $FONT.note 'label' 'center' 18
    Hit 'vrm' $ix $upperY 92 $upperH 604 'Motherboard temperatures'
}
$leftY = $boardY
if ($cpu.Power) {
    # One rear fan above it, where there is room; the wire has to meet the card beside it.
    $ny = if ($rear.Count -and $upperH -lt 190) { $upperY } else { [math]::Max($upperY + $upperH / 2 - 30, $upperY + $(if ($rear.Count) { 112 } else { 0 })) }
    Card 'cpuPower' $PAD $ny $leftW 60
    Label 'cpuPower.label' $PAD ($ny + 8) $leftW 'CPU power' $FONT.note 'label' 'center' 16
    Value 'cpuPower.value' $PAD ($ny + 26) $leftW (V $cpu.Power 'watt') $FONT.big 'center' 24
    Add-CanvasWire 'cpuPower' @(($PAD + $leftW), ($ny + 30)) $(if ($vrmW) { 'vrm' } else { 'cpu' }) @($(if ($vrmW) { $ix } else { $cpuX }), ($ny + 30)) 'power'
    Hit 'cpuPower' $PAD $ny $leftW 60 402 'CPU power'
    if ($ny - $upperY -lt 100) { $leftY = $ny + 74 }
}
if ($view.Cooling) { Add-CanvasWire 'cooling' @(($cpuX + 150), ($topY + $topH)) 'cpu' @(($cpuX + 150), $upperY) 'cooling' 4 }

# ------------------------------------------------------------------ memory
if ($view.Memory) {
    $m = $view.Memory; $mx = $cpuX + $cpuW + $GAP; $mw = $ix + $inner - $mx
    Card 'memory' $mx $upperY $mw $upperH 'card' '' 'memory'
    Header 'memory' ($mx + 14) ($upperY + 10) ($mw - 28) 'Memory' 'memory'
    $y = $upperY + 38
    foreach ($r in @(@('load', $m.Load, 'In use', 'ram'), @('used', 'memory used', 'Used', 'bytes'), @('total', 'memory total', 'Usable', 'bytes'), @('commit', $m.Commit, 'Commit', 'commit')) | Where-Object { $_[1] }) {
        Row "memory.$($r[0])" ($mx + 14) $y ([math]::Min(360, $mw - 28)) $r[2] $(if ($r[1] -is [string]) { Set-CanvasField $r[1] $r[3] } else { V $r[1] $r[3] }) 0.45; $y += $LINE
    }
    Hit 'memory' $mx $upperY $mw $upperH 501 'System memory'
    if ($modules.Count) {
        $n = [math]::Min(4, $modules.Count); $dw = [math]::Min(150, ($mw - 28 + 6) / $n - 6); $dy = $y + 6
        $dh = [math]::Min(190, ($upperY + $upperH - 12 - $dy + 6) / $dimmLines - 6)
        for ($i = 0; $i -lt $modules.Count; $i++) {
            $d = $modules[$i]; $x = $mx + 14 + ($i % 4) * ($dw + 6); $my = $dy + [math]::Floor($i / 4) * ($dh + 6); $name = "memory.module$i"
            Add-CanvasElement $name $x $my $dw $dh -Fill 'inset' -Art 'dimm' -Line 'outline' -LineWidth 1 -Radius 4
            Label "$name.label" $x ($my + 5) $dw (Fit $(if ($dw -lt 76) { ConvertTo-PanelText $d.Slot } else { "DIMM $(ConvertTo-PanelText $d.Slot)" }) $dw $FONT.note) $FONT.note 'label' 'center' 16
            $ty = $my + $dh / 2 - 16
            if ($d.Temperature) { Value "$name.temperature" $x $ty $dw (V $d.Temperature 'tempDimm') 18 'center' 22; $ty += 23 }
            if ($d.Power) { Value "$name.power" $x $ty $dw (V $d.Power 'watt1') $FONT.label 'center' 16 } elseif ($d.Capacity) { Value "$name.capacity" $x $ty $dw (V $d.Capacity 'bytes') $FONT.label 'center' 16 }
        }
        if (@($modules | Where-Object { $_.Temperature }).Count) { Hit 'memory.modules' ($mx + 14) $dy ($mw - 28) ($upperY + $upperH - 12 - $dy) 503 'DIMM temperatures' }
    }
}

# ------------------------------------------------------------------ PCIe link and drives
$wireX = $ix + [math]::Max(154, $vrmW + 30); $linkW = 0
if ($gpu) { Card 'gpu' $ix $gpuY $inner $gpuH 'card' $(if ($gpu.Integrated) { '' } else { 'gpu' }) 'gpu' }
if ($hasLink) {
    $linkW = 206
    Card 'pcie' $ix $driveY $linkW $driveH
    if ($view.NvidiaSmi) {
        foreach ($r in @('now', 'PCIe link', 'link gen', 'link width', 12), @('best', 'Best in range', 'link gen best', 'link width best', 40)) {
            Label "pcie.$($r[0]).label" ($ix + 12) ($driveY + $r[4]) 100 $r[1]
            Value "pcie.$($r[0])" ($ix + 104) ($driveY + $r[4]) 52 (Set-CanvasField $r[2] 'gen'); Value "pcie.$($r[0]).lanes" ($ix + 158) ($driveY + $r[4]) 36 (Set-CanvasField $r[3] 'lanes')
        }
    } else { Label 'pcie.now.label' ($ix + 12) ($driveY + 12) 180 'PCIe link'; Value 'pcie.now' ($ix + 12) ($driveY + 38) 180 (V $gpu.Link 'link') $FONT.value 'left' }
    Add-CanvasWire 'cpu' @($wireX, ($upperY + $upperH)) 'pcie' @($wireX, $driveY) 'data'
    Add-CanvasWire 'pcie' @($wireX, ($driveY + $driveH)) 'gpu' @($wireX, $gpuY) 'data'
    Hit 'pcie' $ix $driveY $linkW $driveH $(if ($view.NvidiaSmi) { 107 } else { 304 }) 'PCIe link'
    $linkW += $GAP
} elseif ($gpu -and -not $driveH) { Add-CanvasWire 'cpu' @($wireX, ($upperY + $upperH)) 'gpu' @($wireX, $gpuY) 'data' }
if ($view.Drives.Count) {
    $n = $view.DrivesDrawn; $more = $view.Drives.Count - $n
    $dw = ($inner - $linkW + 8) / ($n + $(if ($more) { 0.62 } else { 0 })) - 8
    for ($i = 0; $i -lt $n; $i++) {
        $d = $view.Drives[$i]; $x = $ix + $linkW + $i * ($dw + 8); $name = "drive$i"
        Card $name $x $driveY $dw $driveH 'card' '' $name
        Label "$name.title" ($x + 12) ($driveY + 9) ($dw - 72) (Fit "$($d.Letters -join ' ') $(ConvertTo-PanelText $d.Name)".Trim() ($dw - 72) $FONT.label) $FONT.label 'text'
        if ($d.Temperature) { Value "$name.temperature" ($x + $dw - 62) ($driveY + 9) 50 (V $d.Temperature 'tempDrive') 16 }
        # Three different percentages: each with its name.
        $facts = @(@('used', 'Full', $d.Used, 'percent'), @('life', 'Life left', $d.Life, 'life'), @('active', 'Active', $d.Active, 'percent') | Where-Object { $_[2] -or ($_[0] -eq 'used' -and $d.Letters.Count -eq 1) })
        if ($dw -gt 420) { $facts += @(@('read', 'Read', $d.Read, 'rate'), @('write', 'Write', $d.Write, 'rate') | Where-Object { $_[2] }) }
        if ($dw -lt 200) { $facts = @($facts | Select-Object -Last 2) }
        $fw = ($dw - 24) / [math]::Max(1, $facts.Count); $k = 0
        foreach ($f in $facts) {
            $field = if ($f[2]) { V $f[2] $f[3] } else { Set-CanvasField "drive full $($d.Letters[0])" 'percent' }
            Label "$name.$($f[0]).label" ($x + 12 + $k * $fw) ($driveY + 32) $fw $f[1] $FONT.note 'label' 'left' 15
            Value "$name.$($f[0])" ($x + 12 + $k * $fw) ($driveY + 48) $fw $field $FONT.label 'left' 18; $k++
        }
    }
    if ($more) {      # their worst values: none of them is in trouble unseen
        $x = $ix + $linkW + $n * ($dw + 8); $mw = $ix + $inner - $x
        Card 'drives.more' $x $driveY $mw $driveH 'card' '' 'drives.more'
        Label 'drives.more.label' ($x + 10) ($driveY + 9) ($mw - 20) "+ $more more drives" $FONT.label 'text'
        $rest = @($view.Drives | Select-Object -Skip $n)
        if (@($rest | Where-Object { $_.Temperature }).Count) { Label 'drives.more.hot.label' ($x + 10) ($driveY + 32) ($mw - 20) 'Hottest' $FONT.note 'label' 'left' 15; Value 'drives.more.hot' ($x + 10) ($driveY + 48) ($mw - 20) (Set-CanvasField 'drives hottest' 'tempDrive') $FONT.label 'left' 18 }
    }
    Hit 'storage' ($ix + $linkW) $driveY ($inner - $linkW) $driveH 701 'Drive temperatures'
}

# ------------------------------------------------------------------ GPU
if ($gpu) {
    $left = 0; $right = 0
    for ($i = 0; $i -lt $gpuFans.Count; $i++) {
        if ($i % 2 -eq 0) { $x = $ix + 14 + 104 * $left++ } else { $x = $ix + $inner - 14 - 100 - 104 * $right++ }
        $f = $gpuFans[$i]; $duty = @($gpu.Duty | Where-Object { $_.Tags['fan'] -ceq $f.Tags['fan'] })[0]
        Fan "gpu.fan$i" $x ($gpuY + 12) 92 100 $f "Fan $(if ($f.Tags['fan']) { $f.Tags['fan'] } else { $i + 1 })"
        if ($duty) { Value "gpu.fan$i.duty" $x ($gpuY + 121) 100 (V $duty 'percent') $FONT.note 'center' 16 }
    }
    $gx = $ix + 16 + 104 * $left + $(if ($left) { 6 } else { 0 }); $gw = $ix + $inner - 16 - 104 * $right - $(if ($right) { 6 } else { 0 }) - $gx
    Header 'gpu' $gx ($gpuY + 10) $gw "$(ConvertTo-PanelText $gpu.Name)$(if ($gpu.Integrated) { ' (integrated)' })$(if ($view.OtherGpus.Count) { ", 1 of $($view.GpuCount) GPUs" })" 'gpu'
    $hero = if ($gpu.Temperature) { @('temperature', $gpu.Temperature, 'tempGpu') } elseif ($gpu.Load) { @('load', $gpu.Load, 'percent') }
    if ($hero) {
        Value "gpu.$($hero[0])" $gx ($gpuY + 36) 116 (V $hero[1] $hero[2]) $FONT.hero 'left' 48
        Label 'gpu.hero.label' $gx ($gpuY + 84) 74 $(if ($gpu.Temperature) { 'range peak' } else { 'load' }) $FONT.note 'label' 'left' 16
        if ($gpu.Temperature) { Value 'gpu.peak' ($gx + 74) ($gpuY + 84) 44 (Peak $gpu.Temperature 'temp') $FONT.note 'left' 16 }
    }
    $cw = ($gw - 122 - 18) / 2
    $columns = @(@('hotspot', $gpu.HotSpot, 'Hot spot', 'tempGpu'), @('junction', $gpu.Junction, 'Memory', 'tempVram'), @('power', $gpu.Power, $gpu.PowerName, 'watt')), @(@('load', $gpu.Load, 'Load', 'percent'), @('clock', $gpu.Clock, 'Clock', 'mhz'), @('memory', $gpu.Memory, 'VRAM in use', 'percent'))
    for ($c = 0; $c -lt 2; $c++) { $k = 0; foreach ($r in $columns[$c] | Where-Object { $_[1] -and $_[0] -ne $hero[0] }) { Row "gpu.$($r[0])" ($gx + 122 + $c * ($cw + 18)) ($gpuY + 38 + $LINE * $k++) $cw $r[2] (V $r[1] $r[3]) $(if ($r[0] -eq 'clock') { 0.4 } else { 0.6 }) } }
    if ($gpu.Temperature) { Hit 'gpu' $ix $gpuY $inner $gpuH 301 'GPU temperatures' } elseif ($gpu.Load) { Hit 'gpu' $ix $gpuY $inner $gpuH 303 'GPU load' }
    if ($chipRows) {
        $cy = $gpuY + $gpuH - 6 - ($gpuH - $gpuNeed + 34 * $chipRows)
        Label 'gpu.chips.label' $gx ($cy - 21) $gw "Memory chips, ${DEG}C" $FONT.note 'label' 'left' 18
        $n = [math]::Min(16, $gpu.Chips.Count)
        Cells 'gpu.chip' ($ix + 14) $cy ($inner - 25) (($gpuH - $gpuNeed) / $chipRows + 34) $gpu.Chips 'cellVram' $n
        Hit 'gpu.chips' ($ix + 14) $cy ($inner - 28) ($gpuY + $gpuH - 6 - $cy) 306 'Memory chip temperatures'
    }
}
if ($otherH) {      # each with its own outline and its own link
    $list = @($view.OtherGpus); $n = [math]::Min(3, $list.Count); $ow = ($inner + 8) / $n - 8
    for ($i = 0; $i -lt $n; $i++) {
        $o = $list[$i]; $x = $ix + $i * ($ow + 8); $name = "gpu$($o.Index)"
        Card $name $x $otherY $ow $otherH 'card' '' $name
        $gpuTitle = "$(ConvertTo-PanelText $o.Name)$(if ($o.Integrated) { ' (integrated)' })$(if ($i -eq 2 -and $list.Count -gt 3) { ", + $($list.Count - 3) more" })"
        Label "$name.title" ($x + 12) ($otherY + 6) ($ow - 24) (Fit $gpuTitle ($ow - 24) $FONT.label) $FONT.label 'text'
        $facts = @(@('temperature', $o.Temperature, 'Core', 'tempGpu'), @('junction', $o.Junction, 'Memory', 'tempVram'), @('load', $o.Load, 'Load', 'percent'), @('power', $o.Power, 'Power', 'watt') | Where-Object { $_[1] } | Select-Object -First $(if ($n -gt 2) { 2 } elseif ($n -eq 2) { 3 } else { 4 }))
        $fw = ($ow - 24) / [math]::Max(1, $facts.Count); $k = 0
        foreach ($r in $facts) { $share = if ($fw -gt 130) { 60 } else { 0.55 * $fw }; Label "$name.$($r[0]).label" ($x + 12 + $k * $fw) ($otherY + 30) $share $r[2] $FONT.note; Value "$name.$($r[0])" ($x + 12 + $k * $fw + $share) ($otherY + 30) ($fw - $share - 4) (V $r[1] $r[3]) $FONT.value 'left'; $k++ }
        Hit $name $x $otherY $ow $otherH $(if ($o.Temperature) { 301 } else { 303 }) "$(ConvertTo-PanelText $o.Name)" "$($o.Index)"
    }
}
if ($noteH) {
    Card 'unmeasured' $ix $noteY $inner $noteH
    Label 'unmeasured.title' ($ix + 14) ($noteY + 10) ($inner - 28) 'Not measured on this PC' $FONT.title 'text'
    $tw = ($inner - 28 + 8) / 3; $n = 0
    foreach ($x in $notMeasured) {
        Label "unmeasured.$n" ($ix + 14 + ($n % 3) * $tw) ($noteY + 40 + 34 * [math]::Floor($n / 3)) ($tw - 8) "$($x.Substring(0, 1).ToUpperInvariant())$($x.Substring(1))" $FONT.label 'label' 'center' 28; $n++
    }
    # Only what is certain: of the two sources one reads more than the other.
    Label 'unmeasured.why' ($ix + 14) ($noteY + $noteH - 30) ($inner - 28) $(if ($KERNEL) { 'No reading of these, or the part of LTFA that needs a password is not installed.' } elseif ($pc.Source -ceq 'lhm') { 'LibreHardwareMonitor gives no reading of these. HWiNFO, the other sensor source, reads more sensors on many PCs.' } else { 'HWiNFO gives no reading of these on this PC.' }) $FONT.note
}

# ------------------------------------------------------------------ the board's own line
if ($stripH) {
    Card 'boardInfo' $ix $stripY $inner $stripH 'card' '' 'boardInfo'
    $facts = @(foreach ($r in @(@('board', $b.Board, 'Motherboard'), @('chipset', $b.Chipset, 'Chipset'))) { if ($r[1]) { , @($r[0], $r[2], (V $r[1] 'tempBoard')) } })
    if (-not $facts.Count -and -not $b.Vrm) { $facts = @($n = 0; foreach ($p in $b.Probes) { , @("probe$n", (Short (ConvertTo-PanelText $p.ReadingName) 16), (V $p 'temp')); $n++ }) }
    $fw = 120; $nameW = $inner - 24 - $facts.Count * $fw
    Label 'boardInfo.name' ($ix + 14) ($stripY + 6) ($nameW - 8) $(if ($b.Name) { Fit $b.Name ($nameW - 8) $FONT.label } else { 'Motherboard' }) $FONT.label 'text' 'left' 38
    $x = $ix + 12 + $nameW
    foreach ($f in $facts) { Label "boardInfo.$($f[0]).label" $x ($stripY + 6) ($fw - 6) $f[1] $FONT.note 'label' 'left' 16; Value "boardInfo.$($f[0])" $x ($stripY + 24) ($fw - 6) $f[2] $FONT.value 'left'; $x += $fw }
    if ($facts.Count) { Hit 'boardInfo' $ix $stripY $inner $stripH 604 'Motherboard temperatures' }
}

# ------------------------------------------------------------------ GPU power: the connector, measured pin by pin with a WireView
$midY = $gpuY + $gpuH / 2; $fansEnd = $boardY + $boardH; $powered = $gpu -and -not $gpu.Integrated
if ($view.WireView) {
    $wv = $view.WireView; if (-not $fanNeed) { $wireH = $fansEnd - $boardY }; $wy = $fansEnd - $wireH; $fansEnd = $wy - $GAP      # without fans it has the whole column
    Card 'wireview' $rightX $wy $rightW $wireH 'card' '' 'wireview'
    Header 'wireview' ($rightX + 14) ($wy + 10) ($rightW - 28) 'WireView' 'wireview'
    Label 'wireview.pins.label' ($rightX + 14) ($wy + 30) ($rightW - 28) '12 V pins, A' $FONT.note 'label' 'left' 16
    Add-CanvasElement 'wireview.connector' ($rightX + 12) ($wy + 50) ($rightW - 24) 58 -Art 'connector'
    $pw = ($rightW - 40) / $wv.Pins.Count
    for ($i = 0; $i -lt $wv.Pins.Count; $i++) {
        $f = V $wv.Pins[$i] 'pin' 'absent'; $x = $rightX + 20 + $i * $pw
        Add-CanvasElement "wireview.pin$($i + 1)" ($x + 1.5) ($wy + 62) ($pw - 3) 26 -Field $f -FontSize 14 -Align 'center' -Fill @{ Field = $f; Fixed = 'inset' } -Radius 4
        Label "wireview.pin$($i + 1).label" $x ($wy + 89) $pw "$($i + 1)" $FONT.small 'label' 'center' 14
    }
    $y = $wy + 116
    $rows = @(
        if ($wv.Current) { , @('current', 'Total current', (V $wv.Current 'amp')) }
        if ($wv.Power) { , @('power', 'Connector power', (V $wv.Power 'watt')) }
        if ($wv.Voltages.Count) { , @('voltage', 'Lowest pin voltage', (Set-CanvasField 'pin volt low' 'pinVolt')) }
        , @('average', 'Average per pin', (Set-CanvasField 'pin average' 'amp2'))
        , @('highest', 'Highest pin', (Set-CanvasField 'pin highest' 'amp2'))
        , @('lowest', 'Lowest pin', (Set-CanvasField 'pin lowest' 'amp2'))
        , @('spread', 'Highest - lowest', (Set-CanvasField 'pin spread' 'spread'))
        , @('deviation', 'Farthest from average', (Set-CanvasField 'pin deviation' 'deviation'))
        if ($wv.In) { , @('in', 'Temperature in', (V $wv.In 'tempConnector')) }
        if ($wv.Out) { , @('out', 'Temperature out', (V $wv.Out 'tempConnector')) })
    foreach ($r in $rows) { Row "wireview.$($r[0])" ($rightX + 14) $y ($rightW - 28) $r[1] $r[2] 0.64; $y += $LINE }
    Hit 'wireview' $rightX $wy $rightW $wireH 361 'Pin currents'
    Hit 'wireview.values' $rightX ($wy + 116) $rightW (2 * $LINE) 363 'Connector power and current'
    if ($powered) { $jy = [math]::Max($midY, $wy + 20); Add-CanvasWire 'wireview' @($rightX, $jy) 'gpu' @(($ix + $inner), $jy) 'power' }
}

# ------------------------------------------------------------------ case fans
$i = 0
foreach ($f in $rear) {      # above the CPU's power, then below it
    if ($i -eq 0 -and $cpu.Power -and $leftY -eq $boardY) { $fy = $boardY; $leftY = $ny + 74 } else { $fy = $leftY; $leftY += 110 }
    Fan "rearFan$i" $PAD $fy 80 $leftW $f.Item $f.Name $f.Airflow; Hit "rearFan$i" $PAD $fy $leftW 98 605 'Fans and pumps'; $i++
}
if ($others.Count) {
    $fy = $boardY; $area = $fansEnd - $fy
    Card 'fans' $rightX $fy $rightW $area
    Label 'fans.title' ($rightX + 14) ($fy + 10) ($rightW - 28) 'Fans' $FONT.title 'text'
    $nameOf = { param($Fan) $Fan.Name + $(if ($Fan.Position) { " ($($Fan.Position))" }) }
    if ($others.Count -le 8) {      # as many columns as make them largest
        $size = 0
        foreach ($c in 1..[math]::Max(1, [int][math]::Floor(($rightW - 16) / 80))) {
            $line = ($area - 44) / [math]::Ceiling($others.Count / $c); $fit = [math]::Min([math]::Min(($rightW - 16) / $c - 12, $line - 22), 104)
            if ($fit -gt $size) { $size = $fit; $fanColumns = $c; $th = [math]::Min($size + 90, $line) }
        }
        $tw = ($rightW - 16) / $fanColumns
        $i = 0
        foreach ($f in $others) { Fan "fan$i" ($rightX + 8 + ($i % $fanColumns) * $tw) ($fy + 38 + [math]::Floor($i / $fanColumns) * $th) $size $tw $f.Item (& $nameOf $f) $f.Airflow; $i++ }
    } else {      # small tiles: a name and a speed
        $tw = ($rightW - 16) / $fanColumns; $th = [math]::Min(52, ($area - 44) / $fanLines); $i = 0
        foreach ($f in $others) {
            $x = $rightX + 10 + ($i % $fanColumns) * $tw; $y = $fy + 38 + [math]::Floor($i / $fanColumns) * $th
            Add-CanvasElement "fan$i.tile" $x $y ($tw - 6) ($th - 5) -Fill 'inset' -Radius 5
            Label "fan$i.label" ($x + 7) ($y + 1) ($tw - 20) (Fit (& $nameOf $f) ($tw - 20) $FONT.small) $FONT.small 'label' 'left' (($th - 5) / 2)
            Value "fan$i" ($x + 7) ($y + ($th - 7) / 2) ($tw - 20) (V $f.Item 'rpm') $FONT.label 'left' (($th - 5) / 2); $i++
        }
    }
    Hit 'fans' $rightX $fy $rightW $area 605 'Fans and pumps'
}

# ------------------------------------------------------------------ power supply
if ($psuH) {
    $u = $view.Psu
    Card 'psu' $PAD $psuY ($caseW - 2 * $PAD) $psuH 'card' 'psu' 'power'
    Label 'psu.title' ($PAD + 16) ($psuY + 20) 200 'Power supply' $FONT.title 'text'
    $x = $PAD + 260
    # What the motherboard measures is named so: it is not the power supply's own figure.
    $rails = @(if ($u.Direct) { $n = 0; foreach ($r in $u.Own) { , @("own$n", (Fit (ConvertTo-PanelText $r.ReadingName) 140 $FONT.note), (V $r 'volt')); $n++ } }
        else { foreach ($r in @(@('v12', 'Board 12 V', $u.V12, 'rail12'), @('v5', 'Board 5 V', $u.V5, 'volt'), @('v33', 'Board 3.3 V', $u.V33, 'volt'))) { if ($r[2]) { , @($r[0], $r[1], (V $r[2] $r[3])) } } })
    foreach ($r in $rails) { Label "psu.$($r[0]).label" $x ($psuY + 9) 140 $r[1] $FONT.note 'label' 'left' 16; Value "psu.$($r[0])" $x ($psuY + 28) 140 $r[2] 18 'left' 22; $x += 150 }
    if ($u.Total) { Label 'psu.total.label' $x ($psuY + 9) 180 'Whole system (measured)' $FONT.note 'label' 'left' 16; Value 'psu.total' $x ($psuY + 28) 110 (V $u.Total 'watt') 18 'left' 22 }
    if (-not $rails.Count -and -not $u.Total) { Label 'psu.none' $x ($psuY + 20) 400 'No voltage or power sensor' }
    if ($cpu.Power) { $x = $PAD + $(if ($leftY -gt $ny + 74 -or $rear.Count) { 5 } else { $leftW / 2 }); Add-CanvasWire 'psu' @($x, $psuY) 'cpuPower' @($x, ($ny + 60)) 'power' }
    if ($view.WireView) { Add-CanvasWire 'psu' @(($rightX + $rightW / 2), $psuY) 'wireview' @(($rightX + $rightW / 2), ($wy + $wireH)) 'power' }
    elseif ($powered) {      # straight to the card, around the board's edge
        $x = $boardX + $boardW - 5
        Add-CanvasElement 'gpuPower.turn' ($x - 5) ($midY - 5) 10 10      # Grafana draws nothing smaller
        Add-CanvasWire 'gpuPower.turn' @($x, $midY) 'gpu' @(($ix + $inner), $midY) 'power'; Add-CanvasWire 'psu' @($x, $psuY) 'gpuPower.turn' @($x, $midY) 'power'
    }
    if ($u.V12) { Hit 'psu' $PAD $psuY ($caseW - 2 * $PAD) $psuH 601 '12 V rails' } elseif ($u.V5 -or $u.V33) { Hit 'psu' $PAD $psuY ($caseW - 2 * $PAD) $psuH 603 'Other voltages' }
}

$n = 0
foreach ($a in $hits | Sort-Object { - $_.W * $_.H }, { $_.Name }) { Add-CanvasElement $a.Name $a.X $a.Y $a.W $a.H -Links $a.Links -Radius 6; $n++ }

if ($Phone) {      # the same values, placed anew
    $button = [ordered]@{}; $sameTime = '?${__url_time_range}&var-ds=${ds}'      # not $range: that is $RANGE
    if (-not $NoFullDashboard) { $button['Full dashboard'] = "/d/$MainUid$sameTime" }
    if ($OtherUid) { $button['Canvas overview'] = "/d/$OtherUid$sameTime" }
    $column = Get-CanvasPhoneLayout -Element @(Get-CanvasElement) -Button $button
    Reset-CanvasElement -Width $column.Width -Height $column.Height
    foreach ($e in $column.Element) { Add-CanvasElement @e }
}

# ======================================================================== queries
# The phone overview does not ask for what it does not show.
$skip = if ($Phone) { '^(EVENT_|EVENTS_READ$|COVERAGE$|BENCHMARK|RECORDED$|LINK|LIMIT_|RANGE_|NO_GAMES$|GAMES$|NET_|PIN_VOLT$)' } else { '^$' }
$targets = New-Object 'Collections.Generic.List[object]'
$ds = [ordered]@{ type = 'influxdb'; uid = '${ds}' }
function Ask([string]$RefId, [string]$Query, [string]$Alias, [string]$Format = 'time_series') {
    if ($RefId -match $skip) { return }
    $t = [ordered]@{ refId = $RefId; datasource = $ds; rawQuery = $true; resultFormat = $Format; query = $Query }
    if ($Alias) { $t.alias = $Alias }
    $targets.Add($t)
}
$sorted = { param($Values) $set = New-Object 'Collections.Generic.SortedSet[string]' ([StringComparer]::Ordinal); foreach ($x in $Values) { $null = $set.Add($x) }; , [string[]]@($set) }
$group = (@('sensor', 'reading', 'unit') + $tagKeys | ForEach-Object { """$_""" }) -join ', '
$transform = New-Object 'Collections.Generic.List[object]'
$rename = { param($Ref, [Collections.IDictionary]$Names) $transform.Add([ordered]@{ id = 'organize'; filter = [ordered]@{ id = 'byRefId'; options = $Ref }; options = [ordered]@{ renameByName = $Names } }) }
Ask 'READINGS' ("SELECT last(""value"") FROM ""wtf_sensor"" WHERE $NOW AND $(Get-SensorMatch 'sensor' (& $sorted $used.Values.Sensor)) AND $(Get-SensorMatch 'reading' (& $sorted $used.Values.Reading)) GROUP BY $group") ((@('sensor', 'reading', 'unit') + $tagKeys | ForEach-Object { "`$tag_$_" }) -join '|')
# One unit at a time, so that no two quantities share a series.
foreach ($u in $peaks.Values | Group-Object Unit) {
    $extra = @($u.Group | ForEach-Object { $_.Tags.Keys } | Where-Object { $_ -cnotin 'gpuKind', 'gpuIndex', 'cpuIndex' } | Select-Object -Unique)
    Ask "PEAK_$($u.Name.ToUpperInvariant())" ("SELECT max(""value"") FROM ""wtf_sensor"" WHERE $RANGE AND ""unit"" = '$($u.Name)' AND $(Get-SensorMatch 'sensor' (& $sorted $u.Group.Sensor)) AND $(Get-SensorMatch 'reading' (& $sorted $u.Group.Reading)) GROUP BY ""sensor"", ""reading""" + $(if ($extra.Count) { ', ' + (($extra | ForEach-Object { """$_""" }) -join ', ') })) 'peak|$tag_sensor|$tag_reading'
}
if ($measured.Count) {
    # Every condition once, for all states. The overall state is a sum: a critical condition 1000, a warning 1, a part that
    # should give values and does not 0.001.
    $issue = Get-CanvasIssueQuery -Check $measured
    if ($issue) { Ask 'ISSUE' $issue '' 'table' }
    $names = @(@($measured | ForEach-Object { "state|$($_.Part)" }) + @($outlines | ForEach-Object { "outline|$_" }) | ForEach-Object { "sum(""$_"") AS ""$_""" }) -join ', '
    Ask 'STATE' "SELECT $names, sum(""n"") + ($($needed.Count) - sum(""c"")) * 0.001 AS ""state|all"", ceil(($($needed.Count) - sum(""c"")) / 1000) AS ""issue"", sum(""c"") AS ""checks known"", sum(""k"") - 1 AS ""issues more"" FROM $(@(Get-CanvasStateSource -Check $measured) -join ', ')" '' 'table'
}
# What is known about the moment shown, as a sum of different powers of two (CanvasPreview.psm1), below zero to tell it from a
# state. InfluxDB never sums over two measurements, so each has a query: the first that answers is the one shown.
$bit = Get-TelemetryBit; $past = [math]::Max(120, 2 * $window)
$health = "FROM ""wtf_collector_health"" WHERE $NOW"; $wrote = "(SELECT sum(""written"") AS ""w"" $health)"; $upField, $upFrom = if ($KERNEL) { '"uptime"', '"system"' } else { '"System_Up_Time"', '"win_system"' }; $agent = "FROM $upFrom WHERE $NOW"
$known = { param($Ref, [string[]]$From) Ask $Ref "SELECT sum(""b"") AS ""telemetry"", sum(""b"") AS ""state|all"", sum(""b"") AS ""issue"" FROM $($From -join ', ')" '' 'table' }
& $known 'KNOWN_COLLECTOR' @("(SELECT last(""written"") * 0 - $($bit.Collector) AS ""b"" $health)", "(SELECT ""w"" * 0 - $($bit.Values) AS ""b"" FROM $wrote WHERE ""w"" > 0)", "(SELECT last(""written"") * 0 - $($bit.Past) AS ""b"" $health AND time < now() - ${past}s)")
& $known 'KNOWN_PAUSE' @("(SELECT ""e"" * 0 - $($bit.Paused) AS ""b"" FROM (SELECT last(""time_end"") AS ""e"" FROM ""wtf_collection_pause"" WHERE time <= `${__to}ms AND time > `${__to}ms - 90d AND $HOSTF) WHERE ""e"" >= `${__to})")
& $known 'KNOWN_PC' @("(SELECT last($upField) * 0 - $($bit.Agent) AS ""b"" $agent)", "(SELECT last($upField) * 0 - $($bit.Later) AS ""b"" FROM $upFrom WHERE time > `${__to}ms + ${past}s AND $HOSTF)")
# "Today" and "This week" end later than now, and nothing can be recorded there yet.
& $known 'KNOWN_AHEAD' @("(SELECT last(""written"") * 0 - $($bit.Ahead) AS ""b"" FROM ""wtf_collector_health"" WHERE time > now() - ${window}s AND time <= `${__to}ms - $($window + 15)s AND $HOSTF)")
# The database answers, though with nothing about this moment: not the same as no answer. Its field gets its name from an
# override: Grafana puts an answer that a transformation changed before all others, and this one has to come after them.
$answers = [ordered]@{ ANSWER_1 = 'telemetry'; ANSWER_2 = 'state|all'; ANSWER_3 = 'issue' }
foreach ($ref in $answers.Keys) { Ask $ref 'SHOW MEASUREMENTS LIMIT 1' '' 'table' }
Ask 'SEEN' "SELECT last(""written"") AS ""seen values"" FROM ""wtf_collector_health"" WHERE time <= `${__to}ms + 5s AND time > `${__to}ms - 30d AND $HOSTF AND ""written"" > 0" '' 'table'
& $rename 'SEEN' ([ordered]@{ Time = 'last seen' })
Ask 'UPTIME' "SELECT last($upField) $agent" 'uptime'
if ($view.Memory) { Ask 'MEMORY' "SELECT last(""used"") AS ""memory used"", last(""total"") AS ""memory total"" FROM ""mem"" WHERE $NOW" '' 'table' }
foreach ($d in $view.Drives | Select-Object -First $view.DrivesDrawn) { if (-not $d.Used -and $d.Letters.Count -eq 1) { Ask "FULL_$($d.Letters[0][0])" "SELECT 100 - last(""Percent_Free_Space"") FROM ""win_disk"" WHERE $NOW AND ""instance"" = '$($d.Letters[0])'" "drive full $($d.Letters[0])" } }
$hidden = @($view.Drives | Select-Object -Skip $view.DrivesDrawn | Where-Object { $_.Temperature })
if ($hidden.Count) { Ask 'DRIVES_HOTTEST' "SELECT max(""v"") FROM (SELECT last(""value"") AS ""v"" FROM ""wtf_sensor"" WHERE $NOW AND ""unit"" = 'celsius' AND $(Get-SensorMatch 'sensor' (& $sorted $hidden.Sensor)) AND $(Get-SensorMatch 'reading' (& $sorted @($hidden | ForEach-Object { $_.Temperature.Reading }))) GROUP BY ""sensor"")" 'drives hottest' }
if ($hasLink -and $view.NvidiaSmi) {
    Ask 'LINK' "SELECT last(""pcie_link_gen_current"") AS ""link gen"", last(""pcie_link_width_current"") AS ""link width"" FROM ""nvidia_smi"" WHERE $NOW$($view.NvidiaSmiFilter)" '' 'table'
    Ask 'LINK_BEST' "SELECT max(""pcie_link_gen_current"") AS ""link gen best"", max(""pcie_link_width_current"") AS ""link width best"" FROM ""nvidia_smi"" WHERE $RANGE$($view.NvidiaSmiFilter)" '' 'table'
}
if ($view.WireView) {
    # The deviation is left out below an average of 1 A per pin, where the meter's own error would look like an imbalance:
    # a choice for display, not a safety limit.
    $moment = Get-CanvasPinMoment -View $view
    Ask 'PINS' "SELECT ""a"" AS ""pin average"", ""h"" AS ""pin highest"", ""l"" AS ""pin lowest"", ""h"" - ""l"" AS ""pin spread"" FROM $moment ORDER BY time DESC LIMIT 1" '' 'table'
    Ask 'PIN_DEVIATION' "SELECT max(""x"") FROM (SELECT last(""a"") * 0 - 1 AS ""x"" FROM $moment), (SELECT last(""d"") AS ""x"" FROM (SELECT (""h"" - ""l"" + abs(""h"" + ""l"" - 2 * ""a"")) / 2 / ""a"" * 100 AS ""d"" FROM $moment WHERE ""a"" >= 1))" 'pin deviation'
    $volts = SR $view.WireView.Component volt 'pin_\d+_voltage' -Sensor '(?i)wireview'
    if ($volts.Shown.Count) { Ask 'PIN_VOLT' "SELECT min(""v"") FROM (SELECT last(""value"") AS ""v"" FROM ""wtf_sensor"" WHERE $($volts.Where) GROUP BY ""reading"")" 'pin volt low' }
}
foreach ($x in @(@('LIMIT_THERMAL', $thermal, 'gpu thermal limit'), @('LIMIT_POWER', $powerLimit, 'gpu power limit'))) { if ($x[1]) { Ask $x[0] "SELECT max(""v"") FROM (SELECT last(""value"") AS ""v"" FROM ""wtf_sensor"" WHERE $($x[1].Where) GROUP BY ""reading"")" $x[2] } }
if ($turning.Count) {
    $fanGroup = (@('sensor', 'reading') + @($turning | ForEach-Object { $_.Tags.Keys } | Select-Object -Unique) | ForEach-Object { """$_""" }) -join ', '
    $last = "SELECT last(""value"") AS ""v"" FROM ""wtf_sensor"" WHERE $NOW AND ""unit"" = 'rpm' AND $(Get-SensorMatch 'sensor' (& $sorted $turning.Sensor)) AND $(Get-SensorMatch 'reading' (& $sorted $turning.Reading))$(if (@($turning | Where-Object { $_.Tags.ContainsKey('header') }).Count -eq $turning.Count) { " AND $(Get-SensorMatch 'header' (& $sorted @($turning | ForEach-Object { $_.Tags['header'] })))" }) GROUP BY $fanGroup"
    Ask 'FANS' "SELECT sum(""n"") FROM (SELECT ""v"" * 0 AS ""n"" FROM ($last)), (SELECT ""v"" * 0 + 1 AS ""n"" FROM ($last) WHERE ""v"" > 0)" 'fans turning'
}
foreach ($x in @(@('NET_DOWN', 'net down', 'download', $view.Down), @('NET_UP', 'net up', 'upload', $view.Up))) {
    if (@($x[3]).Count) { Ask $x[0] "SELECT max(""v"") FROM (SELECT last(""value"") AS ""v"" FROM ""wtf_sensor"" WHERE $((SR network bytes_per_second 'nic_rate' @{ op = $x[2] }).Where) GROUP BY ""sensor"", ""nicName"")" $x[1] }      # the busiest adapter: the adapters of one card can count the same traffic
}
# The full dashboard's own counts of events, so both always agree. That Telegraf read the event log in the range is what tells
# "none" from "nobody looked".
if (-not $KERNEL) { Add-CrashStatPanel -TimeFilter $RANGE }
Add-CollectorPanel -TimeFilter $RANGE -CollectionIntervalSeconds $CollectionIntervalSeconds -Kernel:$KERNEL
$kit = Get-DashboardPanels
if ($KERNEL) {      # the kernel's counters answer 0 themselves, and Linux has no benchmarks yet
    if ($linkErrors.Need) { Ask 'EVENT_PCIE_ERRORS' $linkErrors.Target.query.Replace($NOW, $RANGE) 'pcie errors' }
} else {
    foreach ($k in $events.Keys) { Ask ('EVENT_' + ($k -replace ' ', '_').ToUpperInvariant()) $kit["p$($events[$k][0])"].targets[0].query $k }
    $zero = @(foreach ($k in $events.Keys) { "last(""metrics_gathered"") * 0 AS ""$k""" }) -join ', '
    Ask 'EVENTS_READ' "SELECT $zero FROM ""internal_gather"" WHERE $RANGE AND ""input"" = 'win_eventlog'" '' 'table'
}
Ask 'COVERAGE' $kit['p1003'].targets[0].query 'coverage'
if (-not $KERNEL) {
    # A session writes "started", and one more row when it ends. One without an end in six hours was cut off.
    $session = { param($Test) "FROM ""wtf_benchmark"" WHERE time > `${__to}ms - 6h AND time <= `${__to}ms + 5s AND $HOSTF AND ""status"" $Test" }
    Ask 'BENCHMARK_NOW' "SELECT ""r"" * 0 - 1 FROM (SELECT sum(""s"") AS ""r"" FROM (SELECT count(""text"") AS ""s"" $(& $session '= ''started''')), (SELECT count(""text"") * -1 AS ""s"" $(& $session '!= ''started'''))) WHERE ""r"" > 0" 'benchmark'
    Ask 'BENCHMARKS' "SELECT count(""text"") FROM ""wtf_benchmark"" WHERE $RANGE AND ""status"" = 'completed'" 'benchmark'
    # None is known only for a range in which something was recorded.
    Ask 'RECORDED' "SELECT last(""written"") * 0 AS ""benchmark"" FROM ""wtf_collector_health"" WHERE $RANGE" '' 'table'
}
$GAMES = Get-GameFilter $pc
if ($hasFps -and $setting.Hidden -cnotcontains 'game') {
    $game = { param($Ref, $Select, $Unit, $Reading, $Time) Ask $Ref "SELECT $Select FROM ""wtf_sensor"" WHERE $Time AND ""component"" = 'other' AND ""reading"" = '$Reading' AND ""unit"" = '$Unit' AND $GAMES GROUP BY ""process""" '' 'table' }
    # Two values per query, so that every row has the start of the range as its time and the rows of a game join.
    & $game 'GAME_FPS' 'last("value") AS "fps now", count("value") AS "samples now"' 'fps' 'framerate_presented_avg' $NOW
    if ($hasLow) { & $game 'GAME_LOW' 'last("value") AS "fps low now", count("value") AS "low samples now"' 'fps' 'framerate_presented_1_low' $NOW }
    if ($hasTime) { & $game 'GAME_TIME' 'last("value") AS "frame time now", count("value") AS "time samples now"' 'ms' 'frame_time_presented_avg' $NOW }
    & $game 'RANGE_FPS' 'mean("value") AS "range fps", count("value") AS "range samples"' 'fps' 'framerate_presented_avg' $RANGE
    if ($hasLow) { & $game 'RANGE_LOW' 'mean("value") AS "range low", count("value") AS "range low samples"' 'fps' 'framerate_presented_1_low' $RANGE }
    # "No game" is known only while the collector writes. With LibreHardwareMonitor it also captures the frames, and a capture that failed is one of its errors.
    $clean = if ($pc.Source -ceq 'lhm') { ' AND "e" = 0' } else { '' }
    Ask 'NO_GAME' "SELECT ""w"" * 0 FROM (SELECT sum(""written"") AS ""w"", sum(""errors"") AS ""e"" $health) WHERE ""w"" > 0$clean" 'game'
    Ask 'NO_GAMES' "SELECT ""w"" * 0 - 1 FROM (SELECT sum(""written"") AS ""w"", sum(""errors"") AS ""e"" FROM ""wtf_collector_health"" WHERE $RANGE) WHERE ""w"" > 0$clean" 'range game'
    Ask 'GAMES' "SELECT count(""m"") FROM (SELECT mean(""value"") AS ""m"" FROM ""wtf_sensor"" WHERE $RANGE AND ""component"" = 'other' AND ""reading"" = 'framerate_presented_avg' AND ""unit"" = 'fps' AND $GAMES GROUP BY ""process"")" 'range games'
}
# One row each: the game with the highest frame rate now, the one with the most samples in the range, the condition with the
# highest number. Every other answer has one row, which "limit" leaves as it is.
foreach ($g in @('GAME', 'fps now', [ordered]@{ process = 'game' }), @('RANGE', 'range samples', [ordered]@{ process = 'range game' }), @('ISSUE', 'issue', [ordered]@{ sensor = 'issue sensor'; reading = 'issue reading' })) {
    $own = if ($g[0] -eq 'ISSUE') { '/^ISSUE$/' } else { "/^$($g[0])_/" }
    if (-not @($targets | Where-Object { $_.refId -match $own.Trim('/') }).Count) { continue }
    $transform.Add([ordered]@{ id = 'merge'; filter = [ordered]@{ id = 'byRefId'; options = $own }; options = [ordered]@{} })
    & $rename $(if ($g[0] -eq 'ISSUE') { '/ISSUE/' } else { "/$($g[0])_/" }) $g[2]      # merged answers have joined names
    $transform.Add([ordered]@{ id = 'sortBy'; options = [ordered]@{ sort = @([ordered]@{ field = $g[1]; desc = $true }) } })
}
$transform.Add([ordered]@{ id = 'limit'; options = [ordered]@{ limitField = 1 } })
$fields = @(Get-CanvasFieldFormat)
$baseMs = 1767225600000      # 2026-01-01: the preview's own time, the same in every run
if ($Preview) {      # made-up readings, and what follows from them (CanvasPreview.psm1)
    $scene = Get-CanvasScene $PreviewState
    $values = Get-CanvasPreviewValue -Scene $scene -View $view -Check $checks -Used $used -Peaks $peaks -Turning $turning -Field $fields.Field
    $targets.Clear(); $transform.Clear()
    if ($values.Count) { $targets.Add((New-CanvasFrameTarget 'EXAMPLE' $values $baseMs)) }
}
# Last, the words for whatever the queries above did not return: a field's first answer is the one shown.
$missing = [ordered]@{}; foreach ($f in $fields) { $missing[$f.Field] = $f.Missing }
$targets.Add((New-CanvasFrameTarget 'MISSING' $missing))
$about = @("The parts of this PC with their values at the end of the selected time range. Click a part for its history in the full dashboard. Colours follow the full dashboard's limits; a dash means the reading gave no value in the last $window s."
    if (-not $KERNEL) { 'Pump and CPU fan are the ones at the motherboard''s CPU and pump headers. Memory chips are in the sensors'' order, not their place on the card. "Board" voltages are measured by the motherboard, not by the power supply. The connector''s power is what the WireView measures; the card''s board power also has what it takes through its slot.' }) -join "`n`n"
$canvas = New-CanvasPanel -Id 1 -Targets $targets.ToArray() -Transformations $transform.ToArray() -Description $about
if (-not $Preview) {
    $canvas.fieldConfig.overrides += @(foreach ($ref in $answers.Keys) {
        $same = @($canvas.fieldConfig.overrides | Where-Object { $_.matcher.options.names -ccontains $answers[$ref] })[0]
        [ordered]@{ matcher = [ordered]@{ id = 'byFrameRefID'; options = $ref }; properties = @([ordered]@{ id = 'displayName'; value = $answers[$ref] }) + @(foreach ($p in $same.properties) { if ($p.id -eq 'mappings') { [ordered]@{ id = 'mappings'; value = @($p.value | Where-Object type -ne 'range') } } else { $p } }) }
    })
}

# ======================================================================== graphs below: a few, the rest is in the full dashboard
Initialize-DashboardKit -TimeFilter $RANGE -IntervalSeconds $CollectionIntervalSeconds
Initialize-SensorQuery -SensorProfile $pc -TimeFilter $RANGE -Hide $hide
$series = {
    param([int]$Id, [string]$Name, [string]$Unit, $Queries, $Max = $null, [object[]]$Overrides = @())
    TS $Id $Name '' @($Queries) $Unit 0 $Max 'green:0' (@(Get-NameOverride @($Queries)) + $Overrides)
    $p = (Get-DashboardPanels)["p$Id"]
    if ($p) { $p.options.legend = [ordered]@{ calcs = @('lastNotNull', 'max'); displayMode = 'list'; placement = 'bottom'; showLegend = $true }; $p.interval = "$([int][math]::Ceiling($CollectionIntervalSeconds))s"; $p.fieldConfig.defaults.custom.lineWidth = 1 }
}
& $series 11 'Temperatures' 'celsius' @(SQ 'max' (SR cpu celsius 'cpu_package_temperature') 'CPU'; SQ 'max' (SR gpu celsius 'gpu_temperature') 'GPU'; SQ 'max' (SR gpu celsius 'gpu_memory_junction_temperature') 'GPU memory')
& $series 12 'Power' 'watt' @(SQ 'max' (SR cpu watt 'cpu_package_power') 'CPU'; SQ 'max' (SR gpu watt $(if ($gpu -and $gpu.PowerName -eq 'Core power') { 'gpu_core_power' } else { 'gpu_power' })) 'GPU')
& $series 13 'CPU and GPU load' 'percent' @(SQ 'mean' (SR cpu percent 'cpu_total_usage') 'CPU'; SQ 'mean' (SR gpu percent 'gpu_core_usage') 'GPU') 100
if ($hasFps) {
    $line = { param($Unit, $Reading, $Agg, $Text) Q "SELECT $Agg(""value"") FROM ""wtf_sensor"" WHERE $RANGE AND ""component"" = 'other' AND ""reading"" = '$Reading' AND ""unit"" = '$Unit' AND $GAMES GROUP BY time(`$__interval), ""process"" fill(null)" "`$tag_process $Text" }
    & $series 14 'Frame rate and frame time' 'suffix: FPS' @((& $line fps framerate_presented_avg mean 'FPS'); if ($hasTime) { & $line ms frame_time_presented_avg max 'frame time' }) $null @(Ov 'byRegexp' '/frame time$/' ([ordered]@{ unit = 'ms'; 'custom.axisPlacement' = 'right' }))
}
& $series 15 'Memory in use' 'percent' @(SQ 'max' (SR system percent 'system_memory_load') 'RAM'; SQ 'max' (SR system percent 'system_virtual_memory_load') 'Commit charge'; SQ 'max' (SR gpu percent 'gpu_memory_usage') 'VRAM') 100
& $series 16 'Fans and pumps' 'rotrpm' @(SQ 'mean' (SR board rpm 'board_fan_speed') '$tag_header'; SQ 'mean' (SR gpu rpm 'gpu_fan_speed') 'GPU fan $tag_fan')
$graphs = @((Get-DashboardPanels).Values)
if ($Phone) { $graphs = @($graphs | Where-Object { $_.id -eq 11 }) }      # the temperatures

# ======================================================================== dashboard
$panels = @(); $y = 0
$banner = 'Preview only ' + [char]0x2014 + ' example data is shown. These readings are not live measurements from your PC.'
if ($Preview) { $panels += [ordered]@{ id = 2; type = 'text'; title = ''; gridPos = [ordered]@{ h = 2; w = 24; x = 0; y = 0 }; options = [ordered]@{ mode = 'markdown'; content = "**$banner**" } }; $y = 2; $graphs = @() }
$rows = if ($Phone) { $column.Rows } else { [int][math]::Round($scale * ($H + 8) / 38) }      # a row of Grafana's grid is 30 pixels and a gap of 8
$wide = if ($Phone) { 6 } else { 24 }      # on a phone Grafana gives every panel the whole width
$canvas.gridPos = [ordered]@{ h = $rows; w = $wide; x = 0; y = $y }; $y += $rows
$panels += $canvas
$perLine = if ($Phone) { 1 } elseif ($graphs.Count -eq 4) { 2 } else { 3 }
for ($i = 0; $i -lt $graphs.Count; $i++) {
    $gw = $wide / $perLine
    $graphs[$i].gridPos = [ordered]@{ h = 7; w = $gw; x = $gw * ($i % $perLine); y = $y + 7 * [math]::Floor($i / $perLine) }; $panels += $graphs[$i]
}
$variables = @((New-DatasourceVariable $Datasource), (New-ConstantVariable 'host' $HostName))
if ($gpu) { $variables += New-ConstantVariable 'gpu' "$($gpu.Index)" }
$variables[0].hide = 2
$full = [ordered]@{ title = 'Full dashboard'; type = 'link'; url = "/d/$MainUid"; icon = 'dashboard'; keepTime = $true; includeVars = $false; asDropdown = $false; targetBlank = $false; tags = @(); tooltip = 'Every reading and its history' }
$phoneLink = [ordered]@{ title = 'Phone view'; type = 'link'; url = "/d/$OtherUid"; icon = 'external link'; keepTime = $true; includeVars = $false; asDropdown = $false; targetBlank = $false; tags = @(); tooltip = 'The same values in one column, for a small screen' }
$top = @(if (-not $Phone) { if (-not $NoFullDashboard) { $full }; if ($OtherUid) { $phoneLink } })      # the phone overview has buttons at its end
$marks = if ($KERNEL) { , @() } elseif (-not $Preview) { Get-DashboardAnnotation -TimeFilter $RANGE }
$dash = New-DashboardModel -Title "${Title}: $HostName" -Uid $Uid -Panels $panels -Variables $variables -From 'now-1h' -Links $top -Tags @('wintelefluxana', $(if ($Phone) { 'phone' } else { 'canvas' })) `
    -Annotations $marks -Description "$(if ($Preview) { "$banner " })$(if ($Phone) { 'This PC at a glance, in one column for a phone.' } else { 'A schematic of this PC with live values, next to the full dashboard.' }) Generated by wintelefluxana."
if (-not $Preview) { $dash.tags += Get-PcDashboardTag }      # listed in the full dashboard's "All PCs" menu: the way back
else { $dash.refresh = ''; $dash.time = [ordered]@{ from = '2025-12-31T23:30:00.000Z'; to = '2026-01-01T00:30:00.000Z' } }
if ($Phone) { foreach ($a in $dash.annotations.list | Where-Object { $_ }) { $a['hide'] = $true } }      # the markers stay, their switches would fill a phone's first screen
Set-StableOrder $dash
New-Item -ItemType Directory -Force -Path (Split-Path -Parent ([IO.Path]::GetFullPath($OutFile))) | Out-Null
[IO.File]::WriteAllText($OutFile, ($dash | ConvertTo-Json -Depth 100), (New-Object Text.UTF8Encoding $false))
Write-Host "$(if ($Phone) { 'Phone' } else { 'Canvas' }) overview written to $OutFile ($(@(Get-CanvasElement).Count) elements, $($targets.Count) queries$(if ($Preview) { ', example data' }))"
