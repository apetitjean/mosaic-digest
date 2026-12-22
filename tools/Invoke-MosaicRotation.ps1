#Requires -Version 7
<#
.SYNOPSIS
    Rotates the shared log and removes old archives and scoring reports, by hand (issue #25).
.DESCRIPTION
    The worker does the same on its own: the log once a minute when it passes LOG_MAX_MB, the archives once a day
    when ARCHIVE_RETENTION_DAYS is set. This script runs both now, with the settings of .env.
    -WhatIf lists what would be renamed or removed, and changes nothing.
.EXAMPLE
    docker compose exec worker pwsh tools/Invoke-MosaicRotation.ps1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Root = $(if ($env:MOSAIC_DIR) { $env:MOSAIC_DIR.TrimEnd('/') } else { Split-Path $PSScriptRoot -Parent }),
    [string]$LogFile = $(if ($env:MOSAIC_LOG_FILE) { $env:MOSAIC_LOG_FILE } else { '/var/log/newsletter.log' })
)
$ErrorActionPreference = 'Stop'
$lib = Join-Path (Split-Path $PSScriptRoot -Parent) 'lib'
. "$lib/Mosaic.Storage.ps1"
. "$lib/Mosaic.RunHistory.ps1"

$settings = Get-RotationSetting -Config (Read-MosaicEnv -Root $Root)
$dry = [bool]$WhatIfPreference

$line = Invoke-LogRotation -Path $LogFile -MaxMB $settings.LogMaxMB -Keep $settings.LogKeep
if ($line) { Add-Content -Path $LogFile -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [INFO] $line"; Write-Output $line }
elseif (-not $dry) { Write-Output "Log: $LogFile under $($settings.LogMaxMB) MB, not rotated" }

if ($settings.ArchiveDays -le 0) {
    Write-Output 'Archives: ARCHIVE_RETENTION_DAYS is not set, everything is kept'
    return
}
$files = @(Remove-OldArchive -Root $Root -Days $settings.ArchiveDays)
$verb  = if ($dry) { 'would be removed' } else { 'removed' }
foreach ($f in $files) { Write-Output "  $f" }
$summary = "[ROTATION] $($files.Count) archive(s) and report(s) older than $([Math]::Max(7, $settings.ArchiveDays)) days $verb"
Write-Output $summary
if (-not $dry -and $files.Count) { Add-Content -Path $LogFile -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [INFO] $summary" }
