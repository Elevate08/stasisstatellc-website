# Slate TV Home setup for Windows (Windows PowerShell 5.1 or PowerShell 7).
# Instructions: https://stasisstate.com/slatetv-setup.html
#
#   powershell -ExecutionPolicy Bypass -File .\slatetv-setup.ps1            set Slate TV as Home
#   powershell -ExecutionPolicy Bypass -File .\slatetv-setup.ps1 -Restore   turn the stock launcher back on
#   powershell -ExecutionPolicy Bypass -File .\slatetv-setup.ps1 -Status    show what Home opens
#
# Connect options (otherwise you are asked):
#   -Connect IP[:PORT]   network debugging (port 5555 if omitted), or the
#                        address on the Wireless debugging screen
#   -Pair IP:PORT        pair first (Wireless debugging), then use -Connect
#   -Serial SERIAL       a device "adb devices" already lists
#   -Apk FILE            install this APK if Slate TV is missing
#
# Set $env:ADB to the full path of adb.exe if it is not on your PATH.
[CmdletBinding()]
param(
    [switch]$Restore,
    [switch]$Status,
    [string]$Connect = '',
    [string]$Pair = '',
    [string]$Serial = '',
    [string]$Apk = ''
)

# adb writes notices to stderr, so results are checked from its output instead.
$ErrorActionPreference = 'Continue'

$Slate = 'com.stasisstate.slatetv'
$Activity = "$Slate/.ui.HomeActivity"
$StockAtv = 'com.google.android.tvlauncher'
$StockGtv = 'com.google.android.apps.tv.launcherx'
# Only ever re-enabled, never disabled: turning this off took a Chromecast HD offline.
$SetupWraith = 'com.google.android.tungsten.setupwraith'
$ResolveHome = 'cmd package resolve-activity --brief --user current --query-flags 65536 -a android.intent.action.MAIN -c android.intent.category.HOME'
$QueryHome = 'cmd package query-activities --brief --user current -a android.intent.action.MAIN -c android.intent.category.HOME'

function Stop-Setup([string]$Message) {
    Write-Host ''
    Write-Host "ERROR: $Message" -ForegroundColor Red
    exit 1
}

function Read-Answer([string]$Prompt) {
    if ([Console]::IsInputRedirected) {
        Stop-Setup 'This step needs you to type an answer. Run the script in a PowerShell window.'
    }
    $answer = Read-Host $Prompt
    if ($null -eq $answer) { return '' }
    return $answer.Trim()
}

$Adb = $env:ADB
if (-not $Adb) {
    $found = Get-Command adb -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { $Adb = $found.Source }
}
if (-not $Adb -and $PSScriptRoot) {
    $local = Join-Path $PSScriptRoot 'platform-tools\adb.exe'
    if (Test-Path $local) { $Adb = $local }
}
if (-not $Adb) { Stop-Setup "adb not found. See 'Get adb' at https://stasisstate.com/slatetv-setup.html" }
if ($Apk -and -not (Test-Path $Apk -PathType Leaf)) { Stop-Setup "APK file not found: $Apk" }

# Start the server first: its "daemon starting" notice would otherwise mix into replies.
$null = & $Adb start-server 2>&1

function Invoke-Adb {
    $out = & $Adb @args 2>&1 | ForEach-Object { "$_" }
    return (($out | Out-String) -replace "`r", '').Trim()
}

# Every device command goes to one named device.
function Invoke-Tv([string]$Command) { return (Invoke-Adb -s $script:Serial shell $Command) }

function Connect-Tv([string]$Address) {
    if ($Address -notmatch ':') { $Address = "${Address}:5555" }
    $out = Invoke-Adb connect $Address
    Write-Host $out
    if ($out -notmatch 'connected to') {
        Stop-Setup "Could not connect to $Address. Check the IP and port, that debugging is on, and that both devices are on the same network. Wireless debugging needs pairing first (-Pair)."
    }
    $script:Serial = $Address
}

function Add-Pairing([string]$Address) {
    if ($Address -notmatch ':') { Stop-Setup "Pairing needs IP:PORT from the 'Pair device with pairing code' screen." }
    $code = Read-Answer '6-digit pairing code shown on the TV'
    $out = Invoke-Adb pair $Address $code
    Write-Host $out
    if ($out -notmatch 'Successfully paired') {
        Stop-Setup "Pairing failed. Open 'Pair device with pairing code' again for a new code and port."
    }
}

