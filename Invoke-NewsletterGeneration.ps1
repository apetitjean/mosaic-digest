<#
.SYNOPSIS
    Multi-user daily newsletter: RSS collection → personalised AI summaries → HTML → e-mail
.NOTES
    Root          : MOSAIC_DIR environment variable, otherwise the folder of this script
    Global config : <root>/.env
    Feeds         : <root>/feeds.json
    Users         : <root>/users/{name}/profile.json
    Prompts       : <root>/prompts/<language>/ (summaries.txt, scoring.txt, highlights.txt)
    E-mail text   : <root>/i18n/newsletter.<language>.json
    Version       : see $ScriptVersion
#>

[CmdletBinding()]
param(
    [switch]$TestMode,
    # Subscriber folder name (users/<name>): letters, digits, "_" and "-" only, as the interface creates them
    [ValidatePattern('^[A-Za-z0-9_-]{0,64}$')]
    [string]$User = "",
    [switch]$MockAI
)

$ErrorActionPreference = 'Stop'
if ($MockAI.IsPresent) { $TestMode = $true }
$ScriptVersion = "1.4.0"
$BaseDir = if ($env:MOSAIC_DIR) { $env:MOSAIC_DIR.TrimEnd('/') } else { $PSScriptRoot }

# ─── Lock file: prevents two concurrent runs for the same user ──────────────
$LocksDir = "$BaseDir/.locks"
if (-not (Test-Path $LocksDir)) { New-Item -ItemType Directory -Path $LocksDir -Force | Out-Null }

# User name of this run ("default" when no -User is given)
$Username = if ($User) { $User } else { "default" }
$LockFile = "$LocksDir/$Username.lock"
$LockTimeoutSeconds = 3600  # 1 hour

# Stop if a run is already in progress
if (Test-Path $LockFile) {
    $LockAge = [datetime]::Now - (Get-Item $LockFile).LastWriteTime
    if ($LockAge.TotalSeconds -lt $LockTimeoutSeconds) {
        Write-Error "⚠️  A run is already in progress for $Username" -ErrorAction Stop
    } else {
        # Stale lock: remove it
        Remove-Item $LockFile -Force | Out-Null
    }
}

# Create the lock file
New-Item -ItemType File -Path $LockFile -Force | Out-Null


# ─── Global config (.env) ────────────────────────────────────────────────────
$EnvFile = "$BaseDir/.env"
if (-not (Test-Path $EnvFile)) {
    Remove-Item $LockFile -Force -ErrorAction SilentlyContinue
    Write-Error "Missing config: $EnvFile (copy .env.example to .env)"; exit 1
}

$cfg = @{}
Get-Content $EnvFile | Where-Object { $_ -match '^\s*[^#]' -and $_ -match '=' } | ForEach-Object {
    $k, $v = $_ -split '=', 2; $cfg[$k.Trim()] = $v.Trim()
}

# Model settings (Ollama, OpenAI-compatible server, OpenRouter): Mosaic-Llm.ps1, shared with the Sunday digest
. (Join-Path $PSScriptRoot 'Mosaic-Llm.ps1')
Import-LlmSettings -Config $cfg
$ResumeBatchSize = if ($cfg["RESUME_BATCH_SIZE"]) { [int]$cfg["RESUME_BATCH_SIZE"] } else { 15 }

# SCORE_OFFSET (+2 in fast mode): a model without reasoning scores about 2 points lower; the scores are shifted once,
# right after scoring, so that every threshold of the pipeline (≥ 7) stays valid.
$ScoreOffset = if ($cfg["SCORE_OFFSET"] -match '^-?\d+$') { [int]$cfg["SCORE_OFFSET"] } else { 0 }

# Per-user settings (profile.json) override the global settings (.env): score_offset = integer added to the scores (clamped to 1-10)

$DefaultScoreThreshold  = if ($cfg["DEFAULT_SCORE_THRESHOLD"])  { [int]$cfg["DEFAULT_SCORE_THRESHOLD"] }  else { 7 }
$DefaultMinArticlesKept = if ($cfg["DEFAULT_MIN_ARTICLES_KEPT"]) { [int]$cfg["DEFAULT_MIN_ARTICLES_KEPT"] } else { 3 }

$MailFrom     = if ($cfg['MAIL_FROM'])     { $cfg['MAIL_FROM'] }     else { "mosaic@localhost" }
$MailFromName = if ($cfg['MAIL_FROM_NAME']) { $cfg['MAIL_FROM_NAME'] } else { "" }
# E-mail sending (direct SMTP or msmtp): functions shared with the Sunday digest
. (Join-Path $PSScriptRoot 'Mail-Transport.ps1')
$HoursBack        = if ($cfg['HOURS_BACK'])         { [int]$cfg['HOURS_BACK'] }         else { 48 }
$HoursBackYoutube = if ($cfg['HOURS_BACK_YOUTUBE']) { [int]$cfg['HOURS_BACK_YOUTUBE'] } else { 168 }
$MaxPerFeed  = if ($cfg['MAX_PER_FEED']) { [int]$cfg['MAX_PER_FEED'] } else { 3 }
# YouTube feeds: disk cache (refreshed by Update-YoutubeCache.ps1). A cache newer than YT_CACHE_PREFER_HOURS is used without any request;
# a cache younger than YT_CACHE_MAX_HOURS is the fallback when YouTube answers with an error.
$YtCacheDir         = "$BaseDir/cache/youtube"
$YtCachePreferHours = if ($cfg['YT_CACHE_PREFER_HOURS']) { [double]$cfg['YT_CACHE_PREFER_HOURS'] } else { 12 }
$YtCacheMaxHours    = if ($cfg['YT_CACHE_MAX_HOURS'])    { [double]$cfg['YT_CACHE_MAX_HOURS'] }    else { 72 }
. (Join-Path $PSScriptRoot 'Youtube-Feeds.ps1')
. (Join-Path $PSScriptRoot 'lib/Mosaic.Feeds.ps1')
. (Join-Path $PSScriptRoot 'lib/Mosaic.DailyInfo.ps1')
. (Join-Path $PSScriptRoot 'lib/Mosaic.Render.ps1')
. (Join-Path $PSScriptRoot 'lib/Mosaic.Scoring.ps1')
. (Join-Path $PSScriptRoot 'lib/Mosaic.Selection.ps1')
$DescMaxLen  = if ($cfg['DESC_MAX_LEN']) { [int]$cfg['DESC_MAX_LEN'] } else { 200 }
$LogFile     = if ($env:MOSAIC_LOG_FILE) { $env:MOSAIC_LOG_FILE } else { "/var/log/newsletter.log" }
# LOG_LEVEL=DEBUG adds the raw LLM answers and the details of the scoring (troubleshooting); INFO by default
$LogDebug    = ($cfg['LOG_LEVEL'] -as [string]) -match '^\s*debug\s*$'
$FeedsFile   = "$BaseDir/feeds.json"
$UsersDir    = "$BaseDir/users"
$ArchiveBase = "$BaseDir/archives"

