# Small interactive console UI for the wintelefluxana scripts (Windows PowerShell 5.1 and 7).
# Arrow keys / Space / Enter where the console supports cursor control; numbered prompts otherwise
# (ISE, some remote hosts). Every prompt takes its default from the script's flags, so a user can
# accept everything with Enter. Never used when input is redirected (CI, scheduled tasks).
Set-StrictMode -Version 2

function Test-TuiAvailable {
    <# True when a person can answer prompts in this session. #>
    try { -not [Console]::IsInputRedirected -and [Environment]::UserInteractive -and $Host.Name -ne 'Default Host' -and $null -ne $Host.UI.RawUI }
    catch { $false }
}

function Test-TuiCursor {
    # Cursor control works in conhost / Windows Terminal; not in the ISE or when output is redirected.
    try { if ([Console]::IsOutputRedirected) { return $false }; $null = [Console]::CursorTop; $Host.Name -ne 'Windows PowerShell ISE Host' }
    catch { $false }
}

function Step-TuiMenu {
    <#
    Pure key handler (unit-tested): returns the new state for a key press.
    State: @{ Index; Selected (bool[]); Count; Multi; Done; Cancelled }
    #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Key, [char]$Char = [char]0)
    $s = @{} + $State; $s.Selected = @($State.Selected)
    switch ($Key) {
        'UpArrow'   { $s.Index = ($s.Index - 1 + $s.Count) % $s.Count }
        'DownArrow' { $s.Index = ($s.Index + 1) % $s.Count }
        'Home'      { $s.Index = 0 }
        'End'       { $s.Index = $s.Count - 1 }
        'Spacebar'  { if ($s.Multi) { $s.Selected[$s.Index] = -not $s.Selected[$s.Index] } }
        'Enter'     { $s.Done = $true }
        'Escape'    { $s.Done = $true; $s.Cancelled = $true }
        default {
            if ($Char -match '[1-9]') {
                $n = [int]"$Char" - 1
                if ($n -lt $s.Count) { $s.Index = $n; if ($s.Multi) { $s.Selected[$n] = -not $s.Selected[$n] } else { $s.Done = $true } }
            } elseif ($s.Multi -and "$Char" -ieq 'a') {
                $all = -not (@($s.Selected | Where-Object { $_ }).Count -eq $s.Count)
                for ($i = 0; $i -lt $s.Count; $i++) { $s.Selected[$i] = $all }
            }
        }
    }
    $s
}

function Write-TuiHeader([string]$Title, [string]$Help) {
    Write-Host ''
    Write-Host " $Title" -ForegroundColor Cyan
    if ($Help) { foreach ($l in ($Help -split "`n")) { Write-Host "   $l" -ForegroundColor DarkGray } }
}

