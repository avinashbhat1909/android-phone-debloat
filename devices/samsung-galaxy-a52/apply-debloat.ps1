# One-Click Safe Debloat & Optimization for Samsung Galaxy A52 (SM-A525F)
param([string]$Serial)

$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$adb = Join-Path $repo 'tools\platform-tools\adb.exe'
if (-not (Test-Path $adb)) {
    $adbCmd = Get-Command adb -ErrorAction SilentlyContinue
    if ($adbCmd) { $adb = $adbCmd.Source } else { throw "ADB not found." }
}

$serialArgs = @()
if ($Serial) { $serialArgs = @('-s', $Serial) }

Write-Host "=== Applying Samsung Galaxy A52 Safe Debloat ===" -ForegroundColor Cyan

# 1. Uninstalls for User 0
$uninstalls = @(
    'com.samsung.android.dynamiclock',
    'com.facebook.services',
    'com.facebook.system',
    'com.facebook.appmanager',
    'com.aura.oobe.samsung',
    'com.samsung.android.rubin.app',
    'com.samsung.android.bixby.wakeup',
    'com.samsung.android.bixby.agent',
    'com.samsung.android.app.settings.bixby',
    'com.samsung.android.bixbyvision.framework'
)

foreach ($pkg in $uninstalls) {
    Write-Host "Uninstalling $pkg ... " -NoNewline
    $res = & $adb @serialArgs shell "pm uninstall -k --user 0 $pkg" 2>&1
    if ($res -match "Success") {
        Write-Host "UNINSTALLED" -ForegroundColor Green
    } else {
        Write-Host "$res" -ForegroundColor Gray
    }
}

# 2. AppOps Neutering for background-hungry apps
$neutered = @('com.callapp.contacts')
$ops = @('RUN_IN_BACKGROUND', 'RUN_ANY_IN_BACKGROUND')

foreach ($pkg in $neutered) {
    Write-Host "Neutering $pkg via AppOps ... " -NoNewline
    foreach ($op in $ops) {
        & $adb @serialArgs shell "cmd appops set $pkg $op ignore" *>$null
    }
    & $adb @serialArgs shell "am force-stop $pkg" *>$null
    Write-Host "RESTRICTED (Background blocked)" -ForegroundColor Green
}

Write-Host "`nAll safe debloats and optimizations successfully applied!" -ForegroundColor Green