# Localisation: e-mail text and prompts follow the language of each subscriber (profile.json "language").
# DEFAULT_LANGUAGE applies to profiles without a language.
$DefaultLanguage = if ($cfg['DEFAULT_LANGUAGE']) { $cfg['DEFAULT_LANGUAGE'].ToLowerInvariant() } else { 'en' }
. (Join-Path $PSScriptRoot 'Mosaic-I18n.ps1')
Import-MosaicStrings -BaseDir $BaseDir -Lang $DefaultLanguage
Import-CategoryMeta -FeedsFile $FeedsFile

# YouTube icon — official logo through the Google favicon service (PNG, works in Gmail)
$YtIcon = '<img src="https://www.google.com/s2/favicons?domain=youtube.com&amp;sz=32" width="16" height="16" alt="YouTube" style="vertical-align:middle;margin-right:5px;">'


# ─── WMO weather codes → emoji (labels: i18n keys "wmo.<code>") ────────────────
$WmoEmoji = @{
    0 = '☀️'; 1 = '🌤️'; 2 = '⛅'; 3 = '☁️'; 45 = '🌫️'; 48 = '🌫️'
    51 = '🌦️'; 53 = '🌦️'; 55 = '🌧️'; 61 = '🌧️'; 63 = '🌧️'; 65 = '🌧️'
    71 = '❄️'; 73 = '❄️'; 75 = '❄️'; 77 = '🌨️'; 80 = '🌦️'; 81 = '🌦️'
    82 = '⛈️'; 85 = '🌨️'; 86 = '🌨️'; 95 = '⛈️'; 96 = '⛈️'; 99 = '⛈️'
}
$TidesApiKey = if ($cfg['API_TIDES_KEY']) { $cfg['API_TIDES_KEY'] } else { '' }
$script:TrackingUrl = if ($cfg['TRACKING_URL']) { $cfg['TRACKING_URL'].TrimEnd('/') } else { '' }


# ─── Logging ──────────────────────────────────────────────────────────────────
function Write-Log {
    param([string]$Message, [string]$Level = "INFO", [string]$UserName = "")
    if ($Level -eq "DEBUG" -and -not $script:LogDebug) { return }
    $prefix = if ($UserName) { "[$UserName] " } else { "" }
    $entry  = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [$Level] $prefix$Message"
    Add-Content -Path $script:LogFile -Value $entry -Encoding UTF8
}

# ─── HTML helpers ─────────────────────────────────────────────────────────
# ─── User profile ───────────────────────────────────────────────────────
function Get-UserProfile([string]$UserPath) {
    $profileFile = "$UserPath/profile.json"
    if (-not (Test-Path $profileFile)) { throw "profile.json missing: $profileFile" }
    $p = Get-Content $profileFile -Raw | ConvertFrom-Json
    if ($null -eq $p.enabled)     { $p | Add-Member -NotePropertyName 'enabled'     -NotePropertyValue $true -Force }
    if ($null -eq $p.max_per_cat) { $p | Add-Member -NotePropertyName 'max_per_cat' -NotePropertyValue 6     -Force }
    if ($null -eq $p.categories)  { $p | Add-Member -NotePropertyName 'categories'  -NotePropertyValue $null -Force }
    if ($null -eq $p.language)        { $p | Add-Member -NotePropertyName 'language'         -NotePropertyValue $script:DefaultLanguage -Force }
    if ($null -eq $p.score_threshold)    { $p | Add-Member -NotePropertyName 'score_threshold'    -NotePropertyValue $script:DefaultScoreThreshold  -Force }
    if ($null -eq $p.min_articles_kept) { $p | Add-Member -NotePropertyName 'min_articles_kept'  -NotePropertyValue $script:DefaultMinArticlesKept -Force }
    if ($null -eq $p.max_videos_per_cat) { $p | Add-Member -NotePropertyName 'max_videos_per_cat' -NotePropertyValue 3 -Force }
    if ($null -eq $p.weather_enabled)      { $p | Add-Member -NotePropertyName 'weather_enabled'      -NotePropertyValue $false -Force }
    if (-not $p.PSObject.Properties['weather_city'])         { $p | Add-Member -NotePropertyName 'weather_city'         -NotePropertyValue ''   -Force }
    if (-not $p.PSObject.Properties['weather_country_code']) { $p | Add-Member -NotePropertyName 'weather_country_code' -NotePropertyValue 'FR' -Force }
    if ($null -eq $p.weather_ephemeris)    { $p | Add-Member -NotePropertyName 'weather_ephemeris'    -NotePropertyValue $true  -Force }
    if ($null -eq $p.weather_nameday)      { $p | Add-Member -NotePropertyName 'weather_nameday'      -NotePropertyValue $true  -Force }
    if ($null -eq $p.weather_tides)        { $p | Add-Member -NotePropertyName 'weather_tides'        -NotePropertyValue $false -Force }
    if (-not $p.PSObject.Properties['weather_tides_city'])   { $p | Add-Member -NotePropertyName 'weather_tides_city'   -NotePropertyValue ''   -Force }
    return $p
}

