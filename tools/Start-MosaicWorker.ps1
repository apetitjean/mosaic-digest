#Requires -Version 7
<#
.SYNOPSIS
    Mosaic worker loop: replaces cron in the Docker image.
.DESCRIPTION
    Every minute, runs one pass of the scheduler (tools/Invoke-MosaicScheduler.ps1, loaded once:
    scheduled generations, "generate now" button, queue). At the UTC times of YT_CACHE_REFRESH_UTC (default "11:00,20:30"), refreshes
    the YouTube feed cache in the background (Update-YoutubeCache.ps1). After each pass, rotates the shared log when it
    passes LOG_MAX_MB, and once a day removes the archives and reports older than ARCHIVE_RETENTION_DAYS (issue #25).
    Started by docker-compose.yml (service "worker").
#>
$ErrorActionPreference = 'Continue'
$Root    = if ($env:MOSAIC_DIR) { $env:MOSAIC_DIR.TrimEnd('/') } else { Split-Path $PSScriptRoot -Parent }
$LogFile = if ($env:MOSAIC_LOG_FILE) { $env:MOSAIC_LOG_FILE } else { '/var/log/newsletter.log' }
$YtTimes = @(($(if ($env:YT_CACHE_REFRESH_UTC) { $env:YT_CACHE_REFRESH_UTC } else { '11:00,20:30' }) -split ',') |
             ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d{2}:\d{2}$' })

$logDir = Split-Path $LogFile -Parent
if ($logDir -and -not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

function Write-WorkerLog([string]$Message, [string]$Level = 'INFO') {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [$Level] [worker] $Message"
    try { Add-Content -Path $LogFile -Value $line -Encoding UTF8 } catch { }
    Write-Host $line
}

. "$Root/tools/Invoke-MosaicScheduler.ps1" -NoRun

# Old (French) setting names of .env and the profiles renamed once, with a backup of each file (issue #19)
$env:MOSAIC_LOG_FILE = $LogFile   # the [MIGRATION] lines go to the shared log
& pwsh -NoProfile -File "$Root/tools/Update-MosaicConfig.ps1" -Root $Root *> $null
if ($LASTEXITCODE) { Write-WorkerLog 'Settings migration failed (see the [MIGRATION] lines): old names are still read' 'WARN' }

# State database (issue #22): schema created or brought up to date, old JSON state files imported once
try {
    $import = Invoke-StateDb -Root $Root -Command 'import-all'
    if ($import.imported) { Write-WorkerLog "State database: $($import.imported) old state file(s) imported, kept as *.json.migrated" }
} catch { Write-WorkerLog "State database not ready: $_" 'ERROR' }

if (-not (Test-Path "$Root/.env")) {
    Write-WorkerLog "No $Root/.env yet: open the web interface, the setup wizard creates it." 'WARN'
}
Write-WorkerLog "Started (root $Root, time zone $(Get-SchedTimeZone), YouTube cache refresh at $($YtTimes -join ', ') UTC)"

$lastMinute = ''
$lastRetentionDay = ''
while ($true) {
    $now    = Get-Date
    $minute = $now.ToString('yyyy-MM-dd HH:mm')
    if ($minute -ne $lastMinute) {
        $lastMinute = $minute
        try {
            Invoke-SchedulerTick *>> $LogFile
        } catch {
            Write-WorkerLog "Scheduler failed: $($_.Exception.Message)" 'ERROR'
        }
        $utc = $now.ToUniversalTime().ToString('HH:mm')
        if ($YtTimes -contains $utc) {
            Write-WorkerLog 'YouTube cache refresh started'
            $null = Start-Job -ScriptBlock { param($s) pwsh -NoProfile -File $s *> $null } -ArgumentList "$Root/Update-YoutubeCache.ps1"
        }
        Get-Job -State Completed, Failed -ErrorAction SilentlyContinue | Remove-Job -Force -ErrorAction SilentlyContinue

        # Log rotation and archive retention (issue #25), with the settings of .env read again each time
        try {
            $rotation = Get-RotationSetting -Config (Read-MosaicEnv -Root $Root)
            $rotated  = Invoke-LogRotation -Path $LogFile -MaxMB $rotation.LogMaxMB -Keep $rotation.LogKeep
            if ($rotated) { Write-WorkerLog $rotated }
            $today = $now.ToString('yyyy-MM-dd')
            if ($rotation.ArchiveDays -gt 0 -and $today -ne $lastRetentionDay) {
                $lastRetentionDay = $today
                $removed = @(Remove-OldArchive -Root $Root -Days $rotation.ArchiveDays -Now $now)
                if ($removed.Count) {
                    Write-WorkerLog "[ROTATION] $($removed.Count) archive(s) and report(s) older than $([Math]::Max(7, $rotation.ArchiveDays)) days removed"
                }
            }
        } catch {
            Write-WorkerLog "Rotation failed: $($_.Exception.Message)" 'WARN'
        }
    }
    Start-Sleep -Seconds ([Math]::Max(1, 60 - (Get-Date).Second))
}
