# Exact frame capture for benchmarks: Intel PresentMon's console app (MIT, signed by Intel).
#
# Optional (install.ps1 -FrameCapture, or the wizard; off by default). Two admin-only places hold it:
#  - <install root>\presentmon\PresentMon.exe: the installed copy. A copy already on this PC (WinGet's
#    Intel.PresentMon.Console, or one on PATH) is used instead of downloading, but only with Intel's
#    valid signature and a supported version; otherwise the pinned download (dependencies.json).
#  - <data root>\captures\<session id>\: each benchmark's own copy of the program and its CSV. The
#    benchmark runs elevated, so it never runs a program, or writes or reads a capture, anywhere a
#    non-administrator can change: Stop-Benchmark.ps1 finds both from the session id alone, never
#    from the session file.

Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'Benchmark.psm1')      # Test-BenchmarkCaptureProcess

$script:Publisher = 'Intel Corporation'
# The console app's file names: PresentMon-<version>-x64.exe on GitHub, presentmon.exe as WinGet's command.
$script:NamePattern = '^PresentMon(-\d+(\.\d+)*-x64)?\.exe$'
# What Start-/Stop-Benchmark.ps1 and the collector (PresentMonProcess.cs) pass; PresentMon 2.x has all of them (checked with 2.6.1).
$script:RequiredOptions = @('--exclude', '--qpc_time', '--output_file', '--session_name', '--stop_existing_session',
    '--terminate_existing_session', '--no_console_stats', '--timed', '--terminate_after_timed', '--output_stdout', '--no_track_input')
$script:SupportedMajor = 2
$script:KeepCaptures = 10
$script:MaxCaptureStoreBytes = 10GB     # all kept capture folders together; the oldest go first (the newest is always kept)
$script:MinFreeBytes = 1GB              # a running capture is ended when free space drops below this

function Get-FrameCaptureDirectory {
    <# The admin-only folder of the installed copy, next to the Telegraf folder. #>
    param([Parameter(Mandatory)][string]$InstallRoot)
    Join-Path $InstallRoot 'presentmon'
}

function Test-PresentMonConsole {
    <#
    True for Intel's PresentMon console app: its file name, at most 16 MB (the GUI application is a
    different, much larger install), and a valid Authenticode signature by Intel. Never runs the file.
    #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $f = Get-Item -LiteralPath $Path
    if ($f.Name -notmatch $script:NamePattern -or $f.Length -gt 16MB) { return $false }
    $sig = Get-AuthenticodeSignature -LiteralPath $f.FullName
    [bool]($sig.Status -eq 'Valid' -and $sig.SignerCertificate -and $sig.SignerCertificate.Subject -match [regex]::Escape($script:Publisher))
}

function Get-TrustedPresentMonProblem {
    <#
    Why the elevated benchmark must not run $Path, or $null: it must be Intel's signed console app
    (Test-PresentMonConsole), in a folder that passes Get-ProtectedFolderProblem. Checked every time,
    right before it runs.
    #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return "$Path is missing" }
    $why = Get-ProtectedFolderProblem -Path (Split-Path -Parent $Path)
    if ($why) { return $why }
    if (-not (Test-PresentMonConsole -Path $Path)) { return "$Path is not Intel's signed PresentMon console app" }
    $null
}

function Get-ProtectedFolderProblem {
    <#
    Why the elevated benchmark must not trust $Path (a folder) and what is in it, or $null: it must be
    reached through no junction or link, and it, everything in it, and every folder above it must be
    changeable only by administrators (above it: only the rights that allow replacing what is below,
    as Find-ServiceTrustProblem -Ancestors checks). Fails closed: any problem refuses it.
    #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return "$Path is missing" }
    $link = Find-ReparsePointInPath -Path $Path
    if ($link) { return "$link is a link or junction" }
    $bad = @(Find-ServiceTrustProblem -Path $Path -Ancestors)
    if ($bad.Count) { return "$($bad[0].Path) can be changed by non-administrators ($($bad[0].Problem))" }
    $null
}

function ConvertFrom-PresentMonHelp {
    <#
    Version and compatibility from the text PresentMon prints for --help (first line "PresentMon 2.6.1").
    Supported: major version 2 with every option the benchmark scripts pass. Returns @{ Version; Supported; Problem }.
    #>
    param([AllowEmptyString()][AllowNull()][string]$Text)
    # Not anchored to line starts: PresentMon prints this to stderr, which Windows PowerShell wraps as error records.
    $ver = if ($Text -match '(?<![\w.-])PresentMon\s+(\d+\.\d+(\.\d+)*)') { $Matches[1] } else { $null }
    $problem = if (-not $ver) { 'it did not report a version' }
        elseif ([int]($ver -split '\.')[0] -ne $script:SupportedMajor) { "version $ver is not supported (PresentMon $($script:SupportedMajor).x is)" }
        else {
            $missing = @($script:RequiredOptions | Where-Object { $Text -notmatch "(?<![\w-])$([regex]::Escape($_))(?![\w-])" })
            if ($missing.Count) { "version $ver lacks $($missing -join ', ')" } else { $null }
        }
    [pscustomobject]@{ Version = $ver; Supported = -not $problem; Problem = $problem }
}

function Get-PresentMonInfo {
    <#
    Runs $Path --help (it prints to stderr and exits 1), read straight from the process: PowerShell would
    reformat stderr lines. Only for a copy in an admin-only folder: see Get-TrustedPresentMonProblem.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $text = try {
        $psi = New-Object Diagnostics.ProcessStartInfo $Path, '--help'
        $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.CreateNoWindow = $true
        $p = [Diagnostics.Process]::Start($psi)
        $err = $p.StandardError.ReadToEndAsync(); $o = $p.StandardOutput.ReadToEnd()
        if (-not $p.WaitForExit(15000)) { $p.Kill() }
        $o + $err.Result
    } catch { "$_" }
    ConvertFrom-PresentMonHelp -Text $text
}

