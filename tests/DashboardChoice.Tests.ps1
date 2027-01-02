# Which dashboards an install makes (Get-DashboardChoice, install.ps1 -Dashboards), the files of each choice, and how one that is
# no longer chosen leaves Grafana. The installer's own steps are tested by tests/Invoke-Lifecycle.ps1 on a build machine.

BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot; $script:Scripts = Join-Path $Repo 'src\scripts'
    Import-Module (Join-Path $PSScriptRoot 'CanvasScenarios.psm1') -Force
    foreach ($m in 'Wtf.Common', 'Grafana', 'CollectorInstall', 'DashboardKit', 'Dashboards') { Import-Module (Join-Path $Scripts "$m.psm1") -Force }
    function Get-Choice([hashtable]$With) { Get-DashboardChoice @With }
}

Describe 'Which dashboards an install makes' {
    It '<Name>' -ForEach @(
        @{ Name = 'a new install: the Canvas overview and the full dashboard'; With = @{ Collector2 = $true }; Made = 'Canvas,Full'; First = 'Canvas'; Case = 'None' }
        @{ Name = 'a new install with a case display layout given: that one too'; With = @{ Collector2 = $true; CaseDisplay = 'Tall'; CaseGiven = $true }; Made = 'Canvas,Full,Case'; First = 'Canvas'; Case = 'Tall' }
        @{ Name = 'what was given, as names or as one text'; With = @{ Collector2 = $true; Given = 'phone, Full' }; Made = 'Full,Phone'; First = 'Full'; Case = 'None' }
        @{ Name = 'none'; With = @{ Collector2 = $true; Given = 'None' }; Made = ''; First = ''; Case = 'None' }
        @{ Name = 'none, recorded'; With = @{ Collector2 = $true; Settings = [pscustomobject]@{ dashboards = @('None'); caseDisplay = 'None' } }; Made = ''; First = ''; Case = 'None' }
        @{ Name = 'an install from before the choice, own Grafana: all it has'; With = @{ Collector2 = $true; Settings = [pscustomobject]@{ caseDisplay = 'Small' }; CaseDisplay = 'Small' }; Made = 'Canvas,Full,AllPCs,Case'; First = 'Canvas'; Case = 'Small' }
        @{ Name = 'the same on this PC, without a case display'; With = @{ Collector2 = $true; Local = $true; Settings = [pscustomobject]@{ caseDisplay = 'None' }; CaseDisplay = 'None' }; Made = 'Canvas,Full'; First = 'Canvas'; Case = 'None' }
        @{ Name = 'the same with the 1.x plugin: no overview as a picture'; With = @{ Settings = [pscustomobject]@{ caseDisplay = 'Wide' } }; Made = 'Full,AllPCs,Case'; First = 'Full'; Case = 'Wide' }
        @{ Name = 'a recorded choice is kept'; With = @{ Collector2 = $true; Settings = [pscustomobject]@{ dashboards = @('Phone', 'Case'); caseDisplay = 'Tall' }; CaseDisplay = 'Tall'; FirstDashboard = 'Canvas' }; Made = 'Phone,Case'; First = 'Phone'; Case = 'Tall' }
        @{ Name = 'a case display taken away by its layout alone'; With = @{ Collector2 = $true; Settings = [pscustomobject]@{ dashboards = @('Full', 'Case'); caseDisplay = 'Wide' }; CaseDisplay = 'None'; CaseGiven = $true }; Made = 'Full'; First = 'Full'; Case = 'None' }
        @{ Name = 'a case display chosen without a layout'; With = @{ Collector2 = $true; Given = 'Case'; CaseDisplay = 'None' }; Made = 'Case'; First = 'Case'; Case = 'Wide' }
        @{ Name = 'All PCs only with a shared Grafana'; With = @{ Collector2 = $true; Local = $true; Given = 'Full', 'AllPCs' }; Made = 'Full'; First = 'Full'; Case = 'None' }
        @{ Name = 'what opens first, as wished'; With = @{ Collector2 = $true; Given = 'Canvas', 'Full', 'Phone'; FirstDashboard = 'Phone' }; Made = 'Canvas,Full,Phone'; First = 'Phone'; Case = 'None' }
    ) {
        $c = Get-Choice $With
        $c.Problem | Should -BeNullOrEmpty; $c.Made -join ',' | Should -BeExactly $Made; $c.First | Should -BeExactly $First; $c.Case | Should -BeExactly $Case
    }
    It 'keeps the choice of what this install cannot have now' { (Get-Choice @{ Given = 'Canvas', 'Full' }).Names | Should -Be @('Canvas', 'Full') }
    It 'refuses what it does not know, and None next to others' {
        (Get-Choice @{ Given = 'Canvas', 'Tablet' }).Problem | Should -Match "does not know 'Tablet'"
        (Get-Choice @{ Given = 'None,Full' }).Problem | Should -Match 'no dashboard at all'
    }
}

