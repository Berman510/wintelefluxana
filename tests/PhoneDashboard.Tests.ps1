# The phone overview (New-CanvasDashboard.ps1 -Phone, CanvasPhone.psm1): one column of the canvas overview's values, for the same
# made-up PCs (tests/CanvasScenarios.psm1). That it is readable was checked by eye in Grafana at a phone's size. ASCII on purpose (5.1).

BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot 'CanvasScenarios.psm1') -Force
    $script:Cases = @((Get-CanvasScenarioName).Keys | ForEach-Object { @{ Name = $_ } })
}
BeforeAll {
    $script:Scripts = Join-Path (Split-Path -Parent $PSScriptRoot) 'src\scripts'
    Import-Module (Join-Path $PSScriptRoot 'Fixtures.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'CanvasScenarios.psm1') -Force
    $script:Made = @{}; $script:Runs = 0
    function Get-Case([string]$Name, [hashtable]$More = @{}) {
        $key = "$Name|" + (($More.Keys | Sort-Object | ForEach-Object { "$_=$($More[$_])" }) -join ',')
        if (-not $Made.ContainsKey($key)) {
            $s = New-CanvasScenario $Name $TestDrive; $o = $s.Options; if (-not $More.Preview) { $o.Remove('PreviewState') }
            foreach ($k in $More.Keys) { $o[$k] = $More[$k] }
            $out = Join-Path $TestDrive "phone$(($script:Runs++)).json"
            & (Join-Path $Scripts 'New-CanvasDashboard.ps1') -ProfilePath $s.ProfilePath -OutFile $out -HostName 'EXAMPLE-PC' @o 6>$null | Out-Null
            $Made[$key] = [IO.File]::ReadAllText($out) | ConvertFrom-Json
        }
        $Made[$key]
    }
    function Get-Canvas($Dashboard) { @($Dashboard.panels | Where-Object type -eq 'canvas')[0] }
    function Get-Element($Dashboard, [string]$Name = '*') { (Get-Canvas $Dashboard).options.root.elements | Where-Object { $_.name -clike $Name } }
    function Get-FieldOf($Element) { @($Element.config.text.field, $Element.config.color.field, $Element.background.color.field, $Element.border.color.field | Where-Object { $_ }) }
    $script:Both = @{ Phone = $true; OtherUid = 'wtf-canvas-example-pc' }
}

Describe 'Phone overview: <Name>' -ForEach $Cases {
    BeforeAll { $script:d = Get-Case $Name $Both; $script:all = @(Get-Element $d) }
    It 'places every element inside one column, under a name of its own' {
        $all.Count | Should -BeGreaterThan 20
        @($all.name | Group-Object -CaseSensitive | Where-Object Count -gt 1) | Should -HaveCount 0
        foreach ($e in $all) { foreach ($side in 'left', 'right', 'top', 'bottom') { $e.placement.$side | Should -BeGreaterOrEqual -0.01 -Because $e.name; $e.placement.$side | Should -BeLessThan 100 -Because $e.name } }
    }
    It 'draws no card over another, and nothing over the text beside it' {
        # The status card's sensor and reading share a place on purpose: at most one of them has a text.
        $shared = '^status\.(sensor|reading|value\..*)$'
        $cards = @($all | Where-Object { $_.border.width -gt 0 }); $texts = @($all | Where-Object { $_.border.width -eq 0 -and -not @($_.links).Count -and $_.name -notmatch $shared })
        foreach ($set in $cards, $texts) { for ($i = 0; $i -lt $set.Count; $i++) { for ($j = $i + 1; $j -lt $set.Count; $j++) {
            $a = $set[$i].placement; $b = $set[$j].placement
            $w = [math]::Min(100 - $a.right, 100 - $b.right) - [math]::Max($a.left, $b.left); $h = [math]::Min(100 - $a.bottom, 100 - $b.bottom) - [math]::Max($a.top, $b.top)
            ($w -gt 0.01 -and $h -gt 0.01) | Should -BeFalse -Because "$($set[$i].name) and $($set[$j].name)"
        } } }
    }
    It 'shows each value with the field and the limits it has on the canvas overview' {
        $canvas = Get-Case $Name; $there = @{}; foreach ($e in Get-Element $canvas) { $there[$e.name] = (Get-FieldOf $e) -join '|' }
        foreach ($e in $all) { $f = (Get-FieldOf $e) -join '|'; if ($f) { $there[$e.name] | Should -BeExactly $f -Because $e.name } }
        $format = { param($Dashboard) $o = @{}; foreach ($x in (Get-Canvas $Dashboard).fieldConfig.overrides) { foreach ($n in $x.matcher.options.names) { $o[$n] = @($x.properties | Where-Object { $_.id -in 'unit', 'thresholds', 'decimals' }) | ConvertTo-Json -Depth 20 -Compress } }; $o }
        $a = & $format $canvas; $b = & $format $d
        foreach ($f in $all | ForEach-Object { Get-FieldOf $_ } | Select-Object -Unique) { $b[$f] | Should -BeExactly $a[$f] -Because $f; $b[$f] | Should -Not -BeNullOrEmpty -Because $f }
    }
    It 'has words for every field without a value' {
        $missing = @((Get-Canvas $d).targets)[-1]; $missing.refId | Should -Be 'MISSING'
        foreach ($f in $all | ForEach-Object { Get-FieldOf $_ } | Select-Object -Unique) { $missing.snapshot.schema.name | Should -Contain $f }
    }
    It 'asks for everything it shows' {
        # What the canvas overview asks for a field and this one leaves out must not be a field shown here.
        $names = { param($Dashboard) @((Get-Canvas $Dashboard).targets | Where-Object { $_.PSObject.Properties['query'] } | ForEach-Object { $q = $_; [regex]::Matches($q.query, ' AS "([^"]+)"') | ForEach-Object { $_.Groups[1].Value }; if ($q.PSObject.Properties['alias']) { $q.alias } } | Select-Object -Unique) }
        $here = & $names $d; $left = @(& $names (Get-Case $Name) | Where-Object { $here -cnotcontains $_ })
        foreach ($f in $all | ForEach-Object { Get-FieldOf $_ } | Select-Object -Unique) { $left | Should -Not -Contain $f }
    }
    It 'asks within the time range and for this PC only' {
        # The one without a time and a PC only asks whether the database answers.
        $asks = @((Get-Canvas $d).targets | Where-Object { $_.PSObject.Properties['query'] -and $_.query -ne 'SHOW MEASUREMENTS LIMIT 1' })
        $asks.Count | Should -BeGreaterThan 5
        foreach ($t in $asks) {
            $t.query | Should -Match '"host" (=|=~) ' -Because $t.refId
            $t.query | Should -Not -Match '__url|var-' -Because $t.refId
            $t.query | Should -Match '\$timeFilter|time [<>]' -Because $t.refId
        }
    }
    It 'has no empty card' {
        foreach ($card in $all | Where-Object { $_.border.width -gt 0 -and $_.name -notlike 'open*' }) {
            $p = $card.placement
            @($all | Where-Object { $_.config.text.field -and $_.placement.left -ge $p.left -and $_.placement.right -ge $p.right -and $_.placement.top -ge $p.top -and $_.placement.bottom -ge $p.bottom }).Count | Should -BeGreaterThan 0 -Because $card.name
        }
    }
}

Describe 'Phone overview: what it is' {
    It 'is a dashboard of its own, with the temperatures below and no switches above' {
        $d = Get-Case 'full' $Both
        $d.uid | Should -BeExactly 'wtf-phone-example-pc'; $d.title | Should -BeExactly 'Phone Overview: EXAMPLE-PC'
        @($d.panels | ForEach-Object { $_.title }) | Should -Be @('', 'Temperatures')
        @($d.links).Count | Should -Be 0
        @($d.annotations.list | Where-Object { -not $_.hide }).Count | Should -Be 0
        $d.tags | Should -Contain 'wintelefluxana-pcs'
    }
    It 'keeps its text size whatever the canvas overview has' {
        $file = Join-Path $TestDrive 'larger.json'; [IO.File]::WriteAllText($file, '{ "schemaVersion": 1, "textSize": "larger" }')
        (Get-Element (Get-Case 'full' ($Both + @{ SettingsPath = $file })) 'cpu.title').config.size | Should -Be 15
    }
    It 'goes only to dashboards there are' {
        @(Get-Element (Get-Case 'full' $Both) 'open?' | ForEach-Object { $_.config.text.fixed }) | Should -Be @('Full dashboard', 'Canvas overview')
        $alone = Get-Case 'full' @{ Phone = $true; NoFullDashboard = $true }
        @(Get-Element $alone | ForEach-Object { $_.links } | Where-Object { $_ }).Count | Should -Be 0
        @(Get-Element $alone 'open*').Count | Should -Be 0
        $c = Get-Case 'full' @{ NoFullDashboard = $true }
        @(Get-Element $c | ForEach-Object { $_.links } | Where-Object { $_ }).Count | Should -Be 0; @($c.links).Count | Should -Be 0
        @((Get-Case 'full').links | ForEach-Object { $_.title }) | Should -Be @('Full dashboard')
        $l = @((Get-Case 'full' @{ OtherUid = 'wtf-phone-example-pc' }).links); @($l | ForEach-Object { $_.title }) | Should -Be @('Full dashboard', 'Phone view'); $l[1].url | Should -BeExactly '/d/wtf-phone-example-pc'
    }
    It 'lists the temperature of each drive when there are several' {
        $d = Get-Case 'drives' $Both
        (Get-Element $d 'drive0.title').config.text.fixed | Should -Be 'Drives'
        @(Get-Element $d 'drive?.temperature').Count | Should -BeGreaterThan 1
    }
    It 'says in a preview that the data is an example' { (Get-Case 'full' ($Both + @{ Preview = $true })).panels[0].options.content | Should -Match 'example data is shown' }
}
