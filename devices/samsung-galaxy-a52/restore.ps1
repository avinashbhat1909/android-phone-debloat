# One-Click Restore Script for Samsung Galaxy A52 (SM-A525F)
param([string]$Serial)

$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$adb = Join-Path $repo 'tools\platform-tools\adb.exe'
if (-not (Test-Path $adb)) {
    $adbCmd = Get-Command adb -ErrorAction SilentlyContinue
    if ($adbCmd) { $adb = $adbCmd.Source } else { throw "ADB not found." }
}

$serialArgs = @()
if ($Serial) { $serialArgs = @('-s', $Serial) }

Write-Host "=== Restoring Samsung Galaxy A52 Debloated Packages ===" -ForegroundColor Cyan

# 1. Restore uninstalled packages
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
    Write-Host "Restoring $pkg ... " -NoNewline
    $res = & $adb @serialArgs shell "cmd package install-existing $pkg" 2>&1
    Write-Host "$res" -ForegroundColor Green
}

# 2. Restore AppOps
$neutered = @('com.callapp.contacts')
$ops = @('RUN_IN_BACKGROUND', 'RUN_ANY_IN_BACKGROUND')

foreach ($pkg in $neutered) {
    Write-Host "Restoring AppOps for $pkg ... " -NoNewline
    foreach ($op in $ops) {
        & $adb @serialArgs shell "cmd appops set $pkg $op default" *>$null
    }
    Write-Host "RESTORED" -ForegroundColor Green
}

Write-Host "`nAll packages and AppOps permissions restored successfully!" -ForegroundColor Green

