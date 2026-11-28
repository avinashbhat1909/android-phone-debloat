<#
.SYNOPSIS
    Interactive Android storage backup verifier and age-based cleanup tool.

.DESCRIPTION
    1. Scans phone storage folders (DCIM, Pictures, Movies, Download, Documents, Recordings,
       WhatsApp, WhatsApp Business, Telegram) for Photos, Videos, Documents, Archives, and APKs,
       and displays a numbered folder-by-folder breakdown.
    2. Lets you pick which folders to process (e.g. 1,3,4 or 1-5 or A for All).
    3. Verifies selected files against your PC backup folder using File Size + MD5 checksum.
    4. Displays a year-by-year Backed Up vs. Missing summary, optionally pulls missing files,
       and lets you set separate retention cutoffs for Photos, Videos, and Docs/Archives.
    5. Only deletes files that are BOTH older than your cutoff AND 100% verified in the backup.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\backup-and-clean.ps1
    powershell -ExecutionPolicy Bypass -File tools\backup-and-clean.ps1 -BackupPath "D:\PhoneBackup" -KeepPhotosFromYear 2024 -KeepVideosFromYear 2025 -KeepDocsFromYear 2025 -DryRun
#>
param(
    [Parameter(Mandatory = $false)]
    [string]$BackupPath,

    [int]$KeepPhotosFromYear = 0,
    [int]$KeepVideosFromYear = 0,
    [int]$KeepDocsFromYear = 0,

    [string[]]$PhoneFolders = @(
        '/sdcard/DCIM',
        '/sdcard/Pictures',
        '/sdcard/Movies',
        '/sdcard/Download',
        '/sdcard/Documents',
        '/sdcard/Recordings',
        '/sdcard/WhatsApp/Media',
        '/sdcard/Android/media/com.whatsapp/WhatsApp/Media',
        '/sdcard/Android/media/com.whatsapp.w4b/WhatsApp Business/Media',
        '/sdcard/Telegram',
        '/sdcard/Android/media/org.telegram.messenger'
    ),

    [switch]$AllFolders,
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

function Get-FileCategory {
    param([string]$FileName)
    $ext = [System.IO.Path]::GetExtension($FileName).ToLowerInvariant()
    switch ($ext) {
        { $_ -in '.jpg', '.jpeg', '.png', '.heic', '.heif', '.webp', '.dng', '.raw', '.gif', '.bmp', '.tif', '.tiff' } { return 'Photo' }
        { $_ -in '.mp4', '.mov', '.mkv', '.avi', '.3gp', '.webm', '.m4v', '.mts' } { return 'Video' }
        { $_ -in '.pdf', '.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx', '.txt', '.csv', '.epub', '.md', '.rtf', '.odt', '.zip', '.rar', '.7z', '.tar', '.gz', '.apk', '.xapk' } { return 'Doc' }
        default { return $null }
    }
}

function Get-EffectiveYear {
    param(
        [string]$FileName,
        [long]$EpochSeconds
    )
    if ($FileName -match '(?:^|[_-])(20[12]\d)[01]\d[0-3]\d(?:[_-]|$|\.)') {
        return [int]$matches[1]
    }
    if ($FileName -match '(?:^|[_-])(20[12]\d)-[01]\d-[0-3]\d') {
        return [int]$matches[1]
    }
    $dt = [System.DateTimeOffset]::FromUnixTimeSeconds($EpochSeconds).LocalDateTime
    return $dt.Year
}

function Get-FolderBucket {
    param([string]$PhonePath)
    $rel = $PhonePath -replace '^/sdcard/', ''
    if ($rel -match 'WhatsApp(?: Business)?/Media/([^/]+)(?:/(Sent|Private))?') {
        $waType = $matches[1]
        $sub    = $matches[2]
        $prefix = if ($rel -match 'WhatsApp Business') { 'WA Business' } else { 'WhatsApp' }
        if ($sub) { return "$prefix/$waType/$sub" }
        return "$prefix/$waType"
    }
    if ($rel -match 'org\.telegram\.messenger/Telegram/([^/]+)') {
        return "Telegram/$($matches[1])"
    }
    $parts = $rel -split '/'
    if ($parts.Count -ge 3 -and $parts[0] -in @('DCIM', 'Pictures', 'Movies', 'Telegram')) {
        return "$($parts[0])/$($parts[1])"
    }
    return $parts[0]
}

function Parse-FolderSelection {
    param(
        [string]$InputText,
        [int]$MaxIndex
    )
    $selected = [System.Collections.Generic.SortedSet[int]]::new()
    $clean = $InputText.Trim()
    if ($clean -match '^(?i)(a|all)$') {
        for ($i = 1; $i -le $MaxIndex; $i++) { [void]$selected.Add($i) }
        return ,$selected
    }
    foreach ($token in ($clean -split '[,\s]+')) {
        if (-not $token) { continue }
        if ($token -match '^(\d+)-(\d+)$') {
            $start = [int]$matches[1]
            $end   = [int]$matches[2]
            if ($start -gt $end) { $tmp = $start; $start = $end; $end = $tmp }
            for ($i = $start; $i -le $end; $i++) {
                if ($i -ge 1 -and $i -le $MaxIndex) { [void]$selected.Add($i) }
            }
        } elseif ($token -match '^\d+$') {
            $idx = [int]$token
            if ($idx -ge 1 -and $idx -le $MaxIndex) { [void]$selected.Add($idx) }
        }
    }
    return ,$selected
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

Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "             ANDROID BACKUP VERIFIER & AGE-BASED STORAGE CLEANUP                " -ForegroundColor Cyan
Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "  Device: $brand $model" -ForegroundColor White

# 2. Scan phone folders first (fast metadata-only pass)
Write-Host "`n[1/5] Discovering files on phone..." -ForegroundColor Yellow
$allPhoneFiles = [System.Collections.Generic.List[PSCustomObject]]::new()

foreach ($folder in $PhoneFolders) {
    $exists = (Invoke-AdbShell "test -d `"$folder`" && echo YES || echo NO").Trim()
    if ($exists -ne 'YES') { continue }

    Write-Host "  Scanning $folder ..." -ForegroundColor DarkGray
    $rawLines = Invoke-AdbShell "find `"$folder`" -type f ! -path '*/.*' -exec stat -c '%Y|%s|%n' {} + 2>/dev/null"
    foreach ($line in $rawLines) {
        if ($line -notmatch '^(\d+)\|(\d+)\|(.+)$') { continue }
        $epoch = [long]$matches[1]
        $size  = [long]$matches[2]
        $path  = $matches[3].Trim()
        if ($size -le 0) { continue }

        $name = [System.IO.Path]::GetFileName($path)
        $cat  = Get-FileCategory -FileName $name
        if (-not $cat) { continue }

        $year   = Get-EffectiveYear -FileName $name -EpochSeconds $epoch
        $bucket = Get-FolderBucket -PhonePath $path
        $allPhoneFiles.Add([PSCustomObject]@{
            Bucket     = $bucket
            Type       = $cat
            Year       = $year
            Size       = $size
            PhonePath  = $path
            FileName   = $name
            BackedUp   = $false
            BackupFile = $null
        })
    }
}

if ($allPhoneFiles.Count -eq 0) {
    Write-Host "No supported files (Photos, Videos, Docs, Archives, APKs) found." -ForegroundColor Yellow
    exit 0
}

# 3. Folder-by-Folder Breakdown & Interactive Selection
$folderGroups = $allPhoneFiles | Group-Object Bucket | Sort-Object { ($_.Group | Measure-Object Size -Sum).Sum } -Descending
$folderMenu = [System.Collections.Generic.List[PSCustomObject]]::new()

Write-Host "`n--- Folder-by-Folder Storage Breakdown ---" -ForegroundColor Cyan
Write-Host ("{0,-3} | {1,-30} | {2,6} | {3,6} | {4,8} | {5,10} | {6,-9}" -f "#", "Folder", "Photos", "Videos", "Docs/Zip", "Total Size", "Years") -ForegroundColor White
Write-Host ("-" * 88) -ForegroundColor DarkGray

$idx = 0
foreach ($grp in $folderGroups) {
    $idx++
    $items   = $grp.Group
    $pCount  = @($items | Where-Object { $_.Type -eq 'Photo' }).Count
    $vCount  = @($items | Where-Object { $_.Type -eq 'Video' }).Count
    $dCount  = @($items | Where-Object { $_.Type -eq 'Doc' }).Count
    $totSize = ($items | Measure-Object Size -Sum).Sum
    $minYr   = ($items | Measure-Object Year -Minimum).Minimum
    $maxYr   = ($items | Measure-Object Year -Maximum).Maximum
    $yrSpan  = if ($minYr -eq $maxYr) { "$minYr" } else { "$minYr-$maxYr" }

    $folderMenu.Add([PSCustomObject]@{
        Index  = $idx
        Bucket = $grp.Name
        Items  = $items
    })

    Write-Host ("{0,-3} | {1,-30} | {2,6} | {3,6} | {4,8} | {5,10} | {6,-9}" -f $idx, $grp.Name, $pCount, $vCount, $dCount, (Format-Bytes $totSize), $yrSpan)
}

Write-Host ("-" * 88) -ForegroundColor DarkGray
$grandTotalSize = ($allPhoneFiles | Measure-Object Size -Sum).Sum
Write-Host ("Total across {0} folders: {1} files ({2})" -f $folderMenu.Count, $allPhoneFiles.Count, (Format-Bytes $grandTotalSize)) -ForegroundColor Green

$selectedFiles = [System.Collections.Generic.List[PSCustomObject]]::new()
if ($AllFolders) {
    $selectedFiles.AddRange($allPhoneFiles)
    Write-Host "Selected ALL folders (-AllFolders)." -ForegroundColor Green
} else {
    while ($true) {
        $choice = Read-Host "`nPick folders to verify & clean (e.g. 1,3,4 or 1-5 or A for All, Q to Quit)"
        if ($choice -match '^(?i)(q|quit)$') {
            Write-Host "Exited without changes." -ForegroundColor Yellow
            exit 0
        }
        $pickedIndices = Parse-FolderSelection -InputText $choice -MaxIndex $folderMenu.Count
        if ($pickedIndices.Count -gt 0) {
            $pickedNames = [System.Collections.Generic.List[string]]::new()
            foreach ($pi in $pickedIndices) {
                $entry = $folderMenu[$pi - 1]
                $pickedNames.Add($entry.Bucket)
                foreach ($it in $entry.Items) { $selectedFiles.Add($it) }
            }
            Write-Host ("Selected ({0} files): {1}" -f $selectedFiles.Count, ($pickedNames -join ', ')) -ForegroundColor Green
            break
        }
        Write-Host "Invalid selection. Enter numbers like '1,2', a range like '1-4', 'A' for All, or 'Q' to Quit." -ForegroundColor Red
    }
}

# 4. Prompt for BackupPath if not provided
if (-not $BackupPath) {
    $BackupPath = Read-Host "`nEnter PC/External backup folder path (e.g. D:\PhoneBackup)"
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

# 5. Index PC backup folder by file size for fast O(1) lookup
Write-Host "`n[2/5] Indexing PC backup folder: $BackupPath ..." -ForegroundColor Yellow
$backupBySize = @{}
$backupHashCache = @{}
$backupFileCount = 0

Get-ChildItem -Path $BackupPath -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
    $cat = Get-FileCategory -FileName $_.Name
    if ($cat) {
        $backupFileCount++
        $sz = [long]$_.Length
        if (-not $backupBySize.ContainsKey($sz)) {
            $backupBySize[$sz] = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
        }
        $backupBySize[$sz].Add($_)
    }
}
Write-Host "  Indexed $backupFileCount files in PC backup." -ForegroundColor Green

# 6. Verify selected phone files against PC backup (Size + MD5 Hash)
Write-Host "`n[3/5] Verifying $($selectedFiles.Count) selected files ($(if ($FastSizeOnly) { 'Size + Name' } else { 'Size + MD5 Checksum' }))..." -ForegroundColor Yellow
$checked = 0
foreach ($item in $selectedFiles) {
    $checked++
    if ($checked % 100 -eq 0) {
        Write-Host "  Verified $checked / $($selectedFiles.Count)..." -ForegroundColor DarkGray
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

# 7. Display Year-by-Year Summary for selected folders
Write-Host "`n[4/5] Year-by-Year Backup Summary (Selected Folders):" -ForegroundColor Cyan
$years = $selectedFiles | Select-Object -ExpandProperty Year -Unique | Sort-Object

Write-Host ("{0,-6} | {1,-24} | {2,-24} | {3,-24}" -f "Year", "Photos (ok / miss)", "Videos (ok / miss)", "Docs/Zip (ok / miss)") -ForegroundColor White
Write-Host ("-" * 86) -ForegroundColor DarkGray

foreach ($yr in $years) {
    $pAll  = @($selectedFiles | Where-Object { $_.Year -eq $yr -and $_.Type -eq 'Photo' })
    $pBack = @($pAll | Where-Object { $_.BackedUp }).Count
    $pMiss = @($pAll | Where-Object { -not $_.BackedUp }).Count

    $vAll  = @($selectedFiles | Where-Object { $_.Year -eq $yr -and $_.Type -eq 'Video' })
    $vBack = @($vAll | Where-Object { $_.BackedUp }).Count
    $vMiss = @($vAll | Where-Object { -not $_.BackedUp }).Count

    $dAll  = @($selectedFiles | Where-Object { $_.Year -eq $yr -and $_.Type -eq 'Doc' })
    $dBack = @($dAll | Where-Object { $_.BackedUp }).Count
    $dMiss = @($dAll | Where-Object { -not $_.BackedUp }).Count

    $pStr = "{0,4}/{1,-4} ({2})" -f $pBack, $pMiss, (Format-Bytes (($pAll | Measure-Object Size -Sum).Sum))
    $vStr = "{0,4}/{1,-4} ({2})" -f $vBack, $vMiss, (Format-Bytes (($vAll | Measure-Object Size -Sum).Sum))
    $dStr = "{0,4}/{1,-4} ({2})" -f $dBack, $dMiss, (Format-Bytes (($dAll | Measure-Object Size -Sum).Sum))

    Write-Host ("{0,-6} | {1,-24} | {2,-24} | {3,-24}" -f $yr, $pStr, $vStr, $dStr)
}

$totalBacked = @($selectedFiles | Where-Object { $_.BackedUp })
$totalMiss   = @($selectedFiles | Where-Object { -not $_.BackedUp })
Write-Host ("-" * 86) -ForegroundColor DarkGray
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

# 8. Age / Year Retention Rules (Separate for Photos, Videos, and Docs/Archives)
Write-Host "`n[5/5] Retention Policy (What to KEEP on your phone)" -ForegroundColor Cyan
if ($KeepPhotosFromYear -eq 0 -and $KeepVideosFromYear -eq 0 -and $KeepDocsFromYear -eq 0) {
    Write-Host "Examples: Enter '2024' to keep 2024+ and delete 2023 & older (if backed up)."
    Write-Host "          Enter '0' to keep ALL, or '9999' to delete ALL backed-up items."

    $pIn = Read-Host "Keep PHOTOS from year onwards (e.g. 2024, 2025, or 0 for all)"
    if ($pIn -match '^\d+$') { $KeepPhotosFromYear = [int]$pIn }

    $vIn = Read-Host "Keep VIDEOS from year onwards (e.g. 2025, or 0 for all)"
    if ($vIn -match '^\d+$') { $KeepVideosFromYear = [int]$vIn }

    $dIn = Read-Host "Keep DOCS/ZIPS/APKS from year onwards (e.g. 2025, 9999, or 0 for all)"
    if ($dIn -match '^\d+$') { $KeepDocsFromYear = [int]$dIn }
}

$toDelete = @($selectedFiles | Where-Object {
    if (-not $_.BackedUp) { return $false }
    if ($_.Type -eq 'Photo' -and $KeepPhotosFromYear -gt 0 -and $_.Year -lt $KeepPhotosFromYear) { return $true }
    if ($_.Type -eq 'Video' -and $KeepVideosFromYear -gt 0 -and $_.Year -lt $KeepVideosFromYear) { return $true }
    if ($_.Type -eq 'Doc'   -and $KeepDocsFromYear   -gt 0 -and $_.Year -lt $KeepDocsFromYear)   { return $true }
    return $false
})

if ($toDelete.Count -eq 0) {
    Write-Host "`nNo verified backed-up files match your deletion criteria. Nothing to delete." -ForegroundColor Green
    exit 0
}

$delPhotos = @($toDelete | Where-Object { $_.Type -eq 'Photo' })
$delVideos = @($toDelete | Where-Object { $_.Type -eq 'Video' })
$delDocs   = @($toDelete | Where-Object { $_.Type -eq 'Doc' })
$reclaimBytes = ($toDelete | Measure-Object Size -Sum).Sum

Write-Host "`n================================================================================" -ForegroundColor Yellow
Write-Host "  SAFE-TO-DELETE SUMMARY (100% Verified in Backup)" -ForegroundColor Yellow
Write-Host "================================================================================" -ForegroundColor Yellow
Write-Host ("  Photos    (< {0}): {1} files ({2})" -f $KeepPhotosFromYear, $delPhotos.Count, (Format-Bytes (($delPhotos | Measure-Object Size -Sum).Sum)))
Write-Host ("  Videos    (< {0}): {1} files ({2})" -f $KeepVideosFromYear, $delVideos.Count, (Format-Bytes (($delVideos | Measure-Object Size -Sum).Sum)))
Write-Host ("  Docs/Zips (< {0}): {1} files ({2})" -f $KeepDocsFromYear, $delDocs.Count, (Format-Bytes (($delDocs | Measure-Object Size -Sum).Sum)))
Write-Host ("  Total Space to Free: {0} ({1} files)" -f (Format-Bytes $reclaimBytes), $toDelete.Count) -ForegroundColor Green
Write-Host "  Unbacked-up files are NEVER touched." -ForegroundColor DarkGray

if ($DryRun) {
    Write-Host "`n[DryRun] Preview of first 15 files that would be deleted:" -ForegroundColor Cyan
    $toDelete | Select-Object -First 15 | ForEach-Object {
        Write-Host ("  [{0}] [{1} {2}] {3} ({4})" -f $_.Bucket, $_.Year, $_.Type, $_.PhonePath, (Format-Bytes $_.Size))
    }
    exit 0
}

$confirm = Read-Host "`nType DELETE to permanently remove these $($toDelete.Count) verified files from your phone"
if ($confirm -ne 'DELETE') {
    Write-Host "Aborted. No files were deleted from your phone." -ForegroundColor Yellow
    exit 0
}

# 9. Delete verified files & refresh Android MediaStore
$deletedCount = 0
foreach ($item in $toDelete) {
    $escaped = $item.PhonePath -replace '"', '\"'
    & $adb @serialArgs shell "rm -f `"$escaped`""
    if ($LASTEXITCODE -eq 0) { $deletedCount++ }
}

& $adb @serialArgs shell "am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d file:///sdcard/DCIM" *>$null

Write-Host "`nDone! Deleted $deletedCount verified files and freed $(Format-Bytes $reclaimBytes)." -ForegroundColor Green
