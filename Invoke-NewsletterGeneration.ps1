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
$ScriptVersion = "1.8.3"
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
# Old (French) setting names still read until Mosaic 2.0; the worker renames them in the files (issue #19)
. (Join-Path $PSScriptRoot 'lib/Mosaic.Config.ps1')
$null = Rename-SettingKey -Setting $cfg

# Model settings (Ollama, OpenAI-compatible server, OpenRouter): lib/Mosaic.Llm.ps1, shared with the Sunday digest
. (Join-Path $PSScriptRoot 'lib/Mosaic.Llm.ps1')
Import-LlmSetting -Config $cfg
$SummaryBatchSize = if ($cfg["SUMMARY_BATCH_SIZE"]) { [int]$cfg["SUMMARY_BATCH_SIZE"] } else { 15 }

# SCORE_OFFSET (+2 in fast mode): a model without reasoning scores about 2 points lower; the scores are shifted once,
# right after scoring, so that every threshold of the pipeline (≥ 7) stays valid.
$ScoreOffset = if ($cfg["SCORE_OFFSET"] -match '^-?\d+$') { [int]$cfg["SCORE_OFFSET"] } else { 0 }

# Per-user settings (profile.json) override the global settings (.env): score_offset = integer added to the scores (clamped to 1-10)

$DefaultScoreThreshold  = if ($cfg["DEFAULT_SCORE_THRESHOLD"])  { [int]$cfg["DEFAULT_SCORE_THRESHOLD"] }  else { 7 }
$DefaultMinArticlesKept = if ($cfg["DEFAULT_MIN_ARTICLES_KEPT"]) { [int]$cfg["DEFAULT_MIN_ARTICLES_KEPT"] } else { 3 }

# E-mail sending (direct SMTP or msmtp): functions shared with the Sunday digest
. (Join-Path $PSScriptRoot 'lib/Mosaic.Mail.ps1')
$HoursBack        = if ($cfg['HOURS_BACK'])         { [int]$cfg['HOURS_BACK'] }         else { 48 }
$HoursBackYoutube = if ($cfg['HOURS_BACK_YOUTUBE']) { [int]$cfg['HOURS_BACK_YOUTUBE'] } else { 168 }
$MaxPerFeed  = if ($cfg['MAX_PER_FEED']) { [int]$cfg['MAX_PER_FEED'] } else { 3 }
# YouTube feeds: disk cache (refreshed by Update-YoutubeCache.ps1). A cache newer than YT_CACHE_PREFER_HOURS is used without any request;
# a cache younger than YT_CACHE_MAX_HOURS is the fallback when YouTube answers with an error.
$YtCacheDir         = "$BaseDir/cache/youtube"
$YtCachePreferHours = if ($cfg['YT_CACHE_PREFER_HOURS']) { [double]$cfg['YT_CACHE_PREFER_HOURS'] } else { 12 }
$YtCacheMaxHours    = if ($cfg['YT_CACHE_MAX_HOURS'])    { [double]$cfg['YT_CACHE_MAX_HOURS'] }    else { 72 }
. (Join-Path $PSScriptRoot 'lib/Mosaic.YouTube.ps1')
. (Join-Path $PSScriptRoot 'lib/Mosaic.Feeds.ps1')
. (Join-Path $PSScriptRoot 'lib/Mosaic.Delivery.ps1')
. (Join-Path $PSScriptRoot 'lib/Mosaic.Alert.ps1')      # scoring problems told to the administrator only (issue #28)
. (Join-Path $PSScriptRoot 'lib/Mosaic.RunHistory.ps1') # run history for the administrator (issue #29)
. (Join-Path $PSScriptRoot 'lib/Mosaic.DailyInfo.ps1')
. (Join-Path $PSScriptRoot 'lib/Mosaic.Render.ps1')
. (Join-Path $PSScriptRoot 'lib/Mosaic.Scoring.ps1')
. (Join-Path $PSScriptRoot 'lib/Mosaic.Selection.ps1')
$DescMaxLen  = if ($cfg['DESC_MAX_LEN']) { [int]$cfg['DESC_MAX_LEN'] } else { 200 }
$LogFile     = if ($env:MOSAIC_LOG_FILE) { $env:MOSAIC_LOG_FILE } else { "/var/log/newsletter.log" }
$script:FetchErrorCount = 0
# LOG_LEVEL=DEBUG adds the raw LLM answers and the details of the scoring (troubleshooting); INFO by default
$LogDebug    = ($cfg['LOG_LEVEL'] -as [string]) -match '^\s*debug\s*$'
$FeedsFile   = "$BaseDir/feeds.json"
$UsersDir    = "$BaseDir/users"
$ArchiveBase = "$BaseDir/archives"
# Run history (issue #29): days kept, empty or 0 = everything
$RunHistoryDays = if ($cfg['RUN_HISTORY_DAYS'] -match '^\d+$') { [int]$cfg['RUN_HISTORY_DAYS'] } else { 0 }

