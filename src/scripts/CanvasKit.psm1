# Building blocks for a Grafana Canvas panel (Grafana's own panel, no plugin): the palette, elements placed in pixels of a
# design size, artwork from the canvas folder, wires, and the formats of the fields shown. It knows nothing about hardware:
# CanvasModel.psm1 finds the parts of a PC, New-CanvasDashboard.ps1 places them.
#
# What Canvas can and cannot do (docs/canvas-dashboard.md) decides a few things here:
# - A text that shows a field is a "rectangle": the other elements say "Field not found" when a reading is missing.
# - Artwork is an SVG in the dashboard itself. Grafana takes an image address as it is only when it contains ":/", which the
#   SVG namespace does as long as it is not percent-encoded.
# - Elements are placed in percent of the panel, so the drawing fills any width; text keeps its size.

$script:Names = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
$script:Elements = New-Object 'Collections.Generic.List[object]'
$script:Boxes = @{}
$script:Formats = [ordered]@{}
$script:Size = @(1, 1)
$script:TextScale = 1.0
$script:Art = @{}

# One palette for everything on the canvas. The colour of a state always comes with a word (Get-CanvasStateMap).
$script:Palette = @{
    text = '#e6edf3'; label = '#94a3b1'; muted = '#6f7c88'
    case = '#0f1419'; card = '#19212a'; board = '#14201c'; inset = '#10161c'; outline = '#33404c'
    healthy = '#6cc47c'; elevated = '#f2cc4d'; warning = '#ff9830'; critical = '#f2495c'; stale = '#c9a26b'; none = '#7b8894'; absent = '#28313a'
    cooling = '#4a90d0'; power = '#c9913a'; data = '#9b7fd8'
    heat0 = '#21403f'; heat1 = '#28504e'; heat2 = '#30615d'; heat3 = '#39736d'
}
function Get-CanvasColor([Parameter(Mandatory)][string]$Name) {
    if (-not $script:Palette.ContainsKey($Name)) { throw "Unknown canvas colour '$Name'" }
    $script:Palette[$Name]
}
function Set-CanvasHeight([Parameter(Mandatory)][int]$Height) { $script:Size[1] = $Height }      # places are worked out at the end
function Initialize-Canvas([Parameter(Mandatory)][int]$Width, [Parameter(Mandatory)][int]$Height, [double]$TextScale = 1) {
    $script:Size = @($Width, $Height); $script:TextScale = $TextScale
    $script:Names.Clear(); $script:Elements.Clear(); $script:Boxes = @{}; $script:Formats = [ordered]@{}
}
function Reset-CanvasElement([Parameter(Mandatory)][int]$Width, [Parameter(Mandatory)][int]$Height) {
    <# An empty canvas of another size, with the fields and their formats kept: for another layout of the same values. #>
    $script:Size = @($Width, $Height); $script:Names.Clear(); $script:Elements.Clear(); $script:Boxes = @{}
}

# ------------------------------------------------------------------ artwork
function Get-CanvasArt([Parameter(Mandatory)][string]$Name) {
    <# The address of a drawing in the canvas folder: the SVG itself. It must be self-contained. #>
    if (-not $script:Art.ContainsKey($Name)) {
        $svg = [IO.File]::ReadAllText((Join-Path $PSScriptRoot "canvas\$Name.svg")).Trim()
        if ($svg -match '(?i)<(script|image|foreignObject|use|style)\b|\bon\w+\s*=|href|url\(|@import' -or -not $svg.StartsWith('<svg xmlns="http://www.w3.org/2000/svg"')) { throw "canvas\$Name.svg is not a self-contained drawing." }
        $script:Art[$Name] = 'data:image/svg+xml,' + $svg.Replace('%', '%25').Replace('"', "'").Replace('#', '%23').Replace('<', '%3C').Replace('>', '%3E')
    }
    $script:Art[$Name]
}

