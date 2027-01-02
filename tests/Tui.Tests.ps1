# Console UI: key handling (pure) and the install wizard driven through the numbered fallback.
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\Influx.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Tui.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\FrameCapture.psm1') -Force      # Get-FrameCaptureChoice (the wizard's options); the file must not depend on others loading it
    Import-Module (Join-Path $script:Repo 'src\scripts\CollectorInstall.psm1') -Force  # Get-SensorSourceNote
    Import-Module (Join-Path $script:Repo 'src\scripts\Dashboards.psm1') -Force        # Get-DashboardChoice
    . (Join-Path $script:Repo 'src\scripts\Install-Wizard.ps1')

    function New-MenuState([int]$Count = 3, [switch]$Multi) {
        @{ Index = 0; Selected = [bool[]]@(1..$Count | ForEach-Object { $false }); Count = $Count; Multi = [bool]$Multi; Done = $false; Cancelled = $false }
    }
    # Answers for Read-Host, in order. The wizard runs through the numbered (no cursor) fallback.
    function Set-Answers([object[]]$a) { $script:Answers = New-Object Collections.Queue; foreach ($x in $a) { $script:Answers.Enqueue($x) } }
    function Get-BaseParams {
        @{ InfluxUrl = $null; Local = $false; GenerateOnly = $false; Upgrade = $false; Repair = $false; InfluxVersion = 'auto'; Database = 'pcmetrics'
           Username = 'telegraf'; Organization = $null; RetentionDays = 30; GrafanaLan = $false; PresentMon = $false; WireView = $false; DiskBuffer = $false
           GrafanaUrl = $null; GrafanaDatasource = 'PC Metrics'; CaseDisplay = 'Wide' }
    }
}

Describe 'Step-TuiMenu' {
    It 'wraps around with the arrow keys' {
        $s = Step-TuiMenu -State (New-MenuState) -Key 'UpArrow'
        $s.Index | Should -Be 2
        (Step-TuiMenu -State $s -Key 'DownArrow').Index | Should -Be 0
    }
    It 'selects with Enter and cancels with Esc' {
        (Step-TuiMenu -State (New-MenuState) -Key 'Enter').Done | Should -BeTrue
        $c = Step-TuiMenu -State (New-MenuState) -Key 'Escape'
        $c.Done | Should -BeTrue; $c.Cancelled | Should -BeTrue
    }
    It 'jumps to and picks an item by number' {
        $s = Step-TuiMenu -State (New-MenuState) -Key 'D2' -Char '2'
        $s.Index | Should -Be 1; $s.Done | Should -BeTrue
    }
    It 'ignores numbers past the end' {
        (Step-TuiMenu -State (New-MenuState) -Key 'D9' -Char '9').Done | Should -BeFalse
    }
    It 'toggles with Space and A in a checklist, without changing the input state' {
        $start = New-MenuState -Multi
        $s = Step-TuiMenu -State $start -Key 'Spacebar'
        $s.Selected[0] | Should -BeTrue
        $start.Selected[0] | Should -BeFalse
        $s = Step-TuiMenu -State $s -Key 'A' -Char 'a'
        @($s.Selected | Where-Object { $_ }).Count | Should -Be 3
        $s = Step-TuiMenu -State $s -Key 'A' -Char 'a'
        @($s.Selected | Where-Object { $_ }).Count | Should -Be 0
    }
}

