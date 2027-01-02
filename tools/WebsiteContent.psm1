# Canonical website content (docs/website-content.md): checks website/content.json against the repository it
# describes, and exports it with the docs and screenshots it names as one deterministic release asset.
#
# Test-WebsiteContent    the problems with website/content.json; empty = consistent with this checkout
# Export-WebsiteContent  website-content-<version>.zip (+ .sha256) and its manifest, for the release
#
# No custom parsers: JSON through ConvertFrom-Json (and Test-Json against the schema where PowerShell 7 offers it),
# PowerShell scripts through PowerShell's own parser.

$script:ContentSchema = 1
$script:ContentPath = 'website/content.json'
$script:SchemaPath = 'website/content.schema.json'
$script:Utf8 = New-Object Text.UTF8Encoding $false
# Files a claim may quote: shipped docs and the code that implements them.
$script:QuotableRx = '^(README\.md|docs/[^/]+\.md|src/[^/]+\.ps1|src/scripts/[^/]+\.(ps1|psm1)|src/dependencies\.json|\.github/(SECURITY|CONTRIBUTING)\.md)$'
$script:DocRx = '^(README\.md|LICENSE|docs/[^/]+\.md)$'
# Docs for people who work on this project: not pages of the website's Documentation section. Every other one is, with "site" in
# the "docs" list of website/content.json.
$script:NotOnSiteRx = '^docs/(.+-checklist|app-design|linux-spike|tray-design|development|overhead-protocol|remediation-2\.0|roadmap|roadmap-history|screenshots|security-scanning|website-content)\.md$'
$script:ImageRx = '^docs/images/[a-z0-9][a-z0-9-]*\.png$'
$script:MaxFileBytes = 5MB
$script:linkProblems = @()

function Read-RepoText([string]$Repo, [string]$Path) {
    # Text with LF line ends, whatever the checkout's line-end setting: hashes do not depend on it.
    ([IO.File]::ReadAllText((Join-Path $Repo $Path), $script:Utf8)).Replace("`r`n", "`n")
}
function ConvertTo-Flat([string]$Text) { ($Text -replace '\s+', ' ').Trim() }
function Get-Sha256Hex([byte[]]$Bytes) {
    $h = [Security.Cryptography.SHA256]::Create()
    try { -join ($h.ComputeHash($Bytes) | ForEach-Object { $_.ToString('x2') }) } finally { $h.Dispose() }
}

function Get-ScriptParameter {
    <# The param block of a script, through PowerShell's parser: @{ Names; Defaults (name -> literal text or value); ShouldProcess } #>
    param([Parameter(Mandatory)][string]$Path)
    $tokens = $null; $errs = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errs)
    if ($errs.Count) { throw "Cannot parse ${Path}: $($errs[0].Message)" }
    $names = @{}; $defaults = @{}
    if ($ast.ParamBlock) {
        foreach ($p in $ast.ParamBlock.Parameters) {
            $n = $p.Name.VariablePath.UserPath; $names[$n.ToLowerInvariant()] = $n
            if ($p.DefaultValue) {
                $v = $p.DefaultValue
                $defaults[$n.ToLowerInvariant()] = if ($v -is [Management.Automation.Language.StringConstantExpressionAst] -or $v -is [Management.Automation.Language.ConstantExpressionAst]) { "$($v.Value)" } else { $v.Extent.Text }
            }
        }
    }
    $sp = [bool]@($ast.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -eq 'CmdletBinding' -and $_.NamedArguments.ArgumentName -contains 'SupportsShouldProcess' }).Count
    @{ Names = $names; Defaults = $defaults; ShouldProcess = $sp; CmdletBinding = [bool]@($ast.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -eq 'CmdletBinding' }).Count }
}

