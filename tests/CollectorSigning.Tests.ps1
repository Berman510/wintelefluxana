# Signing the 2.0 collector: the workflow that holds the project's only cloud identity
# (.github/workflows/sign-collector.yml) stays as narrow as docs/development.md says, and the checks on
# a signed single-file build (tools/CollectorPackage.psm1). No signing, network or .NET build here.
BeforeDiscovery {
    $wf = Join-Path (Split-Path -Parent $PSScriptRoot) '.github\workflows'
    $script:Workflows = @(Get-ChildItem $wf -File | Where-Object Extension -in '.yml', '.yaml' | ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } })
}
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $script:Repo 'tools\CollectorPackage.psm1') -Force
    $script:SignPath = Join-Path $script:Repo '.github\workflows\sign-collector.yml'
    $script:SignText = [IO.File]::ReadAllText($script:SignPath).Replace("`r`n", "`n")

    function ConvertFrom-WorkflowText([string]$Text) {
        <#
        The block-style YAML the workflows use, flattened to an ordered list of @{ Path; Value }:
        'jobs.sign.permissions.id-token' = 'write', 'jobs.sign.steps[0].uses' = 'owner/repo@sha'. Block scalars
        (run: |) keep their text. Windows PowerShell has no YAML parser; a construct this one does not know
        (tabs, anchors, a quoted or odd key, a multi-line plain value) throws, so it cannot hide anything.
        #>
        $out = New-Object System.Collections.Generic.List[object]
        $stack = New-Object System.Collections.Generic.List[object]       # @{ Indent; Path; Item }
        $lines = $Text.Replace("`r`n", "`n").Split("`n"); $n = 0
        while ($n -lt $lines.Count) {
            $line = $lines[$n]; $n++
            if ($line -match '^\s*(#.*)?$') { continue }
            if ($line -match "`t" -or $line -notmatch '^( *)(- )?(.*)$') { throw "line ${n}: not understood: $line" }
            $indent = $Matches[1].Length; $dash = [bool]$Matches[2]; $body = $Matches[3]
            while ($stack.Count -and ($stack[$stack.Count - 1].Indent -gt $indent -or ($stack[$stack.Count - 1].Indent -eq $indent -and -not ($dash -and -not $stack[$stack.Count - 1].Dash)))) { $stack.RemoveAt($stack.Count - 1) }
            $parent = if ($stack.Count) { $stack[$stack.Count - 1] } else { $null }
            $base = if ($parent) { $parent.Path } else { '' }
            if ($dash) {
                if (-not $parent) { throw "line ${n}: a list outside a key" }
                $base = "$base[$($parent.Next)]"; $parent.Next++
                $stack.Add(@{ Indent = $indent; Path = $base; Next = 0; Dash = $true })
                $indent += 2
                if ($body -notmatch '^[A-Za-z0-9_-]+:( |$)') { $out.Add([pscustomobject]@{ Path = $base; Value = ($body -replace '\s+#.*$', '').Trim("'", '"') }); continue }
            }
            if ($body -notmatch '^([A-Za-z0-9_-]+):(?: +(.*))?$') { throw "line ${n}: not understood: $line" }
            $path = $(if ($base) { "$base." }) + $Matches[1]; $value = "$($Matches[2])"
            if ($value -match '^[|>][+-]?\s*$') {
                $block = @()
                while ($n -lt $lines.Count -and ($lines[$n] -match '^\s*$' -or $lines[$n] -match "^ {$($indent + 1),}")) { $block += $lines[$n].Trim(); $n++ }
                $out.Add([pscustomobject]@{ Path = $path; Value = ($block -join "`n").Trim() }); continue
            }
            if ($value -match '^[&*!]') { throw "line ${n}: YAML anchors and tags are not understood" }
            if ($value -notmatch '^[''"]') { $value = ($value -replace '(^|\s+)#.*$', '').Trim() }
            $out.Add([pscustomobject]@{ Path = $path; Value = $value })
            $stack.Add(@{ Indent = $indent; Path = $path; Next = 0; Dash = $false })
        }
        , $out.ToArray()
    }
    function Get-Value($Yaml, [string]$Path) { $h = @($Yaml | Where-Object { $_.Path -ceq $Path }); if ($h.Count -eq 1) { $h[0].Value } elseif ($h.Count) { throw "$Path is given twice" } }
    function Get-Child($Yaml, [string]$Path) {
        # The keys right below a path, in order ('' = the top level).
        $prefix = if ($Path) { "$Path." } else { '' }
        @($Yaml | Where-Object { $_.Path.StartsWith($prefix, [StringComparison]::Ordinal) -and $_.Path.Substring($prefix.Length) -match '^[A-Za-z0-9_-]+$' } | ForEach-Object { $_.Path.Substring($prefix.Length) })
    }

    function Get-SigningWorkflowProblem([string]$Text) {
        <# Every way the text departs from the reviewed design of sign-collector.yml; none = as designed. #>
        try { $y = ConvertFrom-WorkflowText $Text } catch { return "unreadable: $_" }
        $p = New-Object System.Collections.Generic.List[string]
        $same = { param($What, $Got, $Want) if ((@($Got) -join ' | ') -cne (@($Want) -join ' | ')) { $p.Add("$What is '$(@($Got) -join ' | ')', not '$(@($Want) -join ' | ')'") } }
        $under = { param($Path) @($y | Where-Object { $_.Path.StartsWith("$Path.", [StringComparison]::Ordinal) } | ForEach-Object { "$($_.Path.Substring($Path.Length + 1))=$($_.Value)" }) }

        & $same 'top level' (Get-Child $y '') @('name', 'on', 'permissions', 'jobs')
        # Triggers: by hand only.
        & $same 'trigger' (Get-Child $y 'on') 'workflow_dispatch'
        & $same 'trigger value' "$(Get-Value $y 'on')$(Get-Value $y 'on.workflow_dispatch')$(& $under 'on.workflow_dispatch')" ''
        # Permissions: nothing by default, and per job exactly this.
        & $same 'default permissions' (@(Get-Value $y 'permissions') + @(Get-Child $y 'permissions')) '{}'
        & $same 'jobs' (Get-Child $y 'jobs') @('build', 'sign', 'verify')
        foreach ($j in @{ build = 'contents=read'; sign = 'id-token=write'; verify = 'contents=read' }.GetEnumerator()) {
            & $same "$($j.Key) permissions" (@(Get-Value $y "jobs.$($j.Key).permissions" | Where-Object { $_ }) + @(& $under "jobs.$($j.Key).permissions")) $j.Value
        }
        # The environment (the owner's approval) is on the signing job and only there.
        & $same 'environments' @($y | Where-Object { $_.Path -match '^jobs\.[^.]+\.environment' } | ForEach-Object { "$($_.Path)=$($_.Value)" }) 'jobs.sign.environment=release-signing'
        foreach ($j in 'build', 'sign') { & $same "$j condition" (Get-Value $y "jobs.$j.if") "github.ref == 'refs/heads/2.0-beta'" }
        & $same 'verify condition' (Get-Value $y 'jobs.verify.if') @($null)
        & $same 'sign needs' (Get-Value $y 'jobs.sign.needs') 'build'
        & $same 'verify needs' (Get-Value $y 'jobs.verify.needs') '[build, sign]'
        foreach ($x in @($y | Where-Object { $_.Path -match '\.(continue-on-error|container|services|strategy|defaults|secrets)$' })) { $p.Add("$($x.Path) is not part of the design") }

        # The signing job: these steps in this order, nothing from the repository, one file.
        $uses = @($y | Where-Object { $_.Path -match '^jobs\.sign\.steps\[\d+\]\.(uses|run)$' } | ForEach-Object { if ($_.Path -like '*.run') { 'run' } else { ($_.Value -split '@')[0] } })
        & $same 'signing steps' $uses @('actions/download-artifact', 'run', 'azure/login', 'azure/artifact-signing-action', 'run', 'actions/upload-artifact')
        & $same 'signing step conditions' @($y | Where-Object { $_.Path -match '^jobs\.sign\.steps\[\d+\]\.if$' } | ForEach-Object Value) @()
        & $same 'what is signed from' (& $under 'jobs.sign.steps[0].with') @('name=unsigned-executable', 'path=signing')
        & $same 'expected hash' (Get-Value $y 'jobs.sign.steps[1].env.EXPECTED') '${{ needs.build.outputs.exe-sha256 }}'
        $check = "$(Get-Value $y 'jobs.sign.steps[1].run')"
        foreach ($need in 'if ($hash -ne $env:EXPECTED) { throw', '$files.Count -ne 1', "-notmatch '^[0-9a-f]{64}`$') { throw") { if (-not $check.Contains($need)) { $p.Add("the hash check before signing lacks: $need") } }
        foreach ($r in @($y | Where-Object { $_.Path -match '^jobs\.sign\.steps\[\d+\]\.run$' })) {
            if ($r.Value -match '(?i)\btools\b|\bsrc\b|\btests\b|\.ps1|\.psm1|dotnet|\bgit\b|\bgh\b|\bnpm\b|\baz\b|Invoke-|Start-Process|https?:') { $p.Add("the signing job runs more than a hash check: $($Matches[0])") }
        }
        & $same 'signing inputs' (& $under 'jobs.sign.steps[3].with') @(
            'endpoint=https://wus2.codesigning.azure.net/', 'signing-account-name=wtfa', 'certificate-profile-name=wtfa-public'
            'files=${{ github.workspace }}\signing\Wtf.Collector.exe', 'file-digest=SHA256'
            'timestamp-rfc3161=http://timestamp.acs.microsoft.com', 'timestamp-digest=SHA256'
            'description=wintelefluxana collector', 'description-url=https://github.com/Berman510/wintelefluxana'
            'exclude-environment-credential=true', 'cache-dependencies=false')
        # No stored secret anywhere, and the identity's ids only where it logs in.
        foreach ($x in $y) {
            if ($x.Value -match 'secrets\.|github\.token|GITHUB_TOKEN') { $p.Add("$($x.Path) uses a secret or token") }
            if ($x.Value -match 'vars\.' -and $x.Path -notlike 'jobs.sign.steps`[2`].with.*') { $p.Add("$($x.Path) uses a repository variable") }
            if ($x.Path -match '\.run$' -and $x.Value.Contains('${{')) { $p.Add("$($x.Path) puts an expression into a script (pass it through env)") }
        }
        # Published only by the last job, after the check, and only as an artifact.
        $v = @($y | Where-Object { $_.Path -match '^jobs\.verify\.steps\[\d+\]\.(uses|run)$' } | ForEach-Object { if ($_.Path -like '*.run') { $_.Value } else { ($_.Value -split '@')[0] } })
        if ($v.Count -lt 2 -or $v[-1] -cne 'actions/upload-artifact' -or -not $v[-2].StartsWith('.\tools\Complete-SignedCollector.ps1 ')) { $p.Add('the artifact is not published right after Complete-SignedCollector.ps1') }
        foreach ($x in @($y | Where-Object { $_.Path -match '\.steps\[\d+\]\.with\.name$' -and $_.Value -eq 'wtf-collector-signed' -and $_.Path -notlike 'jobs.verify.*' })) { $p.Add("$($x.Path): only the verify job publishes the result") }
        if ($Text -match 'gh release|action-gh-release|upload-release|dotnet nuget push') { $p.Add('the workflow publishes a release') }
        $p.ToArray()
    }
    function Get-UnpinnedAction([string]$Text) {
        # Every "uses:" must name a full commit SHA with its version in a comment. Read from the raw lines: the comment matters.
        # One exception: this repository's own reusable workflow signed-msi.yml, which GitHub takes from the same commit as the caller.
        foreach ($l in $Text.Replace("`r`n", "`n").Split("`n")) {
            if ($l -match '^\s*(-\s+)?[''"]?uses[''"]?\s*:' -and $l -cnotmatch '^\s*(- )?uses: [A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40} # v\d+\.\d+\.\d+$' -and
                $l -cnotmatch '^    uses: \./\.github/workflows/signed-msi\.yml$') { $l.Trim() }
        }
    }
}