Describe 'Install wizard (numbered fallback)' {
    BeforeEach {
        Mock -ModuleName Wtf.Tui Test-TuiCursor { $false }
        Mock -ModuleName Wtf.Tui Write-Host { }
        Mock Write-Host { }
        Mock -ModuleName Wtf.Tui Read-Host { if ($script:Answers.Count) { $script:Answers.Dequeue() } else { throw 'wizard asked more questions than the test answered' } }
        Mock Get-InfluxVersion { @{ Major = 1; Version = '1.8.10'; Product = 'OSS' } }
    }
    It 'remote InfluxDB 1.x: keeps defaults on Enter and returns typed values' {
        $pw = ConvertTo-SecureString 'pw$1' -AsPlainText -Force
        #          action URL                       db   user  password option dashboards layout grafana  link for the tray  ready
        Set-Answers @('2', 'http://influx.lan:8086', '', '', $pw, '1,3', '1,3', '3', '2', 'https://grafana.lan:3000/d/wintelefluxana-gaming', '1')
        $r = Invoke-InstallWizard -Current (Get-BaseParams) -Manifest $null
        $r.InfluxUrl | Should -Be 'http://influx.lan:8086'
        $r.InfluxVersion | Should -Be '1'
        $r.Database | Should -Be 'pcmetrics'
        $r.Username | Should -Be 'telegraf'
        ConvertFrom-SecureStringPlain $r.Password | Should -BeExactly 'pw$1'
        [bool]$r.PresentMon | Should -BeTrue
        [bool]$r.WireView | Should -BeFalse
        [bool]$r.DiskBuffer | Should -BeTrue
        $r.Dashboards | Should -Be @('Full', 'Case'); $r.CaseDisplay | Should -Be 'Small'
        $r.DashboardLink | Should -Be 'https://grafana.lan:3000/d/wintelefluxana-gaming' -Because 'the tray opens the address the user gave, as given'
        $r.ContainsKey('GrafanaUrl') | Should -BeFalse; $r.ContainsKey('GrafanaToken') | Should -BeFalse
        [bool]$r.Local | Should -BeFalse
        $r.ContainsKey('WhatIfPlan') | Should -BeFalse
    }
    It 'pre-fills from flags: Enter everywhere keeps them' {
        $p = Get-BaseParams; $p.InfluxUrl = 'https://influx.lan:8086'; $p.WireView = $true; $p.CaseGiven = $true      # -CaseDisplay Wide was given
        Set-Answers @('', '', '', '', $(New-Object Security.SecureString), '', '', '', '', '', '')
        $r = Invoke-InstallWizard -Current $p -Manifest $null
        $r.InfluxUrl | Should -Be 'https://influx.lan:8086'
        [bool]$r.WireView | Should -BeTrue
        $r.CaseDisplay | Should -Be 'Wide'
        $r.ContainsKey('Password') | Should -BeFalse
    }
    It 're-asks for an invalid URL' {
        Set-Answers @('2', 'http://user:pw@influx:8086', 'not a url', 'http://influx:8086', '', '', $(New-Object Security.SecureString), '', '', '', '', '')
        $r = Invoke-InstallWizard -Current (Get-BaseParams) -Manifest $null
        $r.InfluxUrl | Should -Be 'http://influx:8086'
        $r.ContainsKey('DashboardLink') | Should -BeFalse -Because 'the link was skipped'
    }
    It 'local stack: asks retention, LAN and sign-in (default: no sign-in; with LAN only after consent), can stop at the plan' {
        Set-Answers @('1', '90', '1', '', '1', '-', '', '2')
        $r = Invoke-InstallWizard -Current (Get-BaseParams) -Manifest $null
        [bool]$r.Local | Should -BeTrue
        $r.RetentionDays | Should -Be 90
        [bool]$r.GrafanaLan | Should -BeTrue
        [bool]$r.GrafanaAnonymous | Should -BeTrue
        $r.WhatIfPlan | Should -BeTrue
    }
    It 'local stack: sign-in can be required' {
        Set-Answers @('1', '', '2', '2', '-', '', '2')
        $r = Invoke-InstallWizard -Current (Get-BaseParams) -Manifest $null
        [bool]$r.GrafanaAnonymous | Should -BeFalse
    }
    It 'local stack: network + no sign-in without consent (Enter) keeps sign-in' {
        Set-Answers @('1', '', '1', '', '', '-', '', '2')
        $r = Invoke-InstallWizard -Current (Get-BaseParams) -Manifest $null
        [bool]$r.GrafanaLan | Should -BeTrue
        [bool]$r.GrafanaAnonymous | Should -BeFalse
    }
    It 'local stack: an existing install that requires signing in keeps it when the question is answered with Enter' {
        $m = [pscustomobject]@{ mode = 'local'; installedAt = '2026-12-08'; settings = [pscustomobject]@{ grafanaAnonymous = $false; caseDisplay = 'None' } }
        Set-Answers @('4', '', '2', '', '-', '', '2')          # 1 change settings, 2 upgrade, 3 repair, 4 local, 5 remote
        $r = Invoke-InstallWizard -Current (Get-BaseParams) -Manifest $m
        [bool]$r.Local | Should -BeTrue
        [bool]$r.GrafanaAnonymous | Should -BeFalse
    }
    It 'an install that is set up anew starts with the dashboards and the layout it has' {
        $m = [pscustomobject]@{ mode = 'local'; installedAt = '2026-12-08'; settings = [pscustomobject]@{ dashboards = @('Full', 'Case'); caseDisplay = 'Small' } }
        Set-Answers @('4', '', '2', '', '', '', '', '')
        $r = Invoke-InstallWizard -Current (Get-BaseParams) -Manifest $m
        $r.Dashboards | Should -Be @('Full', 'Case'); $r.CaseDisplay | Should -Be 'Small'
    }
    It 'local stack: an existing anonymous install stays anonymous by default' {
        $m = [pscustomobject]@{ mode = 'local'; installedAt = '2026-12-08'; settings = [pscustomobject]@{ grafanaAnonymous = $true; caseDisplay = 'None' } }
        Set-Answers @('4', '', '2', '', '-', '', '2')
        $r = Invoke-InstallWizard -Current (Get-BaseParams) -Manifest $m
        [bool]$r.GrafanaAnonymous | Should -BeTrue
    }
    Context 'the sensor source (2.0 collector)' {
        BeforeEach {
            $script:Said = New-Object Collections.Generic.List[string]
            Mock Write-Host { $script:Said.Add("$Object") }
            Mock Show-TuiSummary { $script:Rows = $Rows }
            Mock Get-SensorSourceNote { 'It can show fewer sensors than HWiNFO.' } -ParameterFilter { $Source -eq 'lhm' -and $NoOption }
            function New-SourceManifest([string]$Source) { [pscustomobject]@{ mode = 'local'; installedAt = '2026-12-08'; settings = [pscustomobject]@{ sensorSource = $Source; presentMon = $true; tray = $true; caseDisplay = 'Tall' } } }
            $script:p = Get-BaseParams; $p.CollectorDir = 'C:\collector'
        }
        It 'a new install: HWiNFO is first and preselected, so Enter chooses it, without a warning' {
            #          action days lan  sign-in source options dashboards ready
            Set-Answers @('1', '', '', '', '', '', '', '1')
            $r = Invoke-InstallWizard -Current $p -Manifest $null
            $r.SensorSource | Should -Be 'hwinfo'
            $script:Answers.Count | Should -Be 0
            ($script:Said -join ' ') | Should -Not -Match 'fewer sensors'
            $script:Rows['Sensors from'] | Should -Be 'HWiNFO'
            $r.Dashboards | Should -Be @('Canvas', 'Full'); $r.CaseDisplay | Should -Be 'None'; $script:Rows['Dashboards'] | Should -Be 'Canvas overview, Full dashboard'
        }
        It 'LibreHardwareMonitor: says it can show fewer sensors before anything is installed, and again in the summary; the gaming option is on' {
            $p.GameReadings = $true      # as install.ps1 gives it: on until it is turned off
            #          action days lan  sign-in source confirm options (as they are, and WireView) case ready
            Set-Answers @('1', '', '', '', '2', '', '1,2', '', '1')
            $r = Invoke-InstallWizard -Current $p -Manifest $null
            $r.SensorSource | Should -Be 'lhm'
            ($script:Said -join ' ') | Should -Match 'fewer sensors than HWiNFO'
            $script:Rows['Sensors from'] | Should -Match 'fewer sensors'
            [bool]$r.WireView | Should -BeTrue; [bool]$r.PresentMon | Should -BeTrue
        }
        It 'LibreHardwareMonitor: turned off, the gaming option is recorded as off, and a recorded off is what is shown' {
            $p.GameReadings = $true
            Set-Answers @('1', '', '', '', '2', '', '-', '', '1')
            $r = Invoke-InstallWizard -Current $p -Manifest $null
            [bool]$r.PresentMon | Should -BeFalse; $r.ContainsKey('PresentMon') | Should -BeTrue
            $q = $p.Clone(); $q.GameReadings = $false
            Set-Answers @('1', '', '', '', '2', '', '', '', '1')
            [bool](Invoke-InstallWizard -Current $q -Manifest $null).PresentMon | Should -BeFalse
        }
        It 'dashboards: <Name>' -ForEach @(
            @{ Name = 'none at all is allowed, and said in the summary'; Answer = '-'; Expected = @('None'); Row = 'none: readings go to InfluxDB only' }
            @{ Name = 'the phone overview alone'; Answer = '3'; Expected = @('Phone'); Row = 'Phone overview' }
        ) {
            Set-Answers @('1', '', '', '', '', '', $Answer, '1')
            $r = Invoke-InstallWizard -Current $p -Manifest $null
            $r.Dashboards | Should -Be $Expected; $r.CaseDisplay | Should -Be 'None'; $script:Rows['Dashboards'] | Should -Be $Row
        }
        It 'answering no to the notice goes back to the question, with HWiNFO preselected' {
            Set-Answers @('1', '', '', '', '2', '2', '', '', '', '1')
            (Invoke-InstallWizard -Current $p -Manifest $null).SensorSource | Should -Be 'hwinfo'
            $script:Answers.Count | Should -Be 0
        }
        It 'change settings on a PC with <Source>: Enter keeps it, without asking twice' -ForEach @(@{ Source = 'lhm' }, @{ Source = 'hwinfo' }) {
            $c = Get-BaseParams; $c.ChangeSettings = $true
            Set-Answers @('', '', '', '', '', '', '', '', '1')
            (Invoke-InstallWizard -Current $c -Manifest (New-SourceManifest $Source)).SensorSource | Should -Be $Source
            $script:Answers.Count | Should -Be 0
        }
        It 'an upgrade of a 1.x PC given the collector asks; one of a 2.0 PC keeps its source' {
            Set-Answers @('2', '1', '')
            (Invoke-InstallWizard -Current $p -Manifest (New-SourceManifest '')).SensorSource | Should -Be 'hwinfo'
            Set-Answers @('2', '1')
            (Invoke-InstallWizard -Current $p -Manifest (New-SourceManifest 'lhm')).ContainsKey('SensorSource') | Should -BeFalse
        }
        It 'does not ask without the collector (1.x), nor when only generating files' {
            Set-Answers @('1', '', '', '', '', '', '1')
            (Invoke-InstallWizard -Current (Get-BaseParams) -Manifest $null).ContainsKey('SensorSource') | Should -BeFalse
            Set-Answers @('3', 'https://influx.lan:8086', '', '', '', '1')
            (Invoke-InstallWizard -Current $p -Manifest $null).ContainsKey('SensorSource') | Should -BeFalse
        }
    }
    It 'change settings (the tray''s Settings): pre-filled from the install, Enter everywhere keeps it, applied as an upgrade' {
        $m = [pscustomobject]@{ mode = 'local'; installedAt = '2026-12-08'; settings = [pscustomobject]@{
                presentMon = $true; wireView = $false; diskBuffer = $false; tray = $true; resumeAfterRestart = $false
                retentionDays = 30; grafanaLan = $false; grafanaAnonymous = $true; caseDisplay = 'Tall'; frameCapture = 'C:\Program Files\wintelefluxana\presentmon\PresentMon.exe' } }
        $p = Get-BaseParams; $p.ChangeSettings = $true
        #          action  days lan  sign-in options dashboards layout ready
        Set-Answers @('', '', '', '', '', '', '', '1')
        $r = Invoke-InstallWizard -Current $p -Manifest $m
        [bool]$r.Upgrade | Should -BeTrue
        [bool]$r.Local | Should -BeFalse          # the upgrade takes local mode from the install itself
        $r.ContainsKey('InfluxUrl') | Should -BeFalse
        [bool]$r.PresentMon | Should -BeTrue; [bool]$r.Tray | Should -BeTrue; [bool]$r.DiskBuffer | Should -BeFalse
        [bool]$r.ResumeAfterRestart | Should -BeFalse     # "stay paused after a restart" stays on
        $r.RetentionDays | Should -Be 30; [bool]$r.GrafanaAnonymous | Should -BeTrue; $r.CaseDisplay | Should -Be 'Tall'
        $r.ContainsKey('StayPaused') | Should -BeFalse
        [bool]$r.FrameCapture | Should -BeTrue      # recorded as the installed copy's path: kept
    }
    It 'change settings: unticking "Stay paused after a restart" records -ResumeAfterRestart' {
        $m = [pscustomobject]@{ mode = 'remote'; installedAt = '2026-12-08'; settings = [pscustomobject]@{ tray = $true; caseDisplay = 'None' } }
        $p = Get-BaseParams; $p.ChangeSettings = $true
        #          action options (1 gaming, 2 WireView, 3 disk, 4 tray, 5 stay paused)  case  grafana address  ready
        Set-Answers @('', '4', '', '', '1')
        $r = Invoke-InstallWizard -Current $p -Manifest $m
        [bool]$r.Upgrade | Should -BeTrue
        [bool]$r.Tray | Should -BeTrue
        [bool]$r.ResumeAfterRestart | Should -BeTrue
        [bool]$r.FrameCapture | Should -BeFalse     # off unless chosen (or PresentMon is already on the PC)
        $r.CaseDisplay | Should -Be 'None'
    }
    It 'change settings on a remote install: asks for the tray''s dashboard link, pre-filled from the install; - removes it' {
        $m = [pscustomobject]@{ mode = 'remote'; installedAt = '2026-12-08'; settings = [pscustomobject]@{ tray = $true; caseDisplay = 'None' } }
        $p = Get-BaseParams; $p.ChangeSettings = $true
        Set-Answers @('', '', '', 'http://user:pw@ha.lan/a0d7b954_grafana', 'https://ha.lan/a0d7b954_grafana', '1')     # a URL with a password is refused
        (Invoke-InstallWizard -Current $p -Manifest $m).DashboardLink | Should -Be 'https://ha.lan/a0d7b954_grafana'
        $m.settings | Add-Member -NotePropertyName dashboardLink -NotePropertyValue 'https://ha.lan/a0d7b954_grafana'
        Set-Answers @('', '', '', '', '1')
        (Invoke-InstallWizard -Current $p -Manifest $m).DashboardLink | Should -Be 'https://ha.lan/a0d7b954_grafana' -Because 'Enter keeps the recorded link'
        Set-Answers @('', '', '', '-', '1')
        $a = Invoke-InstallWizard -Current $p -Manifest $m
        $a.ContainsKey('DashboardLink') | Should -BeTrue; $a.DashboardLink | Should -Be '' -Because '- removes the link (given as empty, so the recorded one is not used)'
    }
    It 'a first install offers this PC first and preselects it; an existing server when -InfluxUrl was given' {
        Set-Answers @('', '', '', '', '-', '', '2')          # Enter at the first question: the local stack
        [bool](Invoke-InstallWizard -Current (Get-BaseParams) -Manifest $null).Local | Should -BeTrue
        $p = Get-BaseParams; $p.InfluxUrl = 'https://influx.lan:8086'
        Set-Answers @('', '', '', '', $(New-Object Security.SecureString), '', '', '', '', '')
        $r = Invoke-InstallWizard -Current $p -Manifest $null
        [bool]$r.Local | Should -BeFalse; $r.InfluxUrl | Should -Be 'https://influx.lan:8086'
    }
    It 'does not pre-fill a plain http:// URL for a new server' {
        Set-Answers @('2', '', 'https://influx.lan:8086', '', '', $(New-Object Security.SecureString), '', '', '', '', '')
        (Invoke-InstallWizard -Current (Get-BaseParams) -Manifest $null).InfluxUrl | Should -Be 'https://influx.lan:8086' -Because 'Enter with no default asks again'
    }
    It 'defaults to upgrade when an install exists and nothing else was asked for' {
        Set-Answers @('', '1')
        $r = Invoke-InstallWizard -Current (Get-BaseParams) -Manifest ([pscustomobject]@{ mode = 'remote'; installedAt = '2026-12-01' })
        [bool]$r.Upgrade | Should -BeTrue
    }
    It 'returns $null when cancelled' {
        Set-Answers @('3', 'http://influx:8086', '', '', '', '3')    # generate only: URL, database, options, case display, Cancel
        Invoke-InstallWizard -Current (Get-BaseParams) -Manifest $null | Should -BeNullOrEmpty
    }
}
