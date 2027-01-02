# The phone overview's layout: one column, 384 pixels wide, from the elements New-CanvasDashboard.ps1 has made for the canvas overview.
# It only places: every value keeps the field, colours and limits it has there, so the two never say different things.
# A part that is not in the canvas overview (not on this PC, or hidden) is not here either, and the others use its place.

$script:Width = 384
$script:Pad = 12
$script:Gap = 8
$script:Line = 22
$script:Half = ($script:Width - $script:Gap) / 2
# The layout being made: the elements to take from, what is placed, and the click areas that go on top of it.
$script:From = $null; $script:Out = $null; $script:Areas = $null

function Get-PhoneText([string]$Text, [double]$Width, [int]$Size) {
    # A text too long for its place would go on a second line, over what is below it. Letters are measured about as wide as
    # Grafana's font (Inter) has them, and the panel is a little narrower on a phone than in the design.
    $room = $Width * 0.94 / $Size; $used = 0.0; $fits = 0
    foreach ($c in $Text.ToCharArray()) {
        $used += $(if ('MWmw@%'.IndexOf($c) -ge 0) { 0.88 } elseif (' .,:;|!''iljtfrI()[]'.IndexOf($c) -ge 0) { 0.34 } elseif ([char]::IsUpper($c) -or $c -eq '_') { 0.68 } else { 0.58 })
        if ($used -le $room - 0.8) { $fits++ }      # as many as leave room for the dots
    }
    if ($used -gt $room) { $Text.Substring(0, [math]::Max(1, $fits)).TrimEnd() + [char]0x2026 } else { $Text }
}

function Test-PhoneSource([string]$Name) { $script:From.ContainsKey($Name) }
function Get-PhoneSourceText([string]$Name) { if (Test-PhoneSource $Name) { "$($script:From[$Name].config.text.fixed)" } }
function ConvertFrom-PhoneColor($Color) { if ($Color.field) { @{ Field = $Color.field; Fixed = $Color.fixed } } else { $Color.fixed } }
function Copy-PhoneElement([string]$Name, [double]$X, [double]$Y, [double]$W, [double]$H, [string]$Align, [int]$Size) {
    <# An element of the canvas overview, at a place here. Not its drawing: that is made for the shape it has there. #>
    $e = $script:From[$Name]
    if (-not $Align) { $Align = $e.config.align }; if (-not $Size) { $Size = $e.config.size }
    $p = @{ Name = $Name; X = $X; Y = $Y; W = $W; H = $H; FontSize = $Size; Align = $Align; Color = ConvertFrom-PhoneColor $e.config.color
        Fill = ConvertFrom-PhoneColor $e.background.color; Line = ConvertFrom-PhoneColor $e.border.color; LineWidth = $e.border.width; Radius = $e.border.radius }
    if ($e.config.text.mode -ceq 'field') { $p.Field = $e.config.text.field } else { $p.Text = $e.config.text.fixed }
    $script:Out.Add($p)
}
function Add-PhoneLabel([string]$Name, [double]$X, [double]$Y, [double]$W, [string]$Text, [int]$Size = 13, [string]$Color = 'label', [string]$Align = 'left', [double]$H = 20) {
    $script:Out.Add(@{ Name = $Name; X = $X; Y = $Y; W = $W; H = $H; Text = (Get-PhoneText $Text $W $Size); FontSize = $Size; Color = $Color; Align = $Align })
}
function Add-PhoneLink([string]$Name, [string]$Source, [double]$X, [double]$Y, [double]$W, [double]$H) {
    if (Test-PhoneSource "$Source.link") { $script:Areas.Add(@{ Name = "$Name.link"; X = $X; Y = $Y; W = $W; H = $H; Links = @($script:From["$Source.link"].links); Radius = 8 }) }
}