Describe 'The files of a choice' {
    BeforeAll {
        $script:Profile2 = (New-CanvasScenario 'full' $TestDrive).ProfilePath
        function New-Set([hashtable]$More) {
            $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory($dir)
            $set = New-WtfDashboardSet -ProfilePath $Profile2 -OutputDir $dir -Uid 'main-1' -CaseDisplay 'None' -CatalogPath (Join-Path $dir 'dashboard-catalog.json') @More 6>$null
            @{ Dir = $dir; Set = $set; Files = @(@(Get-ChildItem -LiteralPath $dir -File | ForEach-Object Name) -replace '\.json$' | Sort-Object) }
        }
        function Get-LinkList([string]$File) { $d = [IO.File]::ReadAllText($File) | ConvertFrom-Json; @($d.links.url) + @($d.panels | Where-Object type -eq 'canvas' | ForEach-Object { $_.options.root.elements } | ForEach-Object { $_.links.url }) | Where-Object { $_ -match '^/d/' } }
    }
    It 'makes what is chosen, and links only to that' {
        $r = New-Set @{ CanvasHostName = 'EXAMPLE-PC'; PhoneHostName = 'EXAMPLE-PC'; HostName = 'EXAMPLE-PC' }
        $r.Files | Should -Be @('canvas', 'dashboard', 'dashboard-catalog', 'overview', 'phone')
        (Get-LinkList $r.Set.Canvas) -join ' ' | Should -Match '/d/wtf-phone-example-pc'
        (Get-LinkList $r.Set.Phone) -join ' ' | Should -Match '/d/wtf-canvas-example-pc'
    }
    It 'still lists the sensors to choose from without the full dashboard, and has no link to it' {
        $r = New-Set @{ CanvasHostName = 'EXAMPLE-PC'; HostName = 'EXAMPLE-PC'; NoFull = $true; NoOverview = $true }
        $r.Files | Should -Be @('canvas', 'dashboard-catalog'); $r.Set.Dashboard | Should -BeNullOrEmpty
        @(Get-LinkList $r.Set.Canvas) | Should -HaveCount 0
    }
    It 'makes none' { (New-Set @{ NoFull = $true }).Files | Should -Be @('dashboard-catalog') }
}

