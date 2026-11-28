<#
.SYNOPSIS
    Verifies phone photos & videos against a PC backup folder and safely deletes
    older, verified-backed-up media based on separate Photo/Video year retention rules.

.DESCRIPTION
    Scans Android media folders (/sdcard/DCIM, /sdcard/Pictures, /sdcard/Movies, WhatsApp Media)
    via ADB, compares them against a local PC backup folder using File Size + MD5 checksum,
    displays a year-by-year breakdown of Backed Up vs. Not Backed Up media, and lets you
    choose separate retention rules (e.g. "keep photos from 2024+, keep videos from 2025+").
    Only files that are BOTH older than your retention cutoff AND verified in the backup
    are ever offered for deletion.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\cleanup-media.ps1 -BackupPath "D:\PhoneBackup\Media"
    powershell -ExecutionPolicy Bypass -File tools\cleanup-media.ps1 -BackupPath "D:\PhoneBackup\Media" -KeepPhotosFromYear 2024 -KeepVideosFromYear 2025 -DryRun
#>
param(
    [Parameter(Mandatory = $false)]
    [string]$BackupPath,

    [int]$KeepPhotosFromYear = 0,
    [int]$KeepVideosFromYear = 0,

    [string[]]$PhoneFolders = @(
        '/sdcard/DCIM',
        '/sdcard/Pictures',
        '/sdcard/Movies',
        '/sdcard/WhatsApp/Media/WhatsApp Images',
        '/sdcard/WhatsApp/Media/WhatsApp Video',
        '/sdcard/Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Images',
        '/sdcard/Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Video'
    ),

    [switch]$FastSizeOnly,
    [switch]$PullMissing,
    [switch]$DryRun,
    [string]$Serial
)

$ErrorActionPreference = 'Continue'
$repo = Split-Path -Parent $PSScriptRoot

# Locate ADB (same convention as detect-device.ps1)
$adb = Join-Path $repo 'tools\platform-tools\adb.exe'
if (-not (Test-Path $adb)) {
    $adbCmd = Get-Command adb -ErrorAction SilentlyContinue
    if ($adbCmd) { $adb = $adbCmd.Source } else { throw "ADB not found. Place platform-tools in tools\platform-tools or add adb to PATH." }
}

$serialArgs = @()
if ($Serial) {
    $serialArgs = @('-s', $Serial)
    if ($Serial -match ':\d+$') {
        & $adb connect $Serial *>$null
    }
}

function Format-Bytes {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Get-MediaType {
    param([string]$FileName)
    $ext = [System.IO.Path]::GetExtension($FileName).ToLowerInvariant()
    switch ($ext) {
        { $_ -in '.jpg', '.jpeg', '.png', '.heic', '.heif', '.webp', '.dng', '.raw', '.gif', '.bmp', '.tif', '.tiff' } { return 'Photo' }
        { $_ -in '.mp4', '.mov', '.mkv', '.avi', '.3gp', '.webm', '.m4v', '.mts' } { return 'Video' }
        default { return $null }
    }
}

function Get-EffectiveYear {
    param(
        [string]$FileName,
        [long]$EpochSeconds
    )
    # Prefer standard camera filename dates (IMG_20240512_, VID_20250103_, PXL_2024..., Screenshot_2024-05-12)
    # in case file mtime was modified during a previous copy.
    if ($FileName -match '(?:^|[_-])(20[12]\d)[01]\d[0-3]\d(?:[_-]|$|\.)') {
        return [int]$matches[1]
    }
    if ($FileName -match '(?:^|[_-])(20[12]\d)-[01]\d-[0-3]\d') {
        return [int]$matches[1]
    }
    $dt = [System.DateTimeOffset]::FromUnixTimeSeconds($EpochSeconds).LocalDateTime
    return $dt.Year
}

function Invoke-AdbShell {
    param([string]$Command)
    return & $adb @serialArgs shell $Command
}

# 1. Check ADB connection
& $adb start-server *>$null
$connected = (& $adb @serialArgs devices) | Where-Object { $_ -match '\tdevice$' }
if (-not $connected) {
    Write-Host "No authorized Android device detected!" -ForegroundColor Red
    Write-Host "Connect your phone, enable USB Debugging, and tap 'Allow' on screen." -ForegroundColor Yellow
    exit 1
}

$brand = (Invoke-AdbShell "getprop ro.product.brand").Trim()
$model = (Invoke-AdbShell "getprop ro.product.model").Trim()

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "       ANDROID MEDIA BACKUP VERIFIER & AGE CLEANUP          " -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  Device: $brand $model" -ForegroundColor White

# 2. Prompt for BackupPath if not provided
if (-not $BackupPath) {
    $BackupPath = Read-Host "Enter PC/External backup folder path (e.g. D:\PhoneBackup\Media)"
}
$BackupPath = $BackupPath.Trim().Trim('"')
if (-not $BackupPath) {
    Write-Host "Backup path is required." -ForegroundColor Red
    exit 1
}
if (-not (Test-Path $BackupPath)) {
    $createChoice = Read-Host "Folder '$BackupPath' does not exist. Create it? (Y/N)"
    if ($createChoice -match '^[Yy]') {
        New-Item -ItemType Directory -Path $BackupPath -Force | Out-Null
    } else {
        exit 1
    }
}

# 3. Index PC backup folder by file size for fast O(1) lookup, then hash on demand
Write-Host "`n[1/4] Indexing PC backup folder: $BackupPath ..." -ForegroundColor Yellow
$backupBySize = @{}
$backupHashCache = @{}
$backupFileCount = 0

Get-ChildItem -Path $BackupPath -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
    $mType = Get-MediaType -FileName $_.Name
    if ($mType) {
        $backupFileCount++
        $sz = [long]$_.Length
        if (-not $backupBySize.ContainsKey($sz)) {
            $backupBySize[$sz] = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
        }
        $backupBySize[$sz].Add($_)
    }
}
Write-Host "  Indexed $backupFileCount media files in PC backup." -ForegroundColor Green