Describe 'The signing workflow (sign-collector.yml) keeps its reviewed shape' {
    It 'has nothing to report as it is' {
        @(Get-SigningWorkflowProblem $script:SignText) | Should -BeNullOrEmpty
    }
    It 'reports <Name>' -ForEach @(
        @{ Name = 'a pull_request trigger'; From = "on:`n  workflow_dispatch:"; To = "on:`n  workflow_dispatch:`n  pull_request:" }
        @{ Name = 'a pull_request_target trigger'; From = "on:`n  workflow_dispatch:"; To = "on:`n  workflow_dispatch:`n  pull_request_target:" }
        @{ Name = 'a push trigger'; From = "on:`n  workflow_dispatch:"; To = "on:`n  push:`n    branches: [2.0-beta]" }
        @{ Name = 'a trigger list'; From = "on:`n  workflow_dispatch:"; To = 'on: [workflow_dispatch, push]' }
        @{ Name = 'wider default permissions'; From = 'permissions: {}'; To = 'permissions: write-all' }
        @{ Name = 'default permissions as a block'; From = 'permissions: {}'; To = "permissions:`n  id-token: write" }
        @{ Name = 'the signing job without its environment'; From = "    environment: release-signing   # the owner approves; the Azure identity trusts this environment only`n"; To = '' }
        @{ Name = 'another environment'; From = 'environment: release-signing '; To = 'environment: other ' }
        @{ Name = 'the environment on the build job'; From = "    runs-on: windows-latest`n    timeout-minutes: 20`n    permissions:`n      contents: read`n    outputs:"; To = "    runs-on: windows-latest`n    environment: release-signing`n    timeout-minutes: 20`n    permissions:`n      contents: read`n    outputs:" }
        @{ Name = 'an identity for the build job'; From = "      contents: read`n    outputs:"; To = "      contents: read`n      id-token: write`n    outputs:" }
        @{ Name = 'an identity for the verify job'; From = "      contents: read`n    steps:"; To = "      contents: read`n      id-token: write`n    steps:" }
        @{ Name = 'write access for the signing job'; From = '      id-token: write '; To = "      contents: write`n      id-token: write " }
        @{ Name = 'another branch'; From = "    needs: build`n    if: github.ref == 'refs/heads/2.0-beta'"; To = "    needs: build`n    if: always()" }
        @{ Name = 'a checkout in the signing job'; From = "      - uses: azure/login@"; To = "      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1`n      - uses: azure/login@" }
        @{ Name = 'signing without the hash check'; From = 'if ($hash -ne $env:EXPECTED) { throw'; To = 'if ($false) { throw' }
        @{ Name = 'signing a whole folder'; From = '          files: ${{ github.workspace }}\signing\Wtf.Collector.exe'; To = '          files-folder: ${{ github.workspace }}\signing' }
        @{ Name = 'no RFC 3161 timestamp server'; From = "          timestamp-rfc3161: http://timestamp.acs.microsoft.com`n"; To = '' }
        @{ Name = 'signing tools from a shared cache'; From = 'cache-dependencies: false'; To = 'cache-dependencies: true' }
        @{ Name = 'another certificate profile'; From = 'certificate-profile-name: wtfa-public'; To = 'certificate-profile-name: other' }
        @{ Name = 'a stored secret'; From = 'client-id: ${{ vars.AZURE_CLIENT_ID }}'; To = 'client-id: ${{ secrets.AZURE_CLIENT_ID }}' }
        @{ Name = 'a verify job that does not wait for signing'; From = 'needs: [build, sign]'; To = 'needs: build' }
        @{ Name = 'publishing without the check'; From = '.\tools\Complete-SignedCollector.ps1 -UnsignedPackage'; To = 'Write-Host -UnsignedPackage' }
        @{ Name = 'ignored failures'; From = "    needs: [build, sign]`n"; To = "    needs: [build, sign]`n    continue-on-error: true`n" }
        @{ Name = 'another job'; From = "  verify:`n    name:"; To = "  extra:`n    runs-on: windows-latest`n  verify:`n    name:" }
        @{ Name = 'YAML the test cannot read'; From = "    needs: [build, sign]`n"; To = "    <<: *anchor`n    needs: [build, sign]`n" }
    ) {
        $changed = $script:SignText.Replace($From, $To)
        $changed | Should -Not -BeExactly $script:SignText -Because 'the text to loosen must still be in the workflow'
        @(Get-SigningWorkflowProblem $changed).Count | Should -BeGreaterThan 0
    }
}