Describe 'A dashboard that is no longer chosen' {
    BeforeAll {
        # A Grafana with one dashboard "u1": Live is what it holds, Ours what wintelefluxana sent.
        function Set-Grafana([hashtable]$Live, [hashtable]$Ours, [string]$Message = 'wintelefluxana 2.1.2') {
            $script:Live = $Live; $script:Ours = $Ours; $script:Message = $Message; $script:Deleted = @()
            Mock -ModuleName Grafana Invoke-GrafanaHttp {
                $path = ([uri]$Uri).PathAndQuery; $b = $null
                if ($Method -eq 'DELETE') { $script:Deleted += $path; return @{ Status = 200; Body = '{}' } }
                if ($script:Live) {
                    if ($path -eq '/api/dashboards/uid/u1') { $b = @{ dashboard = $script:Live; meta = @{ folderUid = 'f' } } }
                    elseif ($path -like '/api/dashboards/uid/u1/versions[?]*') { $b = @{ versions = @(@{ version = 3; message = ''; createdBy = 'someone'; data = $null }, @{ version = 2; message = $script:Message; createdBy = 'wtf' }) } }
                    elseif ($path -eq '/api/dashboards/uid/u1/versions/2') { $b = @{ version = 2; data = $script:Ours } }
                }
                if ($b) { @{ Status = 200; Body = ($b | ConvertTo-Json -Depth 20 -Compress) } } else { @{ Status = 404; Body = '{"message":"Not found"}' } }
            }
        }
        $script:Conn = New-GrafanaConnection -Url 'https://graf.lan' -Root 'https://graf.lan' -Token (ConvertTo-SecureString 't' -AsPlainText -Force)
        $script:Plain = @{ version = 3; uid = 'u1'; title = 'T'; tags = @('wintelefluxana'); templating = @{ list = @(@{ name = 'host'; type = 'constant'; query = 'EXAMPLE-PC' }) }; panels = @(@{ id = 1; title = 'a' }) }
        $script:Edited = @{ version = 3; uid = 'u1'; title = 'T'; tags = @('wintelefluxana'); templating = @{ list = @(@{ name = 'host'; type = 'constant'; query = 'EXAMPLE-PC' }) }; panels = @(@{ id = 1; title = 'mine' }) }
        function New-Provisioned { $f = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).json"; [IO.File]::WriteAllText($f, ($Plain | ConvertTo-Json -Depth 20)); $f }
    }
    It 'is removed when nobody edited it' {
        Set-Grafana $Plain $Plain; Remove-UnchosenDashboard -Connection $Conn -Uid 'u1' -HostName 'example-pc' | Should -Be 'Removed'; $script:Deleted | Should -Be @('/api/dashboards/uid/u1')
    }
    It 'stays when it was edited, is not ours, or is not there' {
        Set-Grafana $Edited $Plain; Remove-UnchosenDashboard -Connection $Conn -Uid 'u1' -HostName 'example-pc' | Should -Be 'Edited'
        $other = $Plain.Clone(); $other.tags = @('home'); Set-Grafana $other $other; Remove-UnchosenDashboard -Connection $Conn -Uid 'u1' -HostName 'example-pc' | Should -Be 'NotOurs'
        Set-Grafana $Plain $Plain; Remove-UnchosenDashboard -Connection $Conn -Uid 'u1' -HostName 'EXAMPLE-PC2' | Should -Be 'NotOurs' -Because 'it is another PC''s'
        Remove-UnchosenDashboard -Connection $Conn -Uid 'u1' | Should -Be 'NotOurs'
        Set-Grafana $null $null; Remove-UnchosenDashboard -Connection $Conn -Uid 'u1' -HostName 'example-pc' | Should -Be 'Absent'
        $script:Deleted | Should -HaveCount 0
    }
    It 'stays when Grafana does not tell its history' {
        Set-Grafana $Edited $Plain
        Mock -ModuleName Grafana Invoke-GrafanaHttp -ParameterFilter { $Uri -like '*/versions*' } { @{ Status = $script:HistoryStatus; Body = $script:HistoryBody } }
        foreach ($case in @(403, '{"message":"no"}'), @(502, 'bad gateway'), @(200, '{"versions":[]}')) {
            $script:HistoryStatus, $script:HistoryBody = $case
            Remove-UnchosenDashboard -Connection $Conn -Uid 'u1' -HostName 'example-pc' | Should -Be 'Unknown' -Because "$case"
        }
        $script:Deleted | Should -HaveCount 0
    }
    It 'is tried again until it is out, or chosen again' {
        $now = [pscustomobject]@{ Names = @('Canvas') }; $was = [pscustomobject]@{ Names = @('Canvas', 'Full') }
        Get-DroppedDashboard -Was $was -Now $now | Should -Be @('Full')
        Get-DroppedDashboard -Was $now -Now $now -Settings ([pscustomobject]@{ dashboardsToRemove = @('Phone', 'Canvas') }) | Should -Be @('Phone')
        @(Get-DroppedDashboard -Was $null -Now $now) | Should -HaveCount 0
    }
    It 'loses its file in a local Grafana only when it was not edited and that could be checked' {
        $f = New-Provisioned; Set-Grafana $Edited $Plain
        Remove-UnchosenDashboard -Connection $Conn -TargetFile $f | Should -Be 'Edited'
        Remove-UnchosenDashboard -TargetFile $f | Should -Be 'Unknown'
        Test-Path -LiteralPath $f | Should -BeTrue
        Set-Grafana $Plain $Plain; Remove-UnchosenDashboard -Connection $Conn -TargetFile $f | Should -Be 'Removed'
        Test-Path -LiteralPath $f | Should -BeFalse; Remove-UnchosenDashboard -Connection $Conn -TargetFile $f | Should -Be 'Absent'
    }
}

