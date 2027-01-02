<#
.SYNOPSIS
Interactive setup for install.ps1. Dot-sourced by install.ps1; not meant to be run on its own.

.DESCRIPTION
Asks for whatever install.ps1 needs, pre-filled from the flags it was given (and from the last
install's manifest), and returns a hashtable of parameter values for install.ps1 to apply.
Returns $null when the user cancels. Secrets are returned as SecureString only.
#>

function Read-SensorSourceChoice {
    <#
    The 2.0 sensor source: HWiNFO first and preselected, unless this PC (or the command line) already has the other one.
    What LibreHardwareMonitor on its own can miss is said when it is chosen, with the way back. $null = cancelled.
    #>
    param([string]$Default)
    $sources = 'hwinfo', 'lhm'
    $at = [Math]::Max(0, [array]::IndexOf($sources, $Default))
    while ($true) {
        $i = Read-TuiMenu -Title 'Where should the sensor readings come from?' -Default $at -Options @(
            @{ Label = 'HWiNFO'; Description = 'recommended: the most sensors. HWiNFO must be installed and running' },
            @{ Label = 'LibreHardwareMonitor'; Description = 'works without HWiNFO, but can show fewer sensors' })
        if ($null -eq $i) { return $null }
        if ($i -eq 0 -or $Default -eq 'lhm') { return $sources[$i] }      # already the source of this PC: nothing new to say
        Write-Host ''
        foreach ($line in Get-SensorSourceNote -Source lhm -NoOption) { Write-Host "   $line" -ForegroundColor Yellow }
        $ok = Read-TuiConfirm 'Use LibreHardwareMonitor on its own?' $true
        if ($null -eq $ok) { return $null }
        if ($ok) { return 'lhm' }
        $at = 0
    }
}

function Read-PcChoice {
    <# Which PC this is (Get-PcQuestion). Returns what install.ps1 would have been given: @{ ContinuePc } or @{ PcName }. $null = cancelled. #>
    param([Parameter(Mandatory)]$Question, [Parameter(Mandatory)][string]$Proposed, [string]$Selected)
    $options = @($Question.Options) + $Question.New
    $at = if ($Selected) { [Math]::Max(0, [array]::IndexOf([string[]]@($Question.Options | ForEach-Object Name), $Selected)) } else { $options.Count - 1 }
    $i = Read-TuiMenu -Title $Question.Title -Help $Question.Text -Default $at -Options $options
    if ($null -eq $i) { return $null }
    if ($i -lt $options.Count - 1) { return @{ ContinuePc = $options[$i].Name } }
    @{ PcName = (Read-TuiText -Prompt 'Name for this PC''s data' -Default $Proposed -Validate { param($v) Get-PcNameProblem $v }) }
}

function Read-PcLookupLogin {
    <#
    Asks for a login that can read the database, to find out whether it knows this PC: for an install whose own login can only write.
    It is used for this and not stored. Returns Reader (New-PcReader) and Database (what -Read got with it), or $null: without one, setup
    says it could not check. A login counts when the look-up itself works: InfluxDB 2 answers small questions of one that can only write, too.
    #>
    param([Parameter(Mandatory)][int]$Major, [Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][string]$Database, [scriptblock]$Read = { param($Reader) Read-PcDatabase -Reader $Reader -Major $Major })
    Write-Host ''
    Write-Host '   This login can only write, so setup cannot see whether the database knows this PC from before. A login that can read' -ForegroundColor DarkGray
    Write-Host '   tells; it is used once and not kept. Press Enter to go on without: then the name is not checked.' -ForegroundColor DarkGray
    while ($true) {
        if ($Major -eq 1) {
            $user = Read-TuiText -Prompt 'User name that can read (empty: go on without)' -AllowEmpty
            if (-not $user) { return $null }
            $secret = Read-TuiText -Prompt 'Its password' -Secure -AllowEmpty
            $headers = New-InfluxHeaders -Major 1 -Username $user -Password $(if ($secret) { ConvertFrom-SecureStringPlain $secret } else { '' })
        } else {
            $secret = Read-TuiText -Prompt 'API token that can read (empty: go on without)' -Secure -AllowEmpty
            if (-not $secret) { return $null }
            $headers = New-InfluxHeaders -Major $Major -Token (ConvertFrom-SecureStringPlain $secret)
        }
        $reader = New-PcReader -Url $Url -Database $Database -Headers $headers
        $found = & $Read $reader
        if ($found.readable -or $found.failed) { return [pscustomobject]@{ Reader = $reader; Database = $found } }
        Write-Host "   That login cannot read the database$(Get-PcProblemText $found.problem)." -ForegroundColor Yellow
    }
}

function Invoke-InstallWizard {
    param(
        [Parameter(Mandatory)][hashtable]$Current,     # current values of install.ps1's parameters
        $Manifest                                       # existing install manifest, or $null
    )
    # Needs Wtf.Tui.psm1, Wtf.Common.psm1, Influx.psm1 and CollectorInstall.psm1 (install.ps1 imports them).
    $r = @{}
    Write-Host ''
    Write-Host ' wintelefluxana setup' -ForegroundColor Cyan
    Write-Host '   Gaming PC telemetry: HWiNFO64 -> Telegraf -> InfluxDB -> Grafana. Press Enter to keep a suggested value.' -ForegroundColor DarkGray

    # ---- 1. what to do
    $opts = New-Object Collections.Generic.List[object]
    $ids = New-Object Collections.Generic.List[string]
    if ($Manifest) {
        $opts.Add(@{ Label = 'Change the settings of this install'; Description = "options, tray, pausing, case display$(if ($Manifest.mode -eq 'local') { ', history and Grafana access' }); keeps the version" }); $ids.Add('change')
        $opts.Add(@{ Label = 'Upgrade the existing install'; Description = "same settings as last time ($($Manifest.mode), installed $($Manifest.installedAt))" }); $ids.Add('upgrade')
        $opts.Add(@{ Label = 'Repair the existing install'; Description = 'reinstall with the recorded settings and hardware profile' }); $ids.Add('repair')
    }
    # On this PC first: recommended for a first install. An existing server is for people who already run
    # InfluxDB and Grafana elsewhere.
    $opts.Add(@{ Label = 'Install InfluxDB + Grafana on this PC'; Description = 'recommended for a first install' }); $ids.Add('local')
    $opts.Add(@{ Label = 'Send to an existing InfluxDB server'; Description = 'if you already run InfluxDB + Grafana elsewhere' }); $ids.Add('remote')
    $opts.Add(@{ Label = 'Only generate the files'; Description = 'Telegraf config + dashboard; installs nothing (no admin needed)' }); $ids.Add('generate')
    if ($Manifest) { $opts.Add(@{ Label = "Continue another PC's history"; Description = 'go on under the name of a PC the database knows, or give this one another name' }); $ids.Add('continue') }
    $def = if ($Current.ChangeSettings -and $Manifest) { 'change' } elseif ($Current.Upgrade) { 'upgrade' } elseif ($Current.Repair) { 'repair' } elseif ($Current.Local) { 'local' } elseif ($Current.GenerateOnly) { 'generate' } elseif ($Manifest -and -not $Current.InfluxUrl) { 'upgrade' } elseif ($Current.InfluxUrl) { 'remote' } else { 'local' }
    $i = Read-TuiMenu -Title 'What do you want to do?' -Options $opts.ToArray() -Default ([Math]::Max(0, $ids.IndexOf($def)))
    if ($null -eq $i) { return $null }
    $mode = $ids[$i]
    $r.Upgrade = [switch]($mode -eq 'upgrade'); $r.Repair = [switch]($mode -eq 'repair')
    $r.Local = [switch]($mode -eq 'local'); $r.GenerateOnly = [switch]($mode -eq 'generate')
    if ($mode -eq 'continue') { $r.Upgrade = [switch]$true; $r.ChoosePc = $true; return $r }
    $recordedSource = if ($Manifest -and $Manifest.PSObject.Properties['settings'] -and $Manifest.settings -and $Manifest.settings.PSObject.Properties['sensorSource']) { "$($Manifest.settings.sensorSource)" } else { '' }
    if ($mode -in 'upgrade', 'repair') {
        $go = Read-TuiConfirm "$((Get-Culture).TextInfo.ToTitleCase($mode)) now with the recorded settings?"
        if (-not $go) { return $null }
        # An upgrade given the 2.0 collector on a PC still on 1.x: that is when the source is chosen. Else it stays as recorded.
        if ($mode -eq 'upgrade' -and $Current.CollectorDir -and -not $recordedSource -and -not $Current.SensorSource) {
            $source = Read-SensorSourceChoice
            if (-not $source) { return $null }
            $r.SensorSource = $source
        }
        return $r
    }
    # Changing settings: the same steps as a new install, minus where the data goes, pre-filled from
    # the install's recorded settings; applied as an upgrade with those settings given.
    $changing = $mode -eq 'change'
    if ($changing) {
        $Current = $Current.Clone(); $s = $Manifest.settings
        foreach ($k in 'PresentMon', 'FrameCapture', 'WireView', 'DiskBuffer', 'Tray', 'TrayAllUsers', 'ResumeAfterRestart', 'GrafanaLan', 'GrafanaAnonymous', 'CaseDisplay', 'SensorSource', 'RetentionDays', 'GrafanaUrl', 'DashboardLink') {
            $p = if ($s) { $s.PSObject.Properties[$k.Substring(0, 1).ToLower() + $k.Substring(1)] } else { $null }
            if ($p -and $null -ne $p.Value -and "$($p.Value)" -ne '') { $Current[$k] = $p.Value }
        }
        $Current['GameReadings'] = Get-GameReadingChoice -Settings $s
        $Current['FrameCapture'] = [switch](Get-FrameCaptureChoice -Settings $s -Found ($s -and $s.PSObject.Properties['frameCapture'] -and $s.frameCapture))
        $r.Upgrade = [switch]$true
        $mode = if ($Manifest.mode -eq 'local') { 'local' } else { 'remote' }
    }

    # ---- 2. where the data goes
    if (($mode -in 'remote', 'generate') -and -not $changing) {
        Write-Host ''; Write-Host ' InfluxDB server' -ForegroundColor Cyan
        $r.InfluxUrl = Read-TuiText -Prompt 'InfluxDB URL' -Default $(if ($Current.InfluxUrl) { $Current.InfluxUrl } else { '' }) `
            -Help 'For example https://influx.example.lan:8086, or http://192.168.1.10:8086 if your server has no https (no user name or password in the URL).' `
            -Validate { param($v) try { $null = Protect-Url $v; if ($v -notmatch '^https?://[^/:]+') { 'Enter a full URL such as https://influx.example.lan:8086' } } catch { $_.Exception.Message } }
        if (Test-InsecureTransport $r.InfluxUrl) { Write-Host '   Note: plain http sends the credentials unencrypted over your network; https is recommended.' -ForegroundColor Yellow }
        $major = 0
        if ($Current.InfluxVersion -ne 'auto') { $major = [int]$Current.InfluxVersion }
        else {
            try { $v = Get-InfluxVersion -Url $r.InfluxUrl; $major = $v.Major; if ($major) { Write-Host "   Found InfluxDB $($v.Version)" -ForegroundColor Green } }
            catch { Write-Host "   Could not reach it ($($_.Exception.Message))." -ForegroundColor Yellow }
        }
        if (-not $major) {
            $vi = Read-TuiMenu -Title 'Which InfluxDB version is it?' -Options @(
                @{ Label = 'InfluxDB 1.x'; Description = 'user name + password (e.g. Home Assistant add-on)' },
                @{ Label = 'InfluxDB 2.x'; Description = 'organization + bucket + API token' },
                @{ Label = 'InfluxDB 3.x'; Description = 'database + token' })
            if ($null -eq $vi) { return $null }
            $major = $vi + 1
        }
        $r.InfluxVersion = "$major"
        $r.Database = Read-TuiText -Prompt $(if ($major -eq 2) { 'Bucket' } else { 'Database' }) -Default $Current.Database
        if ($mode -eq 'remote') {
            Write-Host '   Recommended: accounts just for wintelefluxana, with access to this database only, not an admin account' -ForegroundColor DarkGray
            Write-Host '   (setup-influxdb.ps1 creates them). Then they can be limited and revoked on their own.' -ForegroundColor DarkGray
            if ($major -eq 1) {
                $r.Username = Read-TuiText -Prompt 'User name Telegraf writes with' -Default $Current.Username -Help 'Create it with setup-influxdb.ps1 if it does not exist yet.'
                $pw = Read-TuiText -Prompt 'Password (Enter = none, or keep the installed one for the same server and user)' -Secure -AllowEmpty
                if ($pw) { $r.Password = $pw }
            } else {
                if ($major -eq 2) { $r.Organization = Read-TuiText -Prompt 'Organization' -Default $Current.Organization }
                $tk = Read-TuiText -Prompt 'API token with write access (Enter = keep the installed one for the same server)' -Secure -AllowEmpty
                if ($tk) { $r.Token = $tk }
            }
        }
    } elseif ($mode -eq 'local') {
        Write-Host ''; Write-Host ' Local InfluxDB + Grafana' -ForegroundColor Cyan
        $days = Read-TuiText -Prompt 'Days of history to keep (0 = forever)' -Default "$($Current.RetentionDays)" -Validate { param($v) if ($v -notmatch '^\d+$') { 'Enter a whole number.' } }
        $r.RetentionDays = [int]$days
        $lan = Read-TuiConfirm 'Allow phones/other PCs on your network to open Grafana?' ([bool]$Current.GrafanaLan)
        if ($null -eq $lan) { return $null }
        $r.GrafanaLan = [switch]$lan
        $who = if ($lan) { 'anyone on your network (and this PC) can view, read-only' } else { 'anyone using this PC can view, read-only; good for a kiosk/in-case display' }
        # Default: what was chosen before. An existing install that requires signing in never becomes
        # anonymous just because this question was answered with Enter; a new install defaults to no sign-in.
        $wasLocal = $Manifest -and $Manifest.PSObject.Properties['mode'] -and $Manifest.mode -eq 'local'
        $recorded = $wasLocal -and $Manifest.PSObject.Properties['settings'] -and $Manifest.settings -and $Manifest.settings.PSObject.Properties['grafanaAnonymous'] -and $Manifest.settings.grafanaAnonymous
        $anonDefault = if ($Current.GrafanaAnonymous) { $true } elseif ($wasLocal) { [bool]$recorded } else { $true }
        $si = Read-TuiMenu -Title 'Signing in to Grafana' -Default $(if ($anonDefault) { 0 } else { 1 }) -Options @(
            @{ Label = 'Open dashboards without signing in'; Description = "$who. A random admin password is saved for changing settings" },
            @{ Label = 'Require signing in'; Description = $(if ($wasLocal -and -not $recorded) { 'as now: your existing admin password' } else { 'you choose the password; the user name is "admin"' }) })
        if ($null -eq $si) { return $null }
        if ($si -eq 0 -and $lan) {
            Write-Host '   Anyone who can reach this PC on your network can then open Grafana without a password and read all collected' -ForegroundColor Yellow
            Write-Host '   telemetry (not only the panels: viewers can run their own read-only queries). They cannot change anything.' -ForegroundColor Yellow
            $ok = Read-TuiConfirm 'Open Grafana to your network without signing in?' $false
            if ($null -eq $ok) { return $null }
            if (-not $ok) { $si = 1 }
        }
        $r.GrafanaAnonymous = [switch]($si -eq 0)
    }

    # ---- 3. the sensor source: only with the 2.0 collector (given now, or installed), which can read either
    if ($mode -ne 'generate' -and ($Current.CollectorDir -or $recordedSource)) {
        $source = Read-SensorSourceChoice -Default $(if ($Current.SensorSource) { "$($Current.SensorSource)" } else { $recordedSource })
        if (-not $source) { return $null }
        $r.SensorSource = $source
    }

    # ---- 4. options
    $optList = @(
        @{ Key = 'PresentMon'; Label = 'Gaming panels (FPS, frame times)'; Description = 'needs HWiNFO PresentMon support; kept even if no game is running now' },
        @{ Key = 'WireView'; Label = 'GPU power connector panels'; Description = 'Thermal Grizzly WireView Pro II (added automatically when detected)' },
        @{ Key = 'DiskBuffer'; Label = 'Keep unsent data on disk'; Description = 'survives Telegraf restarts during an InfluxDB outage; more disk writes' }
    )
    if ("$($r.SensorSource)" -eq 'lhm') {      # there it is a choice of its own, on unless it was turned off
        $optList[0].Description = "the collector gets them with Intel PresentMon (MIT, signed; about 1 MB), as LibreHardwareMonitor has none"
        if ($Current.ContainsKey('GameReadings')) { $Current = $Current.Clone(); $Current.PresentMon = $Current.GameReadings }
    }
    if ($mode -ne 'generate') {
        $optList += @{ Key = 'Tray'; Label = 'Tray icon'; Description = 'collector health, dashboard links, pause/resume and benchmarks in the notification area, for the signed-in user' }
        # Shown as "stay paused" (on by default); recorded as its opposite, -ResumeAfterRestart.
        $optList += @{ Key = 'StayPaused'; Label = 'Stay paused after a restart'; Description = 'a pause from the tray lasts until you resume it, also across restarts' }
        # Last, so the positions of the options above stay as they were.
        $optList += @{ Key = 'FrameCapture'; Label = 'Exact benchmark FPS (frame capture)'; Description = "every frame with Intel PresentMon (MIT, signed): 1% lows, frame times, stutters; $(if ($Current.FrameCapture) { 'preselected: PresentMon is already on this PC' } else { 'downloads it (about 1 MB)' })" }
        $optList += @{ Key = 'TrayAllUsers'; Label = 'Tray icon for every user'; Description = 'everyone who signs in to this PC gets the tray, with benchmarks and exports (administrator approval each time); unticked: only the signed-in user' }
    }
    $isOn = { param($o) if ($o.Key -eq 'StayPaused') { -not $Current.ResumeAfterRestart } else { [bool]$Current[$o.Key] } }
    $sel = Read-TuiMenu -Title 'Options' -Multi -Options $optList -Selected ([bool[]]@($optList | ForEach-Object { & $isOn $_ }))
    if ($null -eq $sel) { return $null }
    for ($k = 0; $k -lt $optList.Count; $k++) {
        if ($optList[$k].Key -eq 'StayPaused') { $r.ResumeAfterRestart = [switch](-not $sel[$k]) } else { $r[$optList[$k].Key] = [switch]$sel[$k] }
    }
    if ($r.TrayAllUsers) { $r.Tray = [switch]$true }      # the tray for every user is still the tray

    # Which dashboards (docs/installation.md#choosing-dashboards); those this install cannot have are not offered.
    $collector2 = [bool]$(if ($r.SensorSource) { $r.SensorSource } else { $Current.SensorSource }); $isLocal = $mode -eq 'local'
    # An install that is there starts with its own, also when it is set up anew: what is not ticked leaves Grafana.
    $was = if ($Manifest) { $Manifest.settings }
    $layout = if (-not $Current.CaseGiven -and $was -and $was.PSObject.Properties['caseDisplay'] -and $was.caseDisplay -in 'Wide', 'Tall', 'Small') { "$($was.caseDisplay)" } else { "$($Current.CaseDisplay)" }
    $has = Get-DashboardChoice -Given $Current.Dashboards -Settings $was -CaseDisplay $layout -CaseGiven:([bool]$Current.CaseGiven) -Local:$isLocal -Collector2:$collector2
    $kinds = @(
        if ($collector2) { @{ Key = 'Canvas'; Label = 'Canvas overview'; Description = 'this PC as a picture' } }
        @{ Key = 'Full'; Label = 'Full dashboard'; Description = 'every reading and its history' }
        if ($collector2) { @{ Key = 'Phone'; Label = 'Phone overview'; Description = 'the most important readings in one column' } }
        if (-not $isLocal) { @{ Key = 'AllPCs'; Label = 'All PCs'; Description = 'every PC that sends to the same database, side by side' } }
        @{ Key = 'Case'; Label = 'Case display'; Description = 'large tiles for a small screen in or next to the case' })
    Write-Host ''; Write-Host ' With none ticked, readings still go to InfluxDB, and you can add dashboards later.' -ForegroundColor DarkGray
    $dashSel = Read-TuiMenu -Title 'Dashboards' -Multi -Options $kinds -Selected ([bool[]]@($kinds | ForEach-Object { $has.Made -contains $_.Key }))
    if ($null -eq $dashSel) { return $null }
    $chosen = @(for ($k = 0; $k -lt $kinds.Count; $k++) { if ($dashSel[$k]) { $kinds[$k].Key } })
    $r.Dashboards = @(if ($chosen.Count) { $chosen } else { 'None' }); $r.CaseDisplay = 'None'
    if ($chosen -contains 'Case') {
        $shapes = @('Wide', 'Tall', 'Small')
        $cd = Read-TuiMenu -Title 'Layout of the case display' -Default ([Math]::Max(0, [array]::IndexOf($shapes, $has.Case))) -Options @(
            @{ Label = 'Wide'; Description = 'one row of large tiles: bar screens such as 1920x480' },
            @{ Label = 'Tall'; Description = 'one column: the same screens mounted upright' },
            @{ Label = 'Small'; Description = 'two rows: 800x480 / 1024x600 panels, tablets' })
        if ($null -eq $cd) { return $null }
        $r.CaseDisplay = $shapes[$cd]
    }

    # ---- 5. Grafana (remote installs)
    $linkPrompt = {
        # Optional, used as given: the address the user opens the dashboard at in a browser. "-" removes a recorded one.
        Read-TuiText -Prompt 'Address you open the dashboard at, for the tray (Enter to skip, - for none)' -AllowEmpty -Default $(if ($Current.DashboardLink) { $Current.DashboardLink } else { '' }) `
            -Help 'Copy it from your browser while the dashboard is open (for Grafana in Home Assistant: the panel address, such as https://<host>/a0d7b954_grafana).' `
            -Validate { param($v) if (-not $v -or $v -eq '-') { return $null }; try { $null = Protect-Url $v; $null } catch { $_.Exception.Message } }
    }
    $askLink = { $l = & $linkPrompt; if ($l -eq '-') { $r.DashboardLink = '' } elseif ($l) { $r.DashboardLink = $l } }
    if ($mode -eq 'remote' -and $changing) {
        Write-Host ''; Write-Host ' Grafana' -ForegroundColor Cyan
        & $askLink
    }
    if ($mode -eq 'remote' -and -not $changing) {
        $gi = Read-TuiMenu -Title 'Grafana dashboard' -Default $(if ($Current.GrafanaUrl) { 0 } else { 1 }) -Options @(
            @{ Label = 'Send it to my Grafana now'; Description = 'a service-account token or a user with the Editor role; checked before anything is installed' },
            @{ Label = 'I will import the dashboards myself'; Description = 'Dashboards > New > Import; the end of the install says where the file is' })
        if ($null -eq $gi) { return $null }
        while ($gi -eq 0) {
            $r.GrafanaUrl = Read-TuiText -Prompt 'Grafana URL' -Default $(if ($r.GrafanaUrl) { $r.GrafanaUrl } elseif ($Current.GrafanaUrl) { $Current.GrafanaUrl } else { 'https://' }) `
                -Validate { param($v) try { $null = Protect-Url $v; $null } catch { $_.Exception.Message } }
            Write-Host '   Recommended: a Grafana organization just for wintelefluxana, with its own InfluxDB datasource and a service' -ForegroundColor DarkGray
            Write-Host '   account that is Admin there only (Admin is needed for the kiosk link). Its dashboards then stay apart from' -ForegroundColor DarkGray
            Write-Host '   everyone else''s. How: docs/installation.md, "Accounts wintelefluxana uses on your servers".' -ForegroundColor DarkGray
            $how = Read-TuiMenu -Title 'Sign in to Grafana with' -Options @(
                @{ Label = 'A service-account token'; Description = 'recommended: a service account in the organization for wintelefluxana (Admin there; Editor if no kiosk link)' },
                @{ Label = 'A user name and password'; Description = 'a Grafana user just for wintelefluxana (Admin of its organization; Editor if no kiosk link); https only' })
            if ($null -eq $how) { return $null }
            $r.Remove('GrafanaToken'); $r.Remove('GrafanaCredential')
            if ($how -eq 0) { $r.GrafanaToken = Read-TuiText -Prompt 'Grafana service-account token' -Secure }
            else {
                $gu = Read-TuiText -Prompt 'Grafana user name'
                $r.GrafanaCredential = [pscredential]::new($gu, (Read-TuiText -Prompt "Password for $gu" -Secure))
            }
            $r.GrafanaDatasource = Read-TuiText -Prompt 'Name of the InfluxDB datasource in Grafana' -Default $(if ($r.GrafanaDatasource) { $r.GrafanaDatasource } else { $Current.GrafanaDatasource })
            # Connect first: nothing is installed yet, so a wrong address or account is fixed here.
            $problems = @()
            try {
                $c = if ($r.GrafanaToken) { New-GrafanaConnection -Url $r.GrafanaUrl -Token $r.GrafanaToken } else { New-GrafanaConnection -Url $r.GrafanaUrl -Credential $r.GrafanaCredential }
                $t = Test-GrafanaConnection $c -Datasource $r.GrafanaDatasource; $problems = @($t.Problems)
            } catch { $problems = @($_.Exception.Message) }
            if (-not $problems.Count) {
                Write-Host "  Grafana $($t.Version): '$($t.Identity)' may create dashboards and use '$($r.GrafanaDatasource)'" -ForegroundColor Green
                $orgNote = Get-GrafanaOrgAdvice $t; if ($orgNote) { Write-Host "  $orgNote" -ForegroundColor $(if ($t.OrgId -eq 1) { 'Yellow' } else { 'Gray' }) }
                break
            }
            foreach ($p in $problems) { Write-Host "  $p" -ForegroundColor Yellow }
            $again = Read-TuiMenu -Title 'Grafana check failed' -Options @(
                @{ Label = 'Try again'; Description = 'change the address, the account or the datasource name' },
                @{ Label = 'I will import the dashboards myself'; Description = 'the install goes on; the end of it says how' })
            if ($null -eq $again) { return $null }
            if ($again -eq 1) { $r.Remove('GrafanaToken'); $r.Remove('GrafanaCredential'); $r.Remove('GrafanaUrl'); $gi = 1 }
        }
        & $askLink
    }

    # ---- 6. summary
    $rows = [ordered]@{ 'Action' = $opts[$i].Label }
    if ($r.InfluxUrl) { $rows['InfluxDB'] = "$($r.InfluxUrl) (v$($r.InfluxVersion)), $(if ($r.InfluxVersion -eq '2') { 'bucket' } else { 'database' }) '$($r.Database)'" }
    if ($r.Username -and $r.InfluxVersion -eq '1') { $rows['User'] = $r.Username + $(if ($r.Password) { ' (password given)' } else { ' (no password / re-use)' }) }
    if ($r.Local) { $rows['Keep data'] = $(if ($r.RetentionDays) { "$($r.RetentionDays) days" } else { 'forever' }); $rows['Grafana on LAN'] = [bool]$r.GrafanaLan; $rows['Grafana sign-in'] = $(if ($r.GrafanaAnonymous) { 'not needed (read-only viewers)' } else { 'required (user name: admin)' }) }
    if ($r.SensorSource) { $rows['Sensors from'] = $(if ($r.SensorSource -eq 'lhm') { 'LibreHardwareMonitor (can show fewer sensors than HWiNFO)' } else { 'HWiNFO' }) }
    $rows['Options'] = (@($optList | Where-Object { if ($_.Key -eq 'StayPaused') { -not $r.ResumeAfterRestart } else { $r[$_.Key] } } | ForEach-Object { $_.Label }) -join ', '); if (-not $rows['Options']) { $rows['Options'] = 'none' }
    $rows['Dashboards'] = if ($chosen.Count) { @($kinds | Where-Object { $chosen -contains $_.Key } | ForEach-Object { $_.Label + $(if ($_.Key -eq 'Case') { " ($($r.CaseDisplay))" }) }) -join ', ' } else { 'none: readings go to InfluxDB only' }
    if ($r.GrafanaUrl) { $rows['Grafana'] = $r.GrafanaUrl }
    Show-TuiSummary 'Summary' $rows
    $next = Read-TuiMenu -Title 'Ready' -Options @(
        @{ Label = $(if ($mode -eq 'generate') { 'Generate the files' } elseif ($changing) { 'Apply the changes' } else { 'Install' }); Description = '' },
        @{ Label = 'Only show what would be done'; Description = 'same as -WhatIf' },
        @{ Label = 'Cancel'; Description = 'nothing is changed' })
    if ($null -eq $next -or $next -eq 2) { return $null }
    if ($next -eq 1) { $r.WhatIfPlan = $true }
    $r
}
