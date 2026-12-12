# Choosing what the uninstaller removes (src/scripts/Uninstall.psm1, src/uninstall.ps1): the optional components
# an install added, the defaults and flags, the record of what an uninstall kept, and -WhatIf runs of
# uninstall.ps1 against a fake install (child process, no administrator rights needed).
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\src\scripts\Wtf.Common.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '..\src\scripts\Uninstall.psm1') -Force
    $script:Uninstall = Join-Path $PSScriptRoot '..\src\uninstall.ps1'

    function New-FakeInstall {
        <# A local install's folders and manifest under TestDrive. -Without: parts that are not there. #>
        param([string[]]$Without = @(), [string]$Mode = 'local', $HwinfoInstalled)
        $base = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $pf = Join-Path $base 'pf'; $pd = Join-Path $base 'pd'
        $dirs = @{ presentmon = "$pf\presentmon"; influxHome = "$pf\influxdb"; grafanaHome = "$pf\grafana"; telegraf = "$pf\telegraf"
            influxData = "$pd\influxdb"; grafanaData = "$pd\grafana"; incidents = "$pd\incidents"; captures = "$pd\captures"; dataDir = "$pd\telegraf" }
        foreach ($k in $dirs.Keys) { if ($k -notin $Without) { New-Item -ItemType Directory -Force -Path $dirs[$k] | Out-Null; Set-Content -LiteralPath (Join-Path $dirs[$k] 'f.txt') -Value 'x' } }
        $paths = [ordered]@{ installRoot = $pf; dataRoot = $pd; installDir = $dirs.telegraf; dataDir = $dirs.dataDir; config = "$($dirs.dataDir)\telegraf.conf" }
        if ($Mode -eq 'local') { $paths.localInfluxDb = $dirs.influxHome; $paths.localGrafana = $dirs.grafanaHome; $paths.localData = $pd }
        $m = [ordered]@{ schemaVersion = 1; product = 'wintelefluxana'; version = '1.12.0'; installedAt = '2026-12-01T00:00:00Z'; mode = $Mode; paths = $paths
            services = @(@{ name = 'wtf-uninstall-test-no-such-service'; binary = "$($dirs.telegraf)\telegraf.exe" })
            scheduledTasks = @(if ($Mode -eq 'local') { 'wtf-test InfluxDB', 'wtf-test Grafana' }) + 'wintelefluxana-tray'
            firewallRules = @(if ($Mode -eq 'local') { 'wtf-test Grafana (TCP 3000)' }); settings = [ordered]@{ hwinfoInstalled = $HwinfoInstalled } }
        $json = $m | ConvertTo-Json -Depth 6
        [IO.File]::WriteAllText((Join-Path (New-Item -ItemType Directory -Force -Path $pd).FullName 'install-manifest.json'), $json)
        [pscustomobject]@{ Manifest = ($json | ConvertFrom-Json); InstallRoot = $pf; DataRoot = $pd; Dirs = $dirs }
    }
    function Invoke-UninstallWhatIf([string]$DataRoot, [string[]]$Arguments = @()) {
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:Uninstall -DataRoot $DataRoot -WhatIf @Arguments 2>&1 | Out-String
        [pscustomobject]@{ Code = $LASTEXITCODE; Text = $out }
    }
}

