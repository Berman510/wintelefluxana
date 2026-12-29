# The 2.0 app package (wintelefluxana.exe): which one an install takes, trusts, keeps or refuses (AppInstall.psm1), and
# replacing or removing it while its tray runs. Temporary folders and stand-in programs only: nothing is installed.
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\AppInstall.psm1') -Force
    $script:none = [pscustomobject]@{ Pinned = @(); Publisher = $null; PublisherEku = $null; OtherPublishers = @() }
    function New-Record([string]$Folder, [string]$Trust = 'untrusted') {
        # An install manifest that records the app in -Folder.
        [pscustomobject]@{ settings = [pscustomobject]@{ app = [pscustomobject]@{ path = $Folder; version = '1.13.0'; commit = 'v1'; manifestSha256 = (Get-TestManifestSha256 $Folder app); trust = $Trust } } }
    }
    function New-Folder { $script:setup = New-TestDirectory 'app-setup'; $script:root = New-TestDirectory 'app-root'; $script:app = Join-Path $script:root 'app' }
    function Remove-Folder { Remove-Item -LiteralPath $script:setup, $script:root -Recurse -Force -ErrorAction SilentlyContinue }
    function Get-Plan([hashtable]$More = @{}) { Get-AppPlan -SetupFolder $script:setup -InstallRoot $script:root -Policy $script:none @More }
}
BeforeDiscovery { $script:isAdminDiscovery = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
Describe 'The app package: the collector''s rules, for its own names' {
    BeforeEach { New-Folder }
    AfterEach { Remove-Folder }
    It 'is not taken for a collector, nor a collector for an app' {
        $a = New-TestCollectorPackage -Dir (Join-Path $script:setup 'app') -Kind app
        Test-CollectorPackage -Path $a -Kind app | Should -BeNullOrEmpty
        Test-CollectorPackage -Path $a | Should -BeLike '*collector-manifest.json is missing*'
        $c = New-TestCollectorPackage -Dir (Join-Path $script:setup 'collector')
        Test-CollectorPackage -Path $c -Kind app | Should -Be 'app-manifest.json is missing (the folder is not an app package)'
        Copy-Item (Join-Path $c 'collector-manifest.json') (Join-Path $c 'app-manifest.json')
        Test-CollectorPackage -Path $c -Kind app | Should -BeLike "app manifest name 'wtf-collector' (expected wtf-app)*"
    }
    It 'refuses a changed, added or missing file' {
        $a = New-TestCollectorPackage -Dir (Join-Path $script:setup 'app') -Kind app
        [IO.File]::WriteAllText("$a\wintelefluxana.exe", 'exe v9')
        (Confirm-CollectorPackage -Path $a -Kind app -Policy $script:none -AllowUntrusted).Problem | Should -BeLike "*'wintelefluxana.exe' does not match its SHA-256*"
        $a = New-TestCollectorPackage -Dir (Join-Path $script:setup 'app') -Kind app
        [IO.File]::WriteAllText("$a\version.dll", 'x')
        Test-CollectorPackage -Path $a -Kind app | Should -BeLike '*the app folder holds 1 file(s) the manifest does not list (version.dll)*'
        Remove-Item "$a\version.dll", "$a\lib\Helper.dll"
        Test-CollectorPackage -Path $a -Kind app | Should -Not -BeNullOrEmpty
    }
    It 'needs a pin, a signature by the project or the opt-in' {
        $a = New-TestCollectorPackage -Dir (Join-Path $script:setup 'app') -Kind app
        (Confirm-CollectorPackage -Path $a -Kind app).Problem | Should -BeLike 'it is not an app release this installer trusts: the SHA-256 of its app-manifest.json*not a signed build*installs only with -AllowUntrustedApp.'
        (Confirm-CollectorPackage -Path $a -Kind app -AllowUntrusted).Trust | Should -Be 'untrusted'
        $pin = [pscustomobject]@{ Pinned = @([pscustomobject]@{ manifestSha256 = (Get-TestManifestSha256 $a app) }); Publisher = $null; OtherPublishers = @() }
        (Confirm-CollectorPackage -Path $a -Kind app -Policy $pin).Trust | Should -Be 'pinned'
    }
    It 'dependencies.json: the app has its own pins, and the project''s one signing identity' {
        $app = Get-CollectorTrustPolicy -Kind app; $collector = Get-CollectorTrustPolicy
        $app.Publisher | Should -Not -BeNullOrEmpty
        $app.Publisher | Should -Be $collector.Publisher
        $app.PublisherEku | Should -Be $collector.PublisherEku
        $f = Join-Path $script:setup 'deps.json'
        [IO.File]::WriteAllText($f, (@{ collector = @{ pinned = @(@{ version = 'c'; manifestSha256 = 'a' * 64 }); signature = @{ publisher = 'P'; publisherEku = '1.2'; otherPublishers = @() } }; app = @{ pinned = @(@{ version = 'a'; manifestSha256 = 'b' * 64 }) } } | ConvertTo-Json -Depth 5))
        (Get-CollectorTrustPolicy -Path $f -Kind app).Pinned.manifestSha256 | Should -Be ('b' * 64)      # a collector pin does not pin an app
        (Get-CollectorTrustPolicy -Path $f).Pinned.manifestSha256 | Should -Be ('a' * 64)
    }
    It 'the project''s own code next to the executable must be signed by the project, not by another accepted publisher' {
        $policy = [pscustomobject]@{ Pinned = @(); Publisher = 'Wtfa Test'; PublisherEku = '1.3.6.1.4.1.311.97.11.22.33.44'; OtherPublishers = @('Other Test') }
        Mock Get-AuthenticodeSignature -ModuleName Wtf.Common { [pscustomobject]@{ Status = 'Valid'; SignerCertificate = [pscustomobject]@{ Subject = $(if ($LiteralPath -like '*.exe') { 'CN=Wtfa Test' } else { 'CN=Other Test' }) } } }
        Mock Test-CollectorSigner -ModuleName Wtf.Common { $Certificate.Subject -eq "CN=$Publisher" }
        Mock Test-CertificateSubjectName -ModuleName Wtf.Common { $true }
        foreach ($dll in 'Wtf.Tray.dll', 'wintelefluxana.dll') {
            $a = New-TestCollectorPackage -Dir (New-TestDirectory 'own-code') -Kind app -ExtraFile @{ $dll = 'x' }
            (Confirm-CollectorPackage -Path $a -Kind app -Policy $policy).Problem | Should -BeLike "*'$dll'*signed by*" -Because $dll
        }
    }
}

Describe 'Which app an install uses (Get-AppPlan)' {
    BeforeEach { New-Folder }
    AfterEach { Remove-Folder }
    It 'no package and nothing installed: the PowerShell tray, without a word' {
        $p = Get-Plan
        $p.Action | Should -Be 'none'; $p.Problem | Should -BeNullOrEmpty; @($p.Warnings).Count | Should -Be 0
    }
    It 'the app''s source code in a repository checkout (src\app) is not a package' {
        [void][IO.Directory]::CreateDirectory("$script:setup\app\Wtf.App"); [IO.File]::WriteAllText("$script:setup\app\Wtf.slnx", 'x')
        Find-SetupPackage -SetupFolder $script:setup -Kind app | Should -Be ''
        (Get-Plan).Action | Should -Be 'none'
        Find-SetupPackage -SetupFolder (Join-Path $script:Repo 'src') -Kind app | Should -Be ''
    }
    It 'app\ of the setup folder is found, and refused when nothing vouches for it' {
        $null = New-TestCollectorPackage -Dir "$script:setup\app" -Kind app
        $p = Get-Plan
        $p.Action | Should -Be 'none'
        $p.Problem | Should -BeLike "The app package in '$script:setup\app' was not accepted: it is not an app release this installer trusts*"
    }
    It 'app\ of the setup folder with a damaged package is refused, never skipped' {
        $null = New-TestCollectorPackage -Dir "$script:setup\app" -Kind app
        Remove-Item "$script:setup\app\app-manifest.json"
        (Get-Plan @{ AllowUntrusted = $true }).Problem | Should -BeLike '*app-manifest.json is missing*'
    }
    It 'a development build is installed with the opt-in, and warned about' {
        $null = New-TestCollectorPackage -Dir "$script:setup\app" -Kind app
        $p = Get-Plan @{ AllowUntrusted = $true }
        $p.Problem | Should -BeNullOrEmpty; $p.Action | Should -Be 'install'; $p.Source | Should -Be "$script:setup\app"
        $p.Check.Trust | Should -Be 'untrusted'; "$($p.Warnings)" | Should -BeLike '*development build*-AllowUntrustedApp*'
        $p.Executable | Should -Be "$script:app\wintelefluxana.exe"
    }
    It '-AppDir goes before app\ of the setup folder' {
        $null = New-TestCollectorPackage -Dir "$script:setup\app" -Kind app
        $given = New-TestCollectorPackage -Dir "$script:setup\given" -Kind app -Tag 'given'
        (Get-Plan @{ AllowUntrusted = $true; AppDir = $given }).Check.Manifest.commit | Should -Be 'given'
    }
    It 'the same package as installed: kept, with the trust it has, and no opt-in asked for again' {
        $null = New-TestCollectorPackage -Dir "$script:setup\app" -Kind app; $null = New-TestCollectorPackage -Dir $script:app -Kind app
        $p = Get-Plan @{ Manifest = (New-Record $script:app) }
        $p.Problem | Should -BeNullOrEmpty; $p.Action | Should -Be 'keep'; $p.Check.Trust | Should -Be 'untrusted'
        @($p.Warnings).Count | Should -Be 0
    }
    It 'another package than the installed one needs the opt-in again' {
        $null = New-TestCollectorPackage -Dir "$script:setup\app" -Kind app -Tag 'v2'; $null = New-TestCollectorPackage -Dir $script:app -Kind app
        (Get-Plan @{ Manifest = (New-Record $script:app) }).Problem | Should -BeLike '*not an app release this installer trusts*'
        (Get-Plan @{ Manifest = (New-Record $script:app); AllowUntrusted = $true }).Action | Should -Be 'install'
    }
    It 'a damaged installed app is replaced from the setup folder that has the recorded package' {
        $null = New-TestCollectorPackage -Dir "$script:setup\app" -Kind app; $null = New-TestCollectorPackage -Dir $script:app -Kind app
        $m = New-Record $script:app
        [IO.File]::WriteAllText("$script:app\wintelefluxana.exe", 'exe xx')
        $p = Get-Plan @{ Manifest = $m }
        $p.Problem | Should -BeNullOrEmpty; $p.Action | Should -Be 'install'
    }
    It 'without a package: an intact, recorded app is kept; a damaged or missing one is not used, and said so' {
        $null = New-TestCollectorPackage -Dir $script:app -Kind app; $m = New-Record $script:app
        (Get-Plan @{ Manifest = $m }).Action | Should -Be 'keep'
        [IO.File]::WriteAllText("$script:app\wintelefluxana.exe", 'exe xx')
        $p = Get-Plan @{ Manifest = $m }
        $p.Action | Should -Be 'none'; $p.Problem | Should -BeNullOrEmpty; "$($p.Warnings)" | Should -BeLike '*is not used*PowerShell tray*'
        $p.Recorded | Should -Not -BeNullOrEmpty                       # stays recorded, so uninstall removes it
        Remove-Item -LiteralPath $script:app -Recurse
        "$((Get-Plan @{ Manifest = $m }).Warnings)" | Should -BeLike '*is missing from*'
    }
    It 'an app folder nobody recorded is not used, and one that is not ours is never replaced' {
        $null = New-TestCollectorPackage -Dir $script:app -Kind app
        (Get-Plan).Action | Should -Be 'none'
        Remove-Item -LiteralPath $script:app -Recurse; [void][IO.Directory]::CreateDirectory($script:app); [IO.File]::WriteAllText("$script:app\theirs.txt", 'x')
        $null = New-TestCollectorPackage -Dir "$script:setup\app" -Kind app
        (Get-Plan @{ AllowUntrusted = $true }).Problem | Should -BeLike '*exists and is not an app wintelefluxana installed*'
    }
    It '-AppDir naming an app folder in place that nobody recorded is checked and installed, not passed over in silence' {
        $null = New-TestCollectorPackage -Dir $script:app -Kind app
        (Get-Plan @{ AppDir = $script:app }).Problem | Should -BeLike '*not an app release this installer trusts*'
        $p = Get-Plan @{ AppDir = $script:app; AllowUntrusted = $true }
        $p.Problem | Should -BeNullOrEmpty; $p.Action | Should -Be 'install'
        (Get-Plan @{ AppDir = $script:app; Manifest = (New-Record $script:app) }).Action | Should -Be 'keep'
    }
    It 'an app moved aside by an unfinished install is the installed one' {
        $null = New-TestCollectorPackage -Dir "$script:app.previous" -Kind app
        $m = [pscustomobject]@{ settings = [pscustomobject]@{ app = [pscustomobject]@{ path = $script:app; manifestSha256 = (Get-TestManifestSha256 "$script:app.previous" app); trust = 'untrusted' } } }
        $p = Get-Plan @{ Manifest = $m }
        $p.Recovery.Action | Should -Be 'restore-previous'; $p.Action | Should -Be 'keep'
    }
    It '-AllowUntrustedApp without any app package is a mistake, not ignored' { (Get-Plan @{ AllowUntrusted = $true }).Problem | Should -BeLike '-AllowUntrustedApp applies only to an app package*' }
}

Describe 'The collector that came with the setup folder' {
    BeforeEach { New-Folder }
    AfterEach { Remove-Folder }
    It 'is not installed again when it is the installed one, and is when it differs or the installed one is damaged' {
        $inst = Join-Path $script:root 'telegraf'
        $offer = New-TestCollectorPackage -Dir "$script:setup\collector"
        Find-SetupPackage -SetupFolder $script:setup -Kind collector | Should -Be $offer
        $null = New-TestCollectorPackage -Dir "$inst\collector"
        $rec = [pscustomobject]@{ manifestSha256 = (Get-TestManifestSha256 $offer) }
        Test-SamePackageInstalled -Package $offer -InstallDir $inst -Recorded $rec -Kind collector | Should -BeTrue
        Test-SamePackageInstalled -Package $offer -InstallDir $inst -Recorded $null -Kind collector | Should -BeFalse
        [IO.File]::WriteAllText("$inst\collector\Wtf.Collector.exe", 'exe xx')
        Test-SamePackageInstalled -Package $offer -InstallDir $inst -Recorded $rec -Kind collector | Should -BeFalse
    }
}

Describe 'Replacing the app while its tray runs' {
    BeforeEach {
        New-Folder
        $script:started = @()
        $script:run = { param($Dir, $Command) $p = Start-Process -FilePath (Join-Path $Dir 'wintelefluxana.exe') -ArgumentList $Command -WorkingDirectory $env:SystemRoot -PassThru; $script:started += $p; $until = [DateTime]::UtcNow.AddSeconds(20); while (-not @(Get-AppProcess -AppDir $Dir | Where-Object Id -eq $p.Id).Count -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 200 }; Start-Sleep -Milliseconds 500; $p }
    }
    AfterEach { foreach ($p in $script:started) { if (-not $p.HasExited) { $p.Kill(); $p.WaitForExit(5000) } }; Remove-Folder }
    It 'the tray is ended, the new app takes its place, and a rollback brings the previous one back' {
        $null = New-AppDouble -Dir $script:app; $old = Get-TestManifestSha256 $script:app app
        $staged = New-AppDouble -Dir "$script:root\app.staging-test" -Tag 'v2'
        $tray = & $script:run $script:app 'tray'
        { [IO.Directory]::Move($script:app, "$script:root\moved") } | Should -Throw      # why it has to be ended
        Stop-TrayProcess -AppDir $script:app | Should -Be 1
        $tray.HasExited | Should -BeTrue
        $step = Update-CollectorFolder -Kind app -InstallDir $script:root -Staged $staged -RecordedSha256 $old
        $step.State | Should -Be 'replaced'
        (Read-CollectorManifest -Path $script:app -Kind app).commit | Should -Be 'v2'
        $new = & $script:run $script:app 'tray'                                           # a sign-in during the install
        Stop-TrayProcess -AppDir $script:app | Should -Be 1
        $new.HasExited | Should -BeTrue
        Undo-CollectorUpdate -Step $step
        Get-TestManifestSha256 $script:app app | Should -Be $old
        Test-Path "$script:app.previous" | Should -BeFalse
    }
    It 'a kept app can be checked and copied while its tray runs' {
        $null = New-AppDouble -Dir $script:app
        $null = & $script:run $script:app 'tray'
        Test-CollectorPackage -Path $script:app -Kind app | Should -BeNullOrEmpty
        $to = Join-Path $script:setup 'copy'; [void][IO.Directory]::CreateDirectory($to)
        $null = Copy-CollectorPackage -Source $script:app -Destination $to -Kind app
        Get-TestManifestSha256 $to app | Should -Be (Get-TestManifestSha256 $script:app app)
    }
    It 'after the commit the previous app is deleted' {
        $null = New-TestCollectorPackage -Dir $script:app -Kind app
        $step = Update-CollectorFolder -Kind app -InstallDir $script:root -Staged (New-TestCollectorPackage -Dir "$script:root\app.staging-test" -Kind app -Tag 'v2')
        Complete-CollectorUpdate -Step $step
        @(Get-ChildItem $script:root | ForEach-Object Name) | Should -Be @('app')
    }
    It 'a <_> window is not ended by an upgrade, which says to close it; uninstalling ends it' -ForEach 'setup', 'settings' {
        $null = New-AppDouble -Dir $script:app
        $setup = & $script:run $script:app $_
        Stop-TrayProcess -AppDir $script:app | Should -Be 0
        $setup.HasExited | Should -BeFalse
        Get-OpenSetupProblem -Folder $script:app | Should -BeLike '*setup window is open*close it*'
        Get-OpenSetupProblem -Folder $script:setup, '' | Should -BeNullOrEmpty
        Stop-TrayProcess -AppDir $script:setup, $script:app -SetupToo | Should -Be 1
        Get-OpenSetupProblem -Folder $script:app | Should -BeNullOrEmpty
        Remove-SafePath -Path $script:app -Under @($script:root)
        Test-Path $script:app | Should -BeFalse
    }
    It 'the settings window, from the installed setup folder, is not in the way of its own install' -Skip:(-not $isAdminDiscovery) {
        $home2 = Join-Path $script:root 'setup'
        $null = New-AppDouble -Dir $script:app; [void][IO.Directory]::CreateDirectory($home2)
        Copy-Item -LiteralPath $script:app -Destination $home2 -Recurse
        foreach ($f in 'install.ps1', 'VERSION') { [IO.File]::WriteAllText("$home2\$f", 'x') }
        $window = & $script:run "$home2\app" 'settings'
        $plan = Get-AppPlan -SetupFolder $home2 -InstallRoot $script:root -Policy $script:none -Manifest (New-Record $script:app)
        $plan.Problem | Should -BeNullOrEmpty -Because 'a development build installed before is not asked about again'
        $folders = @(Get-AppReplacedFolder -Plan $plan -SetupFolder $home2 -InstallRoot $script:root -RefreshesSetup)
        $folders.Count | Should -Be 0
        Get-OpenSetupProblem -Folder $folders | Should -BeNullOrEmpty
        (Update-SetupFolder -Source $home2 -InstallRoot $script:root -App $script:app).Changed | Should -BeFalse
        # A damaged installed app is replaced under that window, which runs from the other copy.
        [IO.File]::WriteAllText("$script:app\lib\Helper.dll", 'damaged')
        $plan = Get-AppPlan -SetupFolder $home2 -InstallRoot $script:root -Policy $script:none -Manifest (New-Record $script:app)
        $plan.Action | Should -Be 'install'
        $folders = @(Get-AppReplacedFolder -Plan $plan -SetupFolder $home2 -InstallRoot $script:root -RefreshesSetup)
        $folders | Should -Be @($script:app)
        Get-OpenSetupProblem -Folder $folders | Should -BeNullOrEmpty
        $window.HasExited | Should -BeFalse
    }
    It 'a setup window from either installed folder is in the way of an install from a download' {
        $home2 = Join-Path $script:root 'setup'
        $null = New-TestCollectorPackage -Dir "$script:setup\app" -Kind app
        $plan = Get-AppPlan -SetupFolder $script:setup -InstallRoot $script:root -Policy $script:none -AllowUntrusted
        @(Get-AppReplacedFolder -Plan $plan -SetupFolder $script:setup -InstallRoot $script:root) | Should -Be @($script:app)
        $folders = @(Get-AppReplacedFolder -Plan $plan -SetupFolder $script:setup -InstallRoot $script:root -RefreshesSetup)
        $folders | Should -Be @($script:app, "$home2\app")
        $null = New-AppDouble -Dir "$home2\app"
        $null = & $script:run "$home2\app" 'setup'
        Get-OpenSetupProblem -Folder $folders | Should -BeLike '*setup window is open*'
    }
    It 'a program of the same name elsewhere is left alone' {
        $null = New-AppDouble -Dir $script:app; $other = New-AppDouble -Dir "$script:setup\app"
        $p = & $script:run $other 'tray'
        Stop-TrayProcess -AppDir $script:app -SetupToo | Should -Be 0
        $p.HasExited | Should -BeFalse
    }
    It 'tells the tray from setup by the first argument, whatever the path looks like' {
        foreach ($c in @(@('"C:\Program Files\x tray\app\wintelefluxana.exe" tray', $true), @('C:\pf\app\wintelefluxana.exe tray', $true), @('"C:\pf\app\wintelefluxana.exe"  tray --x', $true),
                @('"C:\Program Files\x tray\app\wintelefluxana.exe" setup', $false), @('"C:\pf\app\wintelefluxana.exe"', $false), @('"C:\pf\app\wintelefluxana.exe" setup --setup-dir "C:\my tray"', $false), @('"C:\pf\app\wintelefluxana.exe" setup tray', $false),
                @('"C:\pf\app\wintelefluxana.exe" settings', $false), @('"C:\pf\app\wintelefluxana.exe" settings --setup-dir "C:\my tray"', $false))) {
            $script:line = $c[0]
            Mock Get-CimInstance -ModuleName Wtf.Common { [pscustomobject]@{ ProcessId = 1; ExecutablePath = 'C:\pf\app\wintelefluxana.exe'; CommandLine = $script:line } }
            (Get-AppProcess -AppDir 'C:\pf\app').Tray | Should -Be $c[1] -Because $c[0]
        }
    }
}

Describe 'Staging of the app' {
    BeforeEach { New-Folder }
    AfterEach { Remove-Folder }
    It 'has its own folder name, and only its own leftovers are deleted' {
        $d = New-CollectorStagingDirectory -InstallRoot $script:root -SkipAcl -Kind app
        Split-Path -Leaf $d | Should -Match '^app\.staging-[0-9a-f]{32}$'
        $c = Join-Path $script:root ('collector.staging-' + 'a' * 32); [void][IO.Directory]::CreateDirectory($c)
        @(Remove-CollectorStagingLeftover -InstallRoot $script:root -Kind app) | Should -Be @($d)
        Test-Path $c | Should -BeTrue
    }
}

Describe 'The app in install.ps1 and uninstall.ps1' {
    BeforeAll {
        $script:install = [IO.File]::ReadAllText((Join-Path $script:Repo 'src\install.ps1')); $script:uninstall = [IO.File]::ReadAllText((Join-Path $script:Repo 'src\uninstall.ps1'))
        function Get-At([string]$Text) { $i = $script:install.IndexOf($Text); $i | Should -BeGreaterThan 0 -Because "install.ps1 has: $Text"; $script:install.LastIndexOf($Text) | Should -Be $i -Because "only once: $Text"; $i }
    }
    It 'is refused or staged before the transaction, moved inside it, undone by the rollback and completed after the commit' {
        $order = @('$appPlan = Get-AppPlan', 'New-CollectorStagingDirectory -InstallRoot $InstallRoot -Kind app', "Confirm-CollectorPackage -Path `$appStaged", '# ========================================================== transaction',
            'Update-CollectorFolder -InstallDir $InstallRoot -Staged $appStaged', '$transaction.Committed = $true', 'Complete-CollectorUpdate -Step $transaction.App', "'==> Rolling back' ", 'Undo-CollectorUpdate -Step $transaction.App') | ForEach-Object { Get-At $_ }
        ($order | Sort-Object) -join ',' | Should -Be ($order -join ',')
    }
    It 'the tray folder gets every script the tray and its scripts use' {
        $list = [regex]::Match($script:install, '(?m)^\s*\$trayScripts = (.+)$').Groups[1].Value
        $installed = @([regex]::Matches($list, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value })
        $installed.Count | Should -BeGreaterThan 5
        $scripts = Join-Path $script:Repo 'src\scripts'
        $used = foreach ($f in $installed) { [regex]::Matches([IO.File]::ReadAllText((Join-Path $scripts $f)), "\`$PSScriptRoot\)?[ \\]+'?([A-Za-z.\-]+\.psm?1)") | ForEach-Object { $_.Groups[1].Value } }
        # The app names its scripts in one file.
        $app = @([regex]::Matches([IO.File]::ReadAllText((Join-Path $script:Repo 'src\app\Wtf.Tray\LaunchCommand.cs')), 'trayFolder, "([^"]+\.ps1)"') | ForEach-Object { $_.Groups[1].Value })
        $app.Count | Should -Be 3
        foreach ($f in @($used) + $app | Sort-Object -Unique) { $installed | Should -Contain $f }
    }
    It 'the app starts from the startup items; only the PowerShell tray has a task, and only that is recorded' {
        $script:install | Should -Match "(?s)if \(\`$appPlan\.Action -ne 'none'\) \{\s+# The app starts from the PC's startup entry.*?Unregister-ScheduledTask -TaskName \`$TrayTask.*?\} else \{.*?New-ScheduledTaskAction -Execute \`$conhost.*?Register-ScheduledTask -TaskName \`$TrayTask -InputObject"
        $script:install | Should -Not -Match 'New-ScheduledTaskAction -Execute \$appPlan'
        $null = Get-At "if (`$Tray -and `$appPlan.Action -eq 'none') { `$tasks = @(`$tasks) + `$TrayTask }"
    }
    It 'what starts the app is kept for the rollback before it is changed, and put back before the previous tray starts' {
        $order = @('# ========================================================== transaction', 'TraySessions = @(Get-TrayProcess', '$transaction.TrayTaskTouched = $true; Unregister-ScheduledTask', '$now = Get-StartupState', 'Set-StartupEntry -Executable $appPlan.Executable',
            'Set-StartMenuEntry -Path $menuPath', '$transaction.Committed = $true', "'==> Rolling back' ", 'Register-ScheduledTask -TaskName $TrayTask -Xml', 'Restore-StartupState -State $transaction.Startup',
            'Restore-StartMenuEntry -Path $menuPath -Entry $transaction.StartMenu.Was', '-SessionId $transaction.TraySessions) -Startup $(', '$who = @{ SessionId = $transaction.TraySessions') | ForEach-Object { Get-At $_ }
        ($order | Sort-Object) -join ',' | Should -Be ($order -join ',')
        $script:install | Should -Match '\$transaction\.Startup = \$now\s+Set-StartupEntry'; $script:install | Should -Match '\$transaction\.Startup = \$now\s+Remove-StartupEntry'
        $script:install | Should -Match '\$transaction\.StartMenu = @\{ Was = \$menuNow \}\s+Set-StartMenuEntry'
    }
    It 'never says that a tray was started without having looked' {
        $script:install | Should -Not -Match 'Tray started|Start-ScheduledTask'
        [regex]::Matches($script:install, 'Get-TrayStartText -Result').Count | Should -Be 2 -Because 'after the commit and after a rollback'
    }
    It 'what is turned off is in the transaction: backed up with the other files, written before the service starts, made administrators-only' {
        $order = @('$targetFiles += (Join-Path $DataDir ''hardware-profile-1.x.json''), (Join-Path $DataDir ''collector-profile.json''), $installedChoices, $installedCatalog', '$existingFiles = @(', 'Write-SensorChoice -Path $installedChoices -Choice $choices',
            '@(if ($SensorSource) { $installedChoices })', 'Copy-Item -LiteralPath $dashArgs.CatalogPath $installedCatalog -Force', 'Protect-ServiceFile -Path $installedCatalog', 'Start-Service -Name $ServiceName -ErrorAction Stop', '$transaction.Committed = $true') | ForEach-Object { Get-At $_ }
        ($order | Sort-Object) -join ',' | Should -Be ($order -join ',')
    }
    It 'choices that leave nothing, and a collector from before the choices, are refused before the transaction and the local InfluxDB' {
        $stack = Get-At '# ============================================================== local stack'
        foreach ($t in 'Get-CollectorChoiceProblem -Directory', 'Get-SensorChoiceProblem -SensorProfile $known') { Get-At $t | Should -BeLessThan $stack }
    }
    It 'the setup folder for Settings gets the installed app, after it is in place' {
        $put = Get-At "Update-SetupFolder -Source `$PSScriptRoot -InstallRoot `$InstallRoot -DataRoot `$DataRoot -App `$(if (`$appPlan.Action -ne 'none') { `$appPlan.Directory })"
        $put | Should -BeGreaterThan (Get-At 'Update-CollectorFolder -InstallDir $InstallRoot -Staged $appStaged')
    }
    It 'the task that starts the app is one uninstall takes for ours' {
        Import-Module (Join-Path $script:Repo 'src\scripts\Uninstall.psm1') -Force
        $task = [pscustomobject]@{ Actions = @([pscustomobject]@{ Execute = 'C:\pf\app\wintelefluxana.exe'; Arguments = 'tray' }) }
        Get-TaskOwnershipProblem -Name 'wintelefluxana-tray' -Roots @('C:\pf') -Task $task | Should -Be ''
        Get-TaskOwnershipProblem -Name 'wintelefluxana-tray' -Roots @('C:\other') -Task $task | Should -Not -BeNullOrEmpty
    }
    It 'uninstall ends the app''s programs before it deletes the folder' {
        $stop = $script:uninstall.IndexOf('-SetupToo'); $delete = $script:uninstall.IndexOf('Remove-Folder $appDir')
        $stop | Should -BeGreaterThan 0; $delete | Should -BeGreaterThan $stop
        # What would start it again goes first.
        $script:uninstall.IndexOf('Remove-StartupEntry') | Should -BeGreaterThan 0; $script:uninstall.IndexOf('Remove-StartupEntry') | Should -BeLessThan $stop
    }
}