Describe 'Every workflow' {
    It '<Name> pins every action to a full commit SHA with its version' -ForEach $script:Workflows {
        @(Get-UnpinnedAction ([IO.File]::ReadAllText($Path))) | Should -BeNullOrEmpty
    }
    It 'counts tags, branches, short SHAs and a missing version as not pinned' {
        $sha = 'a' * 40
        foreach ($bad in 'azure/login@v3', 'azure/login@master # v3.1.1', 'azure/login@dd104cc # v3.1.1', "azure/login@$sha", "`"azure/login@$sha`" # v3.1.1", './local-action') {
            @(Get-UnpinnedAction "      - uses: $bad") | Should -HaveCount 1 -Because $bad
        }
        @(Get-UnpinnedAction "      - uses: azure/login@$sha # v3.1.1") | Should -BeNullOrEmpty
    }
    It 'takes only signed-msi.yml of this repository, called as a job, without a SHA' {
        $own = './.github/workflows/signed-msi.yml'
        @(Get-UnpinnedAction "    uses: $own") | Should -BeNullOrEmpty
        foreach ($bad in "      - uses: $own", "    uses: $own@master", '    uses: ./.github/workflows/other.yml', '    uses: ./.github/workflows/../signed-msi.yml',
            '    uses: ./.github/actions/signed-msi.yml', '    uses: Berman510/wintelefluxana/.github/workflows/signed-msi.yml@master') {
            @(Get-UnpinnedAction $bad) | Should -HaveCount 1 -Because $bad
        }
    }
    It '<Name> has no cloud identity unless it is a signing workflow' -ForEach $script:Workflows {
        $t = [IO.File]::ReadAllText($Path) -replace '(?m)(^|\s)#.*$', ''        # what it does, not what its comments say
        $t | Should -Not -Match '(?i)aws-actions/|google-github-actions/|write-all|pull_request_target'
        # The two that sign: the collector (this file) and the Windows Installer package (ReleaseSigning.Tests.ps1 holds its shape).
        if ($Name -in 'sign-collector.yml', 'signed-msi.yml') { $t | Should -Match 'environment: release-signing'; return }
        $t | Should -Not -Match '(?i)release-signing|azure/|vars\.AZURE_'
        # GitHub's OIDC token: the release's build provenance (Sigstore), and the two callers of signed-msi.yml.
        if ($Name -notin 'release.yml', 'signing-pilot.yml') { $t | Should -Not -Match 'id-token' }
    }
}

Describe 'Third-party notices of the release (src/THIRD-PARTY-NOTICES.txt)' {
    It 'name every third-party package of the lock file at its version, and the license texts they point to are there' {
        $dir = Join-Path $script:Repo 'src\app\Wtf.Collector'
        $notices = [IO.File]::ReadAllText((Join-Path $script:Repo 'src\THIRD-PARTY-NOTICES.txt'))
        $lock = [IO.File]::ReadAllText((Join-Path $dir 'packages.lock.json')) | ConvertFrom-Json
        $packages = @(@($lock.dependencies.PSObject.Properties)[0].Value.PSObject.Properties | Where-Object { $_.Value.type -ne 'Project' -and $_.Name -notmatch '^(System\.|runtime\.|Microsoft\.)' })
        $packages.Count | Should -BeGreaterThan 4
        foreach ($p in $packages) {
            if ($p.Name -eq 'Mono.Posix.NETStandard') { continue }      # not in the package: ExcludeAssets="all" in the project file
            $notices | Should -Match "(?m)^$([regex]::Escape("$($p.Name) $($p.Value.resolved)"))\r?$"
        }
        [IO.File]::ReadAllText((Join-Path $dir 'Wtf.Collector.csproj')) | Should -Match 'Include="Mono\.Posix\.NETStandard" Version="1\.0\.0" ExcludeAssets="all"'
        foreach ($m in [regex]::Matches($notices, 'licenses/([A-Za-z0-9.-]+\.txt)')) {
            if ($m.Groups[1].Value -like 'dotnet-*') { continue }       # copied from the .NET runtime pack at build time
            Join-Path $script:Repo "src\licenses\$($m.Groups[1].Value)" | Should -Exist
        }
    }
    It 'name every download of the installer with its license and source, and the WiX version of the MSI' {
        $notices = [IO.File]::ReadAllText((Join-Path $script:Repo 'src\THIRD-PARTY-NOTICES.txt')).Replace("`r`n", "`n")
        $deps = ([IO.File]::ReadAllText((Join-Path $script:Repo 'src\dependencies.json')) | ConvertFrom-Json).dependencies
        $installed = @($deps.PSObject.Properties | Where-Object { @($_.Value.usedBy | Where-Object { $_ -notlike 'tests/*' }).Count })
        $installed.Count | Should -BeGreaterThan 4
        foreach ($d in $installed) {
            $notices | Should -Match "(?mi)^$([regex]::Escape($d.Name))( \(.*\))?\n  License: $([regex]::Escape($d.Value.license))\n  Source:  $([regex]::Escape($d.Value.homepage))$"
        }
        $lock = [IO.File]::ReadAllText((Join-Path $script:Repo 'msi\packages.lock.json')) | ConvertFrom-Json
        foreach ($p in @(@($lock.dependencies.PSObject.Properties)[0].Value.PSObject.Properties)) { $notices | Should -Match "(?m)^WiX Toolset $([regex]::Escape($p.Value.resolved)) " }
    }
    It 'are one file for the app, the collector and the setup files' {
        @(Get-ChildItem (Join-Path $script:Repo 'src') -Recurse -Filter 'THIRD-PARTY-NOTICES*' -File | Where-Object FullName -NotMatch '\\(bin|obj)\\').Count | Should -Be 1
        foreach ($p in 'Wtf.App', 'Wtf.Collector') {
            [IO.File]::ReadAllText((Join-Path $script:Repo "src\app\$p\$p.csproj")) | Should -Match '<Import Project="\.\.\\ThirdPartyNotices\.targets" />'
        }
    }
}

Describe 'Signed copy of an executable (tools/CollectorPackage.psm1)' {
    BeforeAll {
        function New-Pe([int]$Length = 1003) {
            # The least a 64-bit PE file has: the fields signing changes, and content that must not change.
            $b = New-Object byte[] $Length
            for ($i = 512; $i -lt $Length; $i++) { $b[$i] = [byte]($i % 251) }
            $b[0] = 0x4D; $b[1] = 0x5A; $b[0x3C] = 0x80
            [BitConverter]::GetBytes([uint32]0x4550).CopyTo($b, 0x80)
            [BitConverter]::GetBytes([uint16]0x20B).CopyTo($b, 0x98)
            , $b
        }
        function Add-FakeSignature([byte[]]$Pe, [byte[]]$Table = [byte[]](1..64)) {
            # What signing does to a file: padding to 8 bytes, the certificate table, its directory entry, the checksum.
            $at = [int]([math]::Ceiling($Pe.Length / 8) * 8)
            $b = New-Object byte[] ($at + $Table.Length)
            $Pe.CopyTo($b, 0); $Table.CopyTo($b, $at)
            [BitConverter]::GetBytes([uint32]$at).CopyTo($b, 0x98 + 144); [BitConverter]::GetBytes([uint32]$Table.Length).CopyTo($b, 0x98 + 148)
            [BitConverter]::GetBytes([uint32]12345).CopyTo($b, 0x98 + 64)
            , $b
        }
        function Get-Problem([byte[]]$Unsigned, [byte[]]$Signed) {
            $u = Join-Path $TestDrive 'u.exe'; $s = Join-Path $TestDrive 's.exe'
            [IO.File]::WriteAllBytes($u, $Unsigned); [IO.File]::WriteAllBytes($s, $Signed)
            Get-SignedCopyProblem -Unsigned $u -Signed $s
        }
    }
    It 'accepts the file plus a signature' {
        $u = New-Pe; Get-Problem $u (Add-FakeSignature $u) | Should -BeNullOrEmpty
        $u = New-Pe 1000; Get-Problem $u (Add-FakeSignature $u) | Should -BeNullOrEmpty
    }
    It 'refuses a file that changed anywhere else, padding and trailing data included' {
        $u = New-Pe
        foreach ($at in 4, 0x90, 600, 1002) {
            $s = Add-FakeSignature $u; $s[$at] = $s[$at] -bxor 1
            Get-Problem $u $s | Should -BeLike '*more than its signature*' -Because "byte $at"
        }
        $s = Add-FakeSignature $u; $s[1005] = 1
        Get-Problem $u $s | Should -BeLike '*padding*'
        Get-Problem $u ([byte[]]((Add-FakeSignature $u) + [byte[]](0, 0))) | Should -BeLike '*after its signature*'
    }
    It 'refuses another file, an unsigned one, an already signed input and something that is no program' {
        $u = New-Pe
        Get-Problem $u (Add-FakeSignature (New-Pe 1100)) | Should -BeLike '*not right after the unsigned file*'
        Get-Problem $u $u | Should -BeLike '*carries no signature*'
        Get-Problem (Add-FakeSignature $u) (Add-FakeSignature $u) | Should -BeLike '*already carries a signature*'
        Get-Problem $u ([byte[]](1..255) * 4) | Should -BeLike '*not a PE file*'
    }
    It 'tells an RFC 3161 timestamp from none, looking only at the signature' {
        $oid = [byte[]](0x06, 0x0A, 0x2B, 0x06, 0x01, 0x04, 0x01, 0x82, 0x37, 0x03, 0x03, 0x01)
        $f = Join-Path $TestDrive 't.exe'
        [IO.File]::WriteAllBytes($f, (Add-FakeSignature (New-Pe) ([byte[]](@(1..20) + @($oid) + @(1..8)))))
        Test-Rfc3161Timestamp -Path $f | Should -BeTrue
        $u = New-Pe; $oid.CopyTo($u, 700)
        [IO.File]::WriteAllBytes($f, (Add-FakeSignature $u))
        Test-Rfc3161Timestamp -Path $f | Should -BeFalse
        [IO.File]::WriteAllBytes($f, $u)
        Test-Rfc3161Timestamp -Path $f | Should -BeFalse
    }
}

Describe 'Libraries inside a single-file executable (tools/CollectorPackage.psm1)' {
    BeforeAll {
        function New-Bundle([hashtable]$File, [uint32]$Major = 6) {
            # Laid out as the .NET SDK does: host (with the marker and the header's offset), files, header.
            $marker = [byte[]](0x8b, 0x12, 0x02, 0xb9, 0x6a, 0x61, 0x20, 0x38, 0x72, 0x7b, 0x93, 0x02, 0x14, 0xd7, 0xa0, 0x32, 0x13, 0xf5, 0xb9, 0xe6, 0xef, 0xae, 0x33, 0x18, 0xee, 0x3b, 0x2d, 0xce, 0x24, 0xb3, 0x6a, 0xae)
            $ms = New-Object IO.MemoryStream; $w = New-Object IO.BinaryWriter($ms, [Text.Encoding]::UTF8)
            $w.Write((New-Object byte[] 100)); $w.Write([long]0); $w.Write($marker)
            $at = @{}
            foreach ($k in $File.Keys) { $at[$k] = $ms.Position; $w.Write([Text.Encoding]::ASCII.GetBytes($File[$k])) }
            $header = $ms.Position
            $w.Write([uint32]$Major); $w.Write([uint32]0); $w.Write([int]$File.Count); $w.Write('bundle-id'); $w.Write((New-Object byte[] 40))
            foreach ($k in $File.Keys) { $w.Write([long]$at[$k]); $w.Write([long]$File[$k].Length); $w.Write([long]0); $w.Write([byte]1); $w.Write([string]$k) }
            $ms.Position = 100; $w.Write([long]$header); $w.Flush()
            $f = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).exe"
            [IO.File]::WriteAllBytes($f, $ms.ToArray()); $f
        }
        $script:nuget = Join-Path $TestDrive 'lib\1.0.0'
        [void][IO.Directory]::CreateDirectory("$script:nuget\runtimes\win-x64")
        [IO.File]::WriteAllText("$script:nuget\runtimes\win-x64\Lib.dll", 'published bytes')
    }
    It 'accepts a library whose bytes are the ones in its NuGet package' {
        $exe = New-Bundle @{ 'Lib.dll' = 'published bytes'; 'Other.dll' = 'x' }
        @(Get-SingleFileBundleEntry -Path $exe).Count | Should -Be 2
        Get-BundledLibraryProblem -Path $exe -Library @{ 'Lib.dll' = $script:nuget } | Should -BeNullOrEmpty
    }
    It 'refuses a changed or missing library, a file that is no bundle and a layout it does not know' {
        Get-BundledLibraryProblem -Path (New-Bundle @{ 'Lib.dll' = 'other bytes' }) -Library @{ 'Lib.dll' = $script:nuget } | Should -BeLike '*not the file its NuGet package holds*'
        Get-BundledLibraryProblem -Path (New-Bundle @{ 'Other.dll' = 'x' }) -Library @{ 'Lib.dll' = $script:nuget } | Should -BeLike '*not in the bundle*'
        $f = Join-Path $TestDrive 'plain.exe'; [IO.File]::WriteAllText($f, 'no bundle here')
        { Get-SingleFileBundleEntry -Path $f } | Should -Throw '*not a single-file bundle*'
        { Get-SingleFileBundleEntry -Path (New-Bundle @{ 'Lib.dll' = 'x' } 7) } | Should -Throw '*version 7*'
    }
}