# ─── Today's weather from Open-Meteo (free, no key) ───────────────────────────
# ─── Moon phase (local computation, reference new moon 2000-01-06 18:14 UTC) ──
# ─── Name day (French Catholic calendar, static table — shown to French-language subscribers only) ───
# ─── Haversine distance (km) between two GPS points ────────────────────────────
# ─── Local extrema (low/high water) of a height series ─────────
# ─── Tides from api-maree.fr (French coast) — reference port + optional offset ───
$script:TidesLocalPorts = Import-TideLocalPort -Path "$BaseDir/tides-local-ports.json"

# ─── Tide curve as an HTML table (no image, no SVG: works in every mail client) ───
# ─── Tide coefficient level (colour + label of the header badge) ───────────────
# ─── Weather units (issue #4) ──────────────────────────────────────────────────
# ─── Weather risk detection ────────────────────────────────────────────────────
# ─── E-mail-safe HTML of the daily info block ─────────────────────────────────
# ─── Orchestrator: builds and returns the HTML block (or "" when disabled) ───

# ─── Article index (keyMap + formatted text) — shared by passes 1 and 2 ──
# ─── Per-user deduplication ────────────────────────────────────────────
# ─── Fetch RSS/Atom ───────────────────────────────────────────────────────────
# ─── Source languages (issue #11) ────────────────────────────────────────────
# ─── Filtering by the user's categories ──────────────────────────────────────
# ─── Duplicates across categories (issue #6) ───────────────────────────────────
# ─── LLM call: JSON summaries ─────────────────────────────────
# ─── LLM abstraction: native Ollama, OpenRouter, or any OpenAI-compatible server ─────────────


# ─── Model variants of a profile: one newsletter per variant ──────────────────


# ─── Algorithmic pick of the top articles for the highlights ────────────────────────────

# ─── Targeted LLM call: key takeaways of the top articles ─────────────────────
# ─── Markdown scoring report ────────────────────────────────────────────
# ─── Pass 1: relevance scoring ─────────────────────────────────────────
# ─── Filters the articles by score ───────────────────────────────────────────
# ─── Best YouTube videos per category ───────────────────
# ─── Construction HTML newsletter ────────────────────────────────────────────
# ─── Markdown archive ─────────────────────────────────────────────────────────
# ─── E-mail open tracking pixel ──────────────────────────────────────────
# ─── Weekly digest cache ──────────────────────────────────
# Weekly cache of the Sunday digest (issue #7): every article sent today at or above the reader's threshold
# (articles added only to reach min_articles_kept are left out), and the videos sent, marked "kind": "video".
function Save-DigestCache {
    param(
        [string]$UserPath,
        $Profile,
        [System.Collections.Specialized.OrderedDictionary]$FilteredArticles,
        [System.Collections.Specialized.OrderedDictionary]$TopVideos = $null,
        [hashtable]$Scores,
        [hashtable]$ResumesMap
    )
    $threshold = if ($Profile -and $null -ne $Profile.score_threshold) { [int]$Profile.score_threshold }
                 elseif ($null -ne $script:DefaultScoreThreshold) { [int]$script:DefaultScoreThreshold } else { 7 }
    $cacheFile = "$UserPath/weekly_digest_cache.json"
    $today     = Get-Date
    $weekNum   = [int](Get-Date -UFormat "%V")
    $year      = $today.Year

    # Load the existing cache when it is the same week
    $cache = [PSCustomObject]@{ week = $weekNum; year = $year; articles = @() }
    $existing = Read-JsonState -Path $cacheFile   # damaged: set aside with an ERROR (issue #15)
    if ($existing -and $existing.week -eq $weekNum -and $existing.year -eq $year) {
        $cache = $existing
        $cache.articles = @($cache.articles)
    }

    $existingUrls = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($a in @($cache.articles)) { [void]$existingUrls.Add($a.url) }

    $newArticles = [System.Collections.Generic.List[object]]::new()
    $add = {
        param($Item, [string]$Category, [string]$Kind)
        $key = if ($Item.Link) { $Item.Link } else { $Item.Title }
        if (-not $existingUrls.Add($key)) { return }
        $score = if ($Scores -and $Scores.ContainsKey($key)) { [int]$Scores[$key] } else { 0 }
        if ($score -lt $threshold) { return }
        $resume = if ($ResumesMap -and $ResumesMap.ContainsKey($key)) { $ResumesMap[$key] } else { "" }
        $entry = [ordered]@{ url = $key; title = $Item.Title; category = $Category; score = $score; resume = $resume
                             feed = $Item.Feed; date = $today.ToString('yyyy-MM-dd') }
        if ($Kind) { $entry['kind'] = $Kind }
        $newArticles.Add([PSCustomObject]$entry)
    }
    foreach ($cat in $FilteredArticles.Keys) {
        foreach ($a in @($FilteredArticles[$cat])) {
            # Videos come from $TopVideos only
            if ($a.Link -match 'youtube\.com|youtu\.be') { continue }
            & $add $a $cat ''
        }
    }
    if ($TopVideos) {
        foreach ($cat in $TopVideos.Keys) { foreach ($v in @($TopVideos[$cat])) { & $add $v $cat 'video' } }
    }

    if ($newArticles.Count -eq 0) { return }
    $cache.articles = @($cache.articles) + @($newArticles)
    Write-TextAtomic -Path $cacheFile -Text ($cache | ConvertTo-Json -Depth 5)
    Write-Log "DigestCache: $($newArticles.Count) article(s) added (week total: $($cache.articles.Count))" -UserName (Split-Path $UserPath -Leaf)
}

