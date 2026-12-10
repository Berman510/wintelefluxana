<#
.SYNOPSIS
Physical acceptance test of frame capture: a real benchmark measures real frames on a PC that
presents them (a GPU and a signed-in desktop). Needs an elevated shell and frame capture installed
(install.ps1 -FrameCapture).

.DESCRIPTION
Opens a small window that animates (run by a renamed copy of powershell.exe, so it is no desktop
app on the exclude list), runs Start-Benchmark.ps1 -DurationSeconds without a game name, and checks
that the session measured that window from the capture: exact values, the right application,
enough frames, a complete capture, PresentMon ended. The session and its capture folder are
removed afterwards unless -KeepSession.

-Probe only checks whether this machine presents frames at all: PresentMon captures every process
for a few seconds while the window animates; returns the frames per application. GitHub's hosted
Windows runners present none (no GPU), so the lifecycle test runs the full check only where the
probe sees frames and reports it as not run elsewhere; run it on a real PC before a release
(docs/operations.md).

Returns an object with the result; throws when a check fails.
#>
[CmdletBinding()]
param(
    [string]$InstallRoot = (Join-Path $env:ProgramFiles 'wintelefluxana'),
    [string]$PresentMonPath,        # Intel's signed console app, passed to Start-Benchmark.ps1 -PresentMonPath (without an install)
    [switch]$Probe,
    [ValidateRange(4, 120)][int]$Seconds = 8,
    [switch]$KeepSession
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$bm = Join-Path $repo 'src\scripts'
Import-Module (Join-Path $bm 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $bm 'FrameCapture.psm1') -Force
Import-Module (Join-Path $bm 'Benchmark.psm1') -Force
if (-not (Test-WtfElevated)) { throw 'Run from an elevated shell (PresentMon records frame events, which needs administrator rights).' }
if ($PresentMonPath) {
    $pmExe = $PresentMonPath
    if (-not (Test-PresentMonConsole -Path $pmExe)) { throw "$pmExe is not Intel's signed PresentMon console app." }
} else {
    $pmExe = Join-Path (Get-FrameCaptureDirectory -InstallRoot $InstallRoot) 'PresentMon.exe'
    $why = Get-TrustedPresentMonProblem -Path $pmExe
    if ($why) { throw "Frame capture is not installed or not usable ($why): .\install.ps1 -Upgrade -FrameCapture, or pass -PresentMonPath" }
}

$work = (New-Item -ItemType Directory -Force (Join-Path ([IO.Path]::GetTempPath()) ("wtf-frames-" + [guid]::NewGuid().ToString('N')))).FullName
$frameWindow = @'
param([int]$Seconds = 20)
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
$w = New-Object System.Windows.Window
$w.Title = 'wintelefluxana frame source'; $w.Width = 320; $w.Height = 240; $w.Topmost = $true
$r = New-Object System.Windows.Shapes.Rectangle; $r.Width = 80; $r.Height = 80; $r.Fill = [System.Windows.Media.Brushes]::SteelBlue
$rt = New-Object System.Windows.Media.RotateTransform; $r.RenderTransform = $rt; $r.RenderTransformOrigin = '0.5,0.5'; $w.Content = $r
$a = New-Object System.Windows.Media.Animation.DoubleAnimation(0, 360, [TimeSpan]::FromSeconds(1)); $a.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
$rt.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $a)
$t = New-Object System.Windows.Threading.DispatcherTimer; $t.Interval = [TimeSpan]::FromSeconds($Seconds); $t.Add_Tick({ $w.Close() }); $t.Start()
$null = $w.ShowDialog()
'@
Copy-Item (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') (Join-Path $work 'wtf-frames.exe')
Set-Content -LiteralPath (Join-Path $work 'frames.ps1') -Encoding ascii -Value $frameWindow
$win = Start-Process (Join-Path $work 'wtf-frames.exe') -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $work 'frames.ps1'), '-Seconds', ($Seconds + 20)) -PassThru
$ids = @()
try {
    Start-Sleep -Seconds 4
    if ($Probe) {
        # Every process, straight from PresentMon (no benchmark): does anything on this machine present frames?
        $csv = Join-Path $work 'probe.csv'
        $psi = New-Object Diagnostics.ProcessStartInfo $pmExe, ("--output_file `"$csv`" --session_name wtf_probe --stop_existing_session --no_console_stats --timed 6 --terminate_after_timed")
        $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $p = [Diagnostics.Process]::Start($psi); $err = $p.StandardError.ReadToEndAsync(); $null = $p.StandardOutput.ReadToEnd()
        if (-not $p.WaitForExit(30000)) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
        $apps = [ordered]@{}
        if (Test-Path -LiteralPath $csv) { foreach ($g in (Import-Csv -LiteralPath $csv | Group-Object Application | Sort-Object Count -Descending)) { $apps[$g.Name] = $g.Count } }
        $n = 0; foreach ($v in $apps.Values) { $n += $v }
        return [pscustomobject]@{ Frames = $n; Apps = $apps; Window = [bool]$apps['wtf-frames.exe']; ExitCode = $p.ExitCode; StdErr = "$($err.Result)".Trim()
            Session = [Diagnostics.Process]::GetCurrentProcess().SessionId }
    }
    $sb = @('-Name', "frame capture acceptance $(Get-Random)", '-DurationSeconds', $Seconds, '-NoInflux')
    if ($PresentMonPath) { $sb += @('-PresentMonPath', $PresentMonPath) }
    $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $bm 'Start-Benchmark.ps1') @sb *>&1 | Out-String
    $s = Get-BenchmarkSession -Id latest; $ids += $s.id
    $r = $s.results
    $fail = { param($m) throw "$m`nsession: $($s | ConvertTo-Json -Depth 4 -Compress)`n$out" }
    if ($s.status -ne 'completed') { & $fail "session $($s.status)" }
    if (-not $r.exact) { & $fail "no exact values: $($r.notes)" }
    if ($r.app -ne 'wtf-frames' -or $r.app_source -ne 'capture') { & $fail "measured '$($r.app)' ($($r.app_source)), expected the test window wtf-frames from the capture" }
    if ([int]$r.frames -lt 50 -or [double]$r.fps_avg -le 5) { & $fail "too few frames: $($r.frames), $($r.fps_avg) FPS" }
    if (-not $r.capture_complete) { & $fail "capture incomplete: $($r.notes)" }
    $cap = Get-BenchmarkCapture -Id $s.id
    if (-not (Test-Path -LiteralPath $cap.Csv) -or (Get-ProtectedFolderProblem -Path $cap.Directory)) { & $fail "capture folder $($cap.Directory) missing or not admin-only" }
    if (@(Get-Process -Name PresentMon -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $cap.Exe }).Count) { & $fail 'PresentMon still running after a timed session' }
    [pscustomobject]@{ Session = $s.id; App = $r.app; Frames = [int]$r.frames; FpsAvg = [double]$r.fps_avg; Fps1PctLow = $r.fps_1pct_low; Complete = [bool]$r.capture_complete }
} finally {
    if (-not $win.HasExited) { Stop-Process -Id $win.Id -Force -ErrorAction SilentlyContinue }
    if (-not $KeepSession) {
        foreach ($i in $ids) {
            Remove-Item (Join-Path $env:LOCALAPPDATA "wintelefluxana\benchmarks\$i") -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item (Get-BenchmarkCapture -Id $i).Directory -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