function Get-CommandParameterProblem {
    <# Every -Parameter a documented command passes to Script exists in that script's param block. #>
    param([Parameter(Mandatory)][string]$Command, [Parameter(Mandatory)][string]$ScriptPath, [Parameter(Mandatory)][string]$Id)
    $tokens = $null; $errs = $null
    $ast = [Management.Automation.Language.Parser]::ParseInput($Command, [ref]$tokens, [ref]$errs)
    if ($errs.Count) { return "commands.${Id}: does not parse as PowerShell: $($errs[0].Message)" }
    $leaf = [IO.Path]::GetFileName($ScriptPath)
    $calls = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] }, $true) |
        Where-Object { $_.CommandElements[0].Extent.Text -match "(^|[\\/])$([regex]::Escape($leaf))$" -or ($leaf -eq 'install.ps1' -and $_.CommandElements[0].Extent.Text -eq '$get') })
    if (-not $calls.Count) { return "commands.${Id}: does not run $leaf" }
    $sp = Get-ScriptParameter -Path $ScriptPath
    $common = @('verbose', 'debug', 'erroraction', 'warningaction', 'informationaction', 'errorvariable', 'warningvariable', 'outvariable', 'outbuffer')
    foreach ($c in $calls) {
        foreach ($e in @($c.CommandElements | Where-Object { $_ -is [Management.Automation.Language.CommandParameterAst] })) {
            $n = $e.ParameterName.ToLowerInvariant()
            if ($sp.Names.ContainsKey($n)) { continue }
            if ($sp.CmdletBinding -and $n -in $common) { continue }
            if ($sp.ShouldProcess -and $n -in 'whatif', 'confirm') { continue }
            # get.ps1 (README: $get = [scriptblock]::Create((irm .../get.ps1))) has a few options of its own and passes the rest to install.ps1.
            if ($c.CommandElements[0].Extent.Text -eq '$get' -and $n -in 'uninstall', 'downloadonly', 'version', 'destination') { continue }
            "commands.${Id}: $leaf has no parameter -$($e.ParameterName)"
        }
    }
}

function Get-Quote {
    # Every { file, quote } object anywhere in the content, with where it is.
    param($Node, [string]$Where)
    if ($Node -is [Array]) { $i = 0; foreach ($x in $Node) { Get-Quote $x "$Where[$i]"; $i++ }; return }
    if ($Node -isnot [PSCustomObject]) { return }
    $names = @($Node.PSObject.Properties.Name)
    if ('file' -in $names -and 'quote' -in $names) { [pscustomobject]@{ Where = $Where; File = $Node.file; Quote = $Node.quote } }
    foreach ($p in $Node.PSObject.Properties) { Get-Quote $p.Value "$Where.$($p.Name)" }
}

function Get-GitHubAnchor([string]$Heading) {
    # GitHub's heading anchors: lower case, punctuation dropped (except - and _), spaces to hyphens.
    (($Heading.Trim().ToLowerInvariant() -replace '[^\p{L}\p{Nd}\s_-]', '') -replace ' ', '-')
}