# ------------------------------------------------------------------ elements
function ConvertTo-CanvasColor($Color) {
    <# A palette name or #rrggbb, or @{ Field = name; Fixed = palette name }: the colour the field's value has. #>
    if ($Color -is [Collections.IDictionary]) { return [ordered]@{ field = $Color.Field; fixed = (ConvertTo-CanvasColor $Color.Fixed).fixed } }
    [ordered]@{ fixed = $(if ($Color -ceq 'transparent' -or "$Color".StartsWith('#')) { $Color } else { Get-CanvasColor $Color }) }
}
function Get-CanvasPercent([double]$Part, [int]$Whole) { [math]::Round(100 * $Part / $Whole, 4) }
function Add-CanvasElement {
    <# -Name: stable and unique, such as "cpu.temperature". -X, -Y, -W, -H: pixels of the design size. #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][double]$X, [Parameter(Mandatory)][double]$Y, [Parameter(Mandatory)][double]$W, [Parameter(Mandatory)][double]$H,
        [string]$Text = '', [string]$Field, [int]$FontSize = 12, $Color = 'text', [string]$Align = 'left', $Fill = 'transparent', [string]$Art, $Line = 'transparent', [int]$LineWidth = 0, [int]$Radius = 0, [object[]]$Links = @())
    if (-not $script:Names.Add($Name)) { throw "Two canvas elements are called '$Name'" }
    $script:Boxes[$Name] = @($X, $Y, $W, $H)
    $show = if ($Field) { [ordered]@{ mode = 'field'; field = $Field; fixed = '' } } else { [ordered]@{ mode = 'fixed'; fixed = $Text } }
    $background = [ordered]@{ color = ConvertTo-CanvasColor $Fill }
    if ($Art) { $background.image = [ordered]@{ mode = 'fixed'; fixed = Get-CanvasArt $Art }; $background.size = 'fill' }
    $script:Elements.Add([ordered]@{
            name = $Name; type = 'rectangle'
            config = [ordered]@{ text = $show; size = [int][math]::Round($FontSize * $script:TextScale); color = ConvertTo-CanvasColor $Color; align = $Align; valign = 'middle' }
            background = $background
            border = [ordered]@{ color = ConvertTo-CanvasColor $Line; width = $LineWidth; radius = $Radius }
            constraint = [ordered]@{ horizontal = 'scale'; vertical = 'scale' }
            placement = $null
            connections = @(); links = @($Links) })
}
function Add-CanvasWire {
    <# A line from a point on one element's edge to a point on another's, both in pixels of the design size. Drawn still: an animated line repaints all the time. #>
    param([Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][double[]]$At, [Parameter(Mandatory)][string]$To, [Parameter(Mandatory)][double[]]$ToAt, [Parameter(Mandatory)][string]$Color, [int]$Width = 3)
    $relative = {
        param($Name, $Point)
        $b = $script:Boxes[$Name]; if (-not $b) { throw "No canvas element '$Name' for a wire" }
        [ordered]@{ x = [math]::Round(2 * ($Point[0] - $b[0]) / $b[2] - 1, 4); y = [math]::Round(1 - 2 * ($Point[1] - $b[1]) / $b[3], 4) }
    }
    $target = & $relative $To $ToAt
    $element = @($script:Elements | Where-Object { $_.name -ceq $From })[0]
    if (-not $element) { throw "No canvas element '$From' for a wire" }
    $element.connections = @($element.connections) + [ordered]@{ targetName = $To; source = & $relative $From $At; target = $target; path = 'straight'
        color = ConvertTo-CanvasColor $Color; size = [ordered]@{ fixed = $Width; min = 1; max = 10 }; direction = [ordered]@{ mode = 'fixed'; fixed = 'none' }; lineStyle = [ordered]@{ style = 'solid'; animate = $false } }
}
function Get-CanvasElement {
    <# The elements, placed in percent of the canvas. #>
    $w, $h = $script:Size
    foreach ($e in $script:Elements) {
        $x, $y, $ew, $eh = $script:Boxes[$e.name]
        if ($x -lt 0 -or $y -lt 0 -or $ew -le 0 -or $eh -le 0 -or $x + $ew -gt $w + 0.01 -or $y + $eh -gt $h + 0.01) { throw "Canvas element '$($e.name)' is outside the canvas ($x, $y, $ew x $eh in $w x $h)" }
        $e.placement = [ordered]@{ left = Get-CanvasPercent $x $w; right = Get-CanvasPercent ($w - $x - $ew) $w; top = Get-CanvasPercent $y $h; bottom = Get-CanvasPercent ($h - $y - $eh) $h; rotation = 0 }
        $e
    }
}