Describe 'The collector manifest is written over the files as they are' {
    It 'lists the signed bytes when it is written again after signing, and passes the installer''s integrity check' {
        Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1') -Force
        $d = Join-Path $TestDrive 'pkg'; [void][IO.Directory]::CreateDirectory("$d\licenses")
        [IO.File]::WriteAllText("$d\Wtf.Collector.exe", 'unsigned'); [IO.File]::WriteAllText("$d\licenses\a.txt", 'text')
        Write-CollectorManifest -Package $d -Version '1.2.3' -Commit 'abc1234' -Runtime 'r' | Should -Be 2
        Test-CollectorPackage -Path $d | Should -BeNullOrEmpty
        [IO.File]::WriteAllText("$d\Wtf.Collector.exe", 'unsigned+signature')
        Test-CollectorPackage -Path $d | Should -Not -BeNullOrEmpty
        Write-CollectorManifest -Package $d -Version '1.2.3' -Commit 'abc1234' -Runtime 'r' | Should -Be 2      # the old manifest does not list itself
        Test-CollectorPackage -Path $d | Should -BeNullOrEmpty
    }
    It 'names the app''s executable for an app package, which the installer''s check of the app accepts and the collector''s does not' {
        Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1') -Force
        $d = Join-Path $TestDrive 'app'; [void][IO.Directory]::CreateDirectory("$d\licenses")
        [IO.File]::WriteAllText("$d\wintelefluxana.exe", 'unsigned'); [IO.File]::WriteAllText("$d\licenses\a.txt", 'text')
        Write-CollectorManifest -Package $d -Version '1.2.3' -Commit 'abc1234' -Runtime 'r' -Kind app | Should -Be 2
        Test-CollectorPackage -Path $d -Kind app | Should -BeNullOrEmpty
        Test-CollectorPackage -Path $d | Should -BeLike '*collector-manifest.json is missing*'
    }
}

