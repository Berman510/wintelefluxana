# The Windows Installer package (msi/, tools/Build-Msi.ps1): the product code of a version, what its scripts decide,
# and the tables of a really built package. Nothing here installs, removes or elevates anything: the scripts run
# against stand-ins in a temporary folder, and the package is only read.
BeforeDiscovery {
    # The table tests build a package, which needs the .NET SDK (WiX is restored by the build). CI must run them:
    # there a missing SDK fails instead of skipping.
    $script:CanBuild = $env:GITHUB_ACTIONS -eq 'true' -or [bool](Get-Command dotnet -ErrorAction SilentlyContinue)
    $script:Elevated = @([Security.Principal.WindowsIdentity]::GetCurrent().Groups | ForEach-Object { $_.Value }) -contains 'S-1-5-32-544'
}
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $script:Repo 'tools\Msi.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\Uninstall.psm1') -Force
    Import-Module (Join-Path $script:Repo 'msi\scripts\PackageActions.psm1') -Force
    $script:WinPs = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
    $script:Utf8 = New-Object Text.UTF8Encoding $false
    $script:StandIns = New-Object System.Collections.Generic.List[string]

    function New-StandInPackage {
        <#
        A folder laid out like an installed package: the package's scripts under test with the engine's own Wtf.Common
        and Uninstall modules, in which only what would reach this PC (the install record's place, the package record,
        the services, the trust check, the public write) is replaced; uninstall.ps1 is a stand-in that notes its call.
        #>
        param([string[]]$Scripts, [switch]$NotInFolder, [string]$Version = '99.0.2')
        $base = New-TestDirectory 'wtf msi'; $script:StandIns.Add($base)
        $root = Join-Path $base 'package folder'      # with spaces, like C:\Program Files
        foreach ($d in 'msi', 'scripts') { [void][IO.Directory]::CreateDirectory((Join-Path $root $d)) }
        foreach ($s in $Scripts) { Copy-Item -LiteralPath (Join-Path $script:Repo "msi\scripts\$s") -Destination (Join-Path $root 'msi') }
        [IO.File]::WriteAllText((Join-Path $root 'VERSION'), "$Version`n", $script:Utf8)
        $replace = {
            param([string]$module, [string[]]$lines)
            $text = [IO.File]::ReadAllText((Join-Path $script:Repo "src\scripts\$module"))
            $at = $text.LastIndexOf('Export-ModuleMember')
            [IO.File]::WriteAllText((Join-Path $root "scripts\$module"), $text.Substring(0, $at) + ($lines -join "`n") + "`n" + $text.Substring($at), (New-Object Text.UTF8Encoding $true))
        }
        & $replace 'Wtf.Common.psm1' @(
            'function Get-WtfManifestPath { Join-Path (Split-Path -Parent $PSScriptRoot) ''data\install-manifest.json'' }'
            "function Get-WtfPackage { param(`$Folder) [pscustomobject]@{ IsPackage = `$true; InFolder = `$$(-not $NotInFolder); ProductCode = '{00000000-0000-4000-8000-000000000000}'; Problem = '' } }"
            'function Get-WtfCollectorService { $f = Join-Path (Split-Path -Parent $PSScriptRoot) ''services.json''; if (Test-Path $f) { @(Get-Content $f -Raw | ConvertFrom-Json) | ForEach-Object { $_ } } }'
            'function Write-PublicReadFile { param($Path, $Content) [IO.File]::WriteAllText($Path, $Content) }')
        & $replace 'Uninstall.psm1' @('function Get-ProtectedFileProblem { param($Path) if (Test-Path "$Path.untrusted") { "$Path can be changed by non-administrators" } else { '''' } }')
        [IO.File]::WriteAllText((Join-Path $root 'uninstall.ps1'), (@(
            'param([switch]$NonInteractive, [switch]$Interactive, [string]$DataRoot)'
            'if (-not $DataRoot) { $DataRoot = Join-Path $PSScriptRoot ''data'' }      # as the real one has a default'
            'Add-Content -LiteralPath (Join-Path $PSScriptRoot ''calls.txt'') "NonInteractive=$([bool]$NonInteractive) Interactive=$([bool]$Interactive) DataRoot=$DataRoot"'
            '$code = [int](Get-Content -LiteralPath (Join-Path $PSScriptRoot ''exit.txt''))'
            'if (-not $code) { Remove-Item -LiteralPath (Join-Path $DataRoot ''install-manifest.json'') }'
            'exit $code'
        ) -join "`n"), $script:Utf8)
        [IO.File]::WriteAllText((Join-Path $root 'exit.txt'), '0')
        $root
    }
    function Write-Record {
        <#
        An install manifest as install.ps1 writes it, in <Folder>. -FromPackage $null leaves the field out, as every
        release before the package did.
        #>
        param([string]$Folder, $FromPackage = $true, [string]$Version = '99.0.2', [hashtable]$Paths = @{}, [string]$Service = 'wintelefluxana-telegraf')
        [void][IO.Directory]::CreateDirectory($Folder)
        $m = New-WtfManifest -Paths $Paths -Services @([ordered]@{ name = $Service }) -InstalledFromPackage ([bool]$FromPackage)
        $m.version = $Version
        if ($null -eq $FromPackage) { $m.Remove('installedFromPackage') } else { $m.installedFromPackage = $FromPackage }
        $path = Join-Path $Folder 'install-manifest.json'
        [IO.File]::WriteAllText($path, ($m | ConvertTo-Json -Depth 10), $script:Utf8)
        $path
    }
    function New-ServiceEntry([string]$DataDir, [string]$Name = 'wintelefluxana-telegraf') {
        [void][IO.Directory]::CreateDirectory($DataDir)
        [IO.File]::WriteAllText((Join-Path $DataDir 'telegraf.conf'), "# telegraf.conf generated by wintelefluxana for a test`n")
        [pscustomobject]@{ Name = $Name; PathName = "`"C:\x\telegraf.exe`" --config `"$(Join-Path $DataDir 'telegraf.conf')`" --service-name $Name" }
    }
    function Get-Plan([object[]]$Records = @(), [string[]]$Unrecorded = @(), [string]$PackageVersion = '99.0.2') {
        Get-WtfPackageRemovalPlan -Found ([pscustomobject]@{ Records = $Records; Unrecorded = $Unrecorded }) -PackageVersion $PackageVersion
    }
    function Get-Record([string]$Path) { [pscustomobject]@{ ManifestPath = $Path; DataRoot = (Split-Path -Parent $Path); Manifest = (Read-WtfManifest -Path $Path); Problem = '' } }
    function Get-Call([string]$Root) { if (Test-Path -LiteralPath (Join-Path $Root 'calls.txt')) { @(Get-Content -LiteralPath (Join-Path $Root 'calls.txt')) } else { @() } }
    function Invoke-Script([string]$Path, [string[]]$Arguments = @()) {
        $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try { $out = & $script:WinPs -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Path @Arguments 2>&1 | ForEach-Object { "$_" }; $code = $LASTEXITCODE } finally { $ErrorActionPreference = $eap }
        [pscustomobject]@{ Code = $code; Output = ($out -join "`n") }
    }
}

AfterAll {
    foreach ($d in $script:StandIns) { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'The product code of a version' {
    # The expected values were computed independently: RFC 4122 version 5 of the version under the UpgradeCode.
    It 'is the name-based UUID of <version> under the upgrade code' -ForEach @(
        @{ version = '1.14.0'; code = '{C5B6DC7B-38AD-53B8-8A4A-3E09799FD1E1}' }
        @{ version = '99.0.1'; code = '{06D9822A-F375-5C87-BFEF-A11DC41F59CA}' }
        @{ version = '99.0.2'; code = '{DEC94C90-90B5-5FB0-8D22-C197AAFDA6B1}' }
    ) {
        Get-WtfMsiProductCode -Version $version | Should -BeExactly $code
        Get-WtfMsiProductCode -Version $version | Should -BeExactly $code -Because 'the same version is the same product'
    }
    It 'refuses what Windows Installer cannot compare: <version>' -ForEach @(
        @{ version = 'dev' }, @{ version = '1.14' }, @{ version = '1.14.0.1' }, @{ version = '256.0.0' }, @{ version = '1.256.0' }, @{ version = '1.0.65536' }, @{ version = '01.2.3' }
    ) { { Get-WtfMsiProductCode -Version $version } | Should -Throw '*not a version*' }
    It 'accepts the repository''s own version' {
        Test-WtfMsiVersion ([IO.File]::ReadAllText((Join-Path $script:Repo 'src\VERSION')).Trim()) | Should -BeTrue
    }
    It 'has one upgrade code, the one the package is built with' {
        $wxs = [IO.File]::ReadAllText((Join-Path $script:Repo 'msi\Package.wxs'))
        ([regex]::Match($wxs, 'UpgradeCode="(\{[0-9A-F-]{36}\})"').Groups[1].Value) | Should -BeExactly (Get-WtfMsiUpgradeCode)
        Get-WtfMsiUpgradeCode | Should -BeExactly '{F2930C99-528F-490B-9EB3-02D05D1E95F7}' -Because 'changing it would leave installed packages behind'
    }
}

Describe 'WiX is pinned' {
    BeforeAll { $script:proj = [IO.File]::ReadAllText((Join-Path $script:Repo 'msi\wintelefluxana.wixproj')) }
    It 'one exact version of the SDK and the extensions, restored in locked mode with their hashes' {
        $v = [regex]::Match($proj, 'Sdk="WixToolset\.Sdk/(7\.\d+\.\d+)"').Groups[1].Value
        $v | Should -Not -BeNullOrEmpty
        $lock = [IO.File]::ReadAllText((Join-Path $script:Repo 'msi\packages.lock.json')) | ConvertFrom-Json
        $deps = @($lock.dependencies.PSObject.Properties.Value.PSObject.Properties)
        $deps.Name | Sort-Object | Should -Be @('WixToolset.UI.wixext', 'WixToolset.Util.wixext')
        foreach ($d in $deps) {
            $proj | Should -Match "Include=`"$([regex]::Escape($d.Name))`" Version=`"\[$([regex]::Escape($v))\]`""
            $d.Value.resolved | Should -Be $v
            $d.Value.contentHash | Should -Not -BeNullOrEmpty
        }
        $proj | Should -Match '<RestoreLockedMode>true</RestoreLockedMode>'
        $proj | Should -Match '<TreatWarningsAsErrors>true</TreatWarningsAsErrors>'
        $proj | Should -Match '<AcceptEula>wix7</AcceptEula>'
        $proj | Should -Not -Match 'SuppressValidation|SuppressIces|NoWarn|SuppressSpecificWarnings'
    }
    It 'from nuget.org only' {
        [xml]$c = [IO.File]::ReadAllText((Join-Path $script:Repo 'msi\NuGet.config'))
        $c.configuration.packageSources.SelectSingleNode('clear') | Should -Not -BeNullOrEmpty
        @($c.configuration.packageSources.add.value) | Should -Be @('https://api.nuget.org/v3/index.json')
    }
}

Describe 'What may be packaged' {
    BeforeEach {
        $script:p = Join-Path (New-TestDirectory 'payload') 'p'
        foreach ($d in 'scripts', 'msi') { [void][IO.Directory]::CreateDirectory((Join-Path $p $d)) }
        foreach ($f in 'install.ps1', 'uninstall.ps1', 'dependencies.json', 'LICENSE', 'THIRD-PARTY-NOTICES.txt', 'scripts\Wtf.Common.psm1', 'scripts\Invoke-TrayAction.ps1',
                       'msi\PackageActions.psm1', 'msi\Open-Setup.ps1', 'msi\Remove-Package.ps1', 'msi\Remove-Collector.ps1') { Set-Content -LiteralPath (Join-Path $p $f) -Value '#' }
        Set-Content -LiteralPath (Join-Path $p 'VERSION') -Value '1.14.0'
    }
    AfterEach { Remove-Item -LiteralPath (Split-Path -Parent $p) -Recurse -Force }
    It 'a complete folder of its version' { Get-WtfMsiPayloadProblem -Path $p -Version 1.14.0 | Should -Be '' }
    It 'not with another VERSION than the package''s' { Get-WtfMsiPayloadProblem -Path $p -Version 1.14.1 | Should -Match "VERSION file says '1\.14\.0'" }
    It 'not without <file>' -ForEach @(@{ file = 'uninstall.ps1' }, @{ file = 'THIRD-PARTY-NOTICES.txt' }, @{ file = 'msi\Remove-Collector.ps1' }, @{ file = 'msi\Remove-Package.ps1' }, @{ file = 'VERSION' }) {
        Remove-Item -LiteralPath (Join-Path $p $file)
        Get-WtfMsiPayloadProblem -Path $p -Version 1.14.0 | Should -Be "$file is missing"
    }
    It 'with an intact <kind> of its version, and not with a damaged one or another version' -ForEach @(@{ kind = 'app' }, @{ kind = 'collector' }) {
        $dir = New-TestCollectorPackage -Dir (Join-Path $p $kind) -Kind $kind                 # says it is 1.13.0
        Get-WtfMsiPayloadProblem -Path $p -Version 1.14.0 | Should -Be "its $kind is version 1.13.0, not 1.14.0"
        Set-Content -LiteralPath (Join-Path $p 'VERSION') -Value '1.13.0'
        Get-WtfMsiPayloadProblem -Path $p -Version 1.13.0 | Should -Be ''
        [IO.File]::WriteAllText("$dir\lib\Helper.dll", 'dll xx')
        Get-WtfMsiPayloadProblem -Path $p -Version 1.13.0 | Should -BeLike "its $kind folder is not an intact package: *does not match its SHA-256*"
    }
    It 'finds a program the installer would not trust (<kind>); one comes into a release only to be signed' -ForEach @(@{ kind = 'app' }, @{ kind = 'collector' }) {
        Get-WtfMsiProgramTrustProblem -Path $p | Should -Be ''
        $null = New-TestCollectorPackage -Dir (Join-Path $p $kind) -Kind $kind
        Get-WtfMsiProgramTrustProblem -Path $p | Should -BeLike "the ${kind}: it is not a* $kind release this installer trusts*"
        Set-Content -LiteralPath (Join-Path $p 'VERSION') -Value '1.13.0'
        $handoff = Join-Path (Split-Path -Parent $p) 'handoff'
        Remove-Item -LiteralPath (Join-Path $p 'msi') -Recurse                                 # as a staged release: the package's scripts are added
        { & (Join-Path $script:Repo 'tools\New-MsiSigningInput.ps1') -ReleaseStage $p -HandoffDir $handoff } | Should -Throw "*Not packaging*it has the $kind already*to be signed with the scripts*"
        Test-Path -LiteralPath $handoff | Should -BeFalse
    }
    It 'from 2.0.0 on, not without a signed app and collector, unless it is a test build' {
        Set-Content -LiteralPath (Join-Path $p 'VERSION') -Value '2.0.0'
        $build = { & (Join-Path $script:Repo 'tools\Build-Msi.ps1') -PayloadDir $p -OutDir (Join-Path (Split-Path -Parent $p) 'out') @args }
        Get-WtfMsiProgramTrustProblem -Path $p -Required | Should -Be 'it has no app'
        $build | Should -Throw '*Not packaging*it has no app*needs -TestBuild*'
        foreach ($kind in 'app', 'collector') { $null = New-SingleFileDouble -Dir (Join-Path $p $kind) -Kind $kind -Version 2.0.0 -Commit abc1234 }
        $build | Should -Throw '*Not packaging*the app: it is not an app release this installer trusts*needs -TestBuild*'
        [IO.Directory]::Delete("$p\collector", $true)
        Mock Confirm-CollectorPackage -ModuleName Msi { [pscustomobject]@{ Problem = $null; Trust = 'signed' } }
        Get-WtfMsiProgramTrustProblem -Path $p -Required | Should -Be 'it has no collector'
        Test-Path -LiteralPath (Join-Path (Split-Path -Parent $p) 'out') | Should -BeFalse
    }
    It 'only a program that can become a signed one is taken to be signed: not <case>' -ForEach @(
        @{ case = 'one of another version'; do = { param($d) $null = New-SingleFileDouble -Dir $d -Kind app -Version 1.13.0 -Commit abc1234 }; say = 'its app is version 1.13.0, not 1.14.0' }
        @{ case = 'one without its licences'; do = { param($d) $null = New-SingleFileDouble -Dir $d -Kind app -Version 1.14.0 -Commit abc1234; [IO.File]::Delete("$d\licenses\dotnet-LICENSE.txt") }; say = 'dotnet-LICENSE.txt' }
        @{ case = 'one that is not a single file'; do = { param($d) $null = New-SingleFileDouble -Dir $d -Kind app -Version 1.14.0 -Commit abc1234; [IO.File]::WriteAllText("$d\wintelefluxana.runtimeconfig.json", '{}') }; say = 'left files next to the executable' }
        @{ case = 'a damaged one'; do = { param($d) $null = New-SingleFileDouble -Dir $d -Kind app -Version 1.14.0 -Commit abc1234; [IO.File]::AppendAllText("$d\wintelefluxana.exe", 'x') }; say = 'not an intact package' }
    ) {
        Remove-Item -LiteralPath (Join-Path $p 'msi') -Recurse
        $d = Join-Path (Split-Path -Parent $p) 'given'; & $do $d
        $handoff = Join-Path (Split-Path -Parent $p) 'handoff'
        { & (Join-Path $script:Repo 'tools\New-MsiSigningInput.ps1') -ReleaseStage $p -HandoffDir $handoff -AppPackage $d } | Should -Throw "*Not packaging*$say*"
        Test-Path -LiteralPath $handoff | Should -BeFalse
    }
    It 'not with <file>, which a release never has' -ForEach @(@{ file = 'run.log' }, @{ file = '.env' }, @{ file = '.env.local' }) {
        Set-Content -LiteralPath (Join-Path $p $file) -Value 'x'
        Get-WtfMsiPayloadProblem -Path $p -Version 1.14.0 | Should -Match 'does not belong'
    }
    It 'with .env.example, which a release has' {
        Set-Content -LiteralPath (Join-Path $p '.env.example') -Value 'x'
        Get-WtfMsiPayloadProblem -Path $p -Version 1.14.0 | Should -Be ''
    }
    It 'not with generated output, or a junction' {
        [void][IO.Directory]::CreateDirectory((Join-Path $p 'output'))
        Get-WtfMsiPayloadProblem -Path $p -Version 1.14.0 | Should -Match 'output folder'
        [IO.Directory]::Delete((Join-Path $p 'output'))
        $null = & cmd.exe /c mklink /J "$p\linked" "$p\scripts"
        try { Get-WtfMsiPayloadProblem -Path $p -Version 1.14.0 | Should -Match 'linked is a link or junction' } finally { [IO.Directory]::Delete("$p\linked", $false) }
    }
    It 'Build-Msi refuses it before building anything' {
        $out = Join-Path (Split-Path -Parent $p) 'out'
        { & (Join-Path $script:Repo 'tools\Build-Msi.ps1') -PayloadDir $p -Version 1.14.1 -OutDir $out } | Should -Throw '*Not packaging*VERSION*'
        Test-Path -LiteralPath $out | Should -BeFalse
    }
}

Describe 'Where a setup window may be opened (Test-WtfSetupSession)' {
    It '<case>: <expected>' -ForEach @(
        @{ case = 'a signed-in person'; sid = 'S-1-5-21-1-2-3-1001'; session = 2; interactive = $true; expected = $true }
        @{ case = 'SYSTEM, even with a desktop'; sid = 'S-1-5-18'; session = 1; interactive = $true; expected = $false }
        @{ case = 'the services'' session'; sid = 'S-1-5-21-1-2-3-1001'; session = 0; interactive = $true; expected = $false }
        @{ case = 'no desktop'; sid = 'S-1-5-21-1-2-3-1001'; session = 2; interactive = $false; expected = $false }
    ) { Test-WtfSetupSession -UserSid $sid -SessionId $session -Interactive $interactive | Should -Be $expected }
}

Describe 'Opening setup (Get-WtfSetupLaunch, Open-Setup.ps1)' {
    It 'elevates Windows PowerShell by its full path, as the tray does, and not from the package''s folder' {
        $l = Get-WtfSetupLaunch -Folder 'C:\Program Files\wintelefluxana-setup\' -SystemDirectory 'C:\Windows\System32'
        $l.FilePath | Should -BeExactly 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
        $l.Verb | Should -Be 'RunAs'
        $l.WorkingDirectory | Should -Be 'C:\Windows\System32'
        $l.ArgumentList -join ' ' | Should -BeExactly '-NoProfile -ExecutionPolicy Bypass -File "C:\Program Files\wintelefluxana-setup\scripts\Invoke-TrayAction.ps1" -Script install.ps1 -Interactive'
    }
    It 'starts the app''s setup when the package has it, not elevated: the app asks for that itself' {
        $root = New-StandInPackage -Scripts @()
        [void][IO.Directory]::CreateDirectory((Join-Path $root 'app'))
        (Get-WtfSetupLaunch -Folder $root -SystemDirectory 'C:\Windows\System32').Verb | Should -Be 'RunAs'      # an app folder without the program: as before
        Set-Content -LiteralPath (Join-Path $root 'app\wintelefluxana.exe') -Value 'x'
        $l = Get-WtfSetupLaunch -Folder "$root\" -SystemDirectory 'C:\Windows\System32'
        $l.FilePath | Should -BeExactly "$root\app\wintelefluxana.exe"
        $l.ArgumentList | Should -Be @('setup')
        $l.ContainsKey('Verb') | Should -BeFalse
        $l.WorkingDirectory | Should -Be 'C:\Windows\System32'
    }
    It 'those arguments start the installer with its wizard, through the real Invoke-TrayAction.ps1, from a path with spaces' {
        $root = New-StandInPackage -Scripts @()
        Copy-Item -LiteralPath (Join-Path $script:Repo 'src\scripts\Invoke-TrayAction.ps1') -Destination (Join-Path $root 'scripts')
        [IO.File]::WriteAllText((Join-Path $root 'install.ps1'), 'param([switch]$Interactive) Set-Content -LiteralPath (Join-Path $PSScriptRoot ''started.txt'') "Interactive=$([bool]$Interactive)"; exit 0', $script:Utf8)
        $l = Get-WtfSetupLaunch -Folder $root -SystemDirectory ([Environment]::GetFolderPath('System'))
        $p = Start-Process -FilePath $l.FilePath -ArgumentList ($l.ArgumentList + @('-CloseAfter', '0')) -WindowStyle Hidden -PassThru      # not elevated here
        $null = $p.Handle; $p.WaitForExit(60000) | Should -BeTrue
        $p.ExitCode | Should -Be 0
        Get-Content -LiteralPath (Join-Path $root 'started.txt') | Should -Be 'Interactive=True'
    }
    It 'starts nothing where no window may be opened, and starts the launch where it may' {
        $root = New-StandInPackage -Scripts 'Open-Setup.ps1'
        # Stand-in decisions, so that nothing is elevated: the launch writes a file.
        [IO.File]::WriteAllText((Join-Path $root 'msi\PackageActions.psm1'), (@(
            'function Test-WtfSetupSession { param($UserSid, $SessionId, $Interactive) Test-Path (Join-Path (Split-Path -Parent $PSScriptRoot) ''desktop.txt'') }'
            'function Get-WtfSetupLaunch { param($Folder, $SystemDirectory) @{ FilePath = $env:ComSpec; WindowStyle = ''Hidden''; ArgumentList = @(''/c'', "echo started> `"$Folder\started.txt`"") } }'
        ) -join "`n"), $script:Utf8)
        $r = Invoke-Script (Join-Path $root 'msi\Open-Setup.ps1')
        $r.Code | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'No setup window'
        Start-Sleep -Seconds 1
        Test-Path -LiteralPath (Join-Path $root 'started.txt') | Should -BeFalse
        Set-Content -LiteralPath (Join-Path $root 'desktop.txt') -Value 'yes'
        $r = Invoke-Script (Join-Path $root 'msi\Open-Setup.ps1')
        $r.Code | Should -Be 0 -Because $r.Output
        $until = (Get-Date).AddSeconds(30)
        while (-not (Test-Path -LiteralPath (Join-Path $root 'started.txt')) -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 200 }
        Test-Path -LiteralPath (Join-Path $root 'started.txt') | Should -BeTrue
    }
}

Describe 'What says a collector belongs to the package (the install manifest)' {
    It 'records whether the install was run from the package''s folder: <value>' -ForEach @(@{ value = $true }, @{ value = $false }) {
        $path = Join-Path $TestDrive "record-$value.json"
        Write-WtfManifest -Manifest (New-WtfManifest -Paths @{} -InstalledFromPackage $value) -Path $path -SkipAcl
        $have = (Read-WtfManifest -Path $path).installedFromPackage
        $have | Should -BeOfType [bool]
        $have | Should -Be $value
    }
    It 'is written by install.ps1 alone, from the folder it runs in, for every install, upgrade and repair' {
        # One record is made, at the end of the transaction, whatever the mode: so -Repair and a take-over set it, an
        # unfinished or rolled-back run leaves the previous one, and nothing else (a rescan) rewrites it without it.
        $writers = @(Get-ChildItem (Join-Path $script:Repo 'src') -Recurse -Include *.ps1, *.psm1 |
                Where-Object { $_.Name -ne 'Wtf.Common.psm1' -and [IO.File]::ReadAllText($_.FullName) -match 'Write-WtfManifest|New-WtfManifest' } | ForEach-Object Name)
        $writers | Should -Be @('install.ps1')
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Repo 'src\install.ps1'), [ref]$null, [ref]$null)
        $calls = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'New-WtfManifest' }, $true))
        $calls.Count | Should -Be 1
        $calls[0].Extent.Text | Should -Match '-InstalledFromPackage \$package\.IsPackage\b'
    }
}

Describe 'Finding the install records (Get-WtfCollectorRecord, Get-WtfCollectorService)' {
    BeforeEach { $script:base = New-TestDirectory 'records'; $script:default = Join-Path $base 'default\install-manifest.json'; $script:trusted = { '' } }
    AfterEach { Remove-Item -LiteralPath $base -Recurse -Force }
    It 'the record in the default data folder, and nothing when there is none' {
        $f = Get-WtfCollectorRecord -DefaultManifest $default -TrustProblem $trusted
        $f.Records.Count, $f.Unrecorded.Count | Should -Be @(0, 0)
        $null = Write-Record (Join-Path $base 'default')
        $f = Get-WtfCollectorRecord -DefaultManifest $default -TrustProblem $trusted -Service (New-ServiceEntry (Join-Path $base 'default\telegraf'))
        $f.Records.Count, $f.Unrecorded.Count | Should -Be @(1, 0)
        $f.Records[0].DataRoot | Should -Be (Join-Path $base 'default')
        $f.Records[0].Manifest.installedFromPackage | Should -BeTrue
    }
    It 'the record of an install with its own -DataDir, found through its collector service (any service name)' {
        $other = Write-Record (Join-Path $base 'own folder') -Service 'my-collector'
        $f = Get-WtfCollectorRecord -DefaultManifest $default -TrustProblem $trusted -Service (New-ServiceEntry (Join-Path $base 'own folder\telegraf') 'my-collector')
        @($f.Records.ManifestPath) | Should -Be @($other)
        $f.Records[0].DataRoot | Should -Be (Join-Path $base 'own folder')
        $f.Unrecorded.Count | Should -Be 0
    }
    It 'a collector service without a record anywhere is named' {
        $f = Get-WtfCollectorRecord -DefaultManifest $default -TrustProblem $trusted -Service (New-ServiceEntry (Join-Path $base 'gone\telegraf') 'left-over')
        $f.Records.Count | Should -Be 0
        @($f.Unrecorded) | Should -Be @('left-over')
    }
    It 'a service whose config is on a drive that is gone does not stop the search' {
        $free = @('Q', 'X', 'Y', 'Z', 'W' | Where-Object { -not (Test-Path "${_}:\") })[0]
        $gone = [pscustomobject]@{ Name = 'left-over'; PathName = "`"C:\x\telegraf.exe`" --config `"${free}:\data\telegraf\telegraf.conf`"" }
        $f = Get-WtfCollectorRecord -DefaultManifest $default -TrustProblem $trusted -Service $gone
        @($f.Unrecorded) | Should -Be @('left-over')
    }
    It 'a record that <case> is a problem, not an absence' -ForEach @(
        @{ case = 'is not JSON'; text = '{ nope' }
        @{ case = 'is another product''s'; text = '{ "product": "x", "schemaVersion": 1 }' }
        @{ case = 'a newer manifest schema wrote'; text = '{ "product": "wintelefluxana", "schemaVersion": 99 }' }
        @{ case = 'is empty'; text = '' }
    ) {
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $default))
        [IO.File]::WriteAllText($default, $text)
        $f = Get-WtfCollectorRecord -DefaultManifest $default -TrustProblem $trusted
        $f.Records.Count | Should -Be 1
        $f.Records[0].Problem | Should -Match 'cannot be read'
    }
    It 'trusted as uninstall.ps1 trusts it: a record non-administrators can change is a problem' {
        $null = Write-Record (Join-Path $base 'default')
        $acl = Get-Acl -LiteralPath $default
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545'), 'Modify', 'Allow')))
        Set-Acl -LiteralPath $default -AclObject $acl
        $f = Get-WtfCollectorRecord -DefaultManifest $default      # the real check
        $f.Records[0].Problem | Should -Match 'can be changed by non-administrators|cannot be read'
        $f.Records[0].Manifest | Should -BeNullOrEmpty
    }
    It 'collector services are the default name and any that runs a config wintelefluxana generated' {
        $ours = (New-ServiceEntry (Join-Path $base 'a\telegraf') 'renamed').PathName
        [void][IO.Directory]::CreateDirectory((Join-Path $base 'b'))
        [IO.File]::WriteAllText((Join-Path $base 'b\telegraf.conf'), "[agent]`n")
        Mock -ModuleName Wtf.Common Get-CimInstance {
            [pscustomobject]@{ Name = 'renamed'; PathName = $ours }
            [pscustomobject]@{ Name = 'someone-else'; PathName = "`"C:\t\telegraf.exe`" --config `"$base\b\telegraf.conf`"" }
            [pscustomobject]@{ Name = 'spooler'; PathName = 'C:\Windows\System32\spoolsv.exe' }
            [pscustomobject]@{ Name = 'wintelefluxana-telegraf'; PathName = 'C:\gone\telegraf.exe' }
        }
        @((Get-WtfCollectorService).Name) | Should -Be @('renamed', 'wintelefluxana-telegraf')
    }
}

Describe 'Which collector removing the package uninstalls (Get-WtfPackageRemovalPlan)' {
    BeforeAll { $script:dir = New-TestDirectory 'plan' }
    AfterAll { Remove-Item -LiteralPath $dir -Recurse -Force }
    It '<case>: <uninstalls>' -ForEach @(
        @{ case = 'set up from the package';                        flag = $true;  version = '99.0.2'; uninstalls = $true }
        @{ case = 'the package upgraded, its setup not run yet';    flag = $true;  version = '99.0.1'; uninstalls = $true }
        @{ case = 'installed by 1.13.1 (no field), package over it'; flag = $null;  version = '1.13.1'; uninstalls = $false }
        @{ case = 'a take-over that was killed (record not rewritten)'; flag = $null; version = '1.13.1'; uninstalls = $false }
        @{ case = 'installed from a ZIP or get.ps1';                flag = $false; version = '99.0.2'; uninstalls = $false }
        @{ case = 'a field that is not a boolean';                  flag = 'true'; version = '99.0.2'; uninstalls = $false }
        @{ case = 'a newer install, not the package''s';            flag = $false; version = '99.1.0'; uninstalls = $false }
        @{ case = 'a newer install than this older package';        flag = $true;  version = '99.0.3'; uninstalls = $false }
        @{ case = 'a newer minor version than this older package';  flag = $true;  version = '99.10.0'; uninstalls = $false }
    ) {
        $p = Get-Plan (Get-Record (Write-Record (Join-Path $dir ([guid]::NewGuid())) -FromPackage $flag -Version $version))
        $p.Refuse | Should -Be ''
        @($p.Uninstall).Count | Should -Be ([int]$uninstalls)
        @($p.Keep).Count | Should -Be ([int](-not $uninstalls))
        if (-not $uninstalls) { $p.Notes -join ' ' | Should -Match 'stays installed' }
    }
    It 'refuses everything when one record cannot be trusted, saying why' {
        $good = Get-Record (Write-Record (Join-Path $dir 'good'))
        $bad = [pscustomobject]@{ ManifestPath = 'C:\x\install-manifest.json'; DataRoot = 'C:\x'; Manifest = $null; Problem = 'C:\x\install-manifest.json can be changed by non-administrators' }
        $p = Get-Plan @($good, $bad)
        $p.Refuse | Should -Match 'can be changed by non-administrators.*the package is not removed'
        (Invoke-WtfCollectorRemoval -Plan $p -Uninstall { throw 'ran' }).Code | Should -Be 1
    }
    It 'says a collector may remain when a service has no record, and that there is none only when there is none' {
        (Get-Plan -Unrecorded 'my-collector').Notes -join ' ' | Should -Match "'my-collector' has no install record.*may remain.*-DataRoot"
        (Get-Plan -Unrecorded 'my-collector').Notes -join ' ' | Should -Not -Match 'No collector install is recorded'
        (Get-Plan).Notes -join ' ' | Should -Match 'No collector install is recorded'
    }
}

Describe 'Before the package''s files are removed (Invoke-WtfCollectorRemoval, Remove-Collector.ps1)' {
    BeforeAll { $script:dir = New-TestDirectory 'ca'; $script:mine = Get-Record (Write-Record (Join-Path $dir 'mine')) }
    AfterAll { Remove-Item -LiteralPath $dir -Recurse -Force }
    It 'without an install record the uninstaller is not run' {
        $script:ran = $false
        $r = Invoke-WtfCollectorRemoval -Plan (Get-Plan) -Uninstall { $script:ran = $true; 1 }
        $r.Code | Should -Be 0; $script:ran | Should -BeFalse
    }
    It 'for the package''s collector it is, in its data folder, and its exit code <code> stops the removal unless it is 0' -ForEach @(@{ code = 0 }, @{ code = 1 }, @{ code = 2 }, @{ code = 3 }) {
        $script:ran = @()
        $r = Invoke-WtfCollectorRemoval -Plan (Get-Plan $mine) -Uninstall { param($d) $script:ran += $d; $code }
        $script:ran | Should -Be @($mine.DataRoot)
        $r.Code | Should -Be $code
    }
    It 'does not run the uninstaller again for a record an earlier run already removed' {
        $a = Get-Record (Write-Record (Join-Path $dir 'twice-a'))
        $b = Get-Record (Write-Record (Join-Path $dir 'twice-b'))
        $script:ran = 0
        $r = Invoke-WtfCollectorRemoval -Plan (Get-Plan @($a, $b)) -Uninstall { $script:ran++; Remove-Item -LiteralPath $a.ManifestPath, $b.ManifestPath; 0 }
        $r.Code, $script:ran | Should -Be @(0, 1)
    }
    It 'the script: nothing to do, then uninstall.ps1 -NonInteractive, then its failure as the script''s' {
        $root = New-StandInPackage -Scripts 'Remove-Collector.ps1', 'PackageActions.psm1'
        $script = Join-Path $root 'msi\Remove-Collector.ps1'
        $r = Invoke-Script $script
        $r.Code | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'No collector install is recorded'
        Get-Call $root | Should -BeNullOrEmpty
        $null = Write-Record (Join-Path $root 'data')
        $r = Invoke-Script $script
        $r.Code | Should -Be 0 -Because $r.Output
        Get-Call $root | Should -Be @("NonInteractive=True Interactive=False DataRoot=$root\data")
        $null = Write-Record (Join-Path $root 'data')
        Set-Content -LiteralPath (Join-Path $root 'exit.txt') -Value '1'
        $r = Invoke-Script $script
        $r.Code | Should -Be 1 -Because $r.Output
        $r.Output | Should -Match 'the package is not removed'
    }
    It 'the script leaves a collector the package did not set up, and says so: <case>' -ForEach @(
        @{ case = 'installed before the package'; flag = $null; version = '1.13.1'; text = 'was not set up by this package' }
        @{ case = 'from a ZIP'; flag = $false; version = '99.0.2'; text = 'was not set up by this package' }
        @{ case = 'newer than the package'; flag = $true; version = '99.0.3'; text = 'newer than this package' }
    ) {
        $root = New-StandInPackage -Scripts 'Remove-Collector.ps1', 'PackageActions.psm1'
        $m = Write-Record (Join-Path $root 'data') -FromPackage $flag -Version $version
        $before = (Get-FileHash -LiteralPath $m).Hash
        $r = Invoke-Script (Join-Path $root 'msi\Remove-Collector.ps1')
        $r.Code | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match $text
        Get-Call $root | Should -BeNullOrEmpty
        (Get-FileHash -LiteralPath $m).Hash | Should -Be $before
    }
    It 'the script finds an install with its own -DataDir by its service' {
        $root = New-StandInPackage -Scripts 'Remove-Collector.ps1', 'PackageActions.psm1'
        $null = Write-Record (Join-Path $root 'own data') -Service 'my-collector'
        ConvertTo-Json @(New-ServiceEntry (Join-Path $root 'own data\telegraf') 'my-collector') | Set-Content -LiteralPath (Join-Path $root 'services.json')
        $r = Invoke-Script (Join-Path $root 'msi\Remove-Collector.ps1')
        $r.Code | Should -Be 0 -Because $r.Output
        Get-Call $root | Should -Be @("NonInteractive=True Interactive=False DataRoot=$root\own data")
    }
    It 'the script fails, and runs nothing, for a record it <case>' -ForEach @(@{ case = 'cannot read' }, @{ case = 'cannot trust' }) {
        $root = New-StandInPackage -Scripts 'Remove-Collector.ps1', 'PackageActions.psm1'
        $m = Write-Record (Join-Path $root 'data')
        if ($case -eq 'cannot read') { [IO.File]::WriteAllText($m, '{ nope') } else { Set-Content -LiteralPath "$m.untrusted" -Value x }
        $r = Invoke-Script (Join-Path $root 'msi\Remove-Collector.ps1')
        $r.Code | Should -Be 1 -Because $r.Output
        $r.Output | Should -Match 'the package is not removed'
        Get-Call $root | Should -BeNullOrEmpty
    }
}

Describe 'A take-over that was killed, for a collector that stays (Restore-WtfTraySetupFolder)' {
    BeforeEach {
        $script:base = New-TestDirectory 'tray'; $script:install = Join-Path $base 'install'; $script:pkg = Join-Path $base 'package'
        [void][IO.Directory]::CreateDirectory((Join-Path $install 'tray'))
        $script:trayJson = Join-Path $install 'tray\tray.json'
        $script:write = { param($path, $content) [IO.File]::WriteAllText($path, $content) }
        function Set-Tray([string]$SetupDir) { [IO.File]::WriteAllText($trayJson, ([ordered]@{ version = '1.13.1'; setupDir = $SetupDir; serviceName = 's' } | ConvertTo-Json)) }
        function Add-Setup([string]$Name) { $d = Join-Path $install $Name; [void][IO.Directory]::CreateDirectory($d); Set-Content -LiteralPath (Join-Path $d 'install.ps1') -Value '#'; $d }
    }
    AfterEach { Remove-Item -LiteralPath $base -Recurse -Force }
    It 'puts the earlier setup folder back and points the tray at it' {
        Set-Tray $pkg; $null = Add-Setup 'setup.old-0123abcd'
        Restore-WtfTraySetupFolder -InstallRoot $install -PackageFolder $pkg -Write $write | Should -Match 'did not finish'
        Test-Path -LiteralPath (Join-Path $install 'setup\install.ps1') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $install 'setup.old-0123abcd') | Should -BeFalse
        $t = [IO.File]::ReadAllText($trayJson) | ConvertFrom-Json
        $t.setupDir, $t.version, $t.serviceName | Should -Be @((Join-Path $install 'setup'), '1.13.1', 's')
    }
    It 'says what to do when there is no earlier setup folder' {
        Set-Tray "$pkg\"
        Restore-WtfTraySetupFolder -InstallRoot $install -PackageFolder $pkg -Write $write | Should -Match 'run install\.ps1 -Upgrade'
    }
    It 'changes nothing when the tray does not use the package''s folder' {
        $setup = Add-Setup 'setup'; Set-Tray $setup; $null = Add-Setup 'setup.old-0123abcd'
        $before = [IO.File]::ReadAllText($trayJson)
        Restore-WtfTraySetupFolder -InstallRoot $install -PackageFolder $pkg -Write { throw 'wrote' } | Should -Be ''
        [IO.File]::ReadAllText($trayJson) | Should -BeExactly $before
        Test-Path -LiteralPath (Join-Path $install 'setup.old-0123abcd') | Should -BeTrue
    }
    It 'the script does it for a collector that stays' {
        $root = New-StandInPackage -Scripts 'Remove-Collector.ps1', 'PackageActions.psm1'
        $null = Write-Record (Join-Path $root 'data') -FromPackage $null -Version '1.13.1' -Paths @{ installRoot = $install }
        Set-Tray $root; $null = Add-Setup 'setup.old-0123abcd'
        $r = Invoke-Script (Join-Path $root 'msi\Remove-Collector.ps1')
        $r.Code | Should -Be 0 -Because $r.Output
        ([IO.File]::ReadAllText($trayJson) | ConvertFrom-Json).setupDir | Should -Be (Join-Path $install 'setup')
        Test-Path -LiteralPath (Join-Path $install 'setup\install.ps1') | Should -BeTrue
    }
}

Describe 'The Uninstall button (Invoke-WtfPackageRemoval, Remove-Package.ps1)' {
    BeforeEach {
        $script:manifest = Write-Record (New-TestDirectory 'rm')
        $script:plan = Get-Plan (Get-Record $manifest)
        $script:removed = @()
        $script:remove = { param($c) $script:removed += $c; 0 }
        $script:pc = '{06D9822A-F375-5C87-BFEF-A11DC41F59CA}'
    }
    AfterEach { Remove-Item -LiteralPath (Split-Path -Parent $manifest) -Recurse -Force }
    It 'removes the package after the uninstaller succeeded and the manifest is gone' {
        $r = Invoke-WtfPackageRemoval -ProductCode $pc -Plan $plan -Uninstall { Remove-Item -LiteralPath $script:manifest; 0 } -RemovePackage $remove
        $r.Code, $r.Removed | Should -Be @(0, $true)
        $script:removed | Should -Be @($pc)
    }
    It 'keeps it when <case>' -ForEach @(
        @{ case = 'the uninstall was cancelled'; exit = 3; gone = $false; want = 3; text = 'Cancelled' }
        @{ case = 'the uninstaller failed'; exit = 1; gone = $false; want = 1; text = 'did not finish' }
        @{ case = 'the uninstaller failed after the manifest went'; exit = 1; gone = $true; want = 1; text = 'did not finish' }
        @{ case = 'it could not run'; exit = 2; gone = $false; want = 2; text = 'did not finish' }
        @{ case = 'it only showed what would be removed'; exit = 0; gone = $false; want = 1; text = 'still installed' }
    ) {
        $r = Invoke-WtfPackageRemoval -ProductCode $pc -Plan $plan -Uninstall { if ($gone) { Remove-Item -LiteralPath $script:manifest }; $exit } -RemovePackage $remove
        $r.Code, $r.Removed | Should -Be @($want, $false)
        $r.Message | Should -Match $text
        $script:removed | Should -BeNullOrEmpty
    }
    It 'only removes the package when there is no install' {
        $script:ran = $false
        $r = Invoke-WtfPackageRemoval -ProductCode $pc -Plan (Get-Plan) -Uninstall { $script:ran = $true; 0 } -RemovePackage $remove
        $r.Removed | Should -BeTrue; $script:ran | Should -BeFalse; $script:removed | Should -Be @($pc)
        $r.Message | Should -Match 'No collector install is recorded'
    }
    It 'only removes the package for a collector it did not set up, and says that the collector stays' {
        $old = Get-Record (Write-Record (Split-Path -Parent $manifest) -FromPackage $null -Version '1.13.1')
        $script:ran = $false
        $r = Invoke-WtfPackageRemoval -ProductCode $pc -Plan (Get-Plan $old) -Uninstall { $script:ran = $true; 0 } -RemovePackage $remove
        $r.Code, $r.Removed | Should -Be @(0, $true)
        $script:ran | Should -BeFalse; $script:removed | Should -Be @($pc)
        $r.Message | Should -Match 'stays installed'
        $r.Message | Should -Match 'The package was removed\.'
        $r.Message | Should -Not -Match 'wintelefluxana was removed'
        Test-Path -LiteralPath $manifest | Should -BeTrue
    }
    It 'removes nothing for a record that cannot be trusted' {
        $script:ran = $false
        $bad = [pscustomobject]@{ ManifestPath = $manifest; DataRoot = (Split-Path -Parent $manifest); Manifest = $null; Problem = "$manifest can be changed by non-administrators" }
        $r = Invoke-WtfPackageRemoval -ProductCode $pc -Plan (Get-Plan $bad) -Uninstall { $script:ran = $true; 0 } -RemovePackage $remove
        $r.Code, $r.Removed | Should -Be @(1, $false)
        $r.Message | Should -Match 'can be changed by non-administrators'
        $script:ran | Should -BeFalse; $script:removed | Should -BeNullOrEmpty
    }
    It 'reports what Windows Installer answered: <msi>' -ForEach @(@{ msi = 1602; ok = $false }, @{ msi = 1603; ok = $false }, @{ msi = 3010; ok = $true }, @{ msi = 1641; ok = $true }) {
        $r = Invoke-WtfPackageRemoval -ProductCode $pc -Plan $plan -Uninstall { Remove-Item -LiteralPath $script:manifest; 0 } -RemovePackage { $msi }
        $r.Removed | Should -Be $ok
        if (-not $ok) { $r.Code | Should -Be $msi }
        $null = Write-Record (Split-Path -Parent $manifest)
    }
    It 'passes only a product code to Windows Installer, and uninstalls nothing without one: <bad>' -ForEach @(@{ bad = '' }, @{ bad = 'x' }, @{ bad = '{06D9822A-F375-5C87-BFEF-A11DC41F59CA} /qn REMOVE=ALL' }) {
        $script:ran = $false
        $r = Invoke-WtfPackageRemoval -ProductCode "$bad " -Plan $plan -Uninstall { $script:ran = $true; 0 } -RemovePackage $remove
        $r.Removed | Should -BeFalse; $script:ran | Should -BeFalse; $script:removed | Should -BeNullOrEmpty
    }
    It 'pressed as Windows does, hidden and elevated already: the uninstaller''s menu gets a window that is not hidden (needs admin)' -Skip:(-not $script:Elevated) {
        $root = New-StandInPackage -Scripts 'Remove-Package.ps1', 'PackageActions.psm1'
        $null = Write-Record (Join-Path $root 'data')
        # The stand-in notes the process that runs it, and the answer 3 (cancelled) keeps everything.
        [IO.File]::WriteAllText((Join-Path $root 'uninstall.ps1'), (@(
            'param([switch]$NonInteractive, [switch]$Interactive, [string]$DataRoot)'
            '$me = Get-CimInstance Win32_Process -Filter "ProcessId=$PID"; $up = Get-CimInstance Win32_Process -Filter "ProcessId=$($me.ParentProcessId)"'
            '[IO.File]::WriteAllText("$PSScriptRoot\window.tmp", "$([bool]$Interactive)|$($up.ProcessId)|$($up.CommandLine)")'
            'Move-Item "$PSScriptRoot\window.tmp" "$PSScriptRoot\window.txt"; exit 3') -join "`n"), $script:Utf8)
        $button = Start-Process -FilePath $script:WinPs -WindowStyle Hidden -PassThru -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$root\msi\Remove-Package.ps1`"")
        $null = $button.Handle; $window = $null
        try {
            $until = [DateTime]::UtcNow.AddSeconds(60); $note = Join-Path $root 'window.txt'
            while (-not (Test-Path -LiteralPath $note) -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 250 }
            $interactive, $window, $line = (Get-Content -LiteralPath $note -Raw) -split '\|', 3
            $interactive | Should -Be 'True'
            [int]$window | Should -Not -Be $button.Id -Because 'the button''s own window is hidden'
            $line | Should -Match '-InWindow'; $line | Should -Not -Match 'Hidden'
        } finally {      # it waits for Enter, so that the result can be read
            foreach ($id in $window, $button.Id) { if ($id) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue } }
        }
    }
    It 'opens that window elevated, by the full path of Windows PowerShell, and not from the package''s folder' {
        $l = Get-WtfRemovalLaunch -Script 'C:\Program Files\wintelefluxana-setup\msi\Remove-Package.ps1' -SystemDirectory 'C:\Windows\System32'
        $l.FilePath | Should -BeExactly 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
        $l.Verb, $l.WindowStyle, $l.WorkingDirectory | Should -Be @('RunAs', 'Normal', 'C:\Windows\System32')
        $l.ArgumentList -join ' ' | Should -BeExactly '-NoProfile -ExecutionPolicy Bypass -File "C:\Program Files\wintelefluxana-setup\msi\Remove-Package.ps1" -InWindow'
    }
    It 'the script, not elevated and asked not to ask: exit 2, nothing run' -Skip:$script:Elevated {
        $root = New-StandInPackage -Scripts 'Remove-Package.ps1', 'PackageActions.psm1'
        $null = Write-Record (Join-Path $root 'data')
        (Invoke-Script (Join-Path $root 'msi\Remove-Package.ps1') @('-NonInteractive')).Code | Should -Be 2
        Get-Call $root | Should -BeNullOrEmpty
    }
    # Only paths that end before Windows Installer is called.
    It 'the script, elevated: a cancelled (3) and a failed (1) uninstaller are its exit code (needs admin)' -Skip:(-not $script:Elevated) {
        $root = New-StandInPackage -Scripts 'Remove-Package.ps1', 'PackageActions.psm1'
        $null = Write-Record (Join-Path $root 'data')
        foreach ($x in 3, 1) {
            Set-Content -LiteralPath (Join-Path $root 'exit.txt') -Value "$x"
            $r = Invoke-Script (Join-Path $root 'msi\Remove-Package.ps1') @('-NonInteractive')
            $r.Code | Should -Be $x -Because $r.Output
        }
        Get-Call $root | Should -Be @("NonInteractive=True Interactive=False DataRoot=$root\data", "NonInteractive=True Interactive=False DataRoot=$root\data")
    }
    It 'the script, elevated: uninstalls only the package''s collector before the package (needs admin): <case>' -Skip:(-not $script:Elevated) -ForEach @(
        @{ case = 'the package''s'; flag = $true; runs = 1; text = 'wintelefluxana was removed' }
        @{ case = 'from before the package'; flag = $null; runs = 0; text = 'was not set up by this package' }
    ) {
        $root = New-StandInPackage -Scripts 'Remove-Package.ps1', 'PackageActions.psm1'
        # Windows Installer is never called here: the removal of the package is replaced by a note of it.
        $module = Join-Path $root 'msi\PackageActions.psm1'
        $patched = [IO.File]::ReadAllText($module).Replace('function Invoke-WtfPackageRemoval {', 'function Invoke-TheRealRemoval {')
        $at = $patched.LastIndexOf('Export-ModuleMember')
        $stub = "function Invoke-WtfPackageRemoval { param(`$ProductCode, `$Plan, `$Uninstall, `$RemovePackage) Invoke-TheRealRemoval -ProductCode `$ProductCode -Plan `$Plan -Uninstall `$Uninstall -RemovePackage { param(`$c) Add-Content -LiteralPath (Join-Path (Split-Path -Parent `$PSScriptRoot) 'msiexec.txt') `$c; 0 } }`n"
        [IO.File]::WriteAllText($module, $patched.Substring(0, $at) + $stub + $patched.Substring($at), $script:Utf8)
        $null = Write-Record (Join-Path $root 'data') -FromPackage $flag -Version '99.0.1'
        $r = Invoke-Script (Join-Path $root 'msi\Remove-Package.ps1') @('-NonInteractive')
        $r.Code | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match $text
        @(Get-Call $root).Count | Should -Be $runs
        Get-Content -LiteralPath (Join-Path $root 'msiexec.txt') | Should -Be '{00000000-0000-4000-8000-000000000000}'
    }
    It 'the script, elevated, outside the installed package''s folder: nothing run (needs admin)' -Skip:(-not $script:Elevated) {
        $root = New-StandInPackage -Scripts 'Remove-Package.ps1', 'PackageActions.psm1' -NotInFolder
        $null = Write-Record (Join-Path $root 'data')
        (Invoke-Script (Join-Path $root 'msi\Remove-Package.ps1') @('-NonInteractive')).Code | Should -Be 1
        Get-Call $root | Should -BeNullOrEmpty
    }
}

Describe 'A built package (tables read, nothing installed)' -Skip:(-not $script:CanBuild) {
    BeforeAll {
        $script:work = New-TestDirectory 'msi-build'
        $script:version = '99.0.1'                                                       # a test version: not a release
        & (Join-Path $script:Repo 'tools\Build-Release.ps1') -Version $version -OutDir (Join-Path $work 'release') -TestBuild 6>$null 3>$null | Out-Null
        New-WtfMsiPayload -ReleaseStage (Join-Path $work "release\wintelefluxana-$version") -Destination (Join-Path $work 'payload')
        $script:built = & (Join-Path $script:Repo 'tools\Build-Msi.ps1') -PayloadDir (Join-Path $work 'payload') -Version $version -OutDir (Join-Path $work 'msi') -TestBuild 6>$null

        # The Windows Installer automation object, by late binding (both PowerShell editions).
        # The values go to COM unwrapped: a PSObject around a string is a type mismatch there.
        function ConvertTo-ComArgument([object[]]$Values) { , ([object[]]@(foreach ($v in $Values) { if ($v -is [psobject]) { $v.PSObject.BaseObject } else { $v } })) }
        function Invoke-Com($Object, [string]$Method, [object[]]$Arguments = @()) { $Object.GetType().InvokeMember($Method, 'InvokeMethod', $null, $Object, (ConvertTo-ComArgument $Arguments)) }
        function Get-Com($Object, [string]$Property, [object[]]$Arguments = @()) { $Object.GetType().InvokeMember($Property, 'GetProperty', $null, $Object, (ConvertTo-ComArgument $Arguments)) }
        function Remove-Com($Object) { if ($Object) { $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($Object) } }
        function Set-Com($Object, [string]$Property, [object[]]$Arguments) { $null = $Object.GetType().InvokeMember($Property, 'SetProperty', $null, $Object, (ConvertTo-ComArgument $Arguments)) }
        $script:installer = New-Object -ComObject WindowsInstaller.Installer
        $script:db = Invoke-Com $installer 'OpenDatabase' @($built.Msi, 0)          # read only
        function Get-Row([string]$Table, [string[]]$Column) {
            # Windows Installer's SQL quotes table and column names with backticks.
            $names = @($Column | ForEach-Object { '`' + $_ + '`' }) -join ','
            $view = Invoke-Com $script:db 'OpenView' @(('SELECT ' + $names + ' FROM `' + $Table + '`'))
            $null = Invoke-Com $view 'Execute'
            while ($r = Invoke-Com $view 'Fetch') {
                $row = [ordered]@{}
                for ($i = 0; $i -lt $Column.Count; $i++) { $row[$Column[$i]] = "$(Get-Com $r 'StringData' @([int]($i + 1)))" }
                [pscustomobject]$row
                Remove-Com $r
            }
            $null = Invoke-Com $view 'Close'
            Remove-Com $view
        }
        $script:property = @{}; foreach ($p in Get-Row 'Property' 'Property', 'Value') { $property[$p.Property] = $p.Value }
        $script:actions = @(Get-Row 'CustomAction' 'Action', 'Type', 'Source', 'Target')
        $script:execute = @{}; foreach ($a in Get-Row 'InstallExecuteSequence' 'Action', 'Condition', 'Sequence') { $execute[$a.Action] = $a }

        # The files as the package holds them: its cabinet read from the database, expanded, and put in the folders
        # the File, Component and Directory tables give.
        $view = Invoke-Com $db 'OpenView' @('SELECT `Name`,`Data` FROM `_Streams`'); $null = Invoke-Com $view 'Execute'
        $cabinet = Join-Path $work 'package.cab'
        while ($r = Invoke-Com $view 'Fetch') {
            if ((Get-Com $r 'StringData' @([int]1)) -like '*.cab') {
                $text = Invoke-Com $r 'ReadStream' @([int]2, [int](Get-Com $r 'DataSize' @([int]2)), [int]1)      # one character per byte
                [IO.File]::WriteAllBytes($cabinet, [Text.Encoding]::GetEncoding(28591).GetBytes([string]$text))
            }
            Remove-Com $r
        }
        $null = Invoke-Com $view 'Close'
        Remove-Com $view
        $expanded = Join-Path $work 'cab'; [void][IO.Directory]::CreateDirectory($expanded)
        $null = & "$env:SystemRoot\System32\expand.exe" $cabinet '-F:*' $expanded
        $long = { param([string]$n) @((($n -split ':')[0]) -split '\|')[-1] }
        $dirs = @{}; foreach ($d in Get-Row 'Directory' 'Directory', 'Directory_Parent', 'DefaultDir') { $dirs[$d.Directory] = $d }
        $components = @{}; foreach ($c in Get-Row 'Component' 'Component', 'ComponentId', 'Directory_', 'Attributes') { $components[$c.Component] = $c }
        $script:components = $components
        $script:files = @(foreach ($f in Get-Row 'File' 'File', 'Component_', 'FileName') {
            $dir = $components[$f.Component_].Directory_; $rel = & $long $f.FileName
            while ($dir -ne 'SetupFolder') { $rel = "$(& $long $dirs[$dir].DefaultDir)/$rel"; $dir = $dirs[$dir].Directory_Parent; if (-not $dir) { throw "$rel is outside the package's folder" } }
            [pscustomobject]@{ Path = $rel; Component = $f.Component_; Hash = (Get-FileHash -LiteralPath (Join-Path $expanded $f.File) -Algorithm SHA256).Hash }
        })
    }
    AfterAll {
        foreach ($o in $script:db, $script:installer) { if ($o) { $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($o) } }
        $script:db = $null; $script:installer = $null
        [GC]::Collect(); [GC]::WaitForPendingFinalizers(); [GC]::Collect()
        if ($script:work) { Remove-Item -LiteralPath $script:work -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'says it is unsigned, and comes with its SHA-256 and the list of its payload''s hashes' {
        Split-Path -Leaf $built.Msi | Should -BeExactly "wintelefluxana-$version-unsigned.msi"
        (Get-AuthenticodeSignature -LiteralPath $built.Msi).Status | Should -Be 'NotSigned'
        [IO.File]::ReadAllText("$($built.Msi).sha256") | Should -BeExactly "$((Get-FileHash -LiteralPath $built.Msi).Hash.ToLower())  wintelefluxana-$version-unsigned.msi`n"
        $listed = @([IO.File]::ReadAllText($built.PayloadList).TrimEnd("`n") -split "`n")
        $listed.Count | Should -Be $files.Count
        foreach ($f in $files) { $listed | Should -Contain "$($f.Hash.ToLower())  $($f.Path)" }
    }
    It 'holds exactly the release ZIP''s files and the package''s scripts, byte for byte, one component each' {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $want = @{}
        $zip = [IO.Compression.ZipFile]::OpenRead((Join-Path $work "release\wintelefluxana-$version.zip"))
        try {
            foreach ($e in $zip.Entries) {
                $s = $e.Open(); $sha = [Security.Cryptography.SHA256]::Create()
                try { $want[($e.FullName -replace '^wintelefluxana/', '')] = [BitConverter]::ToString($sha.ComputeHash($s)) -replace '-' } finally { $sha.Dispose(); $s.Dispose() }
            }
        } finally { $zip.Dispose() }
        foreach ($s in Get-ChildItem -LiteralPath (Join-Path $script:Repo 'msi\scripts') -File) { $want["msi/$($s.Name)"] = (Get-FileHash -LiteralPath $s.FullName).Hash }
        $want.Count | Should -BeGreaterThan 100
        @($files.Path | Sort-Object) | Should -Be @($want.Keys | Sort-Object)
        @($files | Where-Object { $want[$_.Path] -ne $_.Hash } | ForEach-Object Path) | Should -BeNullOrEmpty
        @($files.Component | Sort-Object -Unique).Count | Should -Be $files.Count
    }
    It 'is per machine and x64, of this version, with the derived product code' {
        $property['ALLUSERS'] | Should -Be '1'
        $property['ProductVersion'] | Should -Be $version
        $property['ProductCode'] | Should -BeExactly (Get-WtfMsiProductCode $version)
        $property['UpgradeCode'] | Should -BeExactly (Get-WtfMsiUpgradeCode)
        $summary = Get-Com $installer 'SummaryInformation' @($built.Msi, [int]0)
        Get-Com $summary 'Property' @([int]7) | Should -Be 'x64;1033'
        Remove-Com $summary
        foreach ($c in $components.Values) { ([int]$c.Attributes -band 256) | Should -Be 256 -Because "$($c.Component) is a 64-bit component" }
    }
    It 'installs into Program Files\wintelefluxana-setup, which nobody can change at install' {
        $d = Get-Row 'Directory' 'Directory', 'Directory_Parent', 'DefaultDir' | Where-Object Directory -eq 'SetupFolder'
        $d.Directory_Parent | Should -Be 'ProgramFiles64Folder'
        $d.DefaultDir | Should -Match '(^|\|)wintelefluxana-setup$'
        'SetupFolder' | Should -Not -BeExactly 'SETUPFOLDER' -Because 'only an all-capitals property can be set on the command line'
        $property.Keys | Should -Not -Contain 'WIXUI_INSTALLDIR'
        @(Get-Row 'Dialog' 'Dialog' | Where-Object Dialog -match 'InstallDir|Browse|Customize') | Should -BeNullOrEmpty
    }
    It 'records itself in HKLM as Get-WtfPackage reads it, has its own installed-apps entry and hides Windows Installer''s' {
        $reg = @(Get-Row 'Registry' 'Root', 'Key', 'Name', 'Value', 'Component_')
        @($reg | Where-Object Root -ne '2') | Should -BeNullOrEmpty -Because 'everything is in HKLM'
        $record = @{}; foreach ($r in $reg | Where-Object { $_.Component_ -eq 'PackageRecord' }) { $r.Key | Should -BeExactly 'SOFTWARE\wintelefluxana\Package'; $record[$r.Name] = $r.Value }
        @($record.Keys | Sort-Object) | Should -Be @('InstallFolder', 'ProductCode', 'Version')
        $record['InstallFolder'] | Should -BeExactly '[SetupFolder]'
        $record['ProductCode'] | Should -BeExactly '[ProductCode]'
        $record['Version'] | Should -BeExactly $version
        $entry = @{}; foreach ($r in $reg | Where-Object { $_.Component_ -eq 'InstalledAppsEntry' }) { $r.Key | Should -BeExactly 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\wintelefluxana'; $entry[$r.Name] = $r.Value }
        $entry['DisplayName'] | Should -Be 'wintelefluxana'
        $entry['DisplayVersion'] | Should -Be $version
        $entry['UninstallString'] | Should -BeExactly '"[System64Folder]WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "[SetupFolder]msi\Remove-Package.ps1"'
        $entry['NoModify'], $entry['NoRepair'] | Should -Be @('#1', '#1')
        $property['ARPSYSTEMCOMPONENT'] | Should -Be '1'
        @($reg | Where-Object { $_.Component_ -notin 'PackageRecord', 'InstalledAppsEntry' } | ForEach-Object { "$($_.Key)\$($_.Name)" }) | Should -Be @('SOFTWARE\wintelefluxana\Package\StartMenuEntry')
    }
    It 'adds one Start menu entry, for all users, that opens setup' {
        $s = @(Get-Row 'Shortcut' 'Directory_', 'Name', 'Target', 'Arguments', 'WkDir')
        $s.Count | Should -Be 1
        $s[0].Directory_ | Should -Be 'CommonPrograms'
        $s[0].Name | Should -Match '(^|\|)wintelefluxana setup$'
        $s[0].Target | Should -BeExactly '[System64Folder]WindowsPowerShell\v1.0\powershell.exe'
        $s[0].Arguments | Should -BeExactly '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "[SetupFolder]msi\Open-Setup.ps1"'
        $s[0].WkDir | Should -Be 'System64Folder'
        $parent = @{}; foreach ($d in Get-Row 'Directory' 'Directory', 'Directory_Parent') { $parent[$d.Directory] = $d.Directory_Parent }
        $parent['CommonPrograms'], $parent['CommonStartMenu'], $parent['CommonWindows'], $parent['CommonMicrosoft'] | Should -Be @('CommonStartMenu', 'CommonWindows', 'CommonMicrosoft', 'CommonAppDataFolder')
    }
    It 'upgrades in one transaction, removing the old version first, and refuses a downgrade' {
        [int]$execute['RemoveExistingProducts'].Sequence | Should -Be ([int]$execute['InstallInitialize'].Sequence + 1)
        $u = @(Get-Row 'Upgrade' 'UpgradeCode', 'VersionMin', 'VersionMax', 'ActionProperty')
        @($u | Where-Object UpgradeCode -ne (Get-WtfMsiUpgradeCode)) | Should -BeNullOrEmpty
        ($u | Where-Object ActionProperty -eq 'WIX_UPGRADE_DETECTED').VersionMax | Should -Be $version
        ($u | Where-Object ActionProperty -eq 'WIX_DOWNGRADE_DETECTED').VersionMin | Should -Be $version
        $l = @(Get-Row 'LaunchCondition' 'Condition', 'Description')
        $l.Count | Should -Be 1
        $l[0].Condition | Should -BeExactly 'NOT WIX_DOWNGRADE_DETECTED'
        $l[0].Description | Should -Match 'newer version of wintelefluxana is already installed'
    }
    It 'runs the uninstaller as SYSTEM only for a real uninstall, before anything is removed' {
        @($actions.Action | Sort-Object) | Should -Be @('OpenSetup', 'RemoveCollector', 'SetRemoveCollector') -Because 'a new custom action needs a decision about when it runs'
        $condition = 'REMOVE="ALL" AND NOT UPGRADINGPRODUCTCODE'
        $execute['RemoveCollector'].Condition | Should -BeExactly $condition
        $execute['SetRemoveCollector'].Condition | Should -BeExactly $condition
        $a = $actions | Where-Object Action -eq 'RemoveCollector'
        [int]$a.Type | Should -Be 3073 -Because 'a DLL action (1) that is deferred (1024), not impersonated (2048) and fails the installation when it fails'
        $a.Source, $a.Target | Should -Be @('Wix4UtilCA_X64', 'WixQuietExec')
        ($actions | Where-Object Action -eq 'SetRemoveCollector').Target | Should -BeExactly '"[System64Folder]WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "[SetupFolder]msi\Remove-Collector.ps1"'
        $at = [int]$execute['RemoveCollector'].Sequence
        [int]$execute['SetRemoveCollector'].Sequence | Should -BeLessThan $at
        $at | Should -BeGreaterThan ([int]$execute['InstallInitialize'].Sequence)
        foreach ($later in 'RemoveRegistryValues', 'RemoveShortcuts', 'RemoveFiles', 'InstallFinalize') { $at | Should -BeLessThan ([int]$execute[$later].Sequence) -Because $later }
    }
    It 'that condition, as Windows Installer evaluates it: <case> -> <runs>' -ForEach @(
        @{ case = 'uninstall'; set = @{ REMOVE = 'ALL' }; runs = 1 }
        @{ case = 'the old version being removed by an upgrade'; set = @{ REMOVE = 'ALL'; UPGRADINGPRODUCTCODE = '{06D9822A-F375-5C87-BFEF-A11DC41F59CA}' }; runs = 0 }
        @{ case = 'repair'; set = @{ REINSTALL = 'ALL' }; runs = 0 }
        @{ case = 'install'; set = @{}; runs = 0 }
    ) {
        Set-Com $installer 'UILevel' @([int]2)
        $session = Invoke-Com $installer 'OpenPackage' @($built.Msi, [int]1)      # a session to evaluate in; nothing is run
        try {
            foreach ($k in $set.Keys) { Set-Com $session 'Property' @($k, $set[$k]) }
            Invoke-Com $session 'EvaluateCondition' @($execute['RemoveCollector'].Condition) | Should -Be $runs
        } finally { Remove-Com $session; [GC]::Collect(); [GC]::WaitForPendingFinalizers() }
    }
    It 'offers to open setup only on the last page of the full interface, never otherwise' {
        $a = $actions | Where-Object Action -eq 'OpenSetup'
        ([int]$a.Type -band 0x3F) | Should -Be 34
        ([int]$a.Type -band (1024 -bor 2048)) | Should -Be 0 -Because 'as the person at the screen, not deferred and not as SYSTEM'
        $a.Target | Should -BeExactly '"[System64Folder]WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "[SetupFolder]msi\Open-Setup.ps1"'
        $execute.Keys | Should -Not -Contain 'OpenSetup'
        @(Get-Row 'InstallUISequence' 'Action' | Where-Object Action -eq 'OpenSetup') | Should -BeNullOrEmpty
        $events = @(Get-Row 'ControlEvent' 'Dialog_', 'Control_', 'Event', 'Argument', 'Condition' | Where-Object Argument -eq 'OpenSetup')
        $events.Count | Should -Be 1
        $events[0].Dialog_, $events[0].Control_, $events[0].Event | Should -Be @('ExitDialog', 'Finish', 'DoAction')
        $events[0].Condition | Should -BeExactly 'WIXUI_EXITDIALOGOPTIONALCHECKBOX = 1 AND NOT Installed AND UILevel = 5 AND UserSID <> "S-1-5-18"'
        $property['WIXUI_EXITDIALOGOPTIONALCHECKBOXTEXT'] | Should -Be 'Open wintelefluxana setup now'
    }
}