# ---- cards: @{ Name; Title; Hero; Rows; Link; Top; Height }. A row is @{ Name; Text; Share }: the value, its words, their share of the width.
function New-PhoneRow([string]$Name, [string]$Text, [double]$Share = 0.5) { if (Test-PhoneSource $Name) { @{ Name = $Name; Text = $Text; Share = $Share } } }
function New-PhoneCard([string]$Name, [string]$Title, [object[]]$Rows, [string]$Link = $Name, [string]$Hero) {
    $top = if ($Hero) { 98 } else { 34 }; $list = @($Rows | Where-Object { $_ })
    @{ Name = $Name; Title = $Title; Hero = $Hero; Rows = $list; Link = $Link; Top = $top; Height = $top + $script:Line * $list.Count + 6 }
}
function New-PhonePartCard([string]$Name, [object[]]$Rows) {
    <# CPU or GPU: what the canvas overview shows in large (the temperature, else the load), then up to three values. #>
    $hero = @('temperature', 'load' | Where-Object { (Test-PhoneSource "$Name.$_") -and $script:From["$Name.$_"].config.size -ge 30 })[0]
    $title = (Get-PhoneSourceText "$Name.title") -creplace '^GeForce ' -creplace '^(AMD|Intel) '
    New-PhoneCard $Name $title @($Rows | Where-Object { $_ -and $_.Name -cne "$Name.$hero" } | Select-Object -First 3) -Hero $hero
}
function Add-PhoneCard($Card, [double]$X, [double]$Y, [double]$W, [double]$H) {
    $name = $Card.Name; $left = $X + $script:Pad; $in = $W - 2 * $script:Pad; $state = Test-PhoneSource "$name.state"
    Copy-PhoneElement $name $X $Y $W $H
    Add-PhoneLabel "$name.title" $left ($Y + 8) $(if ($state -and -not $Card.Hero) { $in - 74 } else { $in }) $Card.Title 15 'text'
    if ($state) { Copy-PhoneElement "$name.state" ($X + $W - $script:Pad - 72) ($Y + $(if ($Card.Hero) { 34 } else { 8 })) 72 20 'right' }
    if ($Card.Hero) {
        Copy-PhoneElement "$name.$($Card.Hero)" $left ($Y + 30) 92 46 'left' 32
        Add-PhoneLabel "$name.hero.label" $left ($Y + 76) 72 (Get-PhoneSourceText "$name.hero.label") 12 'label' 'left' 16
        if (Test-PhoneSource "$name.peak") { Copy-PhoneElement "$name.peak" ($left + 72) ($Y + 76) 60 16 'left' }
    }
    $at = $Y + $Card.Top
    foreach ($r in $Card.Rows) {
        Add-PhoneLabel "$($r.Name).label" $left $at ($in * $r.Share) $r.Text
        Copy-PhoneElement $r.Name ($left + $in * $r.Share) $at ($in * (1 - $r.Share)) 20 'right' 15
        $at += $script:Line
    }
    Add-PhoneLink $name $Card.Link $X $Y $W $H
}
function Add-PhoneCardGrid([object[]]$Cards, [double]$Y) {
    <# Two beside each other; one that is left alone takes the whole width. Returns where the next thing goes. #>
    for ($i = 0; $i -lt $Cards.Count; $i += 2) {
        $pair = @($Cards[$i]; if ($i + 1 -lt $Cards.Count) { $Cards[$i + 1] }); $h = 0
        foreach ($c in $pair) { $h = [math]::Max($h, $c.Height) }
        if ($pair.Count -eq 1) { Add-PhoneCard $pair[0] 0 $Y $script:Width $h }
        else { Add-PhoneCard $pair[0] 0 $Y $script:Half $h; Add-PhoneCard $pair[1] ($script:Half + $script:Gap) $Y $script:Half $h }
        $Y += $h + $script:Gap
    }
    $Y
}