function Select-Target {
    if ($Pair) { Add-Pairing $Pair }
    if ($Connect) {
        Connect-Tv $Connect
    } elseif (-not $script:Serial) {
        Write-Host 'How do you want to connect?'
        Write-Host '  1) Wireless debugging: pair with a code (first time)'
        Write-Host '  2) IP address (network debugging, or already paired)'
        Write-Host '  3) A device adb already lists (USB)'
        switch (Read-Answer 'Choose 1, 2 or 3') {
            '1' {
                Add-Pairing (Read-Answer 'IP:PORT on the PAIRING screen')
                Connect-Tv (Read-Answer 'IP:PORT on the main Wireless debugging screen (a different port)')
            }
            '2' { Connect-Tv (Read-Answer 'TV IP address (add :PORT if it is not 5555)') }
            '3' {
                Write-Host (Invoke-Adb devices -l)
                $script:Serial = Read-Answer 'Serial of your TV (first column)'
            }
            default { Stop-Setup 'Choose 1, 2 or 3.' }
        }
    }
    if (-not $script:Serial) { Stop-Setup 'No device chosen.' }
    $tries = 0
    while ($true) {
        $state = Invoke-Adb -s $script:Serial get-state
        if ($state -eq 'device') { break }
        $tries++
        if ($tries -gt 3) { Stop-Setup "The TV is not ready ($state)." }
        $null = Read-Answer "Accept 'Allow debugging?' on the TV, then press Enter"
    }
    Write-Host ''
    Write-Host "TV: $(Invoke-Tv 'getprop ro.product.manufacturer') $(Invoke-Tv 'getprop ro.product.model'), Android $(Invoke-Tv 'getprop ro.build.version.release') ($script:Serial)"
}

function Get-Lines([string]$Command) { return @((Invoke-Tv $Command) -split "`n" | ForEach-Object { $_.Trim() }) }
function Test-Package([string]$Name) { return (Get-Lines "pm list packages --user current $Name") -contains "package:$Name" }
function Test-Disabled([string]$Name) { return (Get-Lines "pm list packages -d --user current $Name") -contains "package:$Name" }

function Get-HomeComponent {
    $line = Get-Lines $ResolveHome | Where-Object { $_ -match '/' } | Select-Object -Last 1
    if ($line) { return $line }
    return ''
}
function Get-HomePackage { return (Get-HomeComponent).Split('/')[0] }
# The TV writes on/off changes to storage a little later; restarting first loses them.
function Wait-ForSave { Write-Host 'Waiting 20 seconds while the TV saves the change...'; Start-Sleep -Seconds 20 }

function Get-EnableCommand([string]$Name) { return "& '$Adb' -s $script:Serial shell pm enable --user current $Name" }

# True when pressing Home really lands on Slate TV.
function Test-SlateHome {
    if ((Get-HomePackage) -ne $Slate) { return $false }
    $null = Invoke-Tv 'input keyevent KEYCODE_HOME'
    Start-Sleep -Seconds 4
    return (Invoke-Tv 'dumpsys window') -match "mCurrentFocus=.*$([regex]::Escape($Slate))/"
}

function Confirm-Installed {
    if (-not (Test-Package $Slate)) {
        if (-not $Apk) {
            Stop-Setup 'Slate TV is not installed on this TV. Install it from Google Play on the TV, then run this again. (Or pass -Apk FILE if you have an APK.) Nothing was changed.'
        }
        if ((Read-Answer "Slate TV is not installed. Install ${Apk}? [y/N]") -notmatch '^(y|yes)$') {
            Stop-Setup 'Not installed. Nothing was changed.'
        }
        Write-Host (Invoke-Adb -s $script:Serial install (Resolve-Path $Apk).Path)
        if (-not (Test-Package $Slate)) { Stop-Setup "Install failed, or that APK is not $Slate." }
    }
    if (Test-Disabled $Slate) { Stop-Setup 'Slate TV is disabled on this TV. Turn it on under Settings > Apps first.' }
    $out = Invoke-Tv "am start -W -n $Activity"
    if ($out -notmatch 'Status: ok') {
        Write-Host $out
        Stop-Setup 'Slate TV did not start. Nothing else was changed.'
    }
    Write-Host 'Slate TV is installed and starts.'
}

function Show-Status {
    if (Test-Package $Slate) { Write-Host 'Slate TV: installed' } else { Write-Host 'Slate TV: not installed' }
    Write-Host "Home opens: $(Get-HomeComponent)"
    foreach ($p in @($StockAtv, $StockGtv, $SetupWraith)) {
        if (Test-Disabled $p) { Write-Host "Turned off: $p" }
    }
}

