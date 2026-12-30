<#
.SYNOPSIS
Shows the case display dashboard full-screen on a chosen monitor at every logon (Microsoft Edge in
kiosk mode), or removes that again.

.DESCRIPTION
Registers a scheduled task for the CURRENT user (at logon, normal rights, never SYSTEM) that starts
Edge in kiosk mode on the given screen with the case display dashboard
(<Grafana>/d/wintelefluxana-case?kiosk&autofitpanels). Edge uses its own profile folder for this, so
it never mixes with your normal browser windows. Run it without -Screen to list the screens.

What it opens: -Url as given; otherwise the case display's public (kiosk) link that install.ps1 made
(no sign-in, this PC only; recorded in the tray's settings), local or on your Grafana server; otherwise
<GrafanaUrl>/d/wintelefluxana-case, which opens without signing in only when Grafana allows anonymous
viewing (install.ps1 -Local -GrafanaAnonymous). See docs/dashboard.md#kiosk-mode-setup.

Works for screens Windows sees as a normal monitor. Vendor LCDs that are driven only by their own
software cannot show a browser.

If it opens on the wrong screen (possible with different display scaling per screen), give Edge's
window position yourself with -Position x,y: a point inside the case screen, in the coordinates
Edge uses there.

.EXAMPLE
.\Register-CaseDisplay.ps1                      # lists the screens
.\Register-CaseDisplay.ps1 -Screen 2            # case display on screen 2 at every logon (and now)
.\Register-CaseDisplay.ps1 -Screen 2 -Url https://grafana.lan/public-dashboards/<link>
.\Register-CaseDisplay.ps1 -Screen 2 -GrafanaUrl http://nas.local:3000 -HostName MY-GAMING-PC
.\Register-CaseDisplay.ps1 -Unregister
#>
[CmdletBinding(DefaultParameterSetName = 'List')]
param(
    [Parameter(ParameterSetName = 'Register', Mandatory)][ValidateRange(1, 16)][int]$Screen,
    [Parameter(ParameterSetName = 'Register')][string]$Url,              # the address to open, as given (such as the kiosk link)
    [Parameter(ParameterSetName = 'Register')][string]$GrafanaUrl = 'http://127.0.0.1:3000',
    [Parameter(ParameterSetName = 'Register')][string]$HostName,       # when several PCs report to the same Grafana
    [Parameter(ParameterSetName = 'Register')][switch]$NoStart,         # register only; do not open it now
    [Parameter(ParameterSetName = 'Register')][ValidatePattern('^-?\d+,-?\d+$')][string]$Position,   # 'x,y' for Edge's window instead of the screen's corner (mixed display scaling)
    [Parameter(ParameterSetName = 'Unregister', Mandatory)][switch]$Unregister
)
$ErrorActionPreference = 'Stop'
$TaskName = 'wintelefluxana case display'
Add-Type -AssemblyName System.Windows.Forms
$screens = @([System.Windows.Forms.Screen]::AllScreens)
$profileDir = Join-Path $env:LOCALAPPDATA 'wintelefluxana\case-display-browser'

if ($PSCmdlet.ParameterSetName -eq 'List') {
    Write-Host 'Screens (use -Screen <number>):'
    for ($i = 0; $i -lt $screens.Count; $i++) {
        $b = $screens[$i].Bounds
        Write-Host ("  {0}: {1}x{2} at {3},{4}{5}" -f ($i + 1), $b.Width, $b.Height, $b.X, $b.Y, $(if ($screens[$i].Primary) { '  (primary)' } else { '' }))
    }
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Write-Host "Case display at logon: $(if ($t) { "registered ($($t.Actions[0].Arguments -replace '.*--window-position=(\S+).*', 'window at $1'))" } else { 'not registered' })"
    return
}
if ($Unregister) {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false; Write-Host "Removed the logon task '$TaskName'." }
    else { Write-Host 'No case display logon task was registered.' }
    Write-Host "Edge's profile for it is kept in $profileDir (delete the folder to remove it)."
    return
}

if ($Screen -gt $screens.Count) { throw "There are $($screens.Count) screens; run without -Screen to list them." }
$uri = [uri]$GrafanaUrl
if ($uri.Scheme -notin 'http', 'https') { throw '-GrafanaUrl must be an http(s) URL.' }
$edge = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe") |
    Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $edge) { throw 'Microsoft Edge was not found.' }
if (-not $Url -and -not $PSBoundParameters.ContainsKey('GrafanaUrl') -and -not $HostName) {
    # The kiosk link the install made (tray.json is readable by every user).
    $tj = Join-Path $env:ProgramFiles 'wintelefluxana\tray\tray.json'
    if (Test-Path -LiteralPath $tj) { try { $k = "$((Get-Content -LiteralPath $tj -Raw | ConvertFrom-Json).caseDisplayUrl)"; if ($k -match '/public-dashboards/') { $Url = $k } } catch { $Url = $null } }
}
if ($Url) {
    $u2 = [uri]$Url
    if ($u2.Scheme -notin 'http', 'https' -or $u2.UserInfo) { throw '-Url must be an http(s) address without a user name or password.' }
    $url = $Url
} else {
    $url = $GrafanaUrl.TrimEnd('/') + '/d/wintelefluxana-case?kiosk&autofitpanels' + $(if ($HostName) { '&var-host=' + [uri]::EscapeDataString($HostName) })
}
if ($url.Contains('"')) { throw 'The address of the case display must not contain a quotation mark.' }      # it would end the argument for Edge
$b = $screens[$Screen - 1].Bounds
$arguments = "--kiosk `"$url`" --edge-kiosk-type=fullscreen --no-first-run --user-data-dir=`"$profileDir`" --window-position=$(if ($Position) { $Position } else { "$($b.X),$($b.Y)" })"

$me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$action = New-ScheduledTaskAction -Execute $edge -Argument $arguments
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $me; $trigger.Delay = 'PT20S'     # let Grafana (and the desktop) start first
$principal = New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
    -Description 'wintelefluxana: shows the case display dashboard full-screen at logon (Register-CaseDisplay.ps1 -Unregister removes it).' -Force | Out-Null
Write-Host "Registered '$TaskName': at logon, Edge shows $url full-screen on screen $Screen ($($b.Width)x$($b.Height))."
if (-not $NoStart) { Start-ScheduledTask -TaskName $TaskName; Write-Host 'Opened it now. Close it with Alt+F4 on that screen.' }