Describe 'The public link of a case display that is no longer chosen' {
    BeforeAll {
        $script:Link = 'https://graf.lan/public-dashboards/0123abcd'
        function Set-Kiosk([string]$Title, [int]$LinkStatus = 200, [int]$Left = 404) {
            $script:Left = $Left; $script:Title = $Title; $script:LinkStatus = $LinkStatus; $script:Deleted = @()
            Mock -ModuleName Grafana Invoke-GrafanaHttp {
                $path = ([uri]$Uri).PathAndQuery
                if ($Method -eq 'DELETE') { $script:Deleted += $path; return @{ Status = $(if ($path -like '*public*') { $script:LinkStatus } else { 200 }); Body = '{"message":"no"}' } }
                if ($path -eq '/api/public/dashboards/0123abcd') { return @{ Status = $script:Left; Body = '{}' } }
                if (-not $script:Title) { return @{ Status = 404; Body = '{}' } }
                if ($path -like '*/public-dashboards') { @{ Status = 200; Body = '{"uid":"pd1","accessToken":"x"}' } } else { @{ Status = 200; Body = (@{ dashboard = @{ title = $script:Title } } | ConvertTo-Json) } }
            }
        }
        $script:Conn = New-GrafanaConnection -Url 'https://graf.lan' -Root 'https://graf.lan' -Token (ConvertTo-SecureString 't' -AsPlainText -Force)
        $script:Kiosk = '/api/dashboards/uid/wintelefluxana-kiosk-example-pc'
    }
    It 'ends before its dashboard goes' { Set-Kiosk 'Case display (kiosk): EXAMPLE-PC'; Remove-KioskDashboard -Connection $Conn -HostName 'EXAMPLE-PC' -Link $Link; $script:Deleted | Should -Be @("$Kiosk/public-dashboards/pd1", $Kiosk) }
    It 'is never said to be gone when it is not' { Set-Kiosk 'Case display (kiosk): EXAMPLE-PC' 403; { Remove-KioskDashboard -Connection $Conn -HostName 'EXAMPLE-PC' -Link $Link } | Should -Throw '*did not end the public link*'; $script:Deleted | Should -HaveCount 1 }
    It 'of another PC stays' { Set-Kiosk 'Case display (kiosk): EXAMPLE_PC'; { Remove-KioskDashboard -Connection $Conn -HostName 'EXAMPLE-PC' -Link $Link } | Should -Throw '*not this PC*'; $script:Deleted | Should -HaveCount 0 }
    It 'that still works, or is on another server, is not said to be gone' {
        Set-Kiosk '' -Left 200; { Remove-KioskDashboard -Connection $Conn -HostName 'EXAMPLE-PC' -Link $Link } | Should -Throw '*another organization*'
        Set-Kiosk 'Case display (kiosk): EXAMPLE-PC'
        { Remove-KioskDashboard -Connection $Conn -HostName 'EXAMPLE-PC' -Link 'https://old.lan/public-dashboards/0123abcd' } | Should -Throw '*another Grafana*'
        $script:Deleted | Should -HaveCount 0
    }
    It 'that is gone already is no problem' { Set-Kiosk ''; { Remove-KioskDashboard -Connection $Conn -HostName 'EXAMPLE-PC' -Link $Link } | Should -Not -Throw }
}

