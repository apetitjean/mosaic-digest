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

# ─── Description of a video ───────────────────────────────────────────────────
# Promotion around a video (sponsor, shop, subscription, social networks), in French and English. The first list
# is always promotion; the words of the second one have other meanings (a tax reduction, news about Amazon…) and
# only count next to a link, or in a few words standing alone ("Product links").
$script:VideoPromoPattern = '(?i)(?<![\p{L}\p{N}])(' + (@(
    'sponsor\w*', 'affili(ate|ation|é|ée|és)s?', 'code ?promo\w*', 'code de réduction', 'promo code', 'code\s*:', '(?-i:([Cc]ode|CODE)\s+["«]?\s?[A-Z][A-Z0-9]{4,})'
    '\d+ ?[%€$] (de )?(réduction\w*|remise|discount|off)', 'coupons?', 'cash ?back', 'giveaway', 'free trial', 'essai gratuit', 'black friday', 'publicité'
    'recevez', 'obten(ez|iens)', 'profite[zr]?', 'command(ez|e ton|e ta)', 'pré-?command\w+', 'pre-?order\w*', 'récompensez-vous', 'réserve[zr]'
    'patreon', 'tipeee?', 'utip', 'ko-?fi', 'paypal', 'merch', 'abonne[zr]?', 'abonne-toi', "s.abonner", 'subscribe', 'suscr[ií]bete'
    'rejoin(s|dre|t|ez)[- ](nous|moi|le|la|les|mon|ma|mes|notre|nos)', 'rejoignez[- ]\w+', 'join (us|me|our|my|the)', 'newsletter'
    'télécharge[rz]? (gratuitement|mon|ma|notre|votre|ton|l.app\w*|revolut)', 'suivez[- ](nous|moi)', 'suis[- ]moi', 'follow (us|me|our)'
    'réseaux sociaux', 'social media', 'contactez[- ](nous|moi)', 'contact us', 'business inquiries', 'pouce bleu', 'cloche', "n.hésite[zr]? pas", 'trouve l.historique'
    "merci d.avoir regardé", 'thanks for watching', 'licensed under', 'creative commons', 'en description', 'in the description'
    'en aucun cas', 'ne constituent? (pas|en rien)', 'à caractère général', 'disclaimer', 'financial advice'
) -join '|') + ')(?![\p{L}\p{N}])'
$script:VideoLinkPattern = '(?i)(?<![\p{L}\p{N}])(liens?|links?|réductions?|remise|offerte?s?|offres?|bonus|prime|gratuit\w*|free|amazon|boutique|shop|store|formations?|coaching|download|télécharge\w*|' +
    'partenaires?|partner\w*|instagram|facebook|twitter|tiktok|linkedin|discord|telegram|twitch|whatsapp|threads|snapchat|contact|crédits?|credits?|music|musiques?|click|clique[zr]?|' +
    'site|website|learn more|en savoir plus|more info\w*|disponible|available|acheter|buy)(?![\p{L}\p{N}])'

function ConvertTo-VideoExcerpt {
    <#
    .SYNOPSIS
        Meaningful text of a YouTube description, on one line; '' when there is none.
    .DESCRIPTION
        Leaves out, sentence by sentence, the links, promotion, keywords (#…), separators and a copy of the title.
        Descriptions often open on a sponsor: when promotion was found before the text, the text starts at the first
        sentence that shares a word with the title, if there is one.
    #>
    param([string]$Description, [string]$Title = '')
    $words = { param($s) @([regex]::Matches([regex]::Replace("$s".Normalize('FormD'), '\p{M}', '').ToLowerInvariant(), '[\p{L}\p{N}]{4,}') | ForEach-Object Value) }
    $titleWords = @(& $words $Title)
    $kept = [System.Collections.Generic.List[string]]::new()
    $promoFirst = $false
    $link = '(?i)(https?://|www\.)\S+|\S+@\S+\.\w+'
    # A short line with a link is there for the link; a long one is a paragraph, judged sentence by sentence
    $parts = foreach ($line in "$Description" -split '\r?\n') {
        if ($line -match $link -and ($line -replace $link, '').Trim().Length -lt 120) { $line }
        else { $line -split '(?<=[.!?…])\s+(?=\S)' }
    }
    foreach ($raw in $parts) {
        $hasLink = $raw -match $link
        $text = $raw -replace '<[^>]+>', ' ' -replace "$link|(?<!\w)#[\p{L}\p{N}_]+", ' ' -replace '^\W*\d{1,2}:\d{2}(:\d{2})?\W*', ''   # links, keywords, time code of a chapter
        $text = $text -replace '[^\p{L}\p{N}\p{P}\p{Sc}+=%°\s]|[\uFE0F\u200D]', ' '                    # emojis
        $text = ($text -replace '\s+', ' ').Trim(' ', '-', '–', '—', '_', '=', '*', '•', '|', '>')
        if ($text -match $script:VideoPromoPattern -or ($hasLink -and $text.Length -lt 120) -or
            (($hasLink -or $text.Length -lt 30) -and $text -match $script:VideoLinkPattern)) {
            if ($kept.Count -eq 0) { $promoFirst = $true }
            continue
        }
        if ($text -notmatch '\p{L}{3}' -or $text.EndsWith(':') -or ($kept.Count -eq 0 -and $text.Length -lt 15)) { continue }
        if ($titleWords.Count -and ((& $words $text) -join ' ') -eq ($titleWords -join ' ')) { continue }
        $kept.Add($text)
    }
    if ($promoFirst) {
        for ($i = 0; $i -lt $kept.Count; $i++) {
            if (@(& $words $kept[$i] | Where-Object { $_ -in $titleWords }).Count) { $kept.RemoveRange(0, $i); break }
        }
    }
    $kept -join ' '
}