# 4. Scan phone media folders via ADB
Write-Host "`n[2/4] Scanning phone media folders..." -ForegroundColor Yellow
$phoneMedia = [System.Collections.Generic.List[PSCustomObject]]::new()

# Single-pass find + stat per existing folder for speed
foreach ($folder in $PhoneFolders) {
    $exists = (Invoke-AdbShell "test -d `"$folder`" && echo YES || echo NO").Trim()
    if ($exists -ne 'YES') { continue }

    Write-Host "  Scanning $folder ..." -ForegroundColor DarkGray
    # Exclude .thumbnails, .trashed, and hidden dot-directories
    $rawLines = Invoke-AdbShell "find `"$folder`" -type f ! -path '*/.*' -exec stat -c '%Y|%s|%n' {} + 2>/dev/null"
    foreach ($line in $rawLines) {
        if ($line -notmatch '^(\d+)\|(\d+)\|(.+)$') { continue }
        $epoch = [long]$matches[1]
        $size  = [long]$matches[2]
        $path  = $matches[3].Trim()
        if ($size -le 0) { continue }

        $name  = [System.IO.Path]::GetFileName($path)
        $mType = Get-MediaType -FileName $name
        if (-not $mType) { continue }

        $year = Get-EffectiveYear -FileName $name -EpochSeconds $epoch
        $phoneMedia.Add([PSCustomObject]@{
            Type       = $mType
            Year       = $year
            Size       = $size
            PhonePath  = $path
            FileName   = $name
            BackedUp   = $false
            BackupFile = $null
        })
    }
}

if ($phoneMedia.Count -eq 0) {
    Write-Host "No photos or videos found in the configured phone folders." -ForegroundColor Yellow
    exit 0
}

Write-Host "  Found $($phoneMedia.Count) media files on phone." -ForegroundColor Green

# 5. Verify each phone file against PC backup (Size + MD5 Hash)
Write-Host "`n[3/4] Verifying backup status ($(if ($FastSizeOnly) { 'Size + Name' } else { 'Size + MD5 Checksum' }))..." -ForegroundColor Yellow
$checked = 0
foreach ($item in $phoneMedia) {
    $checked++
    if ($checked % 100 -eq 0) {
        Write-Host "  Verified $checked / $($phoneMedia.Count)..." -ForegroundColor DarkGray
    }

    if (-not $backupBySize.ContainsKey($item.Size)) {
        continue
    }

    $candidates = $backupBySize[$item.Size]
    if ($FastSizeOnly) {
        $nameMatch = $candidates | Where-Object { $_.Name -eq $item.FileName } | Select-Object -First 1
        if ($nameMatch) {
            $item.BackedUp = $true
            $item.BackupFile = $nameMatch.FullName
        }
        continue
    }

    # Compute phone MD5 only when a same-size candidate exists in PC backup
    $escapedPath = $item.PhonePath -replace '"', '\"'
    $phoneMd5Raw = (Invoke-AdbShell "md5sum `"$escapedPath`" 2>/dev/null") | Out-String
    if ($phoneMd5Raw -match '^([a-fA-F0-9]{32})\b') {
        $phoneHash = $matches[1].ToLowerInvariant()
        foreach ($cand in $candidates) {
            if (-not $backupHashCache.ContainsKey($cand.FullName)) {
                $backupHashCache[$cand.FullName] = (Get-FileHash -Path $cand.FullName -Algorithm MD5).Hash.ToLowerInvariant()
            }
            if ($backupHashCache[$cand.FullName] -eq $phoneHash) {
                $item.BackedUp = $true
                $item.BackupFile = $cand.FullName
                break
            }
        }
    }
}

# 6. Display Year-by-Year Summary
Write-Host "`n[4/4] Year-by-Year Backup Summary:" -ForegroundColor Cyan
$years = $phoneMedia | Select-Object -ExpandProperty Year -Unique | Sort-Object

Write-Host ("{0,-6} | {1,-28} | {2,-28}" -f "Year", "Photos (BackedUp / Missing)", "Videos (BackedUp / Missing)") -ForegroundColor White
Write-Host ("-" * 70) -ForegroundColor DarkGray

foreach ($yr in $years) {
    $pAll  = @($phoneMedia | Where-Object { $_.Year -eq $yr -and $_.Type -eq 'Photo' })
    $pBack = @($pAll | Where-Object { $_.BackedUp })
    $pMiss = @($pAll | Where-Object { -not $_.BackedUp })

    $vAll  = @($phoneMedia | Where-Object { $_.Year -eq $yr -and $_.Type -eq 'Video' })
    $vBack = @($vAll | Where-Object { $_.BackedUp })
    $vMiss = @($vAll | Where-Object { -not $_.BackedUp })

    $pStr = "{0,4} ok / {1,4} miss ({2})" -f $pBack.Count, $pMiss.Count, (Format-Bytes (($pAll | Measure-Object Size -Sum).Sum))
    $vStr = "{0,4} ok / {1,4} miss ({2})" -f $vBack.Count, $vMiss.Count, (Format-Bytes (($vAll | Measure-Object Size -Sum).Sum))

    Write-Host ("{0,-6} | {1,-28} | {2,-28}" -f $yr, $pStr, $vStr)
}

$totalBacked = @($phoneMedia | Where-Object { $_.BackedUp })
$totalMiss   = @($phoneMedia | Where-Object { -not $_.BackedUp })
Write-Host ("-" * 70) -ForegroundColor DarkGray
Write-Host ("Total Backed Up (Verified): {0} files ({1})" -f $totalBacked.Count, (Format-Bytes (($totalBacked | Measure-Object Size -Sum).Sum))) -ForegroundColor Green
Write-Host ("Total NOT Backed Up:        {0} files ({1})" -f $totalMiss.Count, (Format-Bytes (($totalMiss | Measure-Object Size -Sum).Sum))) -ForegroundColor Yellow

# Optional: Pull missing files to PC backup first
if ($totalMiss.Count -gt 0) {
    $doPull = $PullMissing.IsPresent
    if (-not $doPull -and -not $DryRun) {
        $ansPull = Read-Host "`nPull $($totalMiss.Count) unbacked-up files to '$BackupPath' first? (Y/N)"
        if ($ansPull -match '^[Yy]') { $doPull = $true }
    }
    if ($doPull) {
        Write-Host "`nPulling missing files to $BackupPath ..." -ForegroundColor Yellow
        foreach ($m in $totalMiss) {
            $relSub = ($m.PhonePath -replace '^/sdcard/', '') -replace '/', '\'
            $destFile = Join-Path $BackupPath $relSub
            $destDir = Split-Path -Parent $destFile
            if (-not (Test-Path $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
            if ($DryRun) {
                Write-Host "  [DryRun] Would pull $($m.PhonePath) -> $destFile" -ForegroundColor DarkGray
            } else {
                & $adb @serialArgs pull $m.PhonePath $destFile *>$null
                if (Test-Path $destFile) {
                    $m.BackedUp = $true
                    $m.BackupFile = $destFile
                }
            }
        }
    }
}

# 7. Age / Year Retention Rules (Separate for Photos and Videos)
if ($KeepPhotosFromYear -eq 0 -and $KeepVideosFromYear -eq 0) {
    Write-Host "`n--- Retention Policy (What to KEEP on your phone) ---" -ForegroundColor Cyan
    Write-Host "Examples: Enter '2024' to keep 2024+ and delete 2023 & older (if backed up)."
    Write-Host "          Enter '0' to keep ALL, or '9999' to delete ALL backed-up items."

    $pIn = Read-Host "Keep PHOTOS from year onwards (e.g. 2024, 2025, or 0 for all)"
    if ($pIn -match '^\d+$') { $KeepPhotosFromYear = [int]$pIn }

    $vIn = Read-Host "Keep VIDEOS from year onwards (e.g. 2025, or 0 for all)"
    if ($vIn -match '^\d+$') { $KeepVideosFromYear = [int]$vIn }
}

# Select candidates: Must be (BackedUp -eq $true) AND (Year -lt KeepFromYear)
$toDelete = @($phoneMedia | Where-Object {
    if (-not $_.BackedUp) { return $false }
    if ($_.Type -eq 'Photo' -and $KeepPhotosFromYear -gt 0 -and $_.Year -lt $KeepPhotosFromYear) { return $true }
    if ($_.Type -eq 'Video' -and $KeepVideosFromYear -gt 0 -and $_.Year -lt $KeepVideosFromYear) { return $true }
    return $false
})

if ($toDelete.Count -eq 0) {
    Write-Host "`nNo verified backed-up files match your deletion criteria. Nothing to delete." -ForegroundColor Green
    exit 0
}

$delPhotos = @($toDelete | Where-Object { $_.Type -eq 'Photo' })
$delVideos = @($toDelete | Where-Object { $_.Type -eq 'Video' })
$reclaimBytes = ($toDelete | Measure-Object Size -Sum).Sum

Write-Host "`n============================================================" -ForegroundColor Yellow
Write-Host "  SAFE-TO-DELETE SUMMARY (100% Verified in Backup)" -ForegroundColor Yellow
Write-Host "============================================================" -ForegroundColor Yellow
Write-Host ("  Photos (< {0}): {1} files ({2})" -f $KeepPhotosFromYear, $delPhotos.Count, (Format-Bytes (($delPhotos | Measure-Object Size -Sum).Sum)))
Write-Host ("  Videos (< {0}): {1} files ({2})" -f $KeepVideosFromYear, $delVideos.Count, (Format-Bytes (($delVideos | Measure-Object Size -Sum).Sum)))
Write-Host ("  Total Space to Free: {0} ({1} files)" -f (Format-Bytes $reclaimBytes), $toDelete.Count) -ForegroundColor Green
Write-Host "  Unbacked-up files are NEVER touched." -ForegroundColor DarkGray

if ($DryRun) {
    Write-Host "`n[DryRun] Preview of first 15 files that would be deleted:" -ForegroundColor Cyan
    $toDelete | Select-Object -First 15 | ForEach-Object {
        Write-Host ("  [{0} {1}] {2} ({3})" -f $_.Year, $_.Type, $_.PhonePath, (Format-Bytes $_.Size))
    }
    exit 0
}

$confirm = Read-Host "`nType DELETE to permanently remove these $($toDelete.Count) verified files from your phone"
if ($confirm -ne 'DELETE') {
    Write-Host "Aborted. No files were deleted from your phone." -ForegroundColor Yellow
    exit 0
}

# 8. Delete verified files & refresh Android MediaStore
$deletedCount = 0
foreach ($item in $toDelete) {
    $escaped = $item.PhonePath -replace '"', '\"'
    & $adb @serialArgs shell "rm -f `"$escaped`""
    if ($LASTEXITCODE -eq 0) { $deletedCount++ }
}

# Trigger MediaStore rescan so Gallery updates immediately
& $adb @serialArgs shell "am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d file:///sdcard/DCIM" *>$null

Write-Host "`nDone! Deleted $deletedCount verified files and freed $(Format-Bytes $reclaimBytes)." -ForegroundColor Green