Describe 'Zipping a package whose program just ran (tools/CollectorPackage.psm1)' {
    BeforeEach {
        $script:dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory "$dir\p"
        [IO.File]::WriteAllText("$dir\p\Wtf.Collector.exe", 'x')
    }
    It 'waits for a file another program still has open' {
        # Another process holds the file for a few seconds, the way a virus scanner does with a new program.
        [IO.File]::WriteAllText("$dir\hold.ps1", "`$f = [IO.File]::Open('$dir\p\Wtf.Collector.exe', 'Open', 'Read', 'Read'); [IO.File]::WriteAllText('$dir\held', ''); Start-Sleep -Seconds 3; `$f.Dispose()")
        $p = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$dir\hold.ps1`"" -PassThru -WindowStyle Hidden
        try {
            for ($i = 0; $i -lt 300 -and -not (Test-Path "$dir\held"); $i++) { Start-Sleep -Milliseconds 100 }
            "$dir\held" | Should -Exist
            $hash = Compress-CollectorPackage -Package "$dir\p" -Zip "$dir\p.zip"
            $hash | Should -Be (Get-FileHash "$dir\p.zip").Hash.ToLower()
        } finally { if (-not $p.WaitForExit(15000)) { $p.Kill() } }
    }
    It 'gives up after its time and says which file' {
        $f = [IO.File]::Open("$dir\p\Wtf.Collector.exe", 'Open', 'Read', 'Read')
        try { { Wait-PackageFree -Folder "$dir\p" -TimeoutSec 1 } | Should -Throw '*Wtf.Collector.exe is still in use after 1 s*' } finally { $f.Dispose() }
    }
}

Describe 'What a publish must leave (tools/CollectorPackage.psm1)' {
    BeforeEach {
        $script:pub = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory("$script:pub\licenses")
        foreach ($f in 'wintelefluxana.exe', 'THIRD-PARTY-NOTICES.txt', 'licenses\MPL-2.0.txt', 'licenses\dotnet-LICENSE.txt', 'licenses\dotnet-THIRD-PARTY-NOTICES.txt') { [IO.File]::WriteAllText("$script:pub\$f", 'x') }
    }
    It 'accepts the executable with its licences' { Get-PublishedPackageProblem -Package $script:pub -Kind app -SingleFile | Should -BeNullOrEmpty }
    It 'refuses a missing executable, a missing licence and a file next to a single-file executable' {
        Get-PublishedPackageProblem -Package $script:pub -Kind collector | Should -BeLike '*no Wtf.Collector.exe*'
        [IO.File]::WriteAllText("$script:pub\wintelefluxana.runtimeconfig.json", '{}')
        Get-PublishedPackageProblem -Package $script:pub -Kind app -SingleFile | Should -BeLike '*left files next to the executable: wintelefluxana.runtimeconfig.json*'
        Get-PublishedPackageProblem -Package $script:pub -Kind app | Should -BeNullOrEmpty
        Remove-Item -LiteralPath "$script:pub\licenses\dotnet-LICENSE.txt"
        Get-PublishedPackageProblem -Package $script:pub -Kind app | Should -BeLike '*no licenses\dotnet-LICENSE.txt*'
    }
    It 'the app, whose setup runs as administrator, takes no .NET startup hook from the environment' {
        # Its effect is checked on the built program (Invoke-AppSmokeTest, in every Build-App.ps1 run of CI).
        [IO.File]::ReadAllText((Join-Path $script:Repo 'src\app\Wtf.App\Wtf.App.csproj')) | Should -Match '<StartupHookSupport>false</StartupHookSupport>'
        (Get-Command Invoke-AppSmokeTest).Definition | Should -Match 'DOTNET_STARTUP_HOOKS'
    }
    It 'the options of a single file keep the libraries unmodified and nothing is unpacked' {
        $o = @(Get-SingleFileOption)
        foreach ($x in 'IncludeNativeLibrariesForSelfExtract', 'IncludeAllContentForSelfExtract', 'EnableCompressionInSingleFile', 'PublishTrimmed', 'PublishReadyToRun') { $o | Should -Contain "-p:$x=false" }
    }
}
