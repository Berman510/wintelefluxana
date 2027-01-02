# The files install.ps1 and rescan-hardware.ps1 generate (hardware profile, telegraf.conf, dashboards), and where they go. What an
# install uses is made in a folder only administrators can change and is read from there alone. The output folder
# (-OutputDir) can be a user's: it gets copies, without credentials, and nothing is read back from it.
# Needs Wtf.Common.psm1 (Write-AtomicBytes) and Uninstall.psm1 (Test-PathWithin).

$script:GeneratedNames = @('hardware-profile.json', 'telegraf.conf', 'dashboard.json', 'overview.json', 'case-display.json', 'canvas.json', 'phone.json', 'sensor-choices.json', 'dashboard-catalog.json')
$script:OptionalNames = @('dashboard.json', 'overview.json', 'case-display.json', 'canvas.json', 'phone.json')      # not made for every install: an earlier run's is removed

function Get-GeneratedFileName { <# The names of the generated files. #> $script:GeneratedNames }

function Publish-GeneratedFile {
    <#
    Copies the generated files of the folder From to the folder To, each replaced as a whole. A link with such a name in To is
    replaced, not followed. A dashboard that was not made this time is removed from To.
    #>
    param([Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$To)
    if ([IO.Path]::GetFullPath($From).TrimEnd('\') -ieq [IO.Path]::GetFullPath($To).TrimEnd('\')) { return }
    foreach ($name in $script:GeneratedNames) {
        $source = Join-Path $From $name; $target = Join-Path $To $name
        if (Test-Path -LiteralPath $source -PathType Leaf) { Write-AtomicBytes -Path $target -Bytes ([IO.File]::ReadAllBytes($source)) }
        elseif ($name -in $script:OptionalNames -and (Test-Path -LiteralPath $target)) { Remove-Item -LiteralPath $target -Force }
    }
}

function Get-ServiceConfigText {
    <#
    The telegraf.conf the service gets: the generated one (Path) with the InfluxDB password or token in place of its
    placeholder. Throws when a placeholder is left. The result is written only to files for administrators.
    #>
    # The file itself must carry the plain secret, as New-InfluxHeaders' header does.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', '')]
    param([Parameter(Mandatory)][string]$Path, [AllowEmptyString()][string]$Password, [AllowEmptyString()][string]$Token)
    $conf = [IO.File]::ReadAllText($Path)
    $conf = $conf.Replace('password = "${INFLUX_PASSWORD}"   # install.ps1 puts the real password in the installed copy only', "password = $(ConvertTo-TomlString $Password)")
    $conf = $conf.Replace('token = "${INFLUX_TOKEN}"   # install.ps1 puts the real token in the installed copy only', "token = $(ConvertTo-TomlString $Token)")
    if ($conf -match '\$\{INFLUX_(PASSWORD|TOKEN)\}') { throw 'Could not insert the InfluxDB credentials into telegraf.conf' }
    $conf
}

function Get-PreviewOutput {
    <#
    Where -GenerateOnly and -WhatIf write their files, so that they change nothing of an install. Default is the folder an
    install would use, Given the one of -OutputDir ('' if none), InstallFolder every folder of an install.
    A default in one of those becomes a new folder in the temporary folder. A given one must not be in them, except
    where an install keeps its generated files (OutputFolder): then the person asked for exactly that.
    Returns Path, Temporary, and Problem (why the given folder is refused, else '').
    #>
    param([Parameter(Mandatory)][string]$Default, [AllowEmptyString()][string]$Given, [string[]]$InstallFolder = @(), [string[]]$OutputFolder = @())
    $r = [pscustomobject]@{ Path = $(if ($Given) { $Given } else { $Default }); Temporary = $false; Problem = '' }
    if (-not (Test-PathWithin -Path $r.Path -Roots $InstallFolder)) { return $r }
    if (-not $Given) {
        $r.Path = Join-Path ([IO.Path]::GetTempPath()) ('wintelefluxana-preview-' + [guid]::NewGuid().ToString('N').Substring(0, 12)); $r.Temporary = $true
    } elseif (@($OutputFolder | Where-Object { [IO.Path]::GetFullPath($_).TrimEnd('\') -ieq [IO.Path]::GetFullPath($Given).TrimEnd('\') }).Count -eq 0) {
        $r.Problem = "-OutputDir '$Given' is in a folder of the install, and this run must not change the install: choose another folder."
    }
    $r
}

Export-ModuleMember -Function Get-GeneratedFileName, Publish-GeneratedFile, Get-ServiceConfigText, Get-PreviewOutput
