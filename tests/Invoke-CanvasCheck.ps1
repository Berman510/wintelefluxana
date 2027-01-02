<#
.SYNOPSIS
Checks the canvas overview against a real InfluxDB and Grafana: every scenario of tests/CanvasScenarios.psm1, with pictures.

.DESCRIPTION
For each scenario: writes its example readings to a test database as the collector would, runs the queries of the dashboard
made for that PC, and compares every value on the canvas with what the preview shows for the same readings. The preview works
its values out from the readings on its own (CanvasPreview.psm1), so a wrong query and a wrong example both show up. Then it
takes a picture of the dashboard and of its preview, and compares the texts on them.

Everything is local and temporary (tests/CanvasStack.psm1): two programs on this PC's own address, one folder, deleted at the
end. It never touches an installed collector, its database or its Grafana. Needs PowerShell 7; pictures need Node.js and Edge or
Chrome. Nothing here is part of the product. docs/canvas-dashboard.md, "Checking a change".

.EXAMPLE
pwsh tests\Invoke-CanvasCheck.ps1 -OutDir $env:TEMP\canvas
.EXAMPLE
pwsh tests\Invoke-CanvasCheck.ps1 -Scenario full, warning -NoPicture
.EXAMPLE
pwsh tests\Invoke-CanvasCheck.ps1 -Phone
#>
#requires -Version 7
[CmdletBinding()]
param(
    [string[]]$Scenario,
    [string]$OutDir = (Join-Path ([IO.Path]::GetTempPath()) 'wtf-canvas-check'),
    [string]$Programs = (Join-Path ([IO.Path]::GetTempPath()) 'wtf-canvas-programs'),      # the two downloads, kept for the next run
    [switch]$NoPicture,
    [switch]$Phone,      # the phone overview instead, at a phone's width
    [int]$Width = $(if ($Phone) { 412 } else { 1920 }),
    [ValidateSet('small', 'normal', 'large', 'larger')][string]$TextSize = 'normal',      # for the scenarios without settings of their own
    [double]$PictureScale = 1
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
foreach ($m in 'CanvasScenarios', 'CanvasStack', 'CanvasFixtureData') { Import-Module (Join-Path $PSScriptRoot "$m.psm1") -Force }
Import-Module (Join-Path $repo 'src\scripts\SensorProfile.psm1')
Import-Module (Join-Path $repo 'src\scripts\CanvasPreview.psm1')
Import-Module (Join-Path $repo 'src\scripts\Grafana.psm1')
$all = @((Get-CanvasScenarioName).Keys)
$names = if ($Scenario) { foreach ($s in $Scenario -split "," | ForEach-Object Trim) { if ($all -cnotcontains $s) { throw "No scenario '$s'. There are: $($all -join ', ')" }; $s } } else { $all }
$work = Join-Path $OutDir 'work'; $null = New-Item -ItemType Directory -Force -Path $work
$clock = [Diagnostics.Stopwatch]::StartNew()

$made = @($names | ForEach-Object -ThrottleLimit 8 -Parallel {
    $name = $_; $repo = $using:repo; $folder = Join-Path $using:work $name; $null = New-Item -ItemType Directory -Force -Path $folder
    Import-Module (Join-Path $repo 'tests\CanvasScenarios.psm1') -Force
    $s = New-CanvasScenario $name $folder; $o = $s.Options; $state = if ($o.PreviewState) { $o.PreviewState } else { 'Normal' }; $null = $o.Remove('PreviewState')
    if ($using:TextSize -ne 'normal' -and -not $o.SettingsPath) { $o.SettingsPath = Join-Path $folder 'text-size.txt'; [IO.File]::WriteAllText($o.SettingsPath, "{`"schemaVersion`":1,`"textSize`":`"$using:TextSize`"}") }
    $hostName = 'EXAMPLE-' + $name.ToUpperInvariant()
    if ($using:Phone) { $o.Phone = $true }
    $make = { param($File, $Uid, $More) & (Join-Path $repo 'src\scripts\New-CanvasDashboard.ps1') -ProfilePath $s.ProfilePath -OutFile (Join-Path $folder $File) -HostName $hostName -Uid $Uid @o @More 6>&1 | Out-Null }
    & $make 'real.json' "canvas-$name" @{}; & $make 'preview.json' "preview-$name" @{ Preview = $true; PreviewState = $state }
    [pscustomobject]@{ Name = $name; State = $state; Host = $hostName; Folder = $folder; ProfilePath = $s.ProfilePath }
})
$made = @(foreach ($n in $names) { $made | Where-Object Name -CEQ $n })
Write-Host "Made $($made.Count) dashboards and previews ($([int]$clock.Elapsed.TotalSeconds) s)."

function Get-CanvasPanel($Dashboard) { @($Dashboard.panels | Where-Object type -eq 'canvas')[0] }
function Get-ShownValue([Collections.IDictionary]$Answer) {
    <# Field -> value as the canvas finds them: the first answer that has the field, after the transformations. #>
    $out = [ordered]@{}; $rows = @{}
    foreach ($ref in $Answer.Keys) {
        $a = $Answer[$ref]
        if ($a -and $a.PSObject.Properties['error'] -and $a.error) { throw "$ref`: $($a.error)" }
        foreach ($f in @($a.frames | Where-Object { $_ -and $_.data.values.Count })) {
            $row = [ordered]@{}
            for ($c = 0; $c -lt $f.schema.fields.Count; $c++) {
                $field = $f.schema.fields[$c]; $v = @($f.data.values[$c]); if (-not $v.Count) { continue }
                $n = if ($field.config -and $field.config.displayNameFromDS) { $field.config.displayNameFromDS } elseif ($f.schema.fields.Count -eq 2 -and $field.name -eq 'Value') { $f.schema.name } else { $field.name }
                $row[$n] = $v
            }
            $kind = if ($ref -match '^(GAME|RANGE)_') { $Matches[1] } elseif ($ref -ceq 'ISSUE') { 'ISSUE' }
            if ($kind) {
                $count = @($row.Values)[0].Count
                for ($i = 0; $i -lt $count; $i++) {
                    $one = [ordered]@{}; foreach ($k in $row.Keys) { $one[$k] = $row[$k][$i] }
                    $id = if ($kind -eq 'ISSUE') { "$kind$($rows.Count)" } else { "$kind|$($one.process)" }
                    if (-not $rows[$id]) { $rows[$id] = @{ Kind = $kind; Values = [ordered]@{} } }
                    foreach ($k in $one.Keys) { if ($null -ne $one[$k]) { $rows[$id].Values[$k] = $one[$k] } }
                }
                continue
            }
            foreach ($k in $row.Keys) {
                $n = switch ($ref) { 'ANSWER_1' { 'telemetry' } 'ANSWER_2' { 'state|all' } 'ANSWER_3' { 'issue' } 'SEEN' { if ($k -eq 'Time') { 'last seen' } else { $k } } default { $k } }
                if ($n -ne 'Time' -and $null -ne $row[$k][0]) { if (-not $out.Contains($n)) { $out[$n] = $row[$k][0] } }
            }
        }
    }
    foreach ($g in @('GAME', 'fps now', @{ process = 'game' }), @('RANGE', 'range samples', @{ process = 'range game' }), @('ISSUE', 'issue', @{ sensor = 'issue sensor'; reading = 'issue reading' })) {
        $best = @($rows.Values | Where-Object { $_.Kind -eq $g[0] } | Sort-Object { $_.Values[$g[1]] } -Descending)[0]
        if ($best) { foreach ($k in $best.Values.Keys) { $out[$(if ($g[2][$k]) { $g[2][$k] } else { $k })] = $best.Values[$k] } }
    }
    $out
}
# Shown, but not the same by nature: a peak and an average need a history, and the time is the time.
$loose = '^(peak\||range (fps|low)$|coverage$|last seen$)'
function Compare-Shown($Real, $Expected, [string[]]$Field) {
    foreach ($f in $Field) {
        $r = $Real[$f]; $e = $Expected[$f]
        if ($f -ceq 'last seen') { continue }
        if ($null -eq $r -and $null -eq $e) { continue }
        if ($null -eq $r) { "$f`: nothing, expected $e"; continue }
        if ($null -eq $e) { "$f`: $r, expected nothing"; continue }
        if ($f -cmatch $loose) { continue }
        if ($r -is [string] -or $e -is [string]) {
            # The name of any measurement says that the database answers.
            if ($e -cne $r -and -not ("$e" -ceq 'wtf_sensor' -and "$r" -cmatch '^[a-z][a-z0-9_]*$')) { "$f`: $r, expected $e" }; continue
        }
        # A code says more than the canvas shows: what is compared is what it means.
        if ($e -lt -0.5 -and $f -cin 'telemetry', 'state|all', 'issue') { if ($r -ge -0.5 -or (Get-CanvasTelemetryWord $r)[0] -cne (Get-CanvasTelemetryWord $e)[0]) { "$f`: $r, expected $e" }; continue }
        if ([math]::Abs($r - $e) -gt 0.0006 + 0.001 * [math]::Abs($e)) { "$f`: $r, expected $e" }
    }
}

$stack = Start-CanvasStack -Programs $Programs -Folder (Join-Path $OutDir "stack-$PID")
try {
    Write-Host "Test servers run ($([int]$clock.Elapsed.TotalSeconds) s)."
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); $now -= $now % 1000
    $made | ForEach-Object -ThrottleLimit 6 -Parallel {
        Import-Module (Join-Path $using:repo 'tests\CanvasFixtureData.psm1'), (Join-Path $using:repo 'tests\CanvasStack.psm1')
        Import-Module (Join-Path $using:repo 'src\scripts\SensorProfile.psm1'); Import-Module (Join-Path $using:repo 'src\scripts\CanvasPreview.psm1'); Import-Module (Join-Path $using:repo 'src\scripts\Influx.psm1'); Import-Module (Join-Path $using:repo 'src\scripts\Grafana.psm1')
        $lines = @(Get-FixtureLine -SensorProfile (Read-SensorProfile -Path $_.ProfilePath) -Scene (Get-CanvasScene $_.State) -HostName $_.Host -NowMs $using:now)
        for ($i = 0; $i -lt $lines.Count; $i += 20000) { Invoke-InfluxWrite -Url ($using:stack).InfluxUrl -Major 1 -Database pcmetrics -Lines ($lines[$i..[math]::Min($i + 19999, $lines.Count - 1)] -join "`n") }
        foreach ($f in 'real.json', 'preview.json') {
            $r = Invoke-GrafanaApi ($using:stack).Connection 'api/dashboards/db' -Method POST -Body ('{"overwrite":true,"dashboard":' + [IO.File]::ReadAllText((Join-Path $_.Folder $f)) + '}')
            if ($r.Status -ne 200) { throw "$($_.Name)/$f was not taken: $(Get-GrafanaErrorText $r)" }
        }
    }
    Write-Host "Data is written ($([int]$clock.Elapsed.TotalSeconds) s)."
    $report = @(foreach ($c in $made) {
        $scene = Get-CanvasScene $c.State; $look = (Get-FixtureMoment -Scene $scene -NowMs $now).Look
        $file = Join-Path $c.Folder 'real.json'; $canvas = Get-CanvasPanel ([IO.File]::ReadAllText($file) | ConvertFrom-Json); $preview = Get-CanvasPanel ([IO.File]::ReadAllText((Join-Path $c.Folder 'preview.json')) | ConvertFrom-Json)
        $var = @{ host = $c.Host; gpu = "$(@(([IO.File]::ReadAllText($file) | ConvertFrom-Json).templating.list | Where-Object name -eq 'gpu')[0].query)" }
        $asked = @($canvas.targets | Where-Object { $_.PSObject.Properties['query'] })
        $expected = [ordered]@{}; foreach ($s in @($preview.targets | Where-Object refId -eq 'EXAMPLE').snapshot) { if ($s) { $expected[$s.schema.name] = $s.data.values[1][0] } }
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $answer = if ($scene.Telemetry -eq 'none') { [ordered]@{} } else { Invoke-StackQuery -Stack $stack -Target (@($asked | ForEach-Object { $t = $_ | Select-Object *; $t.query = $t.query.Replace('$timeFilter', "time >= $($look - 3600000)ms AND time <= ${look}ms"); $t })) -From ($look - 3600000) -To $look -Variable $var }
        $ms = $watch.ElapsedMilliseconds
        $fields = @($canvas.targets[-1].snapshot.schema.name)
        if ($Phone) {      # it asks only for what it shows
            $shows = @($canvas.options.root.elements | ForEach-Object { $_.config.text.field; $_.config.color.field; $_.background.color.field; $_.border.color.field } | Where-Object { $_ })
            $fields = @($fields | Where-Object { $shows -ccontains $_ })
        }
        $wrong = try { @(Compare-Shown (Get-ShownValue $answer) $expected $fields) } catch { @("$_") }
        [pscustomobject]@{ Name = $c.Name; State = $c.State; Fields = $canvas.targets[-1].snapshot.Count; Queries = $asked.Count; QueryMs = $ms; Kilobytes = [int]((Get-Item $file).Length / 1024); Elements = $canvas.options.root.elements.Count
            Wrong = @($wrong); Look = $look; Picture = $null }
    })
    Write-Host "Queries are compared ($([int]$clock.Elapsed.TotalSeconds) s)."
    if (-not $NoPicture) {
        $jobs = foreach ($r in $report) {
            $ds = if ((Get-CanvasScene $r.State).Telemetry -eq 'none') { '&var-ds=dead' } else { '' }
            "canvas-$($r.Name)?kiosk&from=$($r.Look - 3600000)&to=$($r.Look)$ds=$(Join-Path $OutDir "$($r.Name).png")"; "preview-$($r.Name)?kiosk=$(Join-Path $OutDir "$($r.Name)-preview.png")"
        }
        $shots = @(& node (Join-Path $PSScriptRoot 'canvas-shot.mjs') $stack.GrafanaUrl $Width $PictureScale @jobs | ForEach-Object { $_ | ConvertFrom-Json })
        foreach ($r in $report) {
            $real = @($shots | Where-Object { $_.page -clike "canvas-$($r.Name)[?]*" })[0]; $example = @($shots | Where-Object { $_.page -clike "preview-$($r.Name)[?]*" })[0]
            foreach ($s in $real, $example) {
                if (-not $s -or -not $s.ready) { $r.Wrong += 'no picture'; continue }
                foreach ($x in $s.cut) { $r.Wrong += "text does not fit: $x" }
                foreach ($x in $s.errors) { $r.Wrong += "error on the page: $x" }
            }
            # The same text in the same place, whatever Grafana did with the answers in between.
            $elements = @((Get-CanvasPanel ([IO.File]::ReadAllText((Join-Path $work "$($r.Name)\real.json")) | ConvertFrom-Json)).options.root.elements)
            if ($real.ready -and $example.ready) {
                if ($real.drawn.Count -ne $elements.Count -or $example.drawn.Count -ne $elements.Count) { $r.Wrong += "$($elements.Count) elements, drawn $($real.drawn.Count) and $($example.drawn.Count)" }
                else { for ($i = 0; $i -lt $elements.Count; $i++) {
                    $field = "$($elements[$i].config.text.field)"
                    if ($real.drawn[$i] -cne $example.drawn[$i] -and $field -cnotmatch $loose) { $r.Wrong += "$($elements[$i].name) shows '$($real.drawn[$i])', expected '$($example.drawn[$i])'" }
                } }
            }
            if ($real) { $r.Picture = [pscustomobject]@{ File = $real.file; Milliseconds = $real.ms; Requests = $real.requests; Height = $real.height } }
        }
        Write-Host "Pictures are taken ($([int]$clock.Elapsed.TotalSeconds) s)."
    }
} finally { Stop-CanvasStack $stack -Remove }
$report | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $OutDir 'report.json')
$text = @("Canvas check, $($report.Count) scenarios", '') + @(foreach ($r in $report) { "$(if ($r.Wrong.Count) { 'WRONG' } else { 'ok   ' }) $($r.Name) ($($r.State)): $($r.Fields) fields, $($r.Queries) queries in $($r.QueryMs) ms, $($r.Elements) elements, $($r.Kilobytes) KB"; $r.Wrong | ForEach-Object { "      $_" } })
$text | Set-Content (Join-Path $OutDir 'report.txt'); $text | Write-Host
Remove-Item -LiteralPath $work -Recurse -Force
if (@($report | Where-Object { $_.Wrong.Count }).Count) { exit 1 }