# ─── Newsletter e-mail sending ───────────────────────────────────────────────────
function Complete-Delivery {
    <#
    .SYNOPSIS
        Delivers one newsletter, records its status (delivery.json), and only then remembers its articles in
        seen_articles.json (issue #16). Without e-mail settings it is archived only, which counts as delivered
        (readable in the interface). Returns $true once the articles are remembered. When sending fails, the
        status is "failed", nothing is remembered (the articles stay eligible for "Generate now" or the next
        run) and the error is thrown again.
        Accepted windows, documented in AGENTS.md: an e-mail accepted by the server but reported as failed, or a
        crash between sending and remembering, can send the same articles again (a duplicate, never a loss).
        -AlreadyRemembered: a previous variant of the same run (compare mode) already remembered them.
    #>
    param(
        [string]$HtmlContent, [PSCustomObject]$Profile, [string]$SubjectSuffix = '', [string]$SubjectOverride = '',
        [string]$DeliveryDir, [string]$DeliveryKey, [string]$UserPath,
        [System.Collections.Specialized.OrderedDictionary]$Articles,
        [bool]$AlreadyRemembered = $false, [string]$UserName = '', [string]$VariantName = 'default'
    )
    if (-not (Test-MailConfigured -Config $script:cfg)) {
        Write-Log "No e-mail settings (SMTP_HOST or msmtp): newsletter archived only, readable in the interface" -Level "WARN" -UserName $UserName
        Save-DeliveryStatus -ArchiveDir $DeliveryDir -Key $DeliveryKey -Status 'archived'
    } else {
        try {
            Send-Newsletter -HtmlContent $HtmlContent -Profile $Profile -SubjectSuffix $SubjectSuffix -SubjectOverride $SubjectOverride
        } catch {
            Save-DeliveryStatus -ArchiveDir $DeliveryDir -Key $DeliveryKey -Status 'failed'
            $kept = if ($AlreadyRemembered) { "" } else { " — articles not remembered: they stay eligible for the next run" }
            Write-Log "E-mail sending failed for variant '$VariantName': $_$kept" -Level "ERROR" -UserName $UserName
            throw
        }
        Save-DeliveryStatus -ArchiveDir $DeliveryDir -Key $DeliveryKey -Status 'sent'
    }
    if (-not $AlreadyRemembered) { Save-UserSeenUrl -UserPath $UserPath -Articles $Articles }
    return $true
}

function Send-Newsletter {
    param([string]$HtmlContent, [PSCustomObject]$Profile, [string]$SubjectSuffix = "", [string]$SubjectOverride = "")

    $subject = if ($SubjectOverride) { $SubjectOverride } else { (Tr 'subject.daily' ((Get-Date).ToString((Tr 'date.long'), $script:Culture))) + $SubjectSuffix }
    $tmpHtml = "/tmp/newsletter-$($Profile.name.ToLower())-$(Get-Date -Format 'yyyyMMddHHmm').html"
    $trackingPixel = Get-TrackingPixel -UserName $Profile.name.ToLower() -Date (Get-Date).ToString('yyyy-MM-dd')
    if ($trackingPixel) {
        $HtmlContent = $HtmlContent -replace '(?i)</body>', "$trackingPixel</body>"
    }
    [System.IO.File]::WriteAllText($tmpHtml, $HtmlContent, [System.Text.Encoding]::UTF8)

    $toHeader  = $Profile.email
    $mailFrom  = $script:MailFrom

    $env:MOSAIC_HTML_FILE      = $tmpHtml
    $env:MOSAIC_MAIL_FROM      = $mailFrom
    $env:MOSAIC_MAIL_FROM_NAME = $script:MailFromName
    $env:MOSAIC_MAIL_TO        = $toHeader
    $env:MOSAIC_SUBJECT        = $subject
    Set-MailTransportEnv -Config $script:cfg
    $result = $script:SendMailPy | python3 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Log "Sending error: $result" -Level "ERROR" -UserName $Profile.name
        throw "E-mail sending failed"
    }
    Write-Log "E-mail sent → $($Profile.email)" -UserName $Profile.name
    Remove-Item $tmpHtml -Force -ErrorAction SilentlyContinue
}

# ═══════════════════════════════════════════════════════════════════════════════
# MAIN
# ═══════════════════════════════════════════════════════════════════════════════
Write-Log "════════ Start v$ScriptVersion ════════"
$swGlobal = [System.Diagnostics.Stopwatch]::StartNew()

# ── RSS collection ────────────────────────────────────────────────
$sw = [System.Diagnostics.Stopwatch]::new()
$sw.Restart()
# First install: feeds.json (not versioned) is created from the feeds.example.json template
if (-not (Test-Path $FeedsFile) -and (Test-Path "$BaseDir/feeds.example.json")) {
    Copy-Item "$BaseDir/feeds.example.json" $FeedsFile
    Write-Log "feeds.json missing: created from feeds.example.json" -Level "WARN"
}
if (-not (Test-Path $FeedsFile)) { Write-Log "Feeds file missing: $FeedsFile" -Level "ERROR"; exit 1 }