# ------------------------------------------------------------------ fields
function Get-CanvasStateMap([Collections.IDictionary]$States) {
    <# Words and colours for a number: @{ 0 = 'Healthy', 'healthy' }; each holds from its number up to the next. #>
    $from = @($States.Keys | Sort-Object { [double]$_ })
    for ($i = 0; $i -lt $from.Count; $i++) {
        $s = $States[$from[$i]]
        [ordered]@{ type = 'range'; options = [ordered]@{ from = [double]$from[$i]; to = $(if ($i + 1 -lt $from.Count) { $from[$i + 1] - 0.0001 } else { 1000000000 }); result = [ordered]@{ text = $s[0]; color = Get-CanvasColor $s[1]; index = $i } } }
    }
}
function Get-CanvasStep([object[]]$Steps) {
    <# Threshold steps: a palette name, then number and palette name in turn. #>
    $out = @([ordered]@{ value = $null; color = Get-CanvasColor $Steps[0] })
    for ($i = 1; $i -lt $Steps.Count; $i += 2) { $out += [ordered]@{ value = [double]$Steps[$i]; color = Get-CanvasColor $Steps[$i + 1] } }
    [ordered]@{ mode = 'absolute'; steps = $out }
}
function Add-CanvasFormat {
    <# How a kind of value looks. -Steps: Get-CanvasStep. Every kind shows a dash, or -Missing, in grey when there is no value. #>
    param([Parameter(Mandatory)][string]$Name, [string]$Unit = 'none', $Decimals = $null, [object[]]$Steps = @('text'), [object[]]$Mappings = @())
    $script:Formats[$Name] = @{ Unit = $Unit; Decimals = $Decimals; Steps = $Steps; Mappings = $Mappings; Fields = [ordered]@{} }
}
function Set-CanvasField {
    <# Shows a field in a format; returns its name. -Missing: the words when there is no value; -MissingColor: their colour. #>
    param([Parameter(Mandatory)][string]$Field, [Parameter(Mandatory)][string]$Format, [string]$Missing = [string][char]0x2013, [string]$MissingColor = 'none')
    foreach ($other in $script:Formats.Keys) { if ($other -cne $Format -and $script:Formats[$other].Fields.Contains($Field)) { throw "Field '$Field' has two formats, $other and $Format" } }
    if (-not $script:Formats.Contains($Format)) { throw "Unknown canvas format '$Format'" }
    if (-not $script:Formats[$Format].Fields.Contains($Field)) { $script:Formats[$Format].Fields[$Field] = @($Missing, $MissingColor) }
    $Field
}
function Get-CanvasFieldFormat { foreach ($f in $script:Formats.Keys) { foreach ($name in $script:Formats[$f].Fields.Keys) { [pscustomobject]@{ Field = $name; Format = $f; Unit = $script:Formats[$f].Unit; Missing = Get-CanvasMissingValue $script:Formats[$f].Unit $script:Formats[$f].Fields[$name][0] } } } }
function Get-CanvasMissingValue([string]$Unit, [string]$Word) { if ($Unit.StartsWith('dateTime')) { 0 } else { $Word } }      # a text in a field of times is "NaN"
function Get-CanvasOverride {
    <# The field overrides for every format in use: one per format, by the exact names of its fields. #>
    foreach ($f in $script:Formats.Values) {
        if (-not $f.Fields.Count) { continue }
        $words = [ordered]@{}; $n = 100
        foreach ($m in $f.Fields.Values) { $key = Get-CanvasMissingValue $f.Unit $m[0]; if (-not $words.Contains("$key")) { $words["$key"] = [ordered]@{ text = $m[0]; color = Get-CanvasColor $m[1]; index = $n++ } } }
        # A query for several values at once has an empty place for the one it does not know.
        $first = @($f.Fields.Values)[0]; $none = [ordered]@{ type = 'special'; options = [ordered]@{ match = 'null'; result = [ordered]@{ text = $first[0]; color = Get-CanvasColor $first[1]; index = 99 } } }
        $p = [ordered]@{ color = [ordered]@{ mode = 'thresholds' }; mappings = @([ordered]@{ type = 'value'; options = $words }) + @($f.Mappings) + $none; thresholds = Get-CanvasStep $f.Steps; unit = $f.Unit }
        if ($null -ne $f.Decimals) { $p.decimals = $f.Decimals }
        [ordered]@{ matcher = [ordered]@{ id = 'byNames'; options = [ordered]@{ mode = 'include'; names = [string[]]@($f.Fields.Keys); prefix = 'All except:'; readOnly = $true } }
            properties = @(foreach ($k in $p.Keys) { [ordered]@{ id = $k; value = $p[$k] } }) }
    }
}
function New-CanvasFrameTarget {
    <#
    A query of Grafana's built-in data source whose answer is in the dashboard: one value per field, as text or number.
    After the real queries it holds the words for what they did not return, since a field's first answer is the one shown.
    #>
    param([Parameter(Mandatory)][string]$RefId, [Parameter(Mandatory)][Collections.IDictionary]$Values, [long]$TimeMs = 0)
    $frames = @(foreach ($name in $Values.Keys) {
        $v = $Values[$name]
        [ordered]@{ schema = [ordered]@{ refId = $RefId; name = $name; fields = @([ordered]@{ name = 'Time'; type = 'time' }, [ordered]@{ name = $name; type = $(if ($v -is [string]) { 'string' } else { 'number' }); config = [ordered]@{ displayName = $name } }) }
            data = [ordered]@{ values = @(@($TimeMs), @($v)) } }
    })
    [ordered]@{ refId = $RefId; datasource = [ordered]@{ type = 'grafana'; uid = '-- Grafana --' }; queryType = 'snapshot'; snapshot = $frames }
}
function New-CanvasPanel {
    param([Parameter(Mandatory)][int]$Id, [Parameter(Mandatory)][object[]]$Targets, [object[]]$Transformations = @(), [string]$Description = '')
    [ordered]@{
        id = $Id; type = 'canvas'; title = ''; description = $Description; transparent = $true
        datasource = [ordered]@{ type = 'datasource'; uid = '-- Mixed --' }
        targets = @($Targets); transformations = @($Transformations)
        fieldConfig = [ordered]@{ defaults = [ordered]@{ mappings = @(); thresholds = Get-CanvasStep @('text'); color = [ordered]@{ mode = 'thresholds' } }; overrides = @(Get-CanvasOverride) }
        options = [ordered]@{ inlineEditing = $false; showAdvancedTypes = $true; panZoom = $false
            root = [ordered]@{ name = 'overview'; type = 'frame'; elements = @(Get-CanvasElement); background = [ordered]@{ color = [ordered]@{ fixed = 'transparent' } }; border = [ordered]@{ color = [ordered]@{ fixed = 'transparent' } }
                constraint = [ordered]@{ horizontal = 'left'; vertical = 'top' }; placement = [ordered]@{ left = 0; top = 0; width = 100; height = 100; rotation = 0 } } }
    }
}

Export-ModuleMember -Function Get-CanvasColor, Initialize-Canvas, Set-CanvasHeight, Reset-CanvasElement, Get-CanvasArt, Add-CanvasElement, Add-CanvasWire, Get-CanvasElement, Get-CanvasStateMap, Add-CanvasFormat, Set-CanvasField, Get-CanvasFieldFormat, New-CanvasFrameTarget, New-CanvasPanel