# Localisation: e-mail text and prompts follow the language of each subscriber (profile.json "language").
# DEFAULT_LANGUAGE applies to profiles without a language.
$DefaultLanguage = if ($cfg['DEFAULT_LANGUAGE']) { $cfg['DEFAULT_LANGUAGE'].ToLowerInvariant() } else { 'en' }
. (Join-Path $PSScriptRoot 'lib/Mosaic.I18n.ps1')
Import-MosaicString -BaseDir $BaseDir -Lang $DefaultLanguage
Import-CategoryMeta -FeedsFile $FeedsFile

# Mark of the videos: text on a red background, nothing to download (issue #61). Gmail shows neither inline SVG nor
# data: images, and "▶" would become an emoji on phones; the spaces make the margins in Outlook, which ignores the width.
# Same size (16 x 11), red and triangle as the icon of YouTube, so that readers recognize it.
$YtIcon = '<span class="nl-yt-mark" role="img" aria-label="YouTube" title="YouTube" style="display:inline-block;width:16px;height:11px;overflow:hidden;white-space:nowrap;text-align:center;background-color:#ff0033;color:#ffffff;font-family:Arial,sans-serif;font-size:7px;line-height:11px;border-radius:3px;margin-right:5px;vertical-align:middle;">&nbsp;&nbsp;&#9658;&nbsp;&nbsp;</span>'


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
    if ($Message.StartsWith('Fetch error [')) { $script:FetchErrorCount++ }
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
    $null = Rename-ProfileKey -Profile $p   # old setting names (issue #19)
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
# ─── Newsletter e-mail sending ───────────────────────────────────────────────────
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
$sourceResults = [System.Collections.ArrayList]::new()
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
        $fetchErrorsBefore = $script:FetchErrorCount
        $items = Get-FeedItem -Url $feed.url -FeedName $feed.name `
                               -HoursBack $feedHours -MaxItems $MaxPerFeed -FeedType $feedType -Language "$($feed.language)"
        [void]$sourceResults.Add([pscustomobject]@{
            Url = [string]$feed.url; Type = $feedType; Category = [string]$category.name
            Failed = $script:FetchErrorCount -gt $fetchErrorsBefore
        })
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
        Import-MosaicString -BaseDir $BaseDir -Lang $profile.language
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
            if (-not $MockAI.IsPresent) {
                Save-RunRecord -Root $BaseDir -KeepDays $RunHistoryDays -Record (New-RunRecord -User $userName -Date (Get-Date -Format 'yyyy-MM-dd') `
                    -Version $ScriptVersion -Started (Get-Date) -Finished (Get-Date) -DueTime ([string]$profile.delivery_time) -Result 'skipped' `
                    -Times @{ collection = $timeCollecte.TotalSeconds; total = $timeCollecte.TotalSeconds })
            }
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
        $variantList = @(Get-ModelVariant -Profile $profile)
        $seenSaved = $false
        $scoringOutcomes = [System.Collections.Generic.List[object]]::new()   # one per variant (issue #28)

        foreach ($variant in $variantList) {
        if ($variantList.Count -gt 1) { Write-Log "── Variant [$($variant.Name)]: scoring=$($variant.ScoringProvider)/$($variant.ScoringModel) · summaries=$($variant.SummaryProvider)/$($variant.SummaryModel)" -UserName $userName }

        # ── Pass 1: scoring (articles and videos together) ───────────────────────
        $variantStarted = Get-Date
        $callStart = $script:LlmCallLog.Count   # LLM calls of this variant, for the run history (issue #29)
        $script:LlmPass = 'scoring'
        $sw.Restart()
        $scoringResult = $null
        try {
            $scoringResult = Invoke-LlmScoring -ArticlesByCategory $userArticles `
                                                 -PromptTemplate $promptTemplate `
                                                 -Profile $profile `
                                                 -UserPath $userDir.FullName `
                                                 -PassModel (Resolve-PassModel -Profile $profile -Pass Scoring -Variant $variant) `
                                                 -DetectLanguage:$langFilter.Active
        } catch {
            Write-Log "Scoring error: $_ — single-pass fallback" -Level "WARN" -UserName $userName
            $script:LastScoringFailure = "Scoring error: $_"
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

        $script:LlmPass = 'summaries'
        $sw.Restart()
        $aiResult = $null
        if ($articlesOnly.Count -gt 0) {
            try {
                $aiResult = Invoke-LlmSummary -ArticlesByCategory $articlesOnly `
                                                 -PromptTemplate $promptTemplate `
                                                 -Profile $profile `
                                                 -Scores $(if ($scoringResult) { $scoringResult.Scores } else { $null }) `
                                                 -PassModel (Resolve-PassModel -Profile $profile -Pass Summary -Variant $variant)
            } catch {
                Write-Log "Summaries error: $_" -Level "ERROR" -UserName $userName
                if ($selectedVidCount -eq 0) { continue }
                $aiResult = [PSCustomObject]@{ Highlights = @(); SummaryMap = @{} }
            }
        } else {
            $aiResult = [PSCustomObject]@{ Highlights = @(); SummaryMap = @{} }
        }
        $timeOllama = $sw.Elapsed

        # ── Pass 3: algorithmic pick + key takeaways ───────────────────────────
        $script:LlmPass = 'highlights'
        $sw.Restart()
        if (-not $MockAI.IsPresent) {
            $maxHighlights = if ($profile.PSObject.Properties['highlights_max'] -and $profile.highlights_max) { [int]$profile.highlights_max } else { 3 }
            $topStoryArticles = Select-TopStory -FilteredArticles $filteredArticles `
                                                        -Scores $(if ($scoringResult) { $scoringResult.Scores } else { @{} }) `
                                                        -Max $maxHighlights
            if ($topStoryArticles.Count -gt 0) {
                $highlightResult = Invoke-LlmHighlight -TopArticles $topStoryArticles `
                                                               -SummaryMap $aiResult.SummaryMap `
                                                               -Profile $profile `
                                                               -PassModel (Resolve-PassModel -Profile $profile -Pass Summary -Variant $variant)
                $aiResult = [PSCustomObject]@{ Highlights = $highlightResult; SummaryMap = $aiResult.SummaryMap }
            }
        }

        $timeHighlights = $sw.Elapsed
        $script:LlmPass = ''
        $sw.Restart()   # rendering: daily info, HTML, Markdown archive
        $summaryCount = $aiResult.SummaryMap.Count
        $sourceStat = New-NewsletterSourceStat -SourceResults $sourceResults `
            -AnalysedArticles $userArticles -KeptArticles $filteredArticles -KeptVideos $topVideos -Profile $profile
        $timingParts = @((Tr 'footer.collect' (Format-Elapsed $timeCollecte)), (Tr 'footer.scoring' (Format-Elapsed $timeScoring)),
                         (Tr 'footer.summaries' (Format-Elapsed $timeOllama)))   # counts: source lines above (issue #27)
        if ($MockAI.IsPresent)       { $timingParts += (Tr 'footer.mock') }
        $timingStr   = $timingParts -join ' · '
        # Effective models of the current variant
        $effModelScoring = $variant.ScoringModel
        $effModelSummary = $variant.SummaryModel
        $labelScoring = if ($variant.ScoringProvider -eq 'ollama') { Get-ModelLabel -ModelName $effModelScoring -EffectiveTemp 0.2 } else { $effModelScoring }
        $labelSummary = if ($variant.SummaryProvider -eq 'ollama') { Get-ModelLabel -ModelName $effModelSummary -EffectiveTemp 0.3 } else { $effModelSummary }
        $modelInfo  = Get-ModelFooterText -Variant $variant -Profile $profile -GlobalThinkScoring $script:OllamaThinkScoring -GlobalThinkSummary $script:OllamaThinkSummary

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
                                     -ModelInfo $modelInfo `
                                     -SourceStat $sourceStat

        $archiveSuffix = if ($MockAI.IsPresent) { "dryrun" } elseif ($variant.Name -ne 'default') { $variant.Name } else { "" }
        Save-MarkdownArchive -HtmlContent $html -TimingStr $timingStr -Profile $profile -Suffix $archiveSuffix
        $timeRender = $sw.Elapsed

        # Record of this newsletter for the administrator (issue #29): counts, times, sizes, models; never in -MockAI
        $saveRun = {
            param([string]$Result, $SentAt)
            if ($MockAI.IsPresent) { return }
            try {
                $calls = @($script:LlmCallLog | Select-Object -Skip $callStart)
                $passes = @{ scoring = (Resolve-PassModel -Profile $profile -Pass Scoring -Variant $variant)
                             summaries = (Resolve-PassModel -Profile $profile -Pass Summary -Variant $variant) }
                $passes['highlights'] = $passes['summaries']
                $llm = foreach ($pass in 'scoring', 'summaries', 'highlights') {
                    $pm = $passes[$pass]
                    $server = if ($pm.Provider -eq 'ollama') { Get-OllamaVersion } else { '' }
                    Get-LlmPassSummary -Calls $calls -Pass $pass -PassModel $pm -Detail (Get-LlmModelDetail -Provider $pm.Provider -Model $pm.Model) `
                        -ServerVersion $server -NumThread $(if ($pm.Provider -eq 'ollama') { [int]$script:OllamaNumThread } else { 0 })
                }
                $times = @{ collection = $timeCollecte.TotalSeconds; scoring = $timeScoring.TotalSeconds; summaries = $timeOllama.TotalSeconds
                            highlights = $timeHighlights.TotalSeconds; render = $timeRender.TotalSeconds; sending = $sw.Elapsed.TotalSeconds }
                $times['total'] = ($times.Values | Measure-Object -Sum).Sum
                $status = if ($null -eq $scoringResult) { 'Missing' } elseif ($scoringResult.PSObject.Properties['Status']) { $scoringResult.Status } else { 'Complete' }
                $record = New-RunRecord -User $userName -Date (Get-Date -Format 'yyyy-MM-dd') -Variant $variant.Name -Version $ScriptVersion `
                    -Started $variantStarted.AddSeconds(-$timeCollecte.TotalSeconds) -Finished (Get-Date) -SentAt $SentAt `
                    -DueTime ([string]$profile.delivery_time) -Result $Result -SourceStat $sourceStat -Times $times `
                    -ScoringStatus $status `
                    -Scored $(if ($scoringResult -and $scoringResult.PSObject.Properties['ScoredCount']) { [int]$scoringResult.ScoredCount } else { 0 }) `
                    -Expected $(if ($scoringResult -and $scoringResult.PSObject.Properties['ExpectedCount']) { [int]$scoringResult.ExpectedCount } else { $total }) `
                    -Summaries $summaryCount -Highlights @($aiResult.Highlights | Where-Object { $_ }).Count `
                    -HtmlBytes ([System.Text.Encoding]::UTF8.GetByteCount($html)) -TextChars (Get-TextLength $html) -Llm @($llm) -Environment (Get-RunEnvironment)
                Save-RunRecord -Root $BaseDir -Record $record -KeepDays $RunHistoryDays
            } catch {
                Write-Log "Run history not recorded: $_" -Level "WARN" -UserName $userName
            }
        }

        $sw.Restart()
        $runResult = 'dry-run'; $runSentAt = $null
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
            $runResult = if (Test-MailConfigured -Config $script:cfg) { 'sent' } else { 'archived' }
            try {
                $seenSaved = Complete-Delivery -HtmlContent $html -Profile $profile -SubjectSuffix $subjectSuffix `
                                               -SubjectOverride $subjectOverride -DeliveryDir $deliveryDir -DeliveryKey $deliveryKey `
                                               -UserPath $userDir.FullName -Articles $userArticles -AlreadyRemembered $seenSaved `
                                               -UserName $userName -VariantName $variant.Name
            } catch {
                & $saveRun 'failed' $null
                throw
            }
            $runSentAt = Get-Date
            # Feed the digest cache (every daily user, automatic)
            if (-not $TestMode -and ($profile.frequency -ne "weekly") -and $variant.Name -eq 'default') {
                try {
                    $scoresForDigest = if ($scoringResult -and $scoringResult.Scores) { $scoringResult.Scores } else { @{} }
                    Save-DigestCache -UserPath $userDir.FullName `
                                     -Profile $profile `
                                     -FilteredArticles $filteredArticles `
                                     -TopVideos $topVideos `
                                     -Scores $scoresForDigest `
                                     -SummaryMap $aiResult.SummaryMap
                } catch {
                    Write-Log "DigestCache not saved: $_" -Level "WARN" -UserName $userName
                }
            }
        }

        # Markdown scoring report (after sending, non-blocking)
        try {
            $reportTimestamp = Get-Date -Format 'yyyy-MM-dd-HHmmss'
            $scoresArg = $scoringResult ? $scoringResult.Scores : @{}
            $scoringStatus = if ($null -eq $scoringResult) { 'Missing' }
                             elseif ($scoringResult.PSObject.Properties['Status']) { $scoringResult.Status }
                             else { 'Complete' }
            Save-ScoringReport -UserPath $userDir.FullName `
                               -Profile $profile `
                               -UserArticles $userArticles `
                               -Scores $scoresArg `
                               -SummaryMap $aiResult.SummaryMap `
                               -TopVideos $topVideos `
                               -Timestamp $reportTimestamp `
                               -ChosenCategories $chosenCats `
                               -LanguageDropped $langDropped `
                               -UnknownLanguageKept $unknownKept `
                               -ScoringStatus $scoringStatus `
                               -ScoredCount $(if ($scoringResult -and $scoringResult.PSObject.Properties['ScoredCount']) { $scoringResult.ScoredCount } else { 0 }) `
                               -ExpectedCount $(if ($scoringResult -and $scoringResult.PSObject.Properties['ExpectedCount']) { $scoringResult.ExpectedCount } else { 0 }) `
                               -SourceStat $sourceStat `
                               -PassModel (Resolve-PassModel -Profile $profile -Pass Scoring -Variant $variant) `
                               -FailureReason $(if ($null -eq $scoringResult) { [string]$script:LastScoringFailure } else { '' })
        } catch {
            Write-Log "Warning: scoring report not generated: $_" -Level "WARN" -UserName $userName
        }
        $scoringOutcomes.Add([pscustomobject]@{
            Variant  = $variant.Name
            Status   = $(if ($null -eq $scoringResult) { 'Missing' } elseif ($scoringResult.PSObject.Properties['Status']) { $scoringResult.Status } else { 'Complete' })
            Scored   = $(if ($scoringResult -and $scoringResult.PSObject.Properties['ScoredCount']) { [int]$scoringResult.ScoredCount } else { 0 })
            Expected = $(if ($scoringResult -and $scoringResult.PSObject.Properties['ExpectedCount']) { [int]$scoringResult.ExpectedCount } else { $total })
            Reason   = $(if ($null -eq $scoringResult) { [string]$script:LastScoringFailure } else { '' })
        })
        $timeEnvoi = $sw.Elapsed
        & $saveRun $runResult $runSentAt

        $retenuLog = " · kept: $summaryCount/$total"
        Write-Log "Done [$($variant.Name)] — Scoring: $(Format-Elapsed $timeScoring) · Summaries: $(Format-Elapsed $timeOllama) · Sending: $(Format-Elapsed $timeEnvoi)$retenuLog" -UserName $userName

        } # end foreach variant

        # Scoring problems: shown on the dashboard, e-mailed to the administrator only, once per newsletter (issue #28)
        if ($scoringOutcomes.Count -gt 0 -and -not $MockAI.IsPresent) {
            $runDate = Get-Date -Format 'yyyy-MM-dd'
            Save-ScoringOutcome -UserPath $userDir.FullName -Date $runDate -Outcomes $scoringOutcomes
            if (-not $TestMode) { $null = Send-ScoringAlert -Config $script:cfg -UserName $userName -Date $runDate -Outcomes $scoringOutcomes }
        }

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