Describe 'The phone overview''s uid' {
    It 'is the PC''s own, also for a long or unusual name' {
        Get-PcPhoneUid 'EXAMPLE-PC' | Should -BeExactly 'wtf-phone-example-pc'
        @('my_pc', 'my-pc', ('a' * 40), ('a' * 41) | ForEach-Object { Get-PcPhoneUid $_ } | Select-Object -Unique) | Should -HaveCount 4
        (Get-PcPhoneUid ('a' * 63)).Length | Should -Be 40
    }
}

Describe 'The tray''s link' {
    It 'follows what opens first between all three dashboards' {
        $a = @{ MainUid = 'm-1'; CanvasUid = 'c-1'; PhoneUid = 'p-1' }
        Resolve-DashboardLink -Link 'https://g/d/p-1/phone?kiosk' @a -OpenUid 'm-1' | Should -BeExactly 'https://g/d/m-1?kiosk'
        Resolve-DashboardLink -Link 'https://g/d/c-1' @a -OpenUid 'p-1' | Should -BeExactly 'https://g/d/p-1'
        Resolve-DashboardLink -Link 'https://g/d/other' @a -OpenUid 'p-1' | Should -BeExactly 'https://g/d/other'
    }
    It 'goes to the case display and back, and to Grafana itself when no dashboard is left' {
        $a = @{ MainUid = 'm-1'; CanvasUid = 'c-1'; PhoneUid = 'p-1' }
        Resolve-DashboardLink -Link 'https://g/x/d/m-1/full?orgId=1' @a -OpenUid 'case-1' | Should -BeExactly 'https://g/x/d/case-1?orgId=1'
        Resolve-DashboardLink -Link 'https://g/d/case-1' @a -OpenUid 'c-1' | Should -BeExactly 'https://g/d/case-1' -Because 'the user may have chosen it'
        Resolve-DashboardLink -Link 'https://g/d/case-1' @a -OtherUid 'case-1' -OpenUid 'c-1' | Should -BeExactly 'https://g/d/c-1'
        Resolve-DashboardLink -Link 'https://g/x/d/m-1/full?orgId=1' @a | Should -BeExactly 'https://g/x/'
        Resolve-DashboardLink -Link 'https://g/d/other?a=1' @a | Should -BeExactly 'https://g/d/other?a=1'
    }
    It 'goes only to a dashboard that is in Grafana, and stays when Grafana does not tell' {
        $conn = New-GrafanaConnection -Url 'https://graf.lan' -Root 'https://graf.lan' -Token (ConvertTo-SecureString 't' -AsPlainText -Force)
        $uids = @{ Canvas = 'c-1'; Full = 'm-1'; Case = 'case-1' }
        Mock -ModuleName Grafana Invoke-GrafanaHttp { @{ Status = $(if ($Uri -like '*/c-1') { $script:CanvasStatus } elseif ($Uri -like '*/case-1') { 200 } else { 404 }); Body = '{}' } }
        $script:CanvasStatus = 404; Find-GrafanaDashboardKind -Connection $conn -Kinds 'Canvas', 'Full', 'Case' -Uids $uids | Should -Be 'Case'
        Find-GrafanaDashboardKind -Connection $conn -Kinds 'Canvas', 'Full' -Uids $uids | Should -BeExactly ''
        Find-GrafanaDashboardKind -Connection $conn -Kinds @() -Uids $uids | Should -BeExactly ''
        $script:CanvasStatus = 200; Find-GrafanaDashboardKind -Connection $conn -Kinds 'Canvas', 'Case' -Uids $uids | Should -Be 'Canvas'
        $script:CanvasStatus = 502; $null -eq (Find-GrafanaDashboardKind -Connection $conn -Kinds 'Canvas', 'Case' -Uids $uids) | Should -BeTrue
    }
}
