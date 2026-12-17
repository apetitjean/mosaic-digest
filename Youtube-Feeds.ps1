# YouTube RSS feeds: disk cache, retries and fallback.
#
# Observed (2026-10): during some hours (mostly at night, ~03:00-06:45 UTC) YouTube's RSS feed server answers "404 Not Found"
# for most valid channels, so night-time runs had no video at all. During the day everything answers.
# Design: each feed is cached on disk (Update-YoutubeCache.ps1, run during the day); a run uses the cache when it is recent
# enough (which also avoids night-time requests), otherwise tries live (with retries), then falls back to an older cache.
# A YouTube feed holds the latest videos of the channel and HOURS_BACK_YOUTUBE is 168 h: a cache a few hours old is enough.
#
# This file only holds functions (dot-sourced); it expects a Write-Log function.

$script:YtConsecutiveFails = 0
$script:YtStats = @{ cache = 0; direct = 0; fallback = 0; failed = 0 }

function Get-YoutubeCacheFile {
    param([string]$Url, [string]$CacheDir)
    if ($Url -notmatch 'channel_id=([A-Za-z0-9_-]+)') { return $null }
    return (Join-Path $CacheDir "$($Matches[1]).xml")
}

# Content of a YouTube feed. Source: 'cache' (recent, no request), 'direct', 'fallback' (older cache after a failure) or 'failed'.
# Circuit breaker: after $BreakerAfter consecutive failed feeds, the next ones are tried only once, without waiting.
function Get-YoutubeFeedContent {
    param(
        [string]$Url, [string]$CacheDir,
        [double]$PreferHours = 12, [double]$MaxHours = 72,
        [int]$MaxTries = 3, [int]$WaitSec = -1, [int]$BreakerAfter = 5, [switch]$ForceLive
    )
    if ($WaitSec -lt 0) { $WaitSec = [int]($script:YtWaitSec ?? 3) }   # wait before the 2nd attempt (3 s, then 6 s)
    $cache = Get-YoutubeCacheFile -Url $Url -CacheDir $CacheDir
    $age = $null
    if ($cache -and (Test-Path $cache)) { $age = ((Get-Date) - (Get-Item $cache).LastWriteTime).TotalHours }

    if (-not $ForceLive -and $null -ne $age -and $age -lt $PreferHours) {
        $script:YtStats.cache++
        return [PSCustomObject]@{ Content = (Get-Content $cache -Raw -Encoding UTF8); Source = 'cache'; AgeHours = $age; Error = '' }
    }

    $tries = $MaxTries
    if ($script:YtConsecutiveFails -ge $BreakerAfter) { $tries = 1 }
    $lastErr = ''
    for ($try = 1; $try -le $tries; $try++) {
        try {
            $resp = Invoke-WebRequest -Uri $Url -TimeoutSec 20 -UseBasicParsing -Headers @{ 'User-Agent' = 'Mozilla/5.0 Newsletter-Bot/1.0' }
            $content = [string]$resp.Content
            if ($cache) {
                try {
                    New-Item -ItemType Directory -Path $CacheDir -Force | Out-Null
                    $tmp = "$cache.tmp"
                    [System.IO.File]::WriteAllText($tmp, $content, [System.Text.UTF8Encoding]::new($false))
                    Move-Item -Path $tmp -Destination $cache -Force
                } catch { Write-Log "[YouTube] cannot write the cache: $($_.Exception.Message)" -Level "WARN" }
            }
            $script:YtConsecutiveFails = 0
            $script:YtStats.direct++
            return [PSCustomObject]@{ Content = $content; Source = 'direct'; AgeHours = 0; Error = '' }
        } catch {
            $lastErr = $_.Exception.Message
            if ($try -lt $tries -and $WaitSec -gt 0) { Start-Sleep -Seconds ($WaitSec * $try) }
        }
    }

    $script:YtConsecutiveFails++
    if ($null -ne $age -and $age -le $MaxHours) {
        $script:YtStats.fallback++
        return [PSCustomObject]@{ Content = (Get-Content $cache -Raw -Encoding UTF8); Source = 'fallback'; AgeHours = $age; Error = $lastErr }
    }
    $script:YtStats.failed++
    return [PSCustomObject]@{ Content = $null; Source = 'failed'; AgeHours = $age; Error = $lastErr }
}

# Refreshes the cache of every feed (live requests, several passes over failures). Returns Total, Ok and Failed (URLs).
function Invoke-YoutubeCacheRefresh {
    param([string[]]$Urls, [string]$CacheDir, [int]$Passes = 3, [int]$PauseSec = 60, [int]$WaitSec = 3)
    $all = @($Urls | Where-Object { $_ } | Select-Object -Unique)
    $pending = $all
    for ($pass = 1; $pass -le $Passes -and $pending.Count -gt 0; $pass++) {
        $failed = [System.Collections.Generic.List[string]]::new()
        foreach ($u in $pending) {
            $script:YtConsecutiveFails = 0     # no circuit breaker here: we want as many feeds as possible
            $r = Get-YoutubeFeedContent -Url $u -CacheDir $CacheDir -ForceLive -MaxTries 2 -WaitSec $WaitSec
            if ($r.Source -ne 'direct') { $failed.Add($u) }
        }
        Write-Log "[YT-CACHE] pass $pass/${Passes}: $($pending.Count - $failed.Count)/$($pending.Count) feeds refreshed"
        $pending = @($failed)
        if ($pending.Count -gt 0 -and $pass -lt $Passes -and $PauseSec -gt 0) { Start-Sleep -Seconds $PauseSec }
    }
    return [PSCustomObject]@{ Total = $all.Count; Ok = ($all.Count - $pending.Count); Failed = @($pending) }
}