function Test-WebsiteContent {
    <#
    Checks website/content.json against this checkout. Returns the problems (strings); empty = consistent.
    -Schema runs Test-Json against website/content.schema.json (PowerShell 7; skipped silently on 5.1, where CI
    runs it in the Website content job instead).
    #>
    param([Parameter(Mandatory)][string]$Repo, [switch]$Schema)
    $Repo = [IO.Path]::GetFullPath($Repo)
    $cp = Join-Path $Repo $script:ContentPath
    if (-not (Test-Path -LiteralPath $cp)) { return "$($script:ContentPath) is missing" }
    $raw = Read-RepoText $Repo $script:ContentPath
    if ($Schema -and (Get-Command Test-Json -ErrorAction SilentlyContinue) -and (Get-Command Test-Json).Parameters.ContainsKey('SchemaFile')) {
        $err = $null
        $ok = Test-Json -Json $raw -SchemaFile (Join-Path $Repo $script:SchemaPath) -ErrorVariable err -ErrorAction SilentlyContinue
        if (-not $ok) { foreach ($e in @($err)) { "schema: $($e.Exception.Message) $($e.ErrorDetails.Message)".Trim() }; return }
    }
    try { $c = $raw | ConvertFrom-Json } catch { return "$($script:ContentPath) is not valid JSON: $($_.Exception.Message)" }
    if ($c.schema -ne $script:ContentSchema) { return "schema is $($c.schema); this checker knows schema $($script:ContentSchema)" }
    $tracked = @{}
    Push-Location $Repo; try { foreach ($f in @(git ls-files)) { $tracked[$f] = $true } } finally { Pop-Location }
    if (-not $tracked.Count) { return 'git ls-files listed nothing (run from a git checkout)' }

    # Unique ids in every list that has them.
    foreach ($p in $c.PSObject.Properties) {
        $ids = @(@($p.Value) | Where-Object { $_ -is [PSCustomObject] -and $_.PSObject.Properties['id'] } | ForEach-Object id)
        foreach ($d in @($ids | Group-Object | Where-Object Count -gt 1)) { "$($p.Name): id '$($d.Name)' is used $($d.Count) times" }
    }

    # Every claim quotes a tracked doc or source file, verbatim (whitespace and line wrapping aside).
    $texts = @{}
    foreach ($q in @(Get-Quote $c 'content')) {
        if ("$($q.File)" -notmatch $script:QuotableRx) { "$($q.Where): $($q.File) is not a file claims may quote"; continue }
        if (-not $tracked.ContainsKey($q.File)) { "$($q.Where): $($q.File) is not in the repository"; continue }
        if (-not $texts.ContainsKey($q.File)) { $texts[$q.File] = ConvertTo-Flat (Read-RepoText $Repo $q.File) }
        if (-not $texts[$q.File].Contains((ConvertTo-Flat $q.Quote))) { "$($q.Where): not found in $($q.File): ""$($q.Quote)""" }
    }

    # Docs links: docs/x.md#anchor must exist.
    foreach ($d in @($c.docs)) {
        if ("$($d.path)" -notmatch $script:DocRx -or -not $tracked.ContainsKey($d.path)) { "docs: $($d.path) is not an exportable tracked doc"; continue }
    }
    foreach ($d in @($c.docs | Group-Object path | Where-Object Count -gt 1)) { "docs: $($d.Name) is listed $($d.Count) times" }
    # The Documentation section of the website: a guide is a page of it, or known not to be.
    $onSite = @($c.docs | Where-Object { $_.PSObject.Properties['site'] } | ForEach-Object path)
    foreach ($f in @($tracked.Keys | Where-Object { $_ -match '^docs/[^/]+\.md$' } | Sort-Object)) {
        if ($f -match $script:NotOnSiteRx) { if ($f -in $onSite) { "docs: $f is both on the website and in NotOnSiteRx (tools/WebsiteContent.psm1)" } }
        elseif ($f -notin $onSite) { "docs: $f is not on the website: give it a ""site"" in the ""docs"" list of $($script:ContentPath), or add it to NotOnSiteRx (tools/WebsiteContent.psm1)" }
    }
    $anchors = @{}
    foreach ($ref in @($c.capabilities.docs) + @($c.requirements.docs) + @($c.verification.docs) | Where-Object { $_ }) {
        $file, $anchor = "$ref".Split('#', 2)
        if (-not $tracked.ContainsKey($file)) { "docs link $ref`: no file $file"; continue }
        if (-not $anchor) { continue }
        if (-not $anchors.ContainsKey($file)) {
            $anchors[$file] = @((Read-RepoText $Repo $file).Split("`n") | Where-Object { $_ -match '^#{1,6} ' } | ForEach-Object { Get-GitHubAnchor ($_ -replace '^#{1,6} ', '') })
        }
        if ($anchor -notin $anchors[$file]) { "docs link $ref`: no heading with that anchor" }
    }

    # Website text (roadmap, compatibility): one line, balanced inline markup, links only to the released docs or this
    # repository; docs links must reach a heading.
    $lines = @()
    foreach ($k in 'recent', 'next', 'later') { $i = 0; foreach ($r in @($c.roadmap.$k)) { $lines += , @("roadmap.$k[$i]", $r.text); $i++ } }
    foreach ($k in 'pc', 'software', 'stack') { $i = 0; foreach ($r in @($c.compatibility.$k)) { foreach ($f in 'item', 'label', 'notes') { $lines += , @("compatibility.$k[$i].$f", $r.$f) }; $i++ } }
    foreach ($l in $lines) {
        $where, $text = $l
        if ("$text" -match '[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]') { "${where}: control or direction characters"; continue }
        if ("$text" -match '<[A-Za-z/!]') { "${where}: raw HTML is not rendered" }
        $plain = [regex]::Replace("$text", '\[([^\[\]]+)\]\(([^()\s]+)\)', {
                param($m)
                $target = $m.Groups[2].Value
                if ($target -match '^https://github\.com/Berman510/wintelefluxana(/|$)') { return $m.Groups[1].Value }
                if ($target -notmatch '^(README\.md|docs/[A-Za-z0-9._-]+\.md)(#[a-z0-9_-]+)?$') { $script:linkProblems += "${where}: link target $target is not a doc or this repository" ; return '' }
                $file, $anchor = $target.Split('#', 2)
                if (-not $tracked.ContainsKey($file)) { $script:linkProblems += "${where}: link to missing $file"; return '' }
                if ($anchor) {
                    $heads = @((Read-RepoText $Repo $file).Split("`n") | Where-Object { $_ -match '^#{1,6} ' } | ForEach-Object { Get-GitHubAnchor ($_ -replace '^#{1,6} ', '') })
                    if ($anchor -notin $heads) { $script:linkProblems += "${where}: $target has no heading with that anchor" }
                }
                $m.Groups[1].Value
            })
        $plain = ($plain -replace '\*\*[^*]+\*\*', '' -replace '`[^`]+`', '')
        if ($plain -match '[*`\[\]]') { "${where}: unbalanced or stray markup (* ` [ ])" }
    }
    if ($script:linkProblems) { $script:linkProblems; $script:linkProblems = @() }

    # Defaults: the documented value is the parameter's default in the script.
    $params = @{}
    foreach ($d in @($c.defaults | Where-Object { $_ })) {
        if (-not $d.parameter) { continue }      # behaviour defaults (no parameter) are backed by their quote
        if (-not $tracked.ContainsKey($d.script)) { "defaults.$($d.id): no script $($d.script)"; continue }
        if (-not $params.ContainsKey($d.script)) { $params[$d.script] = Get-ScriptParameter -Path (Join-Path $Repo $d.script) }
        $n = $d.parameter.TrimStart('-').ToLowerInvariant()
        if (-not $params[$d.script].Names.ContainsKey($n)) { "defaults.$($d.id): $($d.script) has no parameter $($d.parameter)"; continue }
        $actual = $params[$d.script].Defaults[$n]
        if ("$actual" -ne "$($d.value)") { "defaults.$($d.id): $($d.script) $($d.parameter) defaults to '$actual', content says '$($d.value)'" }
    }

    # Commands: copied character for character from their doc, and every parameter they pass exists.
    foreach ($m in @($c.commands)) {
        if ($m.script) {
            if (-not $tracked.ContainsKey($m.script)) { "commands.$($m.id): no script $($m.script)"; continue }
            Get-CommandParameterProblem -Command $m.text -ScriptPath (Join-Path $Repo $m.script) -Id $m.id
        }
        if ($m.source.quote -and (ConvertTo-Flat $m.source.quote) -ne (ConvertTo-Flat $m.text) -and -not (ConvertTo-Flat $m.source.quote).Contains((ConvertTo-Flat $m.text))) {
            "commands.$($m.id): the quoted source does not contain the command text"
        }
    }

    # Menu names and wizard choices: the exact strings the app's code shows (setup's questions: in the window and in the console).
    $tray = Read-RepoText $Repo 'src/app/Wtf.Tray/TrayMenu.cs'
    $shown = @([regex]::Matches($tray, '(?:\bItem|\bnew ToolStripMenuItem)\("([^"\\]+)"') | ForEach-Object { $_.Groups[1].Value })
    foreach ($t in @($c.trayMenu)) {
        if ($shown -cnotcontains $t.label) { "trayMenu.$($t.id): no menu item '$($t.label)' in src/app/Wtf.Tray/TrayMenu.cs" }
        foreach ($s in @($t.items | Where-Object { $_ })) { if ($shown -cnotcontains $s) { "trayMenu.$($t.id): no submenu item '$s' in src/app/Wtf.Tray/TrayMenu.cs" } }
    }
    $window = Read-RepoText $Repo 'src/app/Wtf.Wizard/Wording.cs'
    $console = Read-RepoText $Repo 'src/scripts/Install-Wizard.ps1'
    foreach ($w in @($c.installPaths)) {
        if (-not $window.Contains("(`"$($w.wizardLabel)`", `"$($w.wizardDescription)`")")) { "installPaths.$($w.id): the setup window shows no option '$($w.wizardLabel)' with description '$($w.wizardDescription)'" }
        if (-not $console.Contains("Label = '$($w.wizardLabel)'; Description = '$($w.wizardDescription)'")) { "installPaths.$($w.id): the wizard shows no option '$($w.wizardLabel)' with description '$($w.wizardDescription)'" }
    }

    # Pinned versions named in compatibility claims are the pinned versions.
    $deps = (Read-RepoText $Repo 'src/dependencies.json' | ConvertFrom-Json).dependencies
    foreach ($p in @($c.platforms)) {
        foreach ($v in @($p.pinned | Where-Object { $_ })) {
            $dep = $deps.PSObject.Properties[$v.dependency]
            if (-not $dep) { "platforms.$($p.id): no dependency '$($v.dependency)' in src/dependencies.json" }
            elseif ($dep.Value.version -ne $v.version) { "platforms.$($p.id): $($v.dependency) is pinned at $($dep.Value.version), content says $($v.version)" }
        }
    }

    # Screenshots: the exact bytes that were reviewed.
    foreach ($s in @($c.screenshots)) {
        if ("$($s.file)" -notmatch $script:ImageRx -or -not $tracked.ContainsKey($s.file)) { "screenshots: $($s.file) is not a tracked docs/images PNG"; continue }
        $bytes = [IO.File]::ReadAllBytes((Join-Path $Repo $s.file))
        if ((Get-Sha256Hex $bytes) -ne $s.sha256) { "screenshots: $($s.file) changed since its review (sha256 $(Get-Sha256Hex $bytes)); review it again and record the new hash" }
        if ($s.review.owner.status -eq 'approved' -and -not $s.review.owner.date) { "screenshots: $($s.file) owner approval needs a date" }
    }
}

function Export-WebsiteContent {
    <#
    Writes to OutDir:
      website-content-<version>.zip                 content.json, content.schema.json, derived.json, the docs and
                                                    screenshots content.json names; text with LF ends; fixed entry
                                                    order and time: the bytes depend only on the file tree and version
      website-content-<version>.zip.sha256
      website-content-<version>.manifest.json       schema, version, source commit, every file's SHA-256, screenshot
                                                    provenance and review (commit-specific, deterministic per commit)
    Refuses to export when Test-WebsiteContent finds a problem. Returns the paths.
    #>
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$OutDir, [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,
        [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$Commit, [ValidateRange(0, 999)][int]$ContentRevision = 0)
    $Repo = [IO.Path]::GetFullPath($Repo)
    $problems = @(Test-WebsiteContent -Repo $Repo)
    if ($problems.Count) { throw "Website content is inconsistent:`n - $($problems -join "`n - ")" }
    $c = Read-RepoText $Repo $script:ContentPath | ConvertFrom-Json
    $deps = Read-RepoText $Repo 'src/dependencies.json' | ConvertFrom-Json

    # Derived values: never typed by hand, taken from the released files.
    $derived = [ordered]@{
        schema = $script:ContentSchema; appVersion = $Version; tag = "v$Version"
        docsBaseUrl = "https://github.com/Berman510/wintelefluxana/blob/v$Version/"
        downloads = [ordered]@{ zip = "https://github.com/Berman510/wintelefluxana/releases/download/v$Version/wintelefluxana.zip"
            sha256 = "https://github.com/Berman510/wintelefluxana/releases/download/v$Version/wintelefluxana.zip.sha256"
            getPs1 = "https://github.com/Berman510/wintelefluxana/releases/download/v$Version/get.ps1" }
        pinnedComponents = @(foreach ($p in $deps.dependencies.PSObject.Properties) {
            [ordered]@{ name = $p.Name; version = "$($p.Value.version)"; license = "$($p.Value.license)"; homepage = "$($p.Value.homepage)" } })
    }

    # name in the archive -> bytes
    $files = [ordered]@{}
    $files['content.json'] = $script:Utf8.GetBytes((Read-RepoText $Repo $script:ContentPath))
    $files['content.schema.json'] = $script:Utf8.GetBytes((Read-RepoText $Repo $script:SchemaPath))
    $files['derived.json'] = $script:Utf8.GetBytes((($derived | ConvertTo-Json -Depth 6).Replace("`r`n", "`n")) + "`n")
    foreach ($d in @($c.docs)) { $files[$d.path] = $script:Utf8.GetBytes((Read-RepoText $Repo $d.path)) }
    foreach ($s in @($c.screenshots)) { $files[$s.file] = [IO.File]::ReadAllBytes((Join-Path $Repo $s.file)) }
    foreach ($k in @($files.Keys)) {
        if ($k -notmatch '^(content\.json|content\.schema\.json|derived\.json|README\.md|LICENSE|docs/[^/]+\.md|docs/images/[a-z0-9][a-z0-9-]*\.png)$') { throw "Not allowed in the website content: $k" }
        if ($files[$k].Length -gt $script:MaxFileBytes) { throw "Too large for the website content: $k" }
    }

    $null = New-Item -ItemType Directory -Force -Path $OutDir
    $name = "website-content-$Version"
    $zip = Join-Path $OutDir "$name.zip"
    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $keys = [string[]]@($files.Keys); [Array]::Sort($keys, [StringComparer]::Ordinal)
    $entryTime = [DateTimeOffset]::new(2020, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
    $z = [IO.Compression.ZipFile]::Open($zip, 'Create')
    try {
        foreach ($k in $keys) {
            $e = $z.CreateEntry("website-content/$k", [IO.Compression.CompressionLevel]::Optimal)
            $e.LastWriteTime = $entryTime
            $o = $e.Open(); try { $o.Write($files[$k], 0, $files[$k].Length) } finally { $o.Dispose() }
        }
    } finally { $z.Dispose() }
    $zipBytes = [IO.File]::ReadAllBytes($zip)
    $zipHash = Get-Sha256Hex $zipBytes
    [IO.File]::WriteAllText("$zip.sha256", "$zipHash  $name.zip`n", $script:Utf8)

    $types = @{ '.json' = 'application/json'; '.md' = 'text/markdown'; '.png' = 'image/png'; '' = 'text/plain' }
    $manifest = [ordered]@{
        schema = 1; kind = 'wintelefluxana-website-content'; contentSchema = $script:ContentSchema
        appVersion = $Version; tag = "v$Version"; sourceCommit = $Commit; contentRevision = $ContentRevision
        archive = [ordered]@{ name = "$name.zip"; sha256 = $zipHash; bytes = $zipBytes.Length; root = 'website-content/' }
        files = @(foreach ($k in $keys) { [ordered]@{ path = $k; sha256 = (Get-Sha256Hex $files[$k]); bytes = $files[$k].Length; mediaType = $types[[IO.Path]::GetExtension($k)] } })
        screenshots = @(foreach ($s in @($c.screenshots)) { [ordered]@{ path = $s.file; sha256 = $s.sha256; provenance = $s.provenance; review = $s.review } })
        documentation = [ordered]@{ baseUrl = "https://github.com/Berman510/wintelefluxana/blob/v$Version/"; sourceUrl = "https://github.com/Berman510/wintelefluxana/tree/$Commit" }
        compatibility = [ordered]@{ contentSchema = $script:ContentSchema
            rule = 'A consumer accepts only content schemas it knows. Additive fields keep the schema number; a renamed, removed or re-typed field increases it.' }
    }
    $mf = Join-Path $OutDir "$name.manifest.json"
    [IO.File]::WriteAllText($mf, (($manifest | ConvertTo-Json -Depth 8).Replace("`r`n", "`n")) + "`n", $script:Utf8)
    [pscustomobject]@{ Zip = $zip; Sha256File = "$zip.sha256"; Manifest = $mf; Sha256 = $zipHash }
}

Export-ModuleMember -Function Test-WebsiteContent, Export-WebsiteContent, Get-ScriptParameter, Get-CommandParameterProblem, Get-GitHubAnchor