function Read-TuiMenu {
    <#
    .SYNOPSIS
    Single choice (returns the index) or, with -Multi, a checklist (returns bool[]). Returns $null if
    the user pressed Esc. Options: strings, or objects with Label and Description.
    #>
    param([Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][object[]]$Options, [int]$Default = 0,
          [switch]$Multi, [bool[]]$Selected, [string]$Help)
    $labels = @($Options | ForEach-Object { if ($_ -is [string]) { $_ } else { $_.Label } })
    $descs  = @($Options | ForEach-Object { if ($_ -is [string]) { '' } else { "$($_.Description)" } })
    if (-not $Selected) { $Selected = @($labels | ForEach-Object { $false }) }
    $state = @{ Index = [Math]::Max(0, [Math]::Min($Default, $labels.Count - 1)); Selected = $Selected; Count = $labels.Count; Multi = [bool]$Multi; Done = $false; Cancelled = $false }
    $keys = if ($Multi) { 'Up/Down move, Space toggles, A all/none, Enter confirms, Esc cancels' } else { 'Up/Down move, Enter selects (or press its number), Esc cancels' }
    Write-TuiHeader $Title $Help

    if (-not (Test-TuiCursor)) {
        for ($i = 0; $i -lt $labels.Count; $i++) {
            $mark = if ($Multi) { if ($state.Selected[$i]) { '[x] ' } else { '[ ] ' } } else { '' }
            Write-Host ("   {0}) {1}{2}" -f ($i + 1), $mark, $labels[$i]) -NoNewline; if ($descs[$i]) { Write-Host " - $($descs[$i])" -ForegroundColor DarkGray } else { Write-Host '' }
        }
        if ($Multi) {
            $cur = (@(for ($i = 0; $i -lt $labels.Count; $i++) { if ($state.Selected[$i]) { $i + 1 } }) -join ',')
            $a = Read-Host "   Numbers to enable, comma separated [$cur] (- for none)"
            if ($a -eq '') { return [bool[]]$state.Selected }
            $sel = [bool[]]@($labels | ForEach-Object { $false })
            if ($a -ne '-') { foreach ($n in ($a -split '[ ,;]+' | Where-Object { $_ -match '^\d+$' })) { if ([int]$n -ge 1 -and [int]$n -le $labels.Count) { $sel[[int]$n - 1] = $true } } }
            return $sel
        }
        while ($true) {
            $a = Read-Host "   Choice [$($state.Index + 1)]"
            if ($a -eq '') { return $state.Index }
            if ($a -match '^\d+$' -and [int]$a -ge 1 -and [int]$a -le $labels.Count) { return [int]$a - 1 }
            Write-Host "   Enter a number from 1 to $($labels.Count)." -ForegroundColor Yellow
        }
    }

    Write-Host "   ($keys)" -ForegroundColor DarkGray
    $top = [Console]::CursorTop
    $cursorVisible = $true; try { $cursorVisible = [Console]::CursorVisible; [Console]::CursorVisible = $false } catch { Write-Verbose 'Cursor visibility not supported.' }
    try {
        while ($true) {
            [Console]::SetCursorPosition(0, $top)
            $width = [Math]::Max(20, [Console]::WindowWidth - 1)
            for ($i = 0; $i -lt $labels.Count; $i++) {
                $active = $i -eq $state.Index
                $mark = if ($Multi) { if ($state.Selected[$i]) { '[x] ' } else { '[ ] ' } } else { '' }
                $line = ("  {0} {1}{2}" -f $(if ($active) { '>' } else { ' ' }), $mark, $labels[$i])
                $desc = if ($descs[$i]) { "  $($descs[$i])" } else { '' }
                $text = ($line + $desc); if ($text.Length -gt $width) { $text = $text.Substring(0, $width - 3) + '...' }
                $text = $text.PadRight($width)
                if ($active) { Write-Host $text.Substring(0, [Math]::Min($line.Length, $text.Length)) -ForegroundColor Black -BackgroundColor Cyan -NoNewline; Write-Host $text.Substring([Math]::Min($line.Length, $text.Length)) -ForegroundColor Gray }
                else { Write-Host $line -NoNewline; Write-Host $text.Substring([Math]::Min($line.Length, $text.Length)) -ForegroundColor DarkGray }
            }
            $top = [Console]::CursorTop - $labels.Count      # the buffer may have scrolled
            $k = [Console]::ReadKey($true)
            $state = Step-TuiMenu -State $state -Key "$($k.Key)" -Char $k.KeyChar
            if ($state.Done) { break }
        }
    } finally { try { [Console]::CursorVisible = $cursorVisible } catch { Write-Verbose 'Cursor visibility not supported.' } }
    if ($state.Cancelled) { return $null }
    if ($Multi) { [bool[]]$state.Selected } else { $state.Index }
}

function Read-TuiText {
    <#
    .SYNOPSIS
    Text prompt with a default (Enter keeps it) and optional validation. -Secure returns a SecureString;
    with -Secure an empty answer returns $null (the caller decides what "empty" means, e.g. re-use).
    #>
    param([Parameter(Mandatory)][string]$Prompt, [string]$Default, [switch]$Secure, [scriptblock]$Validate, [string]$Help, [switch]$AllowEmpty)
    if ($Help) { foreach ($l in ($Help -split "`n")) { Write-Host "   $l" -ForegroundColor DarkGray } }
    while ($true) {
        if ($Secure) {
            $v = Read-Host "   $Prompt" -AsSecureString
            if ($v.Length -eq 0) { if ($AllowEmpty) { return $null }; Write-Host '   A value is required.' -ForegroundColor Yellow; continue }
            return $v
        }
        $shown = if ($Default) { " [$Default]" } else { '' }
        $v = Read-Host "   $Prompt$shown"
        if ($v -eq '') { $v = $Default }
        if (-not $v -and -not $AllowEmpty) { Write-Host '   A value is required.' -ForegroundColor Yellow; continue }
        if ($Validate -and $v) {
            $problem = & $Validate $v
            if ($problem) { Write-Host "   $problem" -ForegroundColor Yellow; continue }
        }
        return $v
    }
}

function Read-TuiConfirm([string]$Prompt, [bool]$Default = $true) {
    $i = Read-TuiMenu -Title $Prompt -Options @('Yes', 'No') -Default $(if ($Default) { 0 } else { 1 })
    if ($null -eq $i) { return $null }
    $i -eq 0
}

function Show-TuiSummary([string]$Title, [System.Collections.IDictionary]$Rows) {
    Write-TuiHeader $Title
    $w = ($Rows.Keys | ForEach-Object { "$_".Length } | Measure-Object -Maximum).Maximum
    foreach ($k in $Rows.Keys) { Write-Host ("   {0}  {1}" -f "$k".PadRight($w), $Rows[$k]) }
}

Export-ModuleMember -Function Test-TuiAvailable, Test-TuiCursor, Step-TuiMenu, Read-TuiMenu, Read-TuiText, Read-TuiConfirm, Show-TuiSummary
