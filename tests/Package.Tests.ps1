# Running the installer from a folder that belongs to a Windows Installer package: recognising it, handing the tray over to
# it and retiring an earlier setup folder (with rollback), where generated files and reports go, and what is refused.
# Test folders and a test registry key under HKCU only: never the real HKLM key or Program Files.
BeforeDiscovery { $script:isAdminD = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\Tray.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $script:Code = '{0F6B1D2A-1111-4222-8333-ABCDEF012345}'
    function New-Root { Join-Path $env:ProgramData ('wtf-pkg-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) }      # its parents are ones the checks accept
    function New-Release([string]$Path, [string]$Version = '1.14.0') {
        [void][IO.Directory]::CreateDirectory((Join-Path $Path 'scripts'))
        [IO.File]::WriteAllText((Join-Path $Path 'VERSION'), "$Version`n"); [IO.File]::WriteAllText((Join-Path $Path 'install.ps1'), "# $Version")
        [IO.File]::WriteAllText((Join-Path $Path 'scripts\a.psm1'), $Version)
    }
    # A package's folder as Windows Installer leaves it in Program Files: users read, administrators change.
    function New-PackageFolder([string]$Path, [string]$Version = '1.14.0') {
        New-PublicReadDirectory -Path $Path | Should -BeNullOrEmpty       # its missing parents too
        New-Release $Path $Version
        New-PublicReadDirectory -Path $Path | Should -BeNullOrEmpty       # the files: owned by Administrators
    }
    function New-Registration([string]$Folder, [string]$Version = '1.14.0', [string]$ProductCode = $script:Code) { [pscustomobject]@{ InstallFolder = $Folder; Version = $Version; ProductCode = $ProductCode } }
    function Get-Snapshot([string]$Path) {
        # Every file and folder with its content, write time and permissions: equal means untouched. (NTFS updates a folder's time late.)
        @(Get-Item -LiteralPath $Path -Force) + @(Get-ChildItem -LiteralPath $Path -Recurse -Force) | ForEach-Object {
            "$($_.FullName)|$(if (-not $_.PSIsContainer) { $_.LastWriteTimeUtc.Ticks })|$((Get-Acl -LiteralPath $_.FullName).Sddl)|$(if (-not $_.PSIsContainer) { (Get-FileHash -LiteralPath $_.FullName).Hash })" }
    }
    function Get-Leftover([string]$Root) { @(Get-ChildItem -LiteralPath $Root -Directory -Force | Where-Object Name -Match '^setup\.' | ForEach-Object Name) }
    function Test-UserReads([string]$File) { Invoke-AsStandardUser { try { $null = [IO.File]::ReadAllText($File); $true } catch { $false } } }
}

Describe 'Recognising an installed package (Get-WtfPackage)' {
    BeforeEach { $script:root = New-Root; $script:pkg = Join-Path $root 'wintelefluxana-setup' }
    AfterEach { if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force } }
    It 'no record: neither a package nor a managed PC, and nothing to say' {
        $p = Get-WtfPackage -Folder (Join-Path $script:Repo 'src') -Registration $null
        $p.IsPackage, $p.InFolder, $p.Managed | Should -Be @($false, $false, $false)
        $p.Problem | Should -BeNullOrEmpty
    }
    It 'run from the registered folder, with everything agreeing: the package (needs admin)' -Skip:(-not $isAdminD) {
        New-PackageFolder $pkg
        foreach ($as in $pkg, "$pkg\", $pkg.ToUpper()) {
            $p = Get-WtfPackage -Folder $as -Registration (New-Registration "$pkg\")
            $p.Problem | Should -BeNullOrEmpty
            $p.IsPackage | Should -BeTrue
            $p.Folder, $p.Version, $p.ProductCode | Should -Be @($pkg, '1.14.0', $script:Code)
        }
    }
    It 'run from anywhere else: not the package, but the PC has one' {
        New-Release $pkg
        foreach ($as in $root, "$pkg-copy", (Join-Path $pkg 'scripts')) {
            $p = Get-WtfPackage -Folder $as -Registration (New-Registration $pkg)
            $p.IsPackage, $p.InFolder, $p.Managed | Should -Be @($false, $false, $true) -Because $as
        }
    }
    It 'a record without its folder does not count as an installed package, and is named' {
        $p = Get-WtfPackage -Folder $script:Repo -Registration (New-Registration $pkg)
        $p.Managed | Should -BeFalse
        $p.Problem | Should -Match 'holds no wintelefluxana installer'
    }
    It 'a record with an unusable folder is not used: <folder>' -TestCases @(
        @{ folder = '' }, @{ folder = 'wintelefluxana-setup' }, @{ folder = '\\server\share\setup' }, @{ folder = 'C:\' }
        @{ folder = '%ProgramFiles%\wintelefluxana-setup' }, @{ folder = 'C:\%x%\setup' }, @{ folder = 'C:\a:b\setup' }, @{ folder = 'C:relative' }
    ) {
        $p = Get-WtfPackage -Folder $script:Repo -Registration (New-Registration $folder)
        $p.IsPackage, $p.Managed | Should -Be @($false, $false)
        $p.Problem | Should -Match 'names no usable folder'
    }
    It 'in the registered folder but <why>: not a package, with the reason (needs admin)' -Skip:(-not $isAdminD) -TestCases @(
        @{ why = 'another version is there'; change = { param($p, $r) $r.Version = '1.15.0' }; rx = "says version '1\.15\.0'.*holds '1\.14\.0'" }
        @{ why = 'the record has no version'; change = { param($p, $r) $r.Version = '' }; rx = 'says version' }
        @{ why = 'the product code is not one'; change = { param($p, $r) $r.ProductCode = 'x' }; rx = 'no valid product code' }
        @{ why = 'Users can change the folder'; change = { param($p, $r) $null = & icacls.exe $p /grant '*S-1-5-32-545:(OI)(CI)M' /Q }; rx = 'non-administrators can change' }
        @{ why = 'Users can change one file in it'; change = { param($p, $r) $null = & icacls.exe "$p\scripts\a.psm1" /grant '*S-1-5-32-545:M' /Q }; rx = 'non-administrators can change .*a\.psm1' }
        @{ why = 'the signed-in user owns a file in it'; change = { param($p, $r) $null = & icacls.exe "$p\install.ps1" /setowner "*$([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)" /Q }; rx = 'non-administrators can change .*install\.ps1 \(owned by' }
        @{ why = 'a junction is in it'; change = { param($p, $r) $null = & cmd.exe /c mklink /J "$p\docs" "$p\scripts" }; rx = 'docs \(is a link or junction' }
    ) {
        New-PackageFolder $pkg
        $reg = New-Registration $pkg
        & $change $pkg $reg
        try {
            $p = Get-WtfPackage -Folder $pkg -Registration $reg
            $p.IsPackage | Should -BeFalse
            $p.InFolder, $p.Managed | Should -Be @($true, $true)
            $p.Problem | Should -Match $rx
            (Get-InstallConflict -Package $p -Version '1.14.0').Code | Should -Be 6 -Because 'nothing may be installed from it'
        } finally { if (Test-Path "$pkg\docs") { [IO.Directory]::Delete("$pkg\docs", $false) } }
    }
    It 'reached through a junction: not a package (needs admin)' -Skip:(-not $isAdminD) {
        New-PackageFolder $pkg
        $null = & cmd.exe /c mklink /J "$root\via" "$pkg"
        try {
            $p = Get-WtfPackage -Folder "$root\via" -Registration (New-Registration "$root\via")
            $p.IsPackage | Should -BeFalse
            $p.Problem | Should -Match 'via is a link or junction'
        } finally { [IO.Directory]::Delete("$root\via", $false) }
    }
    It 'reads the record from HKLM in the 64-bit view, and what is written there arrives (read back through a test key)' {
        $src = [IO.File]::ReadAllText((Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1'))
        $src | Should -Match "(?m)^\`$script:PackageRegistryHive = 'LocalMachine'"
        $src | Should -Match "(?m)^\`$script:PackageRegistryKey = 'SOFTWARE\\wintelefluxana\\Package'"
        $src | Should -Match 'RegistryView\]::Registry64'
        $test = "Software\wintelefluxana-test-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        $m = Get-Module Wtf.Common
        try {
            & $m { param($k) $script:PackageRegistryHive = 'CurrentUser'; $script:PackageRegistryKey = $k } $test
            Get-WtfPackageRegistration | Should -BeNullOrEmpty
            $k = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($test)
            $k.SetValue('InstallFolder', 'C:\Program Files\wintelefluxana-setup\'); $k.SetValue('Version', '1.14.0'); $k.SetValue('ProductCode', $script:Code); $k.Dispose()
            $r = Get-WtfPackageRegistration
            $r.InstallFolder, $r.Version, $r.ProductCode | Should -Be @('C:\Program Files\wintelefluxana-setup\', '1.14.0', $script:Code)
        } finally {
            [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($test, $false)
            & $m { $script:PackageRegistryHive = 'LocalMachine'; $script:PackageRegistryKey = 'SOFTWARE\wintelefluxana\Package' }
        }
    }
}

Describe 'What is refused before anything changes (Get-InstallConflict)' {
    BeforeAll {
        function New-State([bool]$IsPackage, [bool]$InFolder, [bool]$Managed, [string]$Problem = '') {
            [pscustomobject]@{ IsPackage = $IsPackage; InFolder = $InFolder; Managed = $Managed; Folder = 'C:\Program Files\wintelefluxana-setup'; Version = '1.14.0'; ProductCode = ''; Problem = $Problem }
        }
    }
    It 'nothing on an ordinary PC: a first install, the same version, a newer one' {
        $none = New-State $false $false $false
        foreach ($have in $null, '', '1.14.0', '1.13.1', '1.9.0') { Get-InstallConflict -Package $none -InstalledVersion $have -Version '1.14.0' | Should -BeNullOrEmpty -Because "installed: '$have'" }
    }
    It 'nothing for the package itself, also over an older install made with get.ps1 or the ZIP' {
        Get-InstallConflict -Package (New-State $true $true $true) -InstalledVersion '1.13.1' -Version '1.14.0' | Should -BeNullOrEmpty
    }
    It 'a ZIP or get.ps1 copy on a PC with the package: 6, naming the package''s installer and the releases page' {
        $c = Get-InstallConflict -Package (New-State $false $false $true) -InstalledVersion '1.14.0' -Version '1.15.0'
        $c.Code | Should -Be 6
        $c.Message | Should -Match ([regex]::Escape('C:\Program Files\wintelefluxana-setup\install.ps1'))
        $c.Message | Should -Match 'https://github\.com/Berman510/wintelefluxana/releases'
        $c.Message | Should -Match 'Nothing was changed'
    }
    It 'an older version over a newer install: 7, also from the package, compared as versions and not as text' {
        foreach ($p in (New-State $false $false $false), (New-State $true $true $true)) {
            $c = Get-InstallConflict -Package $p -InstalledVersion '1.14.0' -Version '1.9.3'
            $c.Code | Should -Be 7
            $c.Message | Should -Match 'wintelefluxana 1\.14\.0 is installed, and this is the older 1\.9\.3\. Nothing was changed'
        }
    }
    It 'does not compare what is not a version (a build without a VERSION file)' {
        $none = New-State $false $false $false
        Get-InstallConflict -Package $none -InstalledVersion '1.14.0' -Version 'dev' | Should -BeNullOrEmpty
        Get-InstallConflict -Package $none -InstalledVersion 'dev' -Version '1.0.0' | Should -BeNullOrEmpty
    }
}

Describe 'The installer asks these questions first (install.ps1)' {
    BeforeAll {
        $script:ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Repo 'src\install.ps1'), [ref]$null, [ref]$null)
        function Get-CallOffset([string]$Name) {
            $all = @($script:ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and "$($n.GetCommandName())" -eq $Name }, $true) | ForEach-Object { $_.Extent.StartOffset })
            $all.Count | Should -BeGreaterThan 0 -Because "$Name is called"
            ($all | Measure-Object -Minimum).Minimum
        }
    }
    It 'before the wizard, HWiNFO, the local InfluxDB and Grafana, and the service' {
        $at = Get-CallOffset 'Get-InstallConflict'
        foreach ($later in 'Invoke-InstallWizard', 'Invoke-HwinfoPrerequisite', 'New-RestrictedDirectory', 'Initialize-OutputDirectory', 'Stop-Service', 'Initialize-InstallRoot', 'Remove-CollectorStagingLeftover', 'New-CollectorStagingDirectory', 'New-CollectorProfile') { Get-CallOffset $later | Should -BeGreaterThan $at -Because $later }
        "$($script:ast.Extent.Text)".IndexOf('Install-LocalStack.ps1''') | Should -BeGreaterThan $at
    }
    It 'the data folder is made ours, or refused, before anything in it is read or a local InfluxDB and Grafana go into it' {
        $at = Get-CallOffset 'Initialize-ProtectedDataDirectory'
        Get-CallOffset 'Get-AncestorTrustProblem' | Should -BeLessThan $at
        foreach ($later in 'Read-SensorChoice', 'New-RestrictedDirectory') { Get-CallOffset $later | Should -BeGreaterThan $at -Because $later }
        "$($script:ast.Extent.Text)".IndexOf('Install-LocalStack.ps1'') @') | Should -BeGreaterThan $at
    }
    It 'the root above the program folder is opened to readers before the program folder is made in it' {
        Get-CallOffset 'New-ProtectedInstallDirectory' | Should -BeGreaterThan (Get-CallOffset 'Initialize-InstallRoot')
    }
    It 'every exit code install.ps1 and uninstall.ps1 can end with is in their help and in docs/installation.md' {
        $doc = [IO.File]::ReadAllText((Join-Path $script:Repo 'docs\installation.md'))
        foreach ($x in @{ File = 'install.ps1'; Rx = '\bFail (\d+)\b|\bCode = (\d+)' }, @{ File = 'uninstall.ps1'; Rx = '\bexit (\d+)\b' }) {
            $text = [IO.File]::ReadAllText((Join-Path $script:Repo "src\$($x.File)"))
            if ($x.File -eq 'install.ps1') { $text += [IO.File]::ReadAllText((Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1')) }
            $help = [regex]::Match($text, '(?s)Exit codes: (.*?)\r?\n\r?\n').Groups[1].Value
            $codes = @([regex]::Matches($text, $x.Rx) | ForEach-Object { "$($_.Groups[1].Value)$($_.Groups[2].Value)" } | Sort-Object -Unique)
            $codes.Count | Should -BeGreaterThan 2
            $docs = [regex]::Match($doc, "(?s)\*\*Exit codes$(if ($x.File -eq 'uninstall.ps1') { ' of `uninstall\.ps1`' }):?\*\*:?(.*?)\r?\n\r?\n").Groups[1].Value
            foreach ($c in $codes) {
                $help | Should -Match "(^|[|\s])$c " -Because "$($x.File) can exit with $c"
                $docs | Should -Match "``$c``" -Because "docs/installation.md lists $($x.File)'s exit code $c"
            }
        }
    }
}

Describe 'Handing the tray over to a package (Switch-SetupFolderToPackage)' {
    BeforeEach {
        $script:base = New-Root; $script:root = Join-Path $base 'pf\wintelefluxana'; $script:data = Join-Path $base 'pd'; $script:pkg = Join-Path $base 'pf\wintelefluxana-setup'
        if (([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            New-PackageFolder $pkg; New-PublicReadDirectory -Path $root | Should -BeNullOrEmpty
            New-Release (Join-Path $root 'setup') '1.13.1'
            $script:before = Get-Snapshot $pkg
        }
    }
    AfterEach { if (Test-Path -LiteralPath $base) { Remove-Item -LiteralPath $base -Recurse -Force } }
    It 'names the package''s folder for the tray and deletes the earlier setup folder at the commit, not before (needs admin)' -Skip:(-not $isAdminD) {
        $s = Switch-SetupFolderToPackage -PackageFolder $pkg -InstallRoot $root -DataRoot $data
        $s.Directory | Should -Be $pkg
        Test-Path "$root\setup" | Should -BeFalse
        [IO.File]::ReadAllText((Join-Path $s.Old 'install.ps1')) | Should -Be '# 1.13.1'
        Complete-SetupFolderUpdate -Step $s -InstallRoot $root
        Test-Path "$root\setup" | Should -BeFalse; Get-Leftover $root | Should -BeNullOrEmpty
        Get-Snapshot $pkg | Should -Be $before -Because 'the package''s folder belongs to Windows Installer'
    }
    It 'a rollback puts the earlier setup folder back and leaves the package''s folder as it was (needs admin)' -Skip:(-not $isAdminD) {
        $setup = Get-Snapshot "$root\setup"
        $s = Switch-SetupFolderToPackage -PackageFolder $pkg -InstallRoot $root -DataRoot $data
        Undo-SetupFolderUpdate -Step $s -InstallRoot $root
        Get-Snapshot "$root\setup" | Should -Be $setup
        Get-Leftover $root | Should -BeNullOrEmpty
        Get-Snapshot $pkg | Should -Be $before
    }
    It 'a rollback with nothing to put back never deletes the package''s folder, even when it is under the install root (needs admin)' -Skip:(-not $isAdminD) {
        # Undo-SetupFolderUpdate used to delete the step's Directory: here that is the package.
        $inside = Join-Path $root 'package'; New-PackageFolder $inside; Remove-Item "$root\setup" -Recurse -Force
        $s = Switch-SetupFolderToPackage -PackageFolder $inside -InstallRoot $root -DataRoot $data
        $s.Changed | Should -BeFalse
        Undo-SetupFolderUpdate -Step $s -InstallRoot $root
        Complete-SetupFolderUpdate -Step $s -InstallRoot $root
        Test-Path "$inside\install.ps1" | Should -BeTrue
    }
    It 'killed after the folder was moved aside: <next> (needs admin)' -Skip:(-not $isAdminD) -TestCases @(
        @{ next = 'the next run from the package finishes the job'; from = 'package' }
        @{ next = 'the next run from a download (the package removed since) still has the earlier folder to restore'; from = 'download' }
    ) {
        $null = Switch-SetupFolderToPackage -PackageFolder $pkg -InstallRoot $root -DataRoot $data      # no commit, no rollback: the process died
        Get-Leftover $root | Should -HaveCount 1
        if ($from -eq 'package') {
            $s = Switch-SetupFolderToPackage -PackageFolder $pkg -InstallRoot $root -DataRoot $data
            [IO.File]::ReadAllText((Join-Path $s.Old 'install.ps1')) | Should -Be '# 1.13.1' -Because 'a rollback of this run must still find it'
            Get-Leftover $root | Should -HaveCount 1
            Complete-SetupFolderUpdate -Step $s -InstallRoot $root
            Test-Path "$root\setup" | Should -BeFalse
        } else {
            $src = Join-Path $base 'download'; New-Release $src '1.14.1'
            $s = Update-SetupFolder -Source $src -InstallRoot $root -DataRoot $data
            Undo-SetupFolderUpdate -Step $s -InstallRoot $root
            [IO.File]::ReadAllText("$root\setup\install.ps1") | Should -Be '# 1.13.1'
        }
        Get-Leftover $root | Should -BeNullOrEmpty
        Get-Snapshot $pkg | Should -Be $before
    }
    It 'leaves a folder at setup that is not an earlier installer, or a junction, alone and says so (needs admin)' -Skip:(-not $isAdminD) {
        Remove-Item "$root\setup" -Recurse -Force; [void][IO.Directory]::CreateDirectory("$root\setup"); Set-Content "$root\setup\mine.txt" 'keep'
        $s = Switch-SetupFolderToPackage -PackageFolder $pkg -InstallRoot $root -DataRoot $data
        $s.Kept | Should -Match 'not an earlier wintelefluxana setup folder'
        Complete-SetupFolderUpdate -Step $s -InstallRoot $root
        Get-Content "$root\setup\mine.txt" | Should -Be 'keep'
        Remove-Item "$root\setup" -Recurse -Force
        $null = & cmd.exe /c mklink /J "$root\setup" "$pkg"
        try {
            $s = Switch-SetupFolderToPackage -PackageFolder $pkg -InstallRoot $root -DataRoot $data
            $s.Kept | Should -Match 'link or junction'; $s.Changed | Should -BeFalse
            Get-Snapshot $pkg | Should -Be $before
        } finally { [IO.Directory]::Delete("$root\setup", $false) }
    }
    It 'refuses a package folder that overlaps the setup folder (needs admin)' -Skip:(-not $isAdminD) {
        foreach ($p in "$root\setup", "$root\setup\inner", $root) { { Switch-SetupFolderToPackage -PackageFolder $p -InstallRoot $root } | Should -Throw '*overlap*' }
        Test-Path "$root\setup\install.ps1" | Should -BeTrue
    }
    It 'keeps incident reports of earlier versions: <how> moves them to the administrators-only folder (needs admin)' -Skip:(-not $isAdminD) -TestCases @(@{ how = 'taking over' }, @{ how = 'replacing the folder from a download' }) {
        [void][IO.Directory]::CreateDirectory("$root\setup\output\incidents"); Set-Content "$root\setup\output\incidents\crash.md" 'report'
        # As get.ps1 leaves the setup folder: only administrators can change it, every user can read it.
        New-PublicReadDirectory -Path "$root\setup" | Should -BeNullOrEmpty
        Test-UserReads "$root\setup\output\incidents\crash.md" | Should -BeTrue
        $s = if ($how -eq 'taking over') { Switch-SetupFolderToPackage -PackageFolder $pkg -InstallRoot $root -DataRoot $data }
             else { $src = Join-Path $base 'download'; New-Release $src '1.14.1'; Update-SetupFolder -Source $src -InstallRoot $root -DataRoot $data }
        Complete-SetupFolderUpdate -Step $s -InstallRoot $root
        $kept = @(Get-ChildItem "$data\incidents" -Recurse -File)
        $kept.Name | Should -Be 'crash.md'
        Test-UserReads $kept[0].FullName | Should -BeFalse
    }
}

Describe 'Generated files of an install from a package' {
    BeforeEach { $script:root = New-Root; $script:out = Join-Path $root 'output' }
    AfterEach { if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force } }
    It 'go to the data folder from the package''s folder (also when it is not accepted as a package), else next to the scripts as before' {
        $in = [pscustomobject]@{ IsPackage = $false; InFolder = $true }; $not = [pscustomobject]@{ IsPackage = $false; InFolder = $false }
        Get-DefaultOutputDirectory -Package $in -ScriptRoot 'C:\pkg' -DataRoot 'C:\ProgramData\x' | Should -Be 'C:\ProgramData\x\output'
        Get-DefaultOutputDirectory -Package $in -ScriptRoot 'C:\pkg' | Should -Be (Join-Path $env:ProgramData 'wintelefluxana\output')
        Get-DefaultOutputDirectory -Package $not -ScriptRoot 'C:\zip' -DataRoot 'C:\ProgramData\x' | Should -Be 'C:\zip\output'
    }
    It 'the config and hardware profile are for administrators only; a browser can read the dashboards to import; nothing can be changed (needs admin)' -Skip:(-not $isAdminD) {
        Initialize-OutputDirectory -Path $out -InstallRoot 'C:\nowhere' -DataRoot $root | Should -BeNullOrEmpty
        foreach ($f in 'dashboard.json', 'dashboard-1.x.json', 'overview.json', 'case-display.json', 'canvas.json', 'telegraf.conf', 'hardware-profile.json', 'hardware-profile-1.x.json') { [IO.File]::WriteAllText((Join-Path $out $f), '{}') }
        Test-UserReads "$out\telegraf.conf" | Should -BeFalse -Because 'a new file is closed from the start, before the second call'
        Initialize-OutputDirectory -Path $out -InstallRoot 'C:\nowhere' -DataRoot $root | Should -BeNullOrEmpty
        foreach ($f in 'dashboard.json', 'dashboard-1.x.json', 'overview.json', 'case-display.json', 'canvas.json') { Test-UserReads "$out\$f" | Should -BeTrue -Because $f }
        foreach ($f in 'telegraf.conf', 'hardware-profile.json', 'hardware-profile-1.x.json') { Test-UserReads "$out\$f" | Should -BeFalse -Because $f }
        @(Invoke-AsStandardUser { [IO.Directory]::GetFiles($out) }) | Should -HaveCount 8 -Because 'a file dialog lists the folder'
        Invoke-AsStandardUser { try { [IO.File]::WriteAllText("$out\planted.json", 'x'); 'written' } catch { 'refused' } } | Should -Be 'refused'
        Test-UserReads "$root\output\..\other" | Should -BeFalse
        Test-AdminOnlyAcl -Path $root | Should -BeTrue
        foreach ($f in Get-ChildItem $out) { Test-AdminOnlyAcl -Path $f.FullName -Explain | Should -BeNullOrEmpty -Because $f.Name }
    }
    It 'refuses files someone else could have prepared, and takes over an empty data folder a user made (needs admin)' -Skip:(-not $isAdminD) {
        # C:\ProgramData lets every user create a folder, and the dashboards there are imported into Grafana.
        [void][IO.Directory]::CreateDirectory($root); $null = & icacls.exe $root /grant '*S-1-5-32-545:(OI)(CI)M' /Q
        [void][IO.Directory]::CreateDirectory($out); Set-Content "$out\telegraf.conf" 'planted'
        Initialize-OutputDirectory -Path $out -DataRoot $root | Should -Match 'cannot be trusted'
        Get-Content "$out\telegraf.conf" | Should -Be 'planted'
        Remove-Item $out -Recurse -Force
        Initialize-OutputDirectory -Path $out -DataRoot $root | Should -BeNullOrEmpty
        Test-AdminOnlyAcl -Path $root | Should -BeTrue
    }
    It 'refuses an output folder that is a junction (needs admin)' -Skip:(-not $isAdminD) {
        $null = New-RestrictedDirectory -Path $root; $to = Join-Path $TestDrive 'elsewhere'; [void][IO.Directory]::CreateDirectory($to)
        $null = & cmd.exe /c mklink /J "$out" "$to"
        try { Initialize-OutputDirectory -Path $out -DataRoot $root | Should -Match 'link or junction' } finally { [IO.Directory]::Delete($out, $false) }
    }
    It 'without administrator rights: says so instead of failing half-way' {
        if (Test-WtfElevated) { Invoke-AsStandardUser { Initialize-OutputDirectory -Path $out -DataRoot $root } | Should -Match 'only administrators' }
        else { Initialize-OutputDirectory -Path $out -DataRoot $root | Should -Match 'only administrators' }
        Test-Path $root | Should -BeFalse
    }
}

Describe 'Where incident reports go by default' {
    BeforeAll {
        $script:m = [pscustomobject]@{ paths = [pscustomobject]@{ installRoot = 'C:\Apps\wtfa\'; dataRoot = 'C:\Data\wtfa' } }
        $script:in = [pscustomobject]@{ InFolder = $true }; $script:not = [pscustomobject]@{ InFolder = $false }
    }
    It 'the installed setup folder and the package''s folder: the administrators-only data folder' {
        foreach ($c in @(@($not, 'C:\Apps\wtfa\setup'), @($in, 'C:\Program Files\wintelefluxana-setup'))) {
            $d = Get-DefaultReportDirectory -Package $c[0] -Manifest $m -ScriptRoot $c[1]
            $d.Path | Should -Be 'C:\Data\wtfa\incidents'; $d.Protected | Should -BeTrue
        }
    }
    It 'the package''s folder without a readable manifest: still the data folder, never the package' {
        $d = Get-DefaultReportDirectory -Package $in -Manifest $null -ScriptRoot 'C:\Program Files\wintelefluxana-setup'
        $d.Path | Should -Be (Join-Path $env:ProgramData 'wintelefluxana\incidents'); $d.Protected | Should -BeTrue
    }
    It 'a copy that is not installed: next to it, as before' {
        foreach ($mf in $m, $null) {
            $d = Get-DefaultReportDirectory -Package $not -Manifest $mf -ScriptRoot 'C:\Apps\wtfa-download'
            $d.Path | Should -Be 'C:\Apps\wtfa-download\output\incidents'; $d.Protected | Should -BeFalse
        }
    }
}