Describe 'The optional components an install added' {
    It 'lists frame capture, the local InfluxDB and Grafana, their history and reports, with their defaults' {
        $f = New-FakeInstall
        $c = @(Get-UninstallComponent -Manifest $f.Manifest)
        ($c | ForEach-Object Id) | Should -Be @('frameCapture', 'localStack', 'localData', 'reports')
        ($c | ForEach-Object Default) | Should -Be @('remove', 'remove', 'keep', 'remove')
        $ls = $c | Where-Object Id -eq 'localStack'
        $ls.Tasks | Should -Be @('wtf-test InfluxDB', 'wtf-test Grafana')          # never the tray task: that is part of wintelefluxana itself
        $ls.FirewallRules | Should -Be @('wtf-test Grafana (TCP 3000)')
        ($c | Where-Object Id -eq 'reports').Folders | Should -Be @($f.Dirs.incidents, $f.Dirs.captures)
    }
    It 'lists only what is still on the PC' {
        $f = New-FakeInstall -Mode remote -Without presentmon, influxData, grafanaData, incidents, captures
        @(Get-UninstallComponent -Manifest $f.Manifest) | Should -BeNullOrEmpty
    }
    It 'offers HWiNFO only when the installer installed it and that install is still there' {
        $rec = [pscustomobject]@{ id = 'REALiX.HWiNFO'; installLocation = 'C:\Program Files\HWiNFO64\' }
        $f = New-FakeInstall -Mode remote -HwinfoInstalled $rec
        $here = [pscustomobject]@{ DisplayName = 'HWiNFO64'; InstallLocation = 'C:\Program Files\HWiNFO64' }
        $elsewhere = [pscustomobject]@{ DisplayName = 'HWiNFO64'; InstallLocation = 'D:\Tools\HWiNFO64' }
        $hw = @(Get-UninstallComponent -Manifest $f.Manifest -HwinfoEntries @($here)) | Where-Object Id -eq 'hwinfo'
        $hw.Default | Should -Be 'keep'
        @(Get-UninstallComponent -Manifest $f.Manifest -HwinfoEntries @($elsewhere)) | Where-Object Id -eq 'hwinfo' | Should -BeNullOrEmpty
        @(Get-UninstallComponent -Manifest $f.Manifest -HwinfoEntries @()) | Where-Object Id -eq 'hwinfo' | Should -BeNullOrEmpty
        $g = New-FakeInstall -Mode remote          # HWiNFO that was on the PC before: never recorded, never offered
        @(Get-UninstallComponent -Manifest $g.Manifest -HwinfoEntries @($here)) | Where-Object Id -eq 'hwinfo' | Should -BeNullOrEmpty
    }
}

Describe 'Choices' {
    BeforeAll { $script:C = @(Get-UninstallComponent -Manifest (New-FakeInstall).Manifest) }
    It 'uses the defaults unless told otherwise' {
        $r = Resolve-UninstallChoice -Components $script:C
        $r['frameCapture'], $r['localStack'], $r['localData'], $r['reports'] | Should -Be @('remove', 'remove', 'keep', 'remove')
        $r = Resolve-UninstallChoice -Components $script:C -Choices @{ localData = 'remove'; reports = 'keep'; hwinfo = 'remove' }
        $r['localData'], $r['reports'] | Should -Be @('remove', 'keep')
        $r.Contains('hwinfo') | Should -BeFalse                 # not installed by this install: no choice to make
    }
    It 'keeps the history of a kept local InfluxDB and Grafana, and refuses to remove it explicitly' {
        (Resolve-UninstallChoice -Components $script:C -Choices @{ localStack = 'keep' })['localData'] | Should -Be 'keep'
        { Resolve-UninstallChoice -Components $script:C -Choices @{ localStack = 'keep'; localData = 'remove' } } | Should -Throw '*-KeepLocalStack or -RemoveData*'
    }
}

Describe 'The record of what an uninstall kept' {
    It 'is written only when something of wintelefluxana''s own is kept' {
        $f = New-FakeInstall
        $c = @(Get-UninstallComponent -Manifest $f.Manifest)
        $all = @{}; foreach ($x in $c) { $all[$x.Id] = 'remove' }
        New-KeptRecord -Components $c -Choice $all -InstallRoot $f.InstallRoot -DataRoot $f.DataRoot | Should -BeNullOrEmpty
        $hwOnly = [pscustomobject]@{ Id = 'hwinfo'; Default = 'keep' }
        New-KeptRecord -Components @($hwOnly) -Choice @{ hwinfo = 'keep' } | Should -BeNullOrEmpty     # kept HWiNFO is an ordinary program afterwards
    }
    It 'holds the kept local InfluxDB and Grafana, and gives them back to a later uninstall and install' {
        $f = New-FakeInstall
        $c = @(Get-UninstallComponent -Manifest $f.Manifest)
        $choice = Resolve-UninstallChoice -Components $c -Choices @{ localStack = 'keep'; frameCapture = 'keep' }
        $rec = New-KeptRecord -Components $c -Choice $choice -InstallRoot $f.InstallRoot -DataRoot $f.DataRoot -Version '1.12.0'
        $rec.kept | Should -Be @('frameCapture', 'localStack', 'localData')
        $path = Get-KeptRecordPath -DataRoot $f.DataRoot
        Write-RestrictedFile -Path $path -Content ($rec | ConvertTo-Json -Depth 5) -SkipAcl
        $back = Read-KeptRecord -Path $path
        $again = @(Get-UninstallComponent -Kept $back)
        ($again | ForEach-Object Id) | Should -Be @('frameCapture', 'localStack', 'localData', 'reports')
        ($again | Where-Object Id -eq 'localStack').Tasks | Should -Be @('wtf-test InfluxDB', 'wtf-test Grafana')
        $stack = Get-KeptStack $back
        $stack.InfluxHome, $stack.GrafanaHome, $stack.DataRoot | Should -Be @($f.Dirs.influxHome, $f.Dirs.grafanaHome, $f.DataRoot)
        $stack.Rules | Should -Be @('wtf-test Grafana (TCP 3000)')
        $stack.Remove | Should -BeFalse
    }
    It 'refuses a file that is not a wintelefluxana record, or one from a newer version' {
        $p = Join-Path $TestDrive 'kept.json'
        Set-Content -LiteralPath $p -Value '{"product":"other","schemaVersion":1}'
        { Read-KeptRecord -Path $p } | Should -Throw '*not a wintelefluxana record*'
        Set-Content -LiteralPath $p -Value '{"product":"wintelefluxana","schemaVersion":99}'
        { Read-KeptRecord -Path $p } | Should -Throw '*newer wintelefluxana*'
        Read-KeptRecord -Path (Join-Path $TestDrive 'none.json') | Should -BeNullOrEmpty
    }
}

Describe 'uninstall.ps1 -WhatIf' {
    It 'shows the defaults: removes frame capture, the local InfluxDB and Grafana and reports, keeps the history' {
        $f = New-FakeInstall
        $r = Invoke-UninstallWhatIf $f.DataRoot
        $r.Code | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'Remove  Frame capture'
        $r.Text | Should -Match 'Remove  Local InfluxDB and Grafana'
        $r.Text | Should -Match 'Keep    Local history'
        $r.Text | Should -Match 'Remove  Reports'
        $r.Text | Should -Match ([regex]::Escape("local influxdb program files)`" on target `"$($f.Dirs.influxHome)"))
        $r.Text | Should -Match ([regex]::Escape($f.Dirs.presentmon))
        $r.Text | Should -Match ([regex]::Escape("$($f.DataRoot)\kept-components.json"))      # the kept history is recorded
        $r.Text | Should -Not -Match ([regex]::Escape("Delete folder (local history"))
        $r.Text | Should -Not -Match 'Retrieve the value'
        Test-Path $f.Dirs.presentmon | Should -BeTrue                                          # -WhatIf changed nothing
    }
    It 'follows the flags' {
        $f = New-FakeInstall
        $r = Invoke-UninstallWhatIf $f.DataRoot @('-KeepLocalStack', '-KeepFrameCapture', '-KeepReports')
        $r.Code | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'Keep    Local InfluxDB and Grafana'
        $r.Text | Should -Not -Match 'program files\)'
        $r.Text | Should -Not -Match ([regex]::Escape("on target `"$($f.Dirs.presentmon)"))
        $r.Text | Should -Match 'kept-components\.json'
        $r = Invoke-UninstallWhatIf $f.DataRoot @('-RemoveData')
        $r.Text | Should -Match 'Remove  Local history'
        $r.Text | Should -Match ([regex]::Escape("Delete folder (all local data"))
    }
    It 'refuses to keep the local InfluxDB and Grafana without their data, before changing anything' {
        $f = New-FakeInstall
        $r = Invoke-UninstallWhatIf $f.DataRoot @('-KeepLocalStack', '-RemoveData')
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'Nothing was changed'
    }
    It 'offers what an earlier uninstall kept' {
        $f = New-FakeInstall
        $c = @(Get-UninstallComponent -Manifest $f.Manifest)
        $rec = New-KeptRecord -Components $c -Choice (Resolve-UninstallChoice -Components $c -Choices @{ localStack = 'keep' }) -InstallRoot $f.InstallRoot -DataRoot $f.DataRoot -Version '1.12.0'
        Remove-Item (Join-Path $f.DataRoot 'install-manifest.json')
        Write-RestrictedFile -Path (Get-KeptRecordPath -DataRoot $f.DataRoot) -Content ($rec | ConvertTo-Json -Depth 5) -SkipAcl
        $r = Invoke-UninstallWhatIf $f.DataRoot @('-RemoveData')
        $r.Code | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'Removing what the uninstall of wintelefluxana 1\.12\.0 kept'
        $r.Text | Should -Match ([regex]::Escape("local grafana program files)`" on target `"$($f.Dirs.grafanaHome)"))
        $r.Text | Should -Match ([regex]::Escape("Delete folder (all local data"))
    }
}