function Set-SlateHome {
    Confirm-Installed
    Write-Host 'Setting Slate TV as Home...'
    Write-Host (Invoke-Tv "cmd package set-home-activity --user current $Activity")
    Start-Sleep -Seconds 2
    if (Test-SlateHome) {
        Write-Host ''
        Write-Host 'DONE: Home opens Slate TV. This run did not turn anything off.'
        return 0
    }

    $current = Get-HomePackage
    Write-Host ''
    Write-Host "Home still opens: $current"
    if ($current -eq $StockGtv) {
        Write-Host 'This is Google TV. It ignores the Home setting, and turning its launcher off'
        Write-Host 'opens a Google setup-recovery screen instead of Slate TV. This script will not'
        Write-Host 'do that. Slate TV still works when you open it from the apps list.'
        return 2
    }
    if ($current -ne $StockAtv) {
        Write-Host "This script only turns off Google's Android TV launcher ($StockAtv),"
        Write-Host "so it is leaving this TV's launcher alone."
        return 2
    }

    Write-Host ''
    Write-Host 'The only way left on this TV is to turn off the stock Android TV launcher.'
    Write-Host 'It is not uninstalled. Its home screen rows and ads stop while it is off.'
    Write-Host ''
    Write-Host 'To undo at any time:'
    Write-Host "  powershell -ExecutionPolicy Bypass -File .\slatetv-setup.ps1 -Restore -Serial $script:Serial"
    Write-Host "  or: $(Get-EnableCommand $StockAtv)"
    Write-Host ''
    if ((Read-Answer 'Type DISABLE to turn it off, or press Enter to leave it on') -cne 'DISABLE') {
        Write-Host 'Left the stock launcher on. Home is unchanged.'
        return 2
    }

    # From here on, any failure or Ctrl-C turns the stock launcher back on.
    $ok = $false
    try {
        Write-Host (Invoke-Tv "pm disable-user --user current $StockAtv")
        Start-Sleep -Seconds 2
        # Some TVs forget the choice when the old launcher goes away.
        $null = Invoke-Tv "cmd package set-home-activity --user current $Activity"
        Start-Sleep -Seconds 2
        $ok = Test-SlateHome
    } finally {
        if (-not $ok) {
            # No Write-Host of the result first: after Ctrl-C the adb call must run.
            $result = Invoke-Tv "pm enable --user current $StockAtv"
            Write-Host 'Turning the stock launcher back on...'
            Write-Host $result
            Write-Host "If it is still off, run: $(Get-EnableCommand $StockAtv)"
        }
    }
    if (-not $ok) { Stop-Setup 'Home does not open Slate TV even with the stock launcher off.' }
    Wait-ForSave
    Write-Host ''
    Write-Host "DONE: Home opens Slate TV. Undo with: powershell -ExecutionPolicy Bypass -File .\slatetv-setup.ps1 -Restore -Serial $script:Serial"
    Write-Host 'Wait a minute before restarting or unplugging the TV, so it saves the change.'
    return 0
}

function Restore-Stock {
    $changed = $false
    foreach ($p in @($StockAtv, $StockGtv, $SetupWraith)) {
        if ((Test-Package $p) -and (Test-Disabled $p)) {
            Write-Host "Turning on $p"
            Write-Host (Invoke-Tv "pm enable --user current $p")
            if (Test-Disabled $p) { Stop-Setup "Could not turn it on. Run: $(Get-EnableCommand $p)" }
            $changed = $true
        }
    }
    $stock = ''
    foreach ($p in @($StockGtv, $StockAtv)) {
        if (Test-Package $p) { $stock = $p; break }
    }
    if (-not $stock) {
        Write-Host 'No Google launcher found. Choose your launcher under Settings on the TV.'
        return 2
    }
    $component = Get-Lines $QueryHome | Where-Object { $_.StartsWith("$stock/") } | Select-Object -First 1
    if (-not $component) { Stop-Setup "$stock is on but offers no Home screen. Restart the TV." }
    Write-Host (Invoke-Tv "cmd package set-home-activity --user current $component")
    Start-Sleep -Seconds 2
    $null = Invoke-Tv 'input keyevent KEYCODE_HOME'
    if ($changed) { Wait-ForSave }
    if ((Get-HomePackage) -eq $stock) {
        Write-Host 'DONE: Home opens the stock launcher again.'
        Write-Host 'Wait a minute before restarting or unplugging the TV, so it saves the change.'
        return 0
    }
    Write-Host "The stock launcher is on, but Home opens $(Get-HomeComponent). Restart the TV."
    return 2
}

# Functions below print with Write-Host, so their only return value is the exit code.
Select-Target
if ($Restore) { exit (Restore-Stock) }
if ($Status) { Show-Status; exit 0 }
exit (Set-SlateHome)
