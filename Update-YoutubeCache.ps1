#Requires -Version 7
<#
.SYNOPSIS
    Refreshes the disk cache of the YouTube RSS feeds (outside the night window when YouTube answers 404).
.DESCRIPTION
    The worker runs it during the day (YT_CACHE_REFRESH_UTC). Newsletter runs use this cache (lib/Mosaic.YouTube.ps1).
#>
$ErrorActionPreference = 'Stop'
$BaseDir  = if ($env:MOSAIC_DIR) { $env:MOSAIC_DIR.TrimEnd('/') } else { $PSScriptRoot }
$LogFile  = if ($env:MOSAIC_LOG_FILE) { $env:MOSAIC_LOG_FILE } else { "/var/log/newsletter.log" }
$CacheDir = "$BaseDir/cache/youtube"

function Write-Log {
    param([string]$Message, [string]$Level = "INFO", [string]$UserName = "")
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [$Level] $Message"
    try { Add-Content -Path $LogFile -Value $line -Encoding UTF8 } catch { }
    Write-Host $line
}
. (Join-Path $PSScriptRoot 'lib/Mosaic.YouTube.ps1')

$feedsFile = "$BaseDir/feeds.json"
if (-not (Test-Path $feedsFile)) { Write-Log "[YT-CACHE] feeds.json not found: $feedsFile" -Level "ERROR"; exit 1 }
$feeds = Get-Content $feedsFile -Raw | ConvertFrom-Json
$urls = @($feeds.categories | ForEach-Object { $_.feeds } | ForEach-Object { $_.url } | Where-Object { $_ -match 'youtube\.com/feeds/videos\.xml' })
Write-Log "[YT-CACHE] start: $(@($urls | Select-Object -Unique).Count) YouTube feeds"
$r = Invoke-YoutubeCacheRefresh -Urls $urls -CacheDir $CacheDir
Write-Log "[YT-CACHE] done: $($r.Ok)/$($r.Total) feeds cached$(if ($r.Failed.Count -gt 0) { '; failures: ' + (($r.Failed | ForEach-Object { if ($_ -match 'channel_id=([A-Za-z0-9_-]+)') { $Matches[1] } else { $_ } }) -join ', ') })" -Level $(if ($r.Failed.Count -gt 0) { 'WARN' } else { 'INFO' })