function Get-PresentMonExcludeArgument {
    <#
    --exclude for each desktop app, browser and launcher (names from Get-DefaultPresentMonExclude, regex-escaped), for a
    capture of every process. -Keep: the program the benchmark was started for is captured even if it is one of them.
    #>
    param([string[]]$Name = @(), [string]$Keep)
    @(foreach ($n in $Name) {
            $plain = $n -replace '\\(.)', '$1'
            if ($plain -and $plain -ine ($Keep -replace '\.exe$', '')) { '--exclude'; "$plain.exe" }
        })
}

function Find-PresentMonConsole {
    <#
    The PresentMon console app already on this PC: the installed copy first (unless -ExistingOnly),
    then WinGet's package (machine and user installs), then PATH. Returns the first that passes
    Test-PresentMonConsole as @{ Path; Source = 'installed' | 'existing' }, or $null.
    -Candidate replaces the places searched for an existing copy (tests).
    #>
    param([Parameter(Mandatory)][string]$InstallRoot, [string[]]$Candidate, [switch]$ExistingOnly)
    $ownDir = [IO.Path]::GetFullPath((Get-FrameCaptureDirectory -InstallRoot $InstallRoot)).TrimEnd('\')
    $own = Join-Path $ownDir 'PresentMon.exe'
    if (-not $ExistingOnly) {
        # The folder is for administrators: for anybody else a file in it is out of reach, and Test-Path throws.
        $ok = try { Test-PresentMonConsole -Path $own } catch [UnauthorizedAccessException] { $false }
        if ($ok) { return [pscustomobject]@{ Path = $own; Source = 'installed' } }
    }
    $paths = if ($PSBoundParameters.ContainsKey('Candidate')) { $Candidate } else {
        $pkgRoots = @((Join-Path $env:ProgramFiles 'WinGet\Packages'), (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'))
        @(foreach ($r in $pkgRoots) {
            if (Test-Path -LiteralPath $r) {
                Get-ChildItem -LiteralPath $r -Directory -Filter 'Intel.PresentMon.Console_*' -ErrorAction SilentlyContinue |
                    ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -File -Filter 'PresentMon*.exe' -ErrorAction SilentlyContinue } |
                    Sort-Object LastWriteTime -Descending | ForEach-Object FullName
            }
        }) + @(Get-Command -Name 'presentmon*.exe' -CommandType Application -ErrorAction SilentlyContinue | ForEach-Object Source)
    }
    foreach ($p in $paths) {
        if (-not $p) { continue }
        # WinGet's command is a link: check and copy the file it points to.
        $item = Get-Item -LiteralPath $p -ErrorAction SilentlyContinue
        if ($item -and $item.LinkType -and $item.Target) {
            $t = @($item.Target)[0]
            $p = if ([IO.Path]::IsPathRooted($t)) { $t } else { Join-Path (Split-Path -Parent $item.FullName) $t }
        }
        $full = [IO.Path]::GetFullPath($p)
        if ((Split-Path -Parent $full).TrimEnd('\') -ieq $ownDir) { continue }
        if (Test-PresentMonConsole -Path $full) { return [pscustomobject]@{ Path = $full; Source = 'existing' } }
    }
    $null
}

function Get-FrameCaptureChoice {
    <#
    Whether frame capture is on: -Requested (the command line or the wizard) wins; then the choice the
    install recorded (frameCaptureChoice 'on' / 'off': turned off stays off, even with PresentMon on
    this PC); with no recorded choice (a first install), on when PresentMon's console app is already
    on this PC (-Found).
    #>
    param([Nullable[bool]]$Requested, $Settings, $Found)
    if ($null -ne $Requested) { return [bool]$Requested }
    $c = if ($Settings -and $Settings.PSObject.Properties['frameCaptureChoice']) { "$($Settings.frameCaptureChoice)" } else { '' }
    if ($c -eq 'on') { return $true }
    if ($c -eq 'off') { return $false }
    [bool]$Found
}

function Get-GameReadingChoice {
    <#
    Whether the collector gets the games' readings (FPS, frame times) itself, with PresentMon: only for the sensor source
    LibreHardwareMonitor, as HWiNFO has its own. -Requested (the command line or the wizard) wins; then the choice the
    install recorded (gameReadings 'on' / 'off'); with none, on.
    #>
    param([Nullable[bool]]$Requested, $Settings)
    if ($null -ne $Requested) { return [bool]$Requested }
    -not ($Settings -and $Settings.PSObject.Properties['gameReadings'] -and "$($Settings.gameReadings)" -eq 'off')
}

function Get-PresentMonCopyRecord {
    <# The PresentMon copy an install manifest's settings record, whatever it is used for; before 2.0's game readings, frameCapture was the only use. #>
    param($Settings)
    foreach ($n in 'presentMonCopy', 'frameCapture') { if ($Settings -and $Settings.PSObject.Properties[$n] -and $Settings.$n) { return $Settings.$n } }
}

function Get-FileSha256([string]$Path) { if (Test-Path -LiteralPath $Path -PathType Leaf) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash } }

function Repair-FrameCaptureFolder {
    <#
    After an install that was killed (power loss, closed window) while it changed the presentmon folder:
    decides from the committed install manifest (-Committed: Get-PresentMonCopyRecord of its settings, with the
    SHA-256 of the copy it records; $null when it records none), never from which folders exist:
     - the folder holds the recorded copy: what was kept for a rollback is deleted;
     - presentmon.previous holds it: the unfinished run's folder is removed and the recorded one put back;
     - the manifest records no copy: both are removed (the unfinished run's copy was never committed);
     - neither matches: what was kept for a rollback is deleted, and the folder is checked again (and
       replaced, or removed) by the step that follows.
    Returns what it did, or $null when nothing was left over.
    #>
    param([Parameter(Mandatory)][string]$InstallRoot, $Committed)
    $dir = Get-FrameCaptureDirectory -InstallRoot $InstallRoot; $prev = "$dir.previous"
    $want = if ($Committed -and $Committed -isnot [string] -and $Committed.PSObject.Properties['sha256']) { "$($Committed.sha256)" } else { $null }
    $hasPrev = Test-Path -LiteralPath $prev
    if (-not $hasPrev -and ($Committed -or -not (Test-Path -LiteralPath $dir))) { return $null }
    $cur = Get-FileSha256 (Join-Path $dir 'PresentMon.exe'); $old = if ($hasPrev) { Get-FileSha256 (Join-Path $prev 'PresentMon.exe') } else { $null }
    if (-not $Committed) {
        foreach ($p in $prev, $dir) { if (Test-Path -LiteralPath $p) { Remove-SafePath -Path $p -Under @($InstallRoot) } }
        return 'removed the frame capture an unfinished install left (the install records none)'
    }
    if ($want -and $cur -ne $want -and $old -eq $want) {
        if (Test-Path -LiteralPath $dir) { Remove-SafePath -Path $dir -Under @($InstallRoot) }
        [IO.Directory]::Move($prev, $dir)
        return 'put back the frame capture copy the install records (an unfinished install had replaced it)'
    }
    Remove-SafePath -Path $prev -Under @($InstallRoot)
    if ($want -and $cur -eq $want) { 'deleted the folder an unfinished install kept for a rollback (the recorded copy is in place)' }
    else { 'deleted the folder an unfinished install kept for a rollback; the copy in place is checked again' }
}

function Update-FrameCaptureCopy {
    <#
    Brings <install root>\presentmon to what is wanted, as one step of the install transaction:
     -Enable: a supported, Intel-signed copy. Its source: a copy already on this PC (-Existing, from
       Find-PresentMonConsole -ExistingOnly), else the pinned download. An installed copy identical to
       its source (SHA-256) is kept: an upgrade replaces it only when the pin, or the copy on this PC,
       changed. A copy on this PC of an unsupported version falls back to the pinned download.
     -Enable:$false: no copy.
    The folder is moved aside to presentmon.previous before anything changes, so Undo-FrameCaptureUpdate
    restores it exactly and Complete-FrameCaptureUpdate deletes it after the commit. One left by a run
    that was killed is put back (or dropped, if that run's new copy is there) first.
    Returns the step: Record (manifest settings.presentMonCopy: path, version, sha256, source; $null when
    off), Changed, Message, and what the undo needs.
    #>
    param([Parameter(Mandatory)][string]$InstallRoot, [Parameter(Mandatory)][bool]$Enable, $Existing, [string]$DownloadDirectory, $Committed)
    $dir = Get-FrameCaptureDirectory -InstallRoot $InstallRoot
    $prev = "$dir.previous"; $own = Join-Path $dir 'PresentMon.exe'
    $repaired = Repair-FrameCaptureFolder -InstallRoot $InstallRoot -Committed $Committed     # what a killed run left, by the manifest
    $tx = [pscustomobject]@{ Directory = $dir; PreviousDirectory = $prev; Moved = $false; DirExisted = [bool](Test-Path -LiteralPath $dir); Record = $null; Changed = $false
        Message = $(if ($repaired) { "$repaired; " } else { '' }) }
    $ownOk = (Test-Path -LiteralPath $own) -and -not (Get-TrustedPresentMonProblem -Path $own)
    $moveAside = { if ($tx.DirExisted -and -not $tx.Moved) { [IO.Directory]::Move($dir, $prev); $tx.Moved = $true } }
    if (-not $Enable) {
        if ($tx.DirExisted) { & $moveAside; $tx.Changed = $true; $tx.Message += "removed ($dir)" }
        return $tx
    }
    $place = {
        param([string]$From, [string]$Source)
        & $moveAside
        if (Test-Path -LiteralPath $dir) { Remove-SafePath -Path $dir -Under @($InstallRoot) }
        $why = New-ProtectedInstallDirectory -Path $dir
        if ($why) { throw "Cannot prepare ${dir}: $why" }
        Copy-Item -LiteralPath $From -Destination $own -Force
        Protect-ServiceFile -Path $own
        $bad = Get-TrustedPresentMonProblem -Path $own
        if ($bad) { throw "The copy failed its check: $bad." }
        $tx.Changed = $true
        [pscustomobject]@{ Info = (Get-PresentMonInfo -Path $own); Source = $Source }
    }
    $dl = $DownloadDirectory
    $download = {
        if (-not $dl) { throw 'No download folder.' }
        $d = Save-WtfDependency -Name 'presentmon' -Directory $dl     # SHA-256 and Intel's signature verified
        & $place $d.Executable 'download'
    }
    $pin = Get-WtfDependency 'presentmon'
    if ($Existing) {
        if (-not (Test-PresentMonConsole -Path $Existing.Path)) { throw "$($Existing.Path) is not Intel's signed PresentMon console app." }
        $result = if ($ownOk -and (Get-FileSha256 $own) -eq (Get-FileSha256 $Existing.Path)) { [pscustomobject]@{ Info = (Get-PresentMonInfo -Path $own); Source = $Existing.Path } }
                  else { & $place $Existing.Path $Existing.Path }
        if (-not $result.Info.Supported) {
            $tx.Message = "the copy at $($Existing.Path) is not usable ($($result.Info.Problem)), so the pinned PresentMon $($pin.version) is used: "
            $result = & $download
        }
    } elseif ($ownOk -and (Get-FileSha256 $own) -eq "$($pin.sha256)".ToUpperInvariant()) {
        $result = [pscustomobject]@{ Info = (Get-PresentMonInfo -Path $own); Source = 'download' }
    } else { $result = & $download }
    if (-not $result.Info.Supported) { throw "PresentMon at $own is not usable: $($result.Info.Problem)." }
    $tx.Record = [ordered]@{ path = $own; version = $result.Info.Version; sha256 = (Get-FileSha256 $own); source = $result.Source; verifiedUtc = [DateTime]::UtcNow.ToString('o') }
    $how = if (-not $tx.Changed) { 'unchanged' } elseif ($result.Source -eq 'download') { 'downloaded, SHA-256 verified' } else { "copied from $($result.Source)" }
    $tx.Message += "$own (PresentMon $($result.Info.Version), signed by Intel; $how)"
    $tx
}

function Undo-FrameCaptureUpdate {
    <# Puts the presentmon folder back as it was before Update-FrameCaptureCopy. #>
    param([Parameter(Mandatory)]$Step, [Parameter(Mandatory)][string]$InstallRoot)
    if ($Step.Moved) {
        if (Test-Path -LiteralPath $Step.Directory) { Remove-SafePath -Path $Step.Directory -Under @($InstallRoot) }
        [IO.Directory]::Move($Step.PreviousDirectory, $Step.Directory); $Step.Moved = $false
    } elseif (-not $Step.DirExisted -and (Test-Path -LiteralPath $Step.Directory)) { Remove-SafePath -Path $Step.Directory -Under @($InstallRoot) }
}

function Complete-FrameCaptureUpdate {
    <# After the commit: deletes the previous folder kept for a rollback. #>
    param([Parameter(Mandatory)]$Step, [Parameter(Mandatory)][string]$InstallRoot)
    if ($Step.Moved -and (Test-Path -LiteralPath $Step.PreviousDirectory)) { Remove-SafePath -Path $Step.PreviousDirectory -Under @($InstallRoot) }
    $Step.Moved = $false
}

# ------------------------------------------------------------------ one benchmark's capture
# As Windows has the folder, not the environment, which an account can change for what it starts elevated too.
function Get-CaptureDataRoot { Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'wintelefluxana' }

function Write-CaptureFile([string]$Path, [string]$Content = '') {
    # With the folder's permissions and owner from the start: a file otherwise belongs to whoever writes it, and an account that
    # owns a file can change it without administrator rights. (Not elevated, in tests, as any file.)
    Write-RestrictedFile -Path $Path -Content $Content -SkipAcl:(-not (Test-WtfElevated))
}

function Read-CaptureFile([string]$Path) {
    # The JSON of a small file in a capture folder that has been checked.
    if ((New-Object IO.FileInfo $Path).Length -gt 64KB) { throw "$Path is larger than expected." }
    Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Get-BenchmarkCapture {
    <#
    Where a session's capture is, from its id alone: <data root>\captures\<id>, with the program
    (PresentMon.exe), the CSV and the ETW session name. Throws for an id that is not one.
    #>
    param([Parameter(Mandatory)][string]$Id, [string]$DataRoot = (Get-CaptureDataRoot))
    if (-not (Test-BenchmarkSessionId $Id)) { throw "'$Id' is not a benchmark session id." }
    $dir = Join-Path (Join-Path $DataRoot 'captures') $Id
    [pscustomobject]@{ Directory = $dir; Exe = (Join-Path $dir 'PresentMon.exe'); Csv = (Join-Path $dir 'presentmon.csv'); Record = (Join-Path $dir 'capture.json')
        SessionName = "wtf_$($Id -replace '-', '_')" }
}

function Get-PresentMonCaptureArgument {
    <#
    What a benchmark's PresentMon is started with ($Capture: Get-BenchmarkCapture). Every process is captured, except the
    names in -Exclude (Get-DefaultPresentMonExclude), also when a game is named: it may only be what starts the test
    (3DMark), and what is not captured is lost. The named one is captured even if it is one of those names.
    #>
    param([Parameter(Mandatory)]$Capture, [string[]]$Exclude = @(), [string]$Game, [Parameter(Mandatory)][int]$Seconds)
    @(Get-PresentMonExcludeArgument -Name $Exclude -Keep $Game) + @('--output_file', $Capture.Csv, '--session_name', $Capture.SessionName, '--stop_existing_session',
        '--no_console_stats', '--qpc_time', '--timed', "$Seconds", '--terminate_after_timed')
}

function Get-CaptureClock {
    <#
    The performance counter and the time, read together: with --qpc_time PresentMon writes the counter for every frame, and
    this pair turns it into a time (Get-CaptureWindow), however long PresentMon took to start.
    #>
    $utc = [DateTime]::UtcNow; $qpc = [Diagnostics.Stopwatch]::GetTimestamp()
    [ordered]@{ utc = $utc.ToString('o'); qpc = $qpc; frequency = [Diagnostics.Stopwatch]::Frequency }
}

function Save-BenchmarkCaptureEnd {
    <#
    Notes in the capture folder how the session ended: its tags and times as InfluxDB has them, and why the capture ended
    before it did ($EndedBy, or ''). Measuring another program later (Stop-Benchmark.ps1 -App) replaces that result, and takes
    these from here: the session file can be changed by the user. Only for a folder that has been checked.
    #>
    param([Parameter(Mandatory)]$Capture, [Parameter(Mandatory)]$Session, [Parameter(Mandatory)][string]$Status, [Parameter(Mandatory)][datetime]$Start,
        [Parameter(Mandatory)][datetime]$End, $RestartedAt, [AllowEmptyString()][string]$EndedBy)
    $o = [ordered]@{ id = $Session.id; name = $Session.name; host = $Session.host; status = $Status; start = $Start.ToUniversalTime().ToString('o'); end = $End.ToUniversalTime().ToString('o')
        restartedAt = "$(if ($RestartedAt) { ([datetime]$RestartedAt).ToUniversalTime().ToString('o') })"; endedBy = $EndedBy }
    Write-CaptureFile -Path (Join-Path $Capture.Directory 'ended.json') -Content ($o | ConvertTo-Json)
}

function Read-BenchmarkCaptureEnd {
    <# What Save-BenchmarkCaptureEnd noted, or nothing (a session stopped by an earlier version). Only for a folder that has been checked. #>
    param([Parameter(Mandatory)]$Capture)
    $f = Join-Path $Capture.Directory 'ended.json'
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { return }
    $o = Read-CaptureFile $f
    if ($o.id -and $o.status -and $o.start -and $o.end) { $o }
}

function Save-BenchmarkCaptureRecord {
    <#
    The capture's own record, in its admin-only folder: its state ('starting' before PresentMon runs, then 'running'), the
    process id and start time of PresentMon, what its clock means (Get-CaptureClock), the game the session was started for,
    its version and limits. What stops the capture and reads it trusts this record, not the session file.
    #>
    param([Parameter(Mandatory)]$Capture, [Parameter(Mandatory)][System.Collections.IDictionary]$Record)
    Write-CaptureFile -Path $Capture.Record -Content ($Record | ConvertTo-Json)
}

function Get-CaptureRecordProblem {
    <# Why a capture's record is not one, or $null: a process has an id and a start time, and there is a time limit. #>
    param($Record)
    if ($Record -isnot [Management.Automation.PSCustomObject]) { return 'the capture record is not one' }
    $v = @{}; foreach ($x in $Record.PSObject.Properties) { $v[$x.Name] = $x.Value }
    if ($v['id'] -isnot [string] -or -not (Test-BenchmarkSessionId $v['id'])) { return 'the capture record has no session id' }
    $limit = $v['maxSeconds'] -as [double]
    if (-not $limit -or $limit -lt 0 -or $limit -gt 86400) { return 'the capture record has no time limit' }
    if ($null -eq $v['pid']) { if ($v['state'] -cne 'starting') { return 'the capture record has no process' }; return $null }
    if (($v['pid'] -as [int]) -le 0) { return 'the capture record has no process id' }
    if (-not ($v['startUtc'] -is [datetime] -or $null -ne ("$($v['startUtc'])" -as [DateTimeOffset]))) { return 'the capture record has no start time' }
    $null
}

function Read-BenchmarkCaptureRecord {
    <# The capture record, or $null with a reason in -Problem ([ref]): only from a folder that passes Get-ProtectedFolderProblem. #>
    param([Parameter(Mandatory)]$Capture, [ref]$Problem)
    $why = if (-not (Test-Path -LiteralPath $Capture.Directory)) { 'no capture folder' } else { Get-ProtectedFolderProblem -Path $Capture.Directory }
    if (-not $why -and -not (Test-Path -LiteralPath $Capture.Record -PathType Leaf)) { $why = 'no capture record' }
    $rec = $null
    if (-not $why) { try { $rec = Read-CaptureFile $Capture.Record; $why = Get-CaptureRecordProblem -Record $rec } catch { $why = "the capture record could not be read ($($_.Exception.Message))" } }
    if ($why) { if ($Problem) { $Problem.Value = $why }; return $null }
    $rec
}

function New-BenchmarkCapture {
    <#
    A new admin-only capture folder for session $Id with its own copy of the program ($SourcePath:
    Intel's signed console app), checked there, where nobody else can change it, before it runs.
    Capture folders beyond the newest 10 are deleted. Returns Get-BenchmarkCapture's object.
    #>
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$SourcePath, [string]$DataRoot = (Get-CaptureDataRoot))
    $c = Get-BenchmarkCapture -Id $Id -DataRoot $DataRoot
    if (-not (Test-PresentMonConsole -Path $SourcePath)) { throw "$SourcePath is not Intel's signed PresentMon console app." }
    $root = Split-Path -Parent $c.Directory
    $why = New-ProtectedInstallDirectory -Path $root
    if ($why) { throw "Cannot prepare ${root}: $why" }
    if (Test-Path -LiteralPath $c.Directory) { throw "$($c.Directory) already exists." }
    $why = New-ProtectedInstallDirectory -Path $c.Directory
    if ($why) { throw "Cannot prepare $($c.Directory): $why" }
    try {
        Copy-Item -LiteralPath $SourcePath -Destination $c.Exe
        Protect-ServiceFile -Path $c.Exe
        $bad = Get-TrustedPresentMonProblem -Path $c.Exe
        if ($bad) { throw "The capture copy failed its check: $bad." }
    } catch { Undo-BenchmarkCapture -Capture $c; throw }
    Remove-OldBenchmarkCapture -Root $root -Keep $script:KeepCaptures -MaxTotalBytes $script:MaxCaptureStoreBytes
    $c
}

function Remove-OldBenchmarkCapture {
    <#
    Keeps the newest -Keep capture folders under -Root, and deletes older ones while all of them together
    take more than -MaxTotalBytes (the newest is always kept). Their results stay in the sessions.
    #>
    param([Parameter(Mandatory)][string]$Root, [int]$Keep = 10, [long]$MaxTotalBytes = 10GB)
    $all = @(Get-ChildItem -LiteralPath $Root -Directory | Where-Object { Test-BenchmarkSessionId $_.Name } | Sort-Object Name -Descending)
    $total = 0L; $i = 0
    foreach ($d in $all) {
        $size = 0L; foreach ($f in Get-ChildItem -LiteralPath $d.FullName -File -Recurse -Force -ErrorAction SilentlyContinue) { $size += $f.Length }
        $total += $size
        if ($i -ge $Keep -or ($i -gt 0 -and $total -gt $MaxTotalBytes)) {
            try { Remove-SafePath -Path $d.FullName -Under @($Root); $total -= $size } catch { Write-Verbose "Could not delete the old capture $($d.FullName): $_" }
        }
        $i++
    }
}

function Get-CaptureStopReason {
    <# Why a running capture must end now, or $null: its CSV passed -MaxBytes, or free space dropped below -MinFreeBytes. #>
    param([long]$CsvBytes, [long]$MaxBytes, [long]$FreeBytes, [long]$MinFreeBytes = $script:MinFreeBytes)
    if ($MaxBytes -gt 0 -and $CsvBytes -gt $MaxBytes) { return "the capture reached its size budget ($([math]::Round($MaxBytes / 1MB)) MB)" }
    if ($FreeBytes -lt $MinFreeBytes) { return "free space dropped below $([math]::Round($MinFreeBytes / 1GB, 1)) GB ($([math]::Round($FreeBytes / 1MB)) MB left)" }
    $null
}

function Initialize-CaptureJob {
    # A Windows job that ends the processes in it when the last handle to it closes (Start-BenchmarkCapture). Compiled when a capture needs it.
    if ('Wtf.CaptureJob' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
namespace Wtf {
    public sealed class CaptureJob : IDisposable {
        [StructLayout(LayoutKind.Sequential)]
        struct Limits {
            public long ProcessTime, JobTime; public uint Flags; public UIntPtr MinSet, MaxSet; public uint Active; public UIntPtr Affinity; public uint Priority, Scheduling;
            public ulong Io1, Io2, Io3, Io4, Io5, Io6; public UIntPtr ProcessMemory, JobMemory, PeakProcess, PeakJob;
        }
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr CreateJobObjectW(IntPtr security, string name);
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr OpenJobObjectW(uint access, bool inherit, string name);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetInformationJobObject(IntPtr job, int kind, ref Limits info, int size);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool IsProcessInJob(IntPtr process, IntPtr job, out bool result);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool CloseHandle(IntPtr handle);
        IntPtr job;
        CaptureJob(IntPtr handle) { job = handle; }
        /// <summary>A new job; one of that name that exists already is refused, as somebody else made it.</summary>
        public static CaptureJob Create(string name) {
            IntPtr h = CreateJobObjectW(IntPtr.Zero, name);
            int error = Marshal.GetLastWin32Error();
            if (h == IntPtr.Zero) throw new Win32Exception(error);
            var j = new CaptureJob(h);
            if (error == 183) { j.Dispose(); throw new Win32Exception(error); }
            var limits = new Limits(); limits.Flags = 0x2000;       // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            if (!SetInformationJobObject(h, 9, ref limits, Marshal.SizeOf(typeof(Limits)))) { error = Marshal.GetLastWin32Error(); j.Dispose(); throw new Win32Exception(error); }
            return j;
        }
        public static CaptureJob Open(string name) {
            IntPtr h = OpenJobObjectW(0x4, false, name);            // JOB_OBJECT_QUERY
            if (h == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
            return new CaptureJob(h);
        }
        public void Add(IntPtr process) { if (!AssignProcessToJobObject(job, process)) throw new Win32Exception(Marshal.GetLastWin32Error()); }
        public bool Has(IntPtr process) { bool r; if (!IsProcessInJob(process, job, out r)) throw new Win32Exception(Marshal.GetLastWin32Error()); return r; }
        public void Dispose() { if (job != IntPtr.Zero) { CloseHandle(job); job = IntPtr.Zero; } }
    }
}
'@
}

function Get-BenchmarkCaptureProcess {
    <#
    The running PresentMon of a capture, or nothing: the process its record names, or, when the record only says it was
    about to start, one that runs the capture's own copy since then. Its handle is open when it is checked
    (Test-BenchmarkCaptureProcess), and Windows does not give the id to another process while it is: what is ended
    through this object is what was checked.
    #>
    param([Parameter(Mandatory)]$Capture, [Parameter(Mandatory)]$Record)
    $known = $Record.PSObject.Properties['pid'] -and $Record.pid
    $all = @(if ($known) { Get-Process -Id ([int]$Record.pid) -ErrorAction SilentlyContinue }
        else { Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($Capture.Exe)) -ErrorAction SilentlyContinue })
    foreach ($pm in $all) {
        try { $null = $pm.Handle } catch { Write-Verbose "Process $($pm.Id) is not ours to open: $_"; continue }
        $since = if ($known) { $Record.startUtc } else { try { $pm.StartTime } catch { $null } }
        $check = Test-BenchmarkCaptureProcess -Process $pm -ExpectedPath $Capture.Exe -StartUtc $since
        if ($check.Ours -and -not $pm.HasExited) { return $pm }
        Write-Verbose "Not this capture's process $($pm.Id): $($check.Reason)."
        $pm.Dispose()
    }
}

function Stop-CaptureTrace {
    <#
    Asks the capture's own copy of PresentMon, checked again first, to end its trace session in Windows: PresentMon then
    writes what it has and ends, and one that was killed leaves no session behind. $true when it was asked.
    #>
    param([Parameter(Mandatory)]$Capture)
    $why = Get-TrustedPresentMonProblem -Path $Capture.Exe
    if ($why) { Write-Warning "Not running the stop request ($why)."; return $false }
    try { $null = Invoke-Native $Capture.Exe @('--terminate_existing_session', '--session_name', $Capture.SessionName) 'PresentMon stop request' -Quiet }
    catch { Write-Verbose "PresentMon stop request: $_" }       # also when there is no such session
    $true
}

function Stop-CaptureProgram {
    <# Ends one process that is known to be the capture's ($Process has its handle open), and waits until it is gone. Throws when it is not. #>
    param([Parameter(Mandatory)]$Process)
    if ($Process.HasExited) { return }
    try { $Process.Kill() } catch { Write-Verbose "Ending process $($Process.Id): $_" }        # it may have ended meanwhile
    if (-not $Process.WaitForExit(10000)) { throw "PresentMon (process $($Process.Id)) could not be ended." }
}

function Stop-BenchmarkCaptureProcess {
    <#
    Ends the PresentMon of a capture (Stop-Benchmark.ps1, the watcher), and only that one (Get-BenchmarkCaptureProcess). It
    is asked to end its trace session, else ended. Returns $true when it was running and is ended; throws when it goes on.
    #>
    param([Parameter(Mandatory)]$Capture, [Parameter(Mandatory)]$Record)
    $pm = Get-BenchmarkCaptureProcess -Capture $Capture -Record $Record
    if (-not $pm) { return $false }
    try {
        if ((Stop-CaptureTrace -Capture $Capture) -and $pm.WaitForExit(10000)) { return $true }
        Stop-CaptureProgram -Process $pm
        $true
    } finally { $pm.Dispose() }
}

function Start-CaptureProgram([string]$Path, [string[]]$Argument) {
    # One quoted command line: Start-Process would join the arguments unquoted ("NVIDIA App.exe", paths with spaces).
    $p = Start-Process -FilePath $Path -ArgumentList ((@($Argument) | ForEach-Object { ConvertTo-WindowsArgument $_ }) -join ' ') -PassThru -WindowStyle Hidden
    $null = $p.Handle       # open from here on: its id stays its own, and its exit code can be read
    $p
}

function Start-CaptureWatcher([string]$Id, [int]$MaxMB) {
    $winPs = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
    Start-CaptureProgram -Path $winPs -Argument @('-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot 'Watch-BenchmarkCapture.ps1'), '-Id', $Id, '-MaxCaptureMB', "$MaxMB")
}

function Start-BenchmarkCapture {
    <#
    Starts the capture of a session, completely or not at all: returns its record, or throws with nothing of it left running.
     1. The folder with the session's own copy of the program (New-BenchmarkCapture), and in it the record of what is
        about to start: whatever happens from here on, Stop-Benchmark.ps1 finds what there is to stop.
     2. PresentMon, in a Windows job that ends it when nobody holds the job any more: this process until the watcher does.
        So PresentMon never runs on without somebody who enforces its limits, however either of them ends. Its process id and
        start time go into the record.
     3. The watcher (Watch-BenchmarkCapture.ps1), which takes the job over and says so (watching.json) within
        -WatchTimeoutSeconds.
    When a step fails, or the person presses Ctrl+C, exactly the processes started here are ended and the folder is deleted.
    PresentMon limits only its time itself (--timed); the size of its file and the free space are the watcher's to enforce.
    #>
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$SourcePath, [string]$Game, [string[]]$Exclude = @(), [Parameter(Mandatory)][int]$Seconds,
        [int]$MaxMB = 4096, [int]$WatchTimeoutSeconds = 60)
    $cap = New-BenchmarkCapture -Id $Id -SourcePath $SourcePath
    $p = $null; $w = $null; $job = $null; $done = $false
    try {
        $info = Get-PresentMonInfo -Path $cap.Exe
        if (-not $info.Supported) { throw "PresentMon is not usable: $($info.Problem)" }
        $rec = [ordered]@{ id = $Id; state = 'starting'; pid = $null; startUtc = $null; clock = $null; game = $Game; maxSeconds = $Seconds; maxMB = $MaxMB; version = $info.Version
            job = "Local\wtf-capture-$([guid]::NewGuid().ToString('N'))" }
        Save-BenchmarkCaptureRecord -Capture $cap -Record $rec
        Write-CaptureFile -Path $cap.Csv        # PresentMon writes into this file, which keeps its owner and permissions
        Initialize-CaptureJob
        $job = [Wtf.CaptureJob]::Create($rec.job)
        $rec.clock = Get-CaptureClock
        $p = Start-CaptureProgram -Path $cap.Exe -Argument (Get-PresentMonCaptureArgument -Capture $cap -Exclude $Exclude -Game $Game -Seconds $Seconds)
        $job.Add($p.Handle)
        # The process id and start time identify it later (a reused id is never ended); where the program and the
        # capture are follows from the session id, so nothing here is a path.
        $rec.pid = $p.Id; $rec.startUtc = $p.StartTime.ToUniversalTime().ToString('o'); $rec.state = 'running'
        Save-BenchmarkCaptureRecord -Capture $cap -Record $rec
        $w = Start-CaptureWatcher -Id $Id -MaxMB $MaxMB
        $ready = Join-Path $cap.Directory 'watching.json'; $until = [DateTime]::UtcNow.AddSeconds($WatchTimeoutSeconds)
        while ($true) {
            if ($p.HasExited) { throw "PresentMon ended at once (exit code $($p.ExitCode))" }
            if ($w.HasExited) { throw "the capture watcher ended at once (exit code $($w.ExitCode)), and nothing would keep the capture within its limits" }
            if (Test-Path -LiteralPath $ready -PathType Leaf) { break }
            if ([DateTime]::UtcNow -ge $until) { throw "the capture watcher did not start within $WatchTimeoutSeconds s, and nothing would keep the capture within its limits" }
            Start-Sleep -Milliseconds 100
        }
        $done = $true
        $rec
    } finally {
        if (-not $done) { Undo-BenchmarkCapture -Capture $cap -Process $p -Watcher $w }
        if ($job) { $job.Dispose() }
        foreach ($x in $p, $w) { if ($x) { $x.Dispose() } }
    }
}

function Undo-BenchmarkCapture {
    <# Ends what Start-BenchmarkCapture started ($Process and $Watcher: its own process objects) and deletes the capture's folder. What does not work is said, and the rest is still done. #>
    param([Parameter(Mandatory)]$Capture, $Process, $Watcher)
    if ($Watcher -and -not $Watcher.HasExited) { try { $Watcher.Kill(); $null = $Watcher.WaitForExit(10000) } catch { Write-Warning "The capture watcher (process $($Watcher.Id)) was not ended: $($_.Exception.Message)" } }
    if ($Process) {
        try { Stop-CaptureProgram -Process $Process } catch { Write-Warning $_.Exception.Message }
        $null = Stop-CaptureTrace -Capture $Capture
    }
    try { Remove-SafePath -Path $Capture.Directory -Under @((Split-Path -Parent $Capture.Directory)) } catch { Write-Warning "The folder of the capture that did not start was not deleted ($($Capture.Directory)): $($_.Exception.Message)" }
}

function Enter-BenchmarkCaptureWatch {
    <#
    The watcher takes the capture's job over from Start-Benchmark.ps1, and says so in the capture's folder (watching.json).
    Returns the job: when it is disposed, or this process ends in any way, Windows ends PresentMon.
    #>
    param([Parameter(Mandatory)]$Capture, [Parameter(Mandatory)]$Record)
    if (-not ($Record.PSObject.Properties['job'] -and "$($Record.job)" -match '^Local\\wtf-capture-[0-9a-f]{32}\z')) { throw 'The capture record names no job.' }
    Initialize-CaptureJob
    $job = [Wtf.CaptureJob]::Open($Record.job); $ok = $false
    try {
        $pm = Get-BenchmarkCaptureProcess -Capture $Capture -Record $Record
        if (-not $pm) { throw 'PresentMon is not running.' }
        try { if (-not $job.Has($pm.Handle)) { throw 'PresentMon is not in its job.' } } finally { $pm.Dispose() }
        Write-CaptureFile -Path (Join-Path $Capture.Directory 'watching.json') -Content ([ordered]@{ pid = $PID; utc = [DateTime]::UtcNow.ToString('o') } | ConvertTo-Json)
        $ok = $true
        $job
    } finally { if (-not $ok) { $job.Dispose() } }
}

function Invoke-BenchmarkCaptureWatch {
    <#
    Watches a running capture (Watch-BenchmarkCapture.ps1, started with it): every -IntervalSeconds, the CSV's
    size and the free space where it is written, and that it does not go on past its time limit. When one of them is
    reached, PresentMon is ended and the reason saved in the capture folder (stopped.json, read by Stop-Benchmark.ps1).
    Returns the reason, or $null when PresentMon ended by itself. -FreeBytes replaces the drive's free space (tests).
    #>
    param([Parameter(Mandatory)]$Capture, [Parameter(Mandatory)]$Record, [long]$MaxBytes, [long]$MinFreeBytes = $script:MinFreeBytes,
        [ValidateRange(1, 300)][int]$IntervalSeconds = 5, [Nullable[long]]$FreeBytes, [int]$GraceSeconds = 60)
    $drive = New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($Capture.Directory))
    $until = [DateTime]::UtcNow.AddSeconds([double]$Record.maxSeconds + $GraceSeconds)       # --timed ends it before
    while ($true) {
        $pm = Get-BenchmarkCaptureProcess -Capture $Capture -Record $Record
        if (-not $pm) { return $null }
        $pm.Dispose()
        $csv = if (Test-Path -LiteralPath $Capture.Csv -PathType Leaf) { (Get-Item -LiteralPath $Capture.Csv).Length } else { 0L }
        $free = if ($null -ne $FreeBytes) { [long]$FreeBytes } else { $drive.AvailableFreeSpace }
        $reason = Get-CaptureStopReason -CsvBytes $csv -MaxBytes $MaxBytes -FreeBytes $free -MinFreeBytes $MinFreeBytes
        if (-not $reason -and [DateTime]::UtcNow -ge $until) { $reason = "the capture went on past its time limit ($([math]::Ceiling([double]$Record.maxSeconds / 60)) min)" }
        if ($reason) {
            # The reason first: it is there whenever PresentMon is gone (Stop-Benchmark.ps1 may run right after). A full disk must not keep PresentMon running.
            try { Write-CaptureFile -Path (Join-Path $Capture.Directory 'stopped.json') -Content ([ordered]@{ reason = $reason; csvBytes = $csv; freeBytes = $free; utc = [DateTime]::UtcNow.ToString('o') } | ConvertTo-Json) }
            catch { Write-Warning "Why the capture ended was not noted: $($_.Exception.Message)" }
            $null = Stop-BenchmarkCaptureProcess -Capture $Capture -Record $Record
            return $reason
        }
        Start-Sleep -Seconds $IntervalSeconds
    }
}

function Read-BenchmarkCaptureStop {
    <# Why the watcher ended this capture early (its stopped.json), or $null. Only for a folder Stop-Benchmark.ps1 has checked (Get-ProtectedFolderProblem). #>
    param([Parameter(Mandatory)]$Capture)
    $f = Join-Path $Capture.Directory 'stopped.json'
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { return $null }
    try { Read-CaptureFile $f } catch { [pscustomobject]@{ reason = 'ended early (its note could not be read)' } }
}

function Get-CaptureFreeSpaceProblem {
    <#
    Why a capture of $Seconds might not fit, or $null: it needs 1 GB plus 25 MB a minute free where it
    is written (a CSV row is about 350 bytes; a fast game and a few other windows write about 1,000 rows
    a second). -FreeBytes replaces the drive's free space (tests).
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][int]$Seconds, [Nullable[long]]$FreeBytes)
    $need = 1GB + [long][math]::Ceiling($Seconds / 60) * 25MB
    $drive = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Path))
    if ($null -eq $FreeBytes) { $FreeBytes = (New-Object IO.DriveInfo $drive).AvailableFreeSpace }
    if ($FreeBytes -lt $need) { return "only $([math]::Round($FreeBytes / 1GB, 1)) GB free on $drive; $([math]::Round($need / 1GB, 1)) GB needed for $([math]::Ceiling($Seconds / 60)) minute(s)" }
    $null
}

Export-ModuleMember -Function Get-FrameCaptureDirectory, Test-PresentMonConsole, Get-TrustedPresentMonProblem, ConvertFrom-PresentMonHelp, Get-PresentMonInfo,
    Get-PresentMonExcludeArgument, Find-PresentMonConsole, Get-FrameCaptureChoice, Get-GameReadingChoice, Get-PresentMonCopyRecord, Repair-FrameCaptureFolder, Update-FrameCaptureCopy, Undo-FrameCaptureUpdate, Complete-FrameCaptureUpdate,
    Get-BenchmarkCapture, New-BenchmarkCapture, Get-CaptureFreeSpaceProblem, Remove-OldBenchmarkCapture, Get-CaptureStopReason, Start-BenchmarkCapture, Stop-BenchmarkCaptureProcess, Stop-CaptureTrace, Enter-BenchmarkCaptureWatch,
    Invoke-BenchmarkCaptureWatch, Read-BenchmarkCaptureStop, Get-PresentMonCaptureArgument, Get-CaptureClock, Save-BenchmarkCaptureEnd, Read-BenchmarkCaptureEnd, Get-ProtectedFolderProblem, Save-BenchmarkCaptureRecord, Read-BenchmarkCaptureRecord