$feedsConfig = Get-Content $FeedsFile -Raw | ConvertFrom-Json
$allArticles = [System.Collections.Specialized.OrderedDictionary]::new()

$totalRss = 0; $totalYt = 0; $fluxRss = 0; $fluxYt = 0
foreach ($category in $feedsConfig.categories) {
    $catItems = [System.Collections.Generic.List[PSCustomObject]]::new()
    Write-Log "── 📂 $($category.name) ──"
    foreach ($feed in $category.feeds) {
        # Skip non-RSS YouTube URLs (@handle pages, etc.)
        if ($feed.url -match 'youtube\.com' -and $feed.url -notmatch 'youtube\.com/feeds/videos\.xml') {
            Write-Log "  [WARN] Feed skipped (non-RSS YouTube URL): $($feed.name) — $($feed.url)" -Level WARN
            continue
        }
        $isYt = $feed.url -match 'youtube\.com/feeds/videos\.xml'
        $feedType  = if ($isYt) { "YouTube" } else { "RSS" }
        $feedHours = if ($isYt) { $HoursBackYoutube } else { $HoursBack }
        $items = Get-FeedItem -Url $feed.url -FeedName $feed.name `
                               -HoursBack $feedHours -MaxItems $MaxPerFeed -FeedType $feedType -Language "$($feed.language)"
        if ($items) {
            foreach ($item in $items) { $catItems.Add($item) }
            if ($isYt) { $totalYt += $items.Count; $fluxYt++ } else { $totalRss += $items.Count; $fluxRss++ }
        }
    }
    $allArticles[$category.name] = $catItems
}

$totalCollected = 0
foreach ($v in $allArticles.Values) { $totalCollected += @($v).Count }
$timeCollecte = $sw.Elapsed
Write-Log "[YouTube] feeds: $($script:YtStats.cache) from cache, $($script:YtStats.direct) live, $($script:YtStats.fallback) from the fallback cache, $($script:YtStats.failed) failed"
Write-Log "Collection done: $totalCollected articles in $(Format-Elapsed $timeCollecte) — [RSS] $totalRss art. ($fluxRss feeds) · [YouTube] $totalYt videos ($fluxYt feeds)"

# ── User loop ────────────────────────────────────────────────────────
if (-not (Test-Path $UsersDir)) { Write-Log "Users folder missing: $UsersDir" -Level "ERROR"; exit 1 }

$userDirs = Get-ChildItem -Path $UsersDir -Directory
if ($User) { $userDirs = $userDirs | Where-Object { $_.Name -eq $User } }

foreach ($userDir in $userDirs) {
    $userName = $userDir.Name
    $script:CurrentUserFolder = $userName
    try {
        $profile = Get-UserProfile $userDir.FullName
        Import-MosaicStrings -BaseDir $BaseDir -Lang $profile.language
        if (-not $profile.enabled) {
            Write-Log "User disabled — skipped" -UserName $userName
            continue
        }

        if (-not (Test-ProfileCategory -Profile $profile -KnownNames @($feedsConfig.categories.name))) { continue }

        $promptTemplate = Get-UserPromptTemplate $userDir.FullName $profile
        $seenUrls       = Get-UserSeenUrl $userDir.FullName
        $userArticles   = Get-UserArticle -AllArticles $allArticles -Profile $profile -SeenUrls $seenUrls

        # Source languages of the reader (issue #11): items of a known language not chosen are dropped here,
        # before scoring; the unknown ones get their language from the scoring pass
        $langFilter = Get-SourceLanguageFilter $profile
        $langDroppedBefore = @()
        if ($langFilter.Active) {
            $langSel = Select-ItemByLanguage -ArticlesByCategory $userArticles -Filter $langFilter
            $userArticles = $langSel.Articles
            $langDroppedBefore = @($langSel.Dropped)
            Write-Log "Source languages ($($langFilter.Languages -join ', ')): $($langDroppedBefore.Count) item(s) dropped before scoring, $($langSel.UnknownCount) of unknown language" -UserName $userName
        }

        $total = 0
        foreach ($v in $userArticles.Values) { $total += @($v).Count }
        Write-Log "Total after dedup: $total entries" -UserName $userName

        if ($total -eq 0) {
            Write-Log "No content — newsletter skipped" -Level "WARN" -UserName $userName
            continue
        }

        # ── Split articles / YouTube videos ──────────────────────────────────────
        $pureArticles = [System.Collections.Specialized.OrderedDictionary]::new()
        $allVideos    = [System.Collections.Specialized.OrderedDictionary]::new()
        foreach ($cat in $userArticles.Keys) {
            $arts = @($userArticles[$cat] | Where-Object { -not $_.IsVideo })
            $vids = @($userArticles[$cat] | Where-Object { $_.IsVideo })
            if ($arts.Count -gt 0) { $pureArticles[$cat] = $arts }
            if ($vids.Count -gt 0) { $allVideos[$cat]    = $vids }
        }
        $videoCount   = ($allVideos.Values   | ForEach-Object { @($_).Count } | Measure-Object -Sum).Sum
        $articleCount = ($pureArticles.Values | ForEach-Object { @($_).Count } | Measure-Object -Sum).Sum
        if (-not $videoCount)   { $videoCount   = 0 }
        if (-not $articleCount) { $articleCount = 0 }
        Write-Log "Split: $articleCount article(s), $videoCount video(s)" -UserName $userName

        # ── Model variants (global models, per-user override, comparison) ──
        $variantList = @(Get-ModelVariants -Profile $profile)
        $seenSaved = $false

        foreach ($variant in $variantList) {
        if ($variantList.Count -gt 1) { Write-Log "── Variant [$($variant.Name)]: scoring=$($variant.ScoringProvider)/$($variant.ScoringModel) · summaries=$($variant.ResumesProvider)/$($variant.ResumesModel)" -UserName $userName }

        # ── Pass 1: scoring (articles and videos together) ───────────────────────
        $sw.Restart()
        $scoringResult = $null
        try {
            $scoringResult = Invoke-LlmScoring -ArticlesByCategory $userArticles `
                                                 -PromptTemplate $promptTemplate `
                                                 -Profile $profile `
                                                 -UserPath $userDir.FullName `
                                                 -OverrideProvider $variant.ScoringProvider `
                                                 -OverrideModel $variant.ScoringModel `
                                                 -DetectLanguage:$langFilter.Active
        } catch {
            Write-Log "Scoring error: $_ — single-pass fallback" -Level "WARN" -UserName $userName
        }
        $timeScoring = $sw.Elapsed

        # ── Items found in several categories go to the one chosen at scoring (issue #6) ──
        $chosenCats = if ($scoringResult -and $scoringResult.PSObject.Properties['Categories']) { $scoringResult.Categories } else { @{} }
        $varArticles = Set-ChosenCategory -ArticlesByCategory $pureArticles -Chosen $chosenCats
        $varVideos   = Set-ChosenCategory -ArticlesByCategory $allVideos    -Chosen $chosenCats

        # ── Source languages after scoring: the language the model gave to the unknown items (issue #11) ──
        $langDropped = @($langDroppedBefore); $unknownKept = 0
        if ($langFilter.Active) {
            $detected = if ($scoringResult -and $scoringResult.PSObject.Properties['Languages']) { $scoringResult.Languages } else { @{} }
            $langArts = Select-ItemByLanguage -ArticlesByCategory $varArticles -Filter $langFilter -Detected $detected -Final
            $langVids = Select-ItemByLanguage -ArticlesByCategory $varVideos   -Filter $langFilter -Detected $detected -Final
            $varArticles = $langArts.Articles
            $varVideos   = $langVids.Articles
            $after = @($langArts.Dropped) + @($langVids.Dropped)
            $langDropped = @($langDroppedBefore) + $after
            $unknownKept = $langArts.UnknownCount + $langVids.UnknownCount
            Write-Log "Source languages: $($after.Count) item(s) dropped after scoring, $unknownKept of unknown language kept" -UserName $userName
        }

        # ── Top videos by score ────────────────────────────────────────
        $maxVids  = if ($null -ne $profile.max_videos_per_cat) { [int]$profile.max_videos_per_cat } else { 3 }
        $videoThreshold = ($null -ne $profile.score_threshold) ? [int]$profile.score_threshold : $script:DefaultScoreThreshold
        $topVideos = if ($varVideos.Count -gt 0 -and $maxVids -gt 0) {
            Select-TopVideo -VideosByCategory $varVideos `
                             -Scores $(if ($scoringResult) { $scoringResult.Scores } else { $null }) `
                             -MaxPerCat $maxVids `
                             -Threshold $videoThreshold
        } else { $null }

        $selectedVidCount = if ($topVideos) {
            ($topVideos.Values | ForEach-Object { @($_).Count } | Measure-Object -Sum).Sum
        } else { 0 }
        if (-not $selectedVidCount) { $selectedVidCount = 0 }
        if ($videoCount -gt 0) { Write-Log "Videos: $selectedVidCount/$videoCount selected (threshold ≥ $videoThreshold, at most $maxVids per category)" -UserName $userName }

        # ── Score filtering (between scoring and summaries) ──────────────────
        $scoreFilterResult = if ($scoringResult -and $scoringResult.Scores.Count -gt 0) {
            Select-ArticleByScore -ArticlesByCategory $varArticles `
                                   -Scores $scoringResult.Scores `
                                   -Profile $profile
        } else { $null }
        $filteredArticles = if ($scoreFilterResult) { $scoreFilterResult.Articles } else { $varArticles }
        $filteredCount    = if ($scoreFilterResult) { $scoreFilterResult.KeptCount } else { $articleCount }

        # ── Enforce max_per_cat (articles) and max_videos_per_cat (videos) separately ────
        $maxPerCat = if ($null -ne $profile.max_per_cat) { [int]$profile.max_per_cat } else { 20 }
        $maxVids   = if ($null -ne $profile.max_videos_per_cat) { [int]$profile.max_videos_per_cat } else { 3 }
        $scoresToUse = if ($scoringResult -and $scoringResult.Scores) { $scoringResult.Scores } else { @{} }
        $cappedArticles = [ordered]@{}
        foreach ($cat in $filteredArticles.Keys) {
            $catItems = @($filteredArticles[$cat])
            
            # Split YouTube videos and text articles
            $videos = @($catItems | Where-Object { $_.Link -match 'youtube\.com|youtu\.be' })
            $articles = @($catItems | Where-Object { $_.Link -notmatch 'youtube\.com|youtu\.be' })
            
            # Cap text articles at max_per_cat (sorted by score DESC, then date DESC)
            $topArts = @()
            if ($articles.Count -gt $maxPerCat) {
                $topArts = @($articles | ForEach-Object {
                    $k = if ($_.Link) { $_.Link } else { $_.Title }
                    $s = if ($scoresToUse.ContainsKey($k)) { $scoresToUse[$k] } else { 5 }
                    [PSCustomObject]@{ Art = $_; Score = $s; Date = $_.Date }
                } | Sort-Object @{Expression='Score'; Descending=$true}, @{Expression='Date'; Descending=$true} | Select-Object -First $maxPerCat | ForEach-Object { $_.Art })
                Write-Log "max_per_cat=$maxPerCat on ${cat}: articles $($articles.Count) → $($topArts.Count)" -Level "DEBUG" -UserName $profile.name
            } else {
                $topArts = $articles
            }
            
            # Cap videos at max_videos_per_cat
            $topVids = @($videos | Select-Object -First $maxVids)
            if ($videos.Count -gt $maxVids) {
                Write-Log "max_videos_per_cat=$maxVids on ${cat}: videos $($videos.Count) → $($topVids.Count)" -Level "DEBUG" -UserName $profile.name
            }
            
            # Combine articles and videos
            $cappedArticles[$cat] = @($topArts) + @($topVids)
        }
        $filteredArticles = $cappedArticles
        $filteredCount    = ($cappedArticles.Values | ForEach-Object { @($_).Count } | Measure-Object -Sum).Sum

        # ── Pass 2: summaries (filtered articles + selected videos) ──────
        # Keep the text articles of the capped selection
        $articlesOnly = [ordered]@{}
        foreach ($cat in $cappedArticles.Keys) {
            $catItems = @($cappedArticles[$cat])
            $articlesInCat = @($catItems | Where-Object { $_.Link -notmatch 'youtube\.com|youtu\.be' })
            if ($articlesInCat.Count -gt 0) {
                $articlesOnly[$cat] = $articlesInCat
            }
        }
        # Add the selected YouTube videos to the summaries pass
        if ($topVideos) {
            foreach ($cat in $topVideos.Keys) {
                $vidsInCat = @($topVideos[$cat])
                if ($vidsInCat.Count -gt 0) {
                    if ($articlesOnly.Contains($cat)) {
                        $articlesOnly[$cat] = @($articlesOnly[$cat]) + $vidsInCat
                    } else {
                        $articlesOnly[$cat] = $vidsInCat
                    }
                }
            }
        }

        $sw.Restart()
        $aiResult = $null
        if ($articlesOnly.Count -gt 0) {
            try {
                $aiResult = Invoke-LlmSummary -ArticlesByCategory $articlesOnly `
                                                 -PromptTemplate $promptTemplate `
                                                 -Profile $profile `
                                                 -Scores $(if ($scoringResult) { $scoringResult.Scores } else { $null }) `
                                                 -OverrideProvider $variant.ResumesProvider `
                                                 -OverrideModel $variant.ResumesModel
            } catch {
                Write-Log "Summaries error: $_" -Level "ERROR" -UserName $userName
                if ($selectedVidCount -eq 0) { continue }
                $aiResult = [PSCustomObject]@{ ARetenir = @(); ResumesMap = @{} }
            }
        } else {
            $aiResult = [PSCustomObject]@{ ARetenir = @(); ResumesMap = @{} }
        }
        $timeOllama = $sw.Elapsed

        # ── Pass 3: algorithmic pick + key takeaways ───────────────────────────
        if (-not $MockAI.IsPresent) {
            $maxRetenir = if ($profile.PSObject.Properties['a_retenir_max'] -and $profile.a_retenir_max) { [int]$profile.a_retenir_max } else { 3 }
            $topArticlesRetenir = Select-TopStory -FilteredArticles $filteredArticles `
                                                        -Scores $(if ($scoringResult) { $scoringResult.Scores } else { @{} }) `
                                                        -Max $maxRetenir
            if ($topArticlesRetenir.Count -gt 0) {
                $faitsMarquants = Invoke-LlmHighlight -TopArticles $topArticlesRetenir `
                                                               -ResumesMap $aiResult.ResumesMap `
                                                               -Profile $profile `
                                                               -OverrideProvider $variant.ResumesProvider `
                                                               -OverrideModel $variant.ResumesModel
                $aiResult = [PSCustomObject]@{ ARetenir = $faitsMarquants; ResumesMap = $aiResult.ResumesMap }
            }
        }

        $resumeCount = $aiResult.ResumesMap.Count
        $timingParts = @((Tr 'footer.collect' (Format-Elapsed $timeCollecte)), (Tr 'footer.scoring' (Format-Elapsed $timeScoring)),
                         (Tr 'footer.summaries' (Format-Elapsed $timeOllama)), (Tr 'footer.kept' $filteredCount $articleCount))
        if ($selectedVidCount -gt 0) { $timingParts += (Tr 'footer.videos' $selectedVidCount) }
        if ($MockAI.IsPresent)       { $timingParts += (Tr 'footer.mock') }
        $timingStr   = $timingParts -join ' · '
        # Effective models of the current variant
        $effModelScoring = $variant.ScoringModel
        $effModelResumes = $variant.ResumesModel
        $labelScoring = if ($variant.ScoringProvider -eq 'ollama') { Get-ModelLabel -ModelName $effModelScoring -EffectiveTemp 0.2 } else { $effModelScoring }
        $labelResumes = if ($variant.ResumesProvider -eq 'ollama') { Get-ModelLabel -ModelName $effModelResumes -EffectiveTemp 0.3 } else { $effModelResumes }
        $modelInfo  = Get-ModelFooterText -Variant $variant -Profile $profile -GlobalThinkScoring $script:OllamaThinkScoring -GlobalThinkResumes $script:OllamaThinkResumes

        # ── Daily info block (weather / ephemeris) ──────────────────────
        $dailyInfoIconHtml = ''
        $dailyInfoBodyHtml = ''
        try {
            $dailyInfoObj = Build-DailyInfoBlock -Profile $profile
            if ($dailyInfoObj -and $dailyInfoObj.IconCellHtml) {
                $dailyInfoIconHtml = $dailyInfoObj.IconCellHtml
                $dailyInfoBodyHtml = $dailyInfoObj.BodyHtml
            }
        } catch {
            Write-Log "Weather block not generated: $_" -Level 'WARN' -UserName $userName
        }

        $html = Build-NewsletterHtml -ArticlesByCategory $filteredArticles `
                                     -AiResult $aiResult `
                                     -Profile $profile `
                                     -TimingStr $timingStr `
                                     -VideosByCategory $topVideos `
                                     -DailyInfoIconHtml $dailyInfoIconHtml `
                                     -DailyInfoBodyHtml $dailyInfoBodyHtml `
                                     -ModelInfo $modelInfo

        $archiveSuffix = if ($MockAI.IsPresent) { "dryrun" } elseif ($variant.Name -ne 'default') { $variant.Name } else { "" }
        Save-MarkdownArchive -HtmlContent $html -TimingStr $timingStr -Profile $profile -Suffix $archiveSuffix

        $sw.Restart()
        if ($TestMode) {
            $testDir = if ($env:MOSAIC_TEST_OUTPUT_DIR) { $env:MOSAIC_TEST_OUTPUT_DIR.TrimEnd('/') } else { '/tmp' }
            if (-not (Test-Path $testDir)) { New-Item -ItemType Directory -Path $testDir -Force | Out-Null }
            $outFile = "$testDir/newsletter-test-$userName-$($variant.Name)-$(Get-Date -Format 'yyyyMMdd-HHmm').html"
            $html | Out-File $outFile -Encoding UTF8
            Write-Log "Test mode — HTML: $outFile" -UserName $userName
        } else {
            $subjectSuffix = if ($variant.Name -ne 'default') { " [$($variant.Name)]" } else { "" }
            # Weekly subject
            $subjectOverride = ""
            if ($profile.frequency -eq "weekly") {
                $dayOfWeek   = [int](Get-Date).DayOfWeek  # 0=Sunday, 1=Monday ... 6=Saturday
                $daysFromMon = if ($dayOfWeek -eq 0) { 6 } else { $dayOfWeek - 1 }
                $monday      = (Get-Date).Date.AddDays(-$daysFromMon)
                $sunday      = $monday.AddDays(6)
                $weekNum     = (Get-Date -UFormat "%V")
                $varSuffix   = if ($variant.Name -ne 'default') { " [$($variant.Name)]" } else { "" }
                $dm = Tr 'date.day_month'
                $subjectOverride = (Tr 'subject.weekly' $weekNum $monday.ToString($dm, $script:Culture) $sunday.ToString($dm, $script:Culture)) + $varSuffix
            }
            # Delivery status per archive, shown by the interface (sent / archived only / failed)
            $deliveryKey = (Get-Date -Format 'yyyy-MM-dd') + $(if ($archiveSuffix) { "-$archiveSuffix" } else { "" })
            $deliveryDir = "$script:ArchiveBase/$script:CurrentUserFolder"
            # Sent (or archived), then the articles are remembered: never before (issue #16)
            $seenSaved = Complete-Delivery -HtmlContent $html -Profile $profile -SubjectSuffix $subjectSuffix `
                                           -SubjectOverride $subjectOverride -DeliveryDir $deliveryDir -DeliveryKey $deliveryKey `
                                           -UserPath $userDir.FullName -Articles $userArticles -AlreadyRemembered $seenSaved `
                                           -UserName $userName -VariantName $variant.Name
            # Feed the digest cache (every daily user, automatic)
            if (-not $TestMode -and ($profile.frequency -ne "weekly") -and $variant.Name -eq 'default') {
                try {
                    $scoresForDigest = if ($scoringResult -and $scoringResult.Scores) { $scoringResult.Scores } else { @{} }
                    Save-DigestCache -UserPath $userDir.FullName `
                                     -Profile $profile `
                                     -FilteredArticles $filteredArticles `
                                     -TopVideos $topVideos `
                                     -Scores $scoresForDigest `
                                     -ResumesMap $aiResult.ResumesMap
                } catch {
                    Write-Log "DigestCache not saved: $_" -Level "WARN" -UserName $userName
                }
            }
        }

        # Markdown scoring report (after sending, non-blocking)
        try {
            $reportTimestamp = Get-Date -Format 'yyyy-MM-dd-HHmmss'
            $scoresArg = $scoringResult ? $scoringResult.Scores : @{}
            Save-ScoringReport -UserPath $userDir.FullName `
                               -Profile $profile `
                               -UserArticles $userArticles `
                               -Scores $scoresArg `
                               -ResumesMap $aiResult.ResumesMap `
                               -TopVideos $topVideos `
                               -Timestamp $reportTimestamp `
                               -ChosenCategories $chosenCats `
                               -LanguageDropped $langDropped `
                               -UnknownLanguageKept $unknownKept
        } catch {
            Write-Log "Warning: scoring report not generated: $_" -Level "WARN" -UserName $userName
        }
        $timeEnvoi = $sw.Elapsed

        $retenuLog = " · kept: $resumeCount/$total"
        Write-Log "Done [$($variant.Name)] — Scoring: $(Format-Elapsed $timeScoring) · Summaries: $(Format-Elapsed $timeOllama) · Sending: $(Format-Elapsed $timeEnvoi)$retenuLog" -UserName $userName

        } # end foreach variant

    } catch {
        Write-Log "Unexpected error: $_" -Level "ERROR" -UserName $userName
        if (Test-Path $script:LockFile) { Remove-Item $script:LockFile -Force -ErrorAction SilentlyContinue }
    }
}

Write-Log "════════ End v$ScriptVersion — total duration: $(Format-Elapsed $swGlobal.Elapsed) ════════"

# Remove the lock file
if (Test-Path $LockFile) {
    Remove-Item $LockFile -Force -ErrorAction SilentlyContinue
}