function Get-CanvasPhoneLayout {
    <#
    -Element: the canvas overview's elements (Get-CanvasElement). -Button: name of a dashboard -> its address, in order, for the
    buttons at the end. Returns Width, Height (whole rows of Grafana's grid), Rows and Element: what Add-CanvasElement takes, in order.
    #>
    param([Parameter(Mandatory)][object[]]$Element, [Collections.IDictionary]$Button = @{})
    $script:From = New-Object 'Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    foreach ($e in $Element) { $script:From[$e.name] = $e }
    $script:Out = New-Object 'Collections.Generic.List[object]'; $script:Areas = New-Object 'Collections.Generic.List[object]'
    $w = $script:Width; $pad = $script:Pad; $gap = $script:Gap; $inner = $w - 2 * $pad

    # ---- which PC
    Copy-PhoneElement 'id.brand' 4 2 48 20 'left'
    Add-PhoneLabel 'id.host' 54 2 176 (Get-PhoneSourceText 'id.host') 15 'text'
    Add-PhoneLabel 'id.uptime.label' 236 2 64 'Uptime' 12 'label' 'right'; Copy-PhoneElement 'id.uptime' 304 2 76 20 'right'
    $y = 28

    # ---- the status: what is wrong, if anything
    Copy-PhoneElement 'status' 0 $y $w 140
    Add-PhoneLabel 'status.label' $pad ($y + 8) 140 'System status'; Copy-PhoneElement 'status.value' $pad ($y + 28) 230 34 'left' 24
    Add-PhoneLabel 'telemetry.label' ($w - $pad - 120) ($y + 8) 120 'Telemetry' 13 'label' 'right'; Copy-PhoneElement 'telemetry' ($w - $pad - 120) ($y + 34) 120 20 'right'
    Copy-PhoneElement 'status.issue' $pad ($y + 62) $inner 36 'left'
    foreach ($n in @($script:From.Keys)) {
        if ($n -cin 'status.sensor', 'status.reading') { Copy-PhoneElement $n $pad ($y + 98) 190 18 'left' }
        elseif ($n -clike 'status.value.*') { Copy-PhoneElement $n ($pad + 190) ($y + 98) 64 18 'right' }
    }
    if (Test-PhoneSource 'status.more') { Copy-PhoneElement 'status.more' ($pad + 256) ($y + 98) ($inner - 256) 18 'right' }
    Add-PhoneLabel 'telemetry.seen.label' $pad ($y + 118) 150 'Last values received' 11 'label' 'left' 15; Copy-PhoneElement 'telemetry.seen' ($pad + 150) ($y + 118) ($inner - 150) 15 'right'
    Add-PhoneLink 'status' 'status' 0 $y $w 140
    $y += 140 + $gap

    # ---- CPU and GPU
    $cards = @(
        New-PhonePartCard 'cpu' @((New-PhoneRow 'cpu.power' 'Power' 0.48), (New-PhoneRow 'cpu.load' 'Load' 0.48), (New-PhoneRow 'cpu.clock' (Get-PhoneSourceText 'cpu.clock.label') 0.48)
            (New-PhoneRow 'cpu.ccd1' 'CCD 1' 0.48), (New-PhoneRow 'cpu.thread' 'Busiest thread' 0.6))
        if (Test-PhoneSource 'gpu') {
            New-PhonePartCard 'gpu' @((New-PhoneRow 'gpu.power' 'Power' 0.48), (New-PhoneRow 'gpu.load' 'Load' 0.48), (New-PhoneRow 'gpu.junction' 'Memory' 0.48)
                (New-PhoneRow 'gpu.hotspot' 'Hot spot' 0.48), (New-PhoneRow 'gpu.memory' 'VRAM in use' 0.6), (New-PhoneRow 'gpu.clock' 'Clock' 0.4))
        })
    $y = Add-PhoneCardGrid $cards $y

    # ---- the game: only where frame rates are collected
    if (Test-PhoneSource 'game.now') {
        Copy-PhoneElement 'game' 0 $y $w 92
        Add-PhoneLabel 'game.title' $pad ($y + 8) 60 'Game' 15 'text'; Copy-PhoneElement 'game.name' ($pad + 64) ($y + 8) ($inner - 64) 20 'right'
        $third = $inner / 3; $x = $pad
        foreach ($f in 'now', 'low', 'time' | Where-Object { Test-PhoneSource "game.$_" }) {
            Copy-PhoneElement "game.$f" $x ($y + 32) $third 32 'left'
            Add-PhoneLabel "game.$f.label" $x ($y + 66) $third (Get-PhoneSourceText "game.$f.label") 12 'label' 'left' 16; $x += $third
        }
        Add-PhoneLink 'game' 'game' 0 $y $w 92
        $y += 92 + $gap
    }

    # ---- memory, drives, fans, the power connector: up to four rows each
    $cards = @(
        if (Test-PhoneSource 'memory') {
            New-PhoneCard 'memory' 'Memory' (@((New-PhoneRow 'memory.load' 'In use'), (New-PhoneRow 'memory.used' 'Used')) +
                @(foreach ($n in 0..7) { New-PhoneRow "memory.module$n.temperature" (Get-PhoneSourceText "memory.module$n.label") 0.6 }) + (New-PhoneRow 'memory.commit' 'Commit') | Where-Object { $_ } | Select-Object -First 4)
        }
        if (Test-PhoneSource 'drive0') {
            $letter = @{}; foreach ($n in 0..2) { $t = Get-PhoneSourceText "drive$n.title"; $letter[$n] = if ($t -match '^([A-Z]:)') { $Matches[1] } else { $t } }
            if (Test-PhoneSource 'drive1') {
                # The frame is the first drive's. Another one that is too warm has its own value in colour, and the status names it.
                New-PhoneCard 'drive0' 'Drives' @(foreach ($n in 0..2) { New-PhoneRow "drive$n.temperature" $letter[$n] 0.6 }; New-PhoneRow 'drives.more.hot' 'Hottest other' 0.62) 'storage'
            } else {
                New-PhoneCard 'drive0' $(if ($letter[0].Length -eq 2) { "Drive $($letter[0])" } else { $letter[0] }) @((New-PhoneRow 'drive0.temperature' 'Temp.'), (New-PhoneRow 'drive0.used' 'Full'), (New-PhoneRow 'drive0.life' 'Life left'), (New-PhoneRow 'drive0.active' 'Active')) 'storage'
            }
        }
        $frame = @('fans', 'cooling' | Where-Object { Test-PhoneSource $_ })[0]
        if ($frame) {
            $of = if ((Get-PhoneSourceText 'health.fans.label') -match '\((of \d+)\)') { "Turning ($($Matches[1]))" } else { 'Turning' }
            New-PhoneCard $frame 'Fans, RPM' (@((New-PhoneRow 'health.fans' $of 0.72), (New-PhoneRow 'cooling.pump' 'Pump' 0.6), (New-PhoneRow 'cooling.fan' 'CPU fan' 0.6)) +
                @(foreach ($n in 0..3) { New-PhoneRow "fan$n" (Get-PhoneSourceText "fan$n.label") 0.62 }) | Where-Object { $_ } | Select-Object -First 4)
        }
        if (Test-PhoneSource 'wireview') {
            New-PhoneCard 'wireview' 'WireView' @((New-PhoneRow 'wireview.current' 'Total' 0.56), (New-PhoneRow 'wireview.power' 'Power' 0.56), (New-PhoneRow 'wireview.highest' 'Highest pin' 0.56), (New-PhoneRow 'wireview.deviation' 'Off average' 0.56))
        })
    $cards = @($cards | Where-Object { $_.Rows.Count })
    if ($cards.Count) { $y = Add-PhoneCardGrid $cards $y }

    # ---- to the other dashboards
    $i = 0; $bw = if ($Button.Count) { ($w - $gap * ($Button.Count - 1)) / $Button.Count }
    foreach ($n in @($Button.Keys)) {
        $x = $i * ($bw + $gap); $i++
        $script:Out.Add(@{ Name = "open$i"; X = $x; Y = $y; W = $bw; H = 44; Text = $n; FontSize = 15; Align = 'center'; Fill = 'card'; Line = 'outline'; LineWidth = 2; Radius = 8 })
        $script:Areas.Add(@{ Name = "open$i.link"; X = $x; Y = $y; W = $bw; H = 44; Radius = 8; Links = @([ordered]@{ title = $n; url = $Button[$n]; targetBlank = $false; oneClick = $true }) })
    }
    if ($i) { $y += 44 } else { $y -= $gap }
    $rows = [int][math]::Ceiling(($y + 8) / 38)      # a row of Grafana's grid is 30 pixels and a gap of 8
    [pscustomobject]@{ Width = $w; Height = 38 * $rows - 8; Rows = $rows; Element = $script:Out.ToArray() + $script:Areas.ToArray() }
}

Export-ModuleMember -Function Get-CanvasPhoneLayout
