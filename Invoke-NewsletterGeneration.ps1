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
$ScriptVersion = "1.2.0"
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

$OllamaUrlBase = if ($cfg["OLLAMA_URL"]) { $cfg["OLLAMA_URL"].TrimEnd("/") } else { "http://localhost:11434" }
$OllamaUrl   = "$OllamaUrlBase/api/generate"
$OllamaModelScoring = if ($cfg['OLLAMA_MODEL_SCORING']) { $cfg['OLLAMA_MODEL_SCORING'] } else { "gemma4:e4b" }
$OllamaModelResumes = if ($cfg["OLLAMA_MODEL_RESUMES"]) { $cfg["OLLAMA_MODEL_RESUMES"] } else { "gemma4:e2b" }
# Context window sent with each Ollama call (num_ctx). 0 = use the model's own setting (e.g. from a Modelfile).
# Ollama's default context is far too short for a full article list: the prompt would be truncated.
$OllamaNumCtxScoring = if ($null -ne $cfg['OLLAMA_NUM_CTX_SCORING'] -and $cfg['OLLAMA_NUM_CTX_SCORING'] -ne '') { [int]$cfg['OLLAMA_NUM_CTX_SCORING'] } else { 48000 }
$OllamaNumCtxResumes = if ($null -ne $cfg['OLLAMA_NUM_CTX_RESUMES'] -and $cfg['OLLAMA_NUM_CTX_RESUMES'] -ne '') { [int]$cfg['OLLAMA_NUM_CTX_RESUMES'] } else { 20480 }
# CPU threads Ollama uses per call (num_thread); 0 = Ollama's choice (about the number of physical cores)
$OllamaNumThread = if ($cfg['OLLAMA_NUM_THREAD'] -match '^\d+$') { [int]$cfg['OLLAMA_NUM_THREAD'] } else { 0 }
$ResumeBatchSize = if ($cfg["RESUME_BATCH_SIZE"]) { [int]$cfg["RESUME_BATCH_SIZE"] } else { 15 }

# Model reasoning for summaries: "false" disables it (much faster generation), "true" enables it;
# missing or any other value = the model's default behaviour (no `think` parameter sent to Ollama).
function ConvertTo-OptionalBool([string]$Value) {
    if ($Value -ieq 'true')  { return $true }
    if ($Value -ieq 'false') { return $false }
    return $null
}
$OllamaThinkResumes = ConvertTo-OptionalBool $cfg["OLLAMA_THINK_RESUMES"]
# Same for scoring (OLLAMA_THINK_SCORING). A model without reasoning scores about 2 points lower: SCORE_OFFSET (+2) shifts
# the scores once, right after scoring, so that every threshold of the pipeline (≥ 7) stays valid.
$OllamaThinkScoring = ConvertTo-OptionalBool $cfg["OLLAMA_THINK_SCORING"]
$ScoreOffset = if ($cfg["SCORE_OFFSET"] -match '^-?\d+$') { [int]$cfg["SCORE_OFFSET"] } else { 0 }

# Per-user settings (profile.json) override the global settings (.env); when absent, the global behaviour applies.
#   think_scoring / think_resumes: $true/$false (highlights follow think_resumes: same model)
#   score_offset: integer added to the scores (clamped to 1-10)
function Get-EffectiveThink {
    param($Profile, [string]$Field, $GlobalValue)
    if ($Profile -and $Profile.PSObject.Properties[$Field] -and $Profile.$Field -is [bool]) { return [bool]$Profile.$Field }
    return $GlobalValue
}
# Reasoning setting of a pass as shown in the footer (issue #3). Only Ollama receives "think":
# nothing is shown for the other providers.
function Get-ThinkLabel {
    param([string]$Provider, $Think)
    if ($Provider -ne 'ollama') { return '' }
    if ($Think -is [bool]) { if ($Think) { return (Tr 'footer.think.on') } else { return (Tr 'footer.think.fast') } }
    return (Tr 'footer.think.default')
}
# Footer line: model, provider and reasoning setting of each pass of a variant
function Get-ModelsFooterText {
    param($Variant, $Profile, $GlobalThinkScoring, $GlobalThinkResumes)
    $passes = foreach ($p in @(
            @{ Provider = $Variant.ScoringProvider; Think = (Get-EffectiveThink $Profile 'think_scoring' $GlobalThinkScoring) },
            @{ Provider = $Variant.ResumesProvider; Think = (Get-EffectiveThink $Profile 'think_resumes' $GlobalThinkResumes) })) {
        $provider = Tr "provider.$($p.Provider)"
        $think = Get-ThinkLabel -Provider $p.Provider -Think $p.Think
        if ($think) { Tr 'footer.provider_think' $provider $think } else { $provider }
    }
    Tr 'footer.models' $Variant.ScoringModel $passes[0] $Variant.ResumesModel $passes[1]
}
function Get-EffectiveScoreOffset {
    param($Profile)
    if ($Profile -and $Profile.PSObject.Properties['score_offset'] -and $null -ne $Profile.score_offset) { return [int]$Profile.score_offset }
    return [int]$script:ScoreOffset
}

# OpenRouter — required when provider=openrouter in the global or per-user settings
$OpenRouterApiKey = if ($cfg["OPENROUTER_API_KEY"]) { $cfg["OPENROUTER_API_KEY"] } else { "" }
$OpenRouterUrl    = "https://openrouter.ai/api/v1"
# Any OpenAI-compatible server (provider "openai"): LM Studio, llama.cpp, vLLM, LocalAI, Ollama's /v1,
# or a cloud API (OpenAI, Mistral, Groq…). The key is optional for local servers.
$OpenAIBaseUrl = if ($cfg["OPENAI_BASE_URL"]) { $cfg["OPENAI_BASE_URL"].TrimEnd("/") } else { "https://api.openai.com/v1" }
$OpenAIApiKey  = if ($cfg["OPENAI_API_KEY"]) { $cfg["OPENAI_API_KEY"] } else { "" }
$OpenAITimeoutSec = if ($cfg["OPENAI_TIMEOUT_SEC"]) { [int]$cfg["OPENAI_TIMEOUT_SEC"] } else { 1800 }
$DefaultScoringProvider = if ($cfg["DEFAULT_SCORING_PROVIDER"]) { $cfg["DEFAULT_SCORING_PROVIDER"] } else { "ollama" }
$DefaultResumesProvider = if ($cfg["DEFAULT_RESUMES_PROVIDER"]) { $cfg["DEFAULT_RESUMES_PROVIDER"] } else { "ollama" }
$DefaultScoreThreshold  = if ($cfg["DEFAULT_SCORE_THRESHOLD"])  { [int]$cfg["DEFAULT_SCORE_THRESHOLD"] }  else { 7 }
$DefaultMinArticlesKept = if ($cfg["DEFAULT_MIN_ARTICLES_KEPT"]) { [int]$cfg["DEFAULT_MIN_ARTICLES_KEPT"] } else { 3 }

function Get-OllamaModelLabel {
    param([string]$ModelName, [float]$EffectiveTemp = 0.3)
    try {
        $body = @{ model = $ModelName } | ConvertTo-Json -Depth 2
        $resp = Invoke-RestMethod -Uri "$($script:OllamaUrlBase)/api/show" `
            -Method POST `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) `
            -ContentType 'application/json; charset=utf-8' `
            -TimeoutSec 10
        $d = $resp.details
        $arch   = if ($d.architecture)  { $d.architecture }  else { '' }
        $params = if ($d.parameter_size) { $d.parameter_size } else { '' }
        $quant  = if ($d.quantization_level) { $d.quantization_level } else { '' }
        $ctx    = if ($d.num_ctx)  { [int]$d.num_ctx }  else { 0 }
        $ctxLabel  = if ($ctx -ge 1024) { "$([Math]::Round($ctx/1024))k" } else { [string]$ctx }
        $archLabel = if ($arch) { [System.Globalization.CultureInfo]::InvariantCulture.TextInfo.ToTitleCase($arch.ToLower()) } else { $ModelName }
        $parts = @($archLabel)
        if ($params) { $parts += $params }
        if ($quant)  { $parts += $quant }
        if ($ctx -gt 0) { $parts += "ctx $ctxLabel" }
        $parts += "temp $EffectiveTemp"
        return $parts -join ' · '
    } catch { return $ModelName }
}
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

function Format-Elapsed([System.TimeSpan]$ts) {
    if ($ts.TotalSeconds -lt 60) { return "$([math]::Round($ts.TotalSeconds))s" }
    return "$([math]::Floor($ts.TotalMinutes))min $($ts.Seconds)s"
}

# ─── HTML helpers ─────────────────────────────────────────────────────────
function Escape-Html([string]$Text) {
    if (-not $Text) { return "" }
    return $Text -replace '&','&amp;' -replace '<','&lt;' -replace '>','&gt;' -replace '"','&quot;'
}

function Remove-HtmlTags {
    param([string]$Text)
    if (-not $Text) { return "" }
    $Text = [regex]::Replace($Text, '<[^>]+>', ' ')
    $Text = $Text -replace '&amp;','&' -replace '&lt;','<' -replace '&gt;','>' `
                  -replace '&quot;','"' -replace '&#39;',"'" -replace '&nbsp;',' '
    return ([regex]::Replace($Text, '\s+', ' ')).Trim()
}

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

function Get-UserPromptTemplate([string]$UserPath, [object]$Profile) {
    $baseFile = Get-PromptPath -BaseDir $script:BaseDir -Lang $Profile.language -Name 'summaries.txt'
    if (-not (Test-Path $baseFile)) { throw "Summaries prompt missing: $baseFile" }
    $base = Get-Content $baseFile -Raw -Encoding UTF8
    $desc = if ($Profile.PSObject.Properties['description'] -and $Profile.description) { $Profile.description.Trim() } else { "" }
    return $base -replace '\{\{USER_PROFILE\}\}', $desc
}

function Get-GeoCoordinates {
    param(
        [string]$City,
        [string]$CountryCode = 'FR'
    )
    try {
        $encoded = [System.Uri]::EscapeDataString($City)
        $url = "https://geocoding-api.open-meteo.com/v1/search?name=$encoded&count=1&language=$($script:StringsLang)&format=json&country_code=$CountryCode"
        $resp = Invoke-RestMethod -Uri $url -TimeoutSec 10 -Method GET
        if ($resp.results -and $resp.results.Count -gt 0) {
            $r = $resp.results[0]
            return [PSCustomObject]@{
                Lat      = [double]$r.latitude
                Lon      = [double]$r.longitude
                CityName = $r.name
                Region   = if ($r.admin1) { $r.admin1 } else { '' }
            }
        }
        Write-Log "Geocoding: no result for '$City' ($CountryCode)" -Level 'WARN'
        return $null
    } catch {
        Write-Log "Geocoding error for '$City': $_" -Level 'WARN'
        return $null
    }
}

# ─── Today's weather from Open-Meteo (free, no key) ───────────────────────────
function Get-OpenMeteoWeather {
    param(
        [double]$Lat,
        [double]$Lon
    )
    try {
        $fields = 'temperature_2m_max,temperature_2m_min,weathercode,windspeed_10m_max,precipitation_sum,uv_index_max,sunrise,sunset'
        $url = "https://api.open-meteo.com/v1/forecast?latitude=$Lat&longitude=$Lon&daily=$fields&timezone=auto&forecast_days=1"
        $resp = Invoke-RestMethod -Uri $url -TimeoutSec 10 -Method GET
        $d    = $resp.daily
        $code = [int]$d.weathercode[0]
        $wmo  = if ($script:WmoEmoji.ContainsKey($code)) { @{ Emoji = $script:WmoEmoji[$code]; Label = (Tr "wmo.$code") } }
                else { @{ Emoji = '🌡️'; Label = (Tr 'weather.code' $code) } }
        return [PSCustomObject]@{
            TempMin      = [math]::Round([double]$d.temperature_2m_min[0], 1)
            TempMax      = [math]::Round([double]$d.temperature_2m_max[0], 1)
            WeatherCode  = $code
            WeatherEmoji = $wmo.Emoji
            WeatherLabel = $wmo.Label
            WindMax      = [math]::Round([double]$d.windspeed_10m_max[0], 1)
            PrecipSum    = [math]::Round([double]$d.precipitation_sum[0], 1)
            UvIndex      = [math]::Round([double]$d.uv_index_max[0], 1)
            Sunrise      = $d.sunrise[0]
            Sunset       = $d.sunset[0]
        }
    } catch {
        Write-Log "Open-Meteo weather error: $_" -Level 'WARN'
        return $null
    }
}

# ─── Moon phase (local computation, reference new moon 2000-01-06 18:14 UTC) ──
function Get-MoonPhase {
    $knownNewMoon   = [datetime]::new(2000, 1, 6, 18, 14, 0, [System.DateTimeKind]::Utc)
    $synodicMonth   = 29.53058867
    $daysSince      = ([datetime]::UtcNow - $knownNewMoon).TotalDays
    $cyclePos       = $daysSince % $synodicMonth
    if ($cyclePos -lt 0) { $cyclePos += $synodicMonth }
    $phaseIdx = [int][math]::Floor($cyclePos / ($synodicMonth / 8)) % 8
    $emojis = @('🌑', '🌒', '🌓', '🌔', '🌕', '🌖', '🌗', '🌘')
    return [PSCustomObject]@{
        Emoji   = $emojis[$phaseIdx]
        Label   = Tr "moon.$phaseIdx"
        AgeDays = [math]::Round($cyclePos, 1)
    }
}

# ─── Name day (French Catholic calendar, static table — shown to French-language subscribers only) ───
function Get-NameDuJour {
    $cal = @{
        '01-01'='Marie';       '01-02'='Basile';      '01-03'='Geneviève';   '01-04'='Odilon'
        '01-05'='Édouard';     '01-06'='Melchior';    '01-07'='Raymond';     '01-08'='Lucien'
        '01-09'='Alix';        '01-10'='Guillaume';   '01-11'='Paulin';      '01-12'='Tatiana'
        '01-13'='Yvette';      '01-14'='Nina';        '01-15'='Rémi';        '01-16'='Marcel'
        '01-17'='Roseline';    '01-18'='Prisca';      '01-19'='Marius';      '01-20'='Sébastien'
        '01-21'='Agnès';       '01-22'='Vincent';     '01-23'='Barnard';     '01-24'='François'
        '01-25'='Paul';        '01-26'='Timothée';    '01-27'='Angèle';      '01-28'='Thomas'
        '01-29'='Gildas';      '01-30'='Martine';     '01-31'='Marcelle'
        '02-01'='Ella';        '02-02'='Présentation';'02-03'='Blaise';      '02-04'='Véronique'
        '02-05'='Agathe';      '02-06'='Gaston';      '02-07'='Eugénie';     '02-08'='Jacqueline'
        '02-09'='Apolline';    '02-10'='Arnaud';      '02-11'='Lourdes';     '02-12'='Félix'
        '02-13'='Béatrice';    '02-14'='Valentin';    '02-15'='Claude';      '02-16'='Julienne'
        '02-17'='Alexis';      '02-18'='Bernadette';  '02-19'='Gabin';       '02-20'='Aimée'
        '02-21'='Damien';      '02-22'='Isabelle';    '02-23'='Lazare';      '02-24'='Modeste'
        '02-25'='Roméo';       '02-26'='Nestor';      '02-27'='Honorine';    '02-28'='Romain'
        '02-29'='Auguste'
        '03-01'='Aubin';       '03-02'='Charles';     '03-03'='Guénolé';     '03-04'='Casimir'
        '03-05'='Olive';       '03-06'='Colette';     '03-07'='Félicité';    '03-08'='Jean de Dieu'
        '03-09'='Françoise';   '03-10'='Vivien';      '03-11'='Rosine';      '03-12'='Justine'
        '03-13'='Rodrigue';    '03-14'='Mathilde';    '03-15'='Louise';      '03-16'='Bénédicte'
        '03-17'='Patrick';     '03-18'='Cyrille';     '03-19'='Joseph';      '03-20'='Herbert'
        '03-21'='Clémence';    '03-22'='Léa';         '03-23'='Victorien';   '03-24'='Clémentine'
        '03-25'='Annonciation';'03-26'='Larissa';     '03-27'='Habib';       '03-28'='Gontran'
        '03-29'='Gwladys';     '03-30'='Amédée';      '03-31'='Benjamin'
        '04-01'='Hugues';      '04-02'='Sandrine';    '04-03'='Richard';     '04-04'='Isidore'
        '04-05'='Irène';       '04-06'='Marcellin';   '04-07'='Jean-Baptiste';'04-08'='Julie'
        '04-09'='Gautier';     '04-10'='Fulbert';     '04-11'='Stanislas';   '04-12'='Jules'
        '04-13'='Ida';         '04-14'='Maxime';      '04-15'='Paterne';     '04-16'='Benoît'
        '04-17'='Anicet';      '04-18'='Parfait';     '04-19'='Emma';        '04-20'='Odette'
        '04-21'='Anselme';     '04-22'='Alexandre';   '04-23'='Georges';     '04-24'='Fidèle'
        '04-25'='Marc';        '04-26'='Alida';       '04-27'='Zita';        '04-28'='Valérie'
        '04-29'='Catherine';   '04-30'='Robert'
        '05-01'='Sigismond';   '05-02'='Boris';       '05-03'='Philippe';    '05-04'='Sylvain'
        '05-05'='Judith';      '05-06'='Prudence';    '05-07'='Gisèle';      '05-08'='Victoire'
        '05-09'='Pacôme';      '05-10'='Solange';     '05-11'='Estelle';     '05-12'='Achille'
        '05-13'='Rolande';     '05-14'='Matthias';    '05-15'='Denise';      '05-16'='Honoré'
        '05-17'='Pascal';      '05-18'='Éric';        '05-19'='Yves';        '05-20'='Bernardin'
        '05-21'='Constantin';  '05-22'='Émile';       '05-23'='Didier';      '05-24'='Donatien'
        '05-25'='Sophie';      '05-26'='Bérenger';    '05-27'='Augustin';    '05-28'='Germain'
        '05-29'='Aymar';       '05-30'='Ferdinand';   '05-31'='Pétronille'
        '06-01'='Justin';      '06-02'='Blandine';    '06-03'='Kévin';       '06-04'='Clotilde'
        '06-05'='Igor';        '06-06'='Norbert';     '06-07'='Gilbert';     '06-08'='Médard'
        '06-09'='Diane';       '06-10'='Landry';      '06-11'='Barnabé';     '06-12'='Guy'
        '06-13'='Antoine';     '06-14'='Élisée';      '06-15'='Germaine';    '06-16'='Régis'
        '06-17'='Hervé';       '06-18'='Léonce';      '06-19'='Romuald';     '06-20'='Silvère'
        '06-21'='Rodolphe';    '06-22'='Alban';       '06-23'='Audrey';      '06-24'='Jean-Baptiste'
        '06-25'='Prosper';     '06-26'='Anthelme';    '06-27'='Fernand';     '06-28'='Irénée'
        '06-29'='Pierre';      '06-30'='Martial'
        '07-01'='Thierry';     '07-02'='Martinien';   '07-03'='Thomas';      '07-04'='Florent'
        '07-05'='Antoine';     '07-06'='Mariette';    '07-07'='Raoul';       '07-08'='Thibaut'
        '07-09'='Amandine';    '07-10'='Ulrich';      '07-11'='Benoît';      '07-12'='Olivier'
        '07-13'='Henri';       '07-14'='Camille';     '07-15'='Donald';      '07-16'='Carmen'
        '07-17'='Charlotte';   '07-18'='Frédéric';    '07-19'='Arsène';      '07-20'='Marina'
        '07-21'='Victor';      '07-22'='Marie-Madeleine';'07-23'='Brigitte'; '07-24'='Christine'
        '07-25'='Jacques';     '07-26'='Anne';        '07-27'='Nathalie';    '07-28'='Samson'
        '07-29'='Marthe';      '07-30'='Juliette';    '07-31'='Ignace'
        '08-01'='Alphonse';    '08-02'='Julien';      '08-03'='Lydie';       '08-04'='Jean-Marie'
        '08-05'='Abel';        '08-06'='Gaétan';      '08-07'='Gaétan';      '08-08'='Dominique'
        '08-09'='Amour';       '08-10'='Laurent';     '08-11'='Claire';      '08-12'='Clarisse'
        '08-13'='Hippolyte';   '08-14'='Eusèbe';      '08-15'='Marie';       '08-16'='Armel'
        '08-17'='Hyacinthe';   '08-18'='Hélène';      '08-19'='Jean-Eudes';  '08-20'='Bernard'
        '08-21'='Christophe';  '08-22'='Fabrice';     '08-23'='Rose';        '08-24'='Barthélemy'
        '08-25'='Louis';       '08-26'='Natacha';     '08-27'='Monique';     '08-28'='Augustin'
        '08-29'='Sabine';      '08-30'='Fiacre';      '08-31'='Aristide'
        '09-01'='Gilles';      '09-02'='Ingrid';      '09-03'='Grégoire';    '09-04'='Rosalie'
        '09-05'='Raïssa';      '09-06'='Bertrand';    '09-07'='Reine';       '09-08'='Adrien'
        '09-09'='Alain';       '09-10'='Inès';        '09-11'='Adelphe';     '09-12'='Apollinaire'
        '09-13'='Aimé';        '09-14'='Croix';       '09-15'='Roland';      '09-16'='Édith'
        '09-17'='Renaud';      '09-18'='Nadège';      '09-19'='Émilie';      '09-20'='Davy'
        '09-21'='Matthieu';    '09-22'='Maurice';     '09-23'='Constance';   '09-24'='Thècle'
        '09-25'='Hermann';     '09-26'='Côme';        '09-27'='Vincent';     '09-28'='Venceslas'
        '09-29'='Michel';      '09-30'='Jérôme'
        '10-01'='Thérèse';     '10-02'='Léger';       '10-03'='Gérard';      '10-04'='François'
        '10-05'='Fleur';       '10-06'='Bruno';       '10-07'='Serge';       '10-08'='Pélagie'
        '10-09'='Denis';       '10-10'='Ghislain';    '10-11'='Firmin';      '10-12'='Wilfrid'
        '10-13'='Géraud';      '10-14'='Juste';       '10-15'='Thérèse';     '10-16'='Edwige'
        '10-17'='Baudouin';    '10-18'='Luc';         '10-19'='René';        '10-20'='Adeline'
        '10-21'='Céline';      '10-22'='Élodie';      '10-23'='Jean';        '10-24'='Florentin'
        '10-25'='Crépin';      '10-26'='Dimitri';     '10-27'='Émeline';     '10-28'='Simon'
        '10-29'='Narcisse';    '10-30'='Théophile';   '10-31'='Quentin'
        '11-01'='Toussaint';   '11-02'='Défunts';     '11-03'='Hubert';      '11-04'='Charles'
        '11-05'='Sylvie';      '11-06'='Bertille';    '11-07'='Carine';      '11-08'='Geoffrey'
        '11-09'='Théodore';    '11-10'='Léon';        '11-11'='Martin';      '11-12'='Christian'
        '11-13'='Brice';       '11-14'='Sidoine';     '11-15'='Albert';      '11-16'='Marguerite'
        '11-17'='Élisabeth';   '11-18'='Aude';        '11-19'='Tanguy';      '11-20'='Edmond'
        '11-21'='Présentation';'11-22'='Cécile';      '11-23'='Clément';     '11-24'='Flora'
        '11-25'='Catherine';   '11-26'='Delphine';    '11-27'='Sévrin';      '11-28'='Jacques'
        '11-29'='Saturnin';    '11-30'='André'
        '12-01'='Florence';    '12-02'='Viviane';     '12-03'='François-Xavier';'12-04'='Barbara'
        '12-05'='Gérald';      '12-06'='Nicolas';     '12-07'='Ambroise';    '12-08'='Marie'
        '12-09'='Pierre';      '12-10'='Romaric';     '12-11'='Daniel';      '12-12'='Jeanne'
        '12-13'='Lucie';       '12-14'='Odile';       '12-15'='Ninon';       '12-16'='Alice'
        '12-17'='Gaël';        '12-18'='Gatien';      '12-19'='Urbain';      '12-20'='Abraham'
        '12-21'='Thomas';      '12-22'='Françoise';   '12-23'='Armand';      '12-24'='Adèle'
        '12-25'='Noël';        '12-26'='Étienne';     '12-27'='Jean';        '12-28'='Innocents'
        '12-29'='David';       '12-30'='Roger';       '12-31'='Sylvestre'
    }
    $key = (Get-Date).ToString('MM-dd')
    if ($cal.ContainsKey($key)) { return $cal[$key] } else { return '' }
}

# ─── Haversine distance (km) between two GPS points ────────────────────────────
function Get-Haversine([double]$Lat1,[double]$Lon1,[double]$Lat2,[double]$Lon2) {
    $R    = 6371
    $dLat = ($Lat2 - $Lat1) * [Math]::PI / 180
    $dLon = ($Lon2 - $Lon1) * [Math]::PI / 180
    $a    = [Math]::Sin($dLat/2)*[Math]::Sin($dLat/2) +
            [Math]::Cos($Lat1*[Math]::PI/180)*[Math]::Cos($Lat2*[Math]::PI/180)*
            [Math]::Sin($dLon/2)*[Math]::Sin($dLon/2)
    return $R * 2 * [Math]::Atan2([Math]::Sqrt($a), [Math]::Sqrt(1-$a))
}

# ─── Local extrema (low/high water) of a height series ─────────
function Get-LocalExtrema([array]$Data) {
    # ConvertFrom-Json turns ISO timestamps into UTC [DateTime] (time zone lost).
    # The Paris time is computed from the index instead: data[i] = Paris midnight + i×10 min
    # (the API is called with from=T00:00&step=10&tz=Europe/Paris).
    $list = [System.Collections.Generic.List[PSCustomObject]]::new()
    for ($i = 1; $i -lt ($Data.Count - 1); $i++) {
        $prev = [double]$Data[$i-1].height
        $curr = [double]$Data[$i].height
        $next = [double]$Data[$i+1].height
        $minutes = $i * 10
        $time = '{0:D2}:{1:D2}' -f [int][math]::Floor($minutes / 60), ($minutes % 60)
        if ($curr -ge $prev -and $curr -gt $next) {
            $list.Add([PSCustomObject]@{
                Time   = $time
                Height = "$([math]::Round($curr, 2)) m"
                Type   = 'HM'; Icon = '🌊'; Label = 'High water'
            })
        } elseif ($curr -le $prev -and $curr -lt $next) {
            $list.Add([PSCustomObject]@{
                Time   = $time
                Height = "$([math]::Round($curr, 2)) m"
                Type   = 'BM'; Icon = '🏖️'; Label = 'Low water'
            })
        }
    }
    return $list.ToArray()
}

# ─── Tides from api-maree.fr (French coast) — reference port + optional offset ───
# Local ports missing from the API are computed from a reference port and a time offset
# in minutes. Optional list in <root>/tides-local-ports.json (not versioned, template:
# tides-local-ports.example.json):
#   { "town-name": { "label": "Displayed name", "ref": "<api-maree.fr site_id>", "offset_min": 10 } }
# Keys are normalised (lower case, no accents, dashes) as in Get-TidesLocalPort.
function Import-TidesLocalPorts([string]$Path) {
    $table = @{}
    if (-not $Path -or -not (Test-Path $Path)) { return $table }
    try {
        $json = Get-Content $Path -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($p in $json.PSObject.Properties) {
            if ($p.Name.StartsWith('_')) { continue }   # comment keys ("_comment")
            $table[$p.Name.ToLowerInvariant()] = @{ Label = [string]$p.Value.label; Ref = [string]$p.Value.ref; OffsetMin = [int]$p.Value.offset_min }
        }
    } catch { Write-Log "Tides: cannot read $Path ($_), local ports ignored" -Level 'WARN' }
    return $table
}
$script:TidesLocalPorts = Import-TidesLocalPorts -Path "$BaseDir/tides-local-ports.json"

function Get-TidesLocalPort([string]$City) {
    if (-not $City) { return $null }
    $n = $City.Normalize([System.Text.NormalizationForm]::FormD) -replace '\p{Mn}', ''
    $n = ($n.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
    return $script:TidesLocalPorts[$n]
}

# Shifts an "HH:mm" time by N minutes; $null when the result falls outside the day.
function Add-TideMinutes([string]$Time, [int]$Minutes) {
    if ($Time -notmatch '^(\d{1,2})[:h](\d{2})$') { return $null }
    $m = [int]$Matches[1] * 60 + [int]$Matches[2] + $Minutes
    if ($m -lt 0 -or $m -ge 1440) { return $null }
    return '{0:D2}:{1:D2}' -f [int][math]::Floor($m / 60), ($m % 60)
}

# Converts the /tide-extrema answer (requested day): extrema + coefficient (highest of the day).
function ConvertFrom-TideExtrema {
    param($Days, [string]$DateStr, [int]$OffsetMin = 0)
    $list = [System.Collections.Generic.List[PSCustomObject]]::new()
    $coef = 0
    $day = @($Days) | Where-Object {
        $d = if ($_.date -is [datetime]) { $_.date.ToString('yyyy-MM-dd') } else { "$($_.date)" }
        $d -eq $DateStr
    } | Select-Object -First 1
    if ($day) {
        foreach ($e in @($day.extrema)) {
            $t = Add-TideMinutes -Time ([string]$e.time) -Minutes $OffsetMin
            if (-not $t) { continue }
            $h = "$([math]::Round([double]$e.height, 2)) m"
            if ($e.type -eq 'PM') {
                $list.Add([PSCustomObject]@{ Time = $t; Height = $h; Type = 'HM'; Icon = '🌊'; Label = 'High water' })
                if ($e.coef -and [int]$e.coef -gt $coef) { $coef = [int]$e.coef }
            } else {
                $list.Add([PSCustomObject]@{ Time = $t; Height = $h; Type = 'BM'; Icon = '🏖️'; Label = 'Low water' })
            }
        }
    }
    return [PSCustomObject]@{ Extremes = $list.ToArray(); Coefficient = $(if ($coef -gt 0) { $coef } else { $null }) }
}

# Takes GPS coordinates (geocoded upstream in Build-DailyInfoBlock) and, when the town
# is a known local port, uses its reference port.
function Get-TidesData {
    param([double]$Lat, [double]$Lon, [string]$City = '', $OffsetMin = $null)
    if (-not $script:TidesApiKey) { return $null }
    try {
        $dateStr = (Get-Date).ToString('yyyy-MM-dd')
        $base    = 'https://api-maree.fr'
        $key     = $script:TidesApiKey

        # 1. Ports known by the API
        $sitesResp = Invoke-RestMethod -Uri "$base/sites?key=$key" -TimeoutSec 15
        $sites = $sitesResp.sites
        if (-not $sites -or $sites.Count -eq 0) {
            Write-Log 'Tides: /sites list empty or unreachable' -Level 'WARN'
            return $null
        }
        $withDist = @($sites | ForEach-Object {
            [PSCustomObject]@{
                SiteId = $_.site_id
                Name   = $_.site_name
                Dist   = Get-Haversine -Lat1 $Lat -Lon1 $Lon -Lat2 ([double]$_.latitude) -Lon2 ([double]$_.longitude)
            }
        })

        # 2. Reference port: declared local port (tides-local-ports.json), otherwise the nearest one
        $local = Get-TidesLocalPort -City $City
        $port1 = $null
        if ($local) { $port1 = $withDist | Where-Object { $_.SiteId -eq $local.Ref } | Select-Object -First 1 }
        if (-not $port1) { $local = $null; $port1 = $withDist | Sort-Object Dist | Select-Object -First 1 }
        $offset      = if ($local) { [int]$local.OffsetMin } else { 0 }
        if ($null -ne $OffsetMin -and "$OffsetMin" -ne '') { $offset = [int]$OffsetMin }
        $displayName = if ($local) { $local.Label } else { $port1.Name }
        $refNote     = if ($offset -ne 0) { '{0} {1}{2} min' -f (($port1.Name -split ' \(')[0]), $(if ($offset -gt 0) { '+' } else { '-' }), [math]::Abs($offset) } else { '' }

        Write-Log "Tides: $displayName (reference port $($port1.Name), $([math]::Round($port1.Dist)) km, offset $offset min)" -Level 'INFO'

        # 3. High/low waters + official coefficient (/tide-extrema)
        $extremes = $null; $coeff = $null; $curveHeights = $null
        try {
            $ex = Invoke-RestMethod -Uri "$base/tide-extrema?site=$($port1.SiteId)&from=$dateStr&to=$dateStr&tz=Europe/Paris&key=$key" -TimeoutSec 15
            $conv = ConvertFrom-TideExtrema -Days $ex.data -DateStr $dateStr -OffsetMin $offset
            if ($conv.Extremes.Count -gt 0) { $extremes = $conv.Extremes; $coeff = $conv.Coefficient }
        } catch {
            Write-Log "Tides: /tide-extrema unavailable ($_), falling back to the height curve" -Level 'WARN'
        }

        # 3a. Heights for the curve (optional: no heights, no curve)
        if ($extremes -and -not $curveHeights) {
            try {
                $wl = Invoke-RestMethod -Uri "$base/water-levels?site=$($port1.SiteId)&from=${dateStr}T00:00&to=${dateStr}T23:59&step=10&tz=Europe/Paris&key=$key" -TimeoutSec 15
                if ($wl -and $wl.data -and @($wl.data).Count -ge 48) { $curveHeights = @($wl.data | ForEach-Object { [double]$_.height }) }
            } catch { Write-Log "Tides: height curve unavailable ($_)" -Level 'WARN' }
        }

        # 3b. Fallback: extrema detected on the height curve; approximate coefficient
        if (-not $extremes) {
            $resp = Invoke-RestMethod -Uri "$base/water-levels?site=$($port1.SiteId)&from=${dateStr}T00:00&to=${dateStr}T23:59&step=10&tz=Europe/Paris&key=$key" -TimeoutSec 15
            if (-not $resp -or -not $resp.data -or $resp.data.Count -lt 3) { return $null }
            # The API already filters on the Paris date (tz=Europe/Paris): do not filter again with [datetime].
            $dayData = @($resp.data)
            $found = Get-LocalExtrema -Data $dayData
            $shifted = [System.Collections.Generic.List[PSCustomObject]]::new()
            foreach ($e in $found) {
                $t = Add-TideMinutes -Time $e.Time -Minutes $offset
                if ($t) { $e.Time = $t; $shifted.Add($e) }
            }
            $extremes = $shifted.ToArray()
            $heights = @($dayData | ForEach-Object { [double]$_.height })
            $curveHeights = $heights
            $range   = ($heights | Measure-Object -Maximum).Maximum - ($heights | Measure-Object -Minimum).Minimum
            $coeff   = [math]::Min(120, [math]::Max(20, [int][math]::Round($range / 4.0 * 95)))
        }

        # Mapping to maree.shom.fr for a direct link per port
        $shomMap = @{
            'aber-wrac-h'='ABER_WRAC_H';'anse-de-primel'='PRIMEL';'arcachon'='ARCACHON_EYRAC';'arcachon-jetee-d-eyrac'='ARCACHON_EYRAC'
            'arradon'='ARRADON';'arromanches-les-bains'='ARROMANCHES-LES-BAINS';'audierne'='SAINTE_EVETTE'
            'auray-st-goustan'='FORT-ESPAGNOL';'baie-de-morlaix-carantec'='MORLAIX_PEN_AL_LANN'
            'baie-de-saint-brieuc-le-legue'='LE_LEGUE_BOUEE';'barfleur'='BARFLEUR'
            'belle-ile-le-palais'='LE_PALAIS';'benodet'='BENODET'
            'berck-plage-fort-mahon'='BOUEE_FORT-MAHON';'binic'='BINIC';'biscarrosse'='BISCARROSSE'
            'bordeaux'='LE_MARQUIS';'boucau-bayonne-biarritz'='BOUCAU-BAYONNE'
            'boulogne-sur-mer'='BOULOGNE-SUR-MER';'brest'='BREST';'brignogan-plage'='BRIGNOGAN'
            'calais'='CALAIS';'camaret-sur-mer'='CAMARET-SUR-MER';'cancale'='CANCALE'
            'cap-ferret'='CAP_FERRET';'carteret'='CARTERET';'cayeux-sur-mer'='CAYEUX-SUR-MER'
            'cherbourg'='CHERBOURG';'concarneau'='CONCARNEAU';'cordouan'='CORDOUAN'
            'courseulles-sur-mer'='COURSEULLES_LARGE';'dahouet'='DAHOUET';'dielette'='DIELETTE'
            'dieppe'='DIEPPE';'dives-sur-mer'='DIVES-SUR-MER';'douarnenez'='DOUARNENEZ'
            'dunkerque'='DUNKERQUE';'erquy'='ERQUY_PORT';'etel'='ENTREE_RIVIERE_ETEL'
            'etretat'='ETRETAT';'fecamp'='FECAMP';'fromentine'='BOUEE_FROMENTINE'
            'goury'='GOURY';'grandcamp'='GRANDCAMP';'granville'='ILES_CHAUSEY'
            'graveline'='GRAVELINES';'hoedic'='HOEDIC';'honfleur'='HONFLEUR';'houat'='HOUAT'
            'ile-d-oleron-la-cotiniere'='LA_COTINIERE';'ile-d-yeu'='PORT-JOINVILLE'
            'ile-de-groix-port-tudy'='PORT-TUDY';'ile-de-re-saint-martin'='SAINT-MARTIN_DE_RE'
            'ile-des-hebihens'='SAINT_BRIAC_SUR_MER';'iles-saint-marcouf'='ILES_SAINT-MARCOUF'
            'l-aber-benoit'='ABER_BENOIT_MEAN_RENEAT';'la-rochelle-pallice'='LA_ROCHELLE-PALLICE'
            'la-trinite-sur-mer'='LA_TRINITE-SUR-MER';'laber-ildut-lanildut'='LANILDUT'
            'lacanau-large'='LACANAU_LARGE';'le-conquet'='LE_CONQUET';'le-croisic'='LE_CROISIC'
            'le-guilvinec'='LE_GUILVINEC';'le-havre'='LE_HAVRE';'le-havre-antifer'='ANTIFER'
            'le-logeo'='LE_LOGEO';'le-pouldu'='LE_POULDU';'le-pouliguen'='LE_POULIGUEN'
            'le-treport'='DIEPPE';'les-heaux-de-brehat'='LES_HEAUX-DE-BREHAT'
            'les-sables-d-olonne'='LES_SABLES-D_OLONNE';'lesconil'='LESCONIL'
            'locmariaquer'='LOCMARIAQUER';'locquemeau'='LOCQUEMEAU';'locquirec'='LOCQUIREC'
            'loctudy'='LOCTUDY';'lorient'='PORT-LOUIS_LOCMALO';'mimizan'='MIMIZAN'
            'morgat'='MORGAT';'noirmoutier-l-herbaudiere'='L_HERBAUDIERE'
            'omonville-la-rogue'='OMONVILLE-LA-ROGUE';'ouistreham'='OUISTREHAM'
            'paimpol'='BREHAT_MEN_JOLIGUET';'pauillac'='PAUILLAC';'penerf'='PENERF'
            'penfret-iles-de-glenan'='GLENAN_PENFRET';'penmarch-saint-guenole'='SAINT-GUENOLE'
            'perros-guirec'='PERROS-GUIREC_TRESTRAOU';'ploumanach'='PLOUMANACH'
            'pointe-d-agon'='LES_ARDENTES';'pointe-de-gatseau'='POINTE_DE_GATSEAU'
            'pointe-de-grave-port-bloc'='PORT-BLOC';'pointe-de-saint-gildas'='POINTE_DE_SAINT-GILDAS'
            'pornic'='PORNIC';'pornichet'='PORNICHET';'port-beni'='TREGUIER'
            'port-du-crouesty'='LE_CROUESTY';'port-en-bessin'='PORT-EN-BESSIN'
            'port-louis-locmalo'='PORT-LOUIS_LOCMALO';'port-manech'='PORT_MANECH'
            'port-navalo'='PORT-NAVALO';'portbail'='PORTBAIL';'portsall'='PORTSALL'
            'quiberon-port-haliguen'='PORT-HALIGUEN';'quiberon-port-maria'='PORT-MARIA'
            'richards'='RICHARD';'roscoff'='ILE_DE_BATZ';'royan'='ROYAN';'saint-cast'='SAINT-CAST'
            'saint-germain-sur-ay'='SAINT-GERMAIN-SUR-AY'
            'saint-gilles-croix-de-vie'='ST-GILLES-CROIX-DE-VIE';'saint-jean-de-luz'='SOCOA'
            'saint-malo'='SAINT-MALO';'saint-nazaire'='SAINT-NAZAIRE'
            'saint-quay-portrieux'='SAINT-QUAY-PORTRIEUX';'saint-vaast-la-hougue'='SAINT-VAAST-LA-HOUGUE'
            'saint-valery-en-caux'='SAINT-VALERY-EN-CAUX';'trebeurden'='TREBEURDEN'
            'treguier'='TREGUIER';'trehiguier'='TREHIGUIER';'trez-hir'='TREZ-HIR'
            'trouville-deauville'='DEAUVILLE';'vannes'='PASSAGE_SAINT-ARMEL'
            'vierville'='PORT-EN-BESSIN';'vieux-boucau'='VIEUX-BOUCAU';'wissant'='WISSANT'
        }
        $shomCode = $shomMap[$port1.SiteId]
        $shomUrl  = if ($shomCode) { "https://maree.shom.fr/harbor/${shomCode}/hlt/0" } else { '' }

        return [PSCustomObject]@{
            Extremes    = @($extremes)
            PortName    = $displayName
            RefNote     = $refNote
            Heights     = $curveHeights
            OffsetMin   = $offset
            PortSiteId  = $port1.SiteId
            PortDist    = [int][math]::Round($port1.Dist)
            Coefficient = $coeff
            ShomUrl     = $shomUrl
        }
    } catch {
        Write-Log "Tides API error: $_" -Level 'WARN'
        return $null
    }
}

# ─── Tide curve as an HTML table (no image, no SVG: works in every mail client) ───
# Heights: one height every 10 min from midnight (144 points). The curve is shifted
# by OffsetMin (local port). One column every 20 min; white top = high
# mer, orange = basse mer.
function Build-TideCurveHtml {
    param([double[]]$Heights, [int]$OffsetMin = 0, $Extremes = @(), [int]$MaxPx = 54, [int]$MinPx = 6)
    $n = @($Heights).Count
    if ($n -lt 48) { return '' }
    $cols = 72
    $vals = for ($j = 0; $j -lt $cols; $j++) {
        $idx = [math]::Min($n - 1, [math]::Max(0, ($j * 20 - $OffsetMin) / 10.0))
        $i0 = [int][math]::Floor($idx); $i1 = [math]::Min($n - 1, $i0 + 1); $f = $idx - $i0
        $Heights[$i0] * (1 - $f) + $Heights[$i1] * $f
    }
    $min = ($vals | Measure-Object -Minimum).Minimum; $max = ($vals | Measure-Object -Maximum).Maximum
    $span = [math]::Max(0.1, $max - $min)
    $mark = @{}
    foreach ($e in @($Extremes)) {
        if ($e.Time -match '^(\d+):(\d+)$') { $mark[[int][math]::Min($cols - 1, [math]::Round(([int]$Matches[1] * 60 + [int]$Matches[2]) / 20.0))] = $e.Type }
    }
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("<table width='100%' cellpadding='0' cellspacing='0' border='0' style='border-collapse:collapse;'><tr>")
    for ($j = 0; $j -lt $cols; $j++) {
        $h   = [int][math]::Round($MinPx + ($vals[$j] - $min) / $span * ($MaxPx - $MinPx))
        $cap = if ($mark.ContainsKey($j)) { if ($mark[$j] -eq 'HM') { '#ffffff' } else { '#ffcc80' } } else { '#4dd0e1' }
        $top = $MaxPx + 2 - $h
        [void]$sb.Append("<td valign='bottom' style='padding:0 0.5px;font-size:0;line-height:0;'><table width='100%' cellpadding='0' cellspacing='0' border='0'><tr><td height='$top' style='height:${top}px;font-size:0;line-height:0;'>&nbsp;</td></tr><tr><td height='2' bgcolor='$cap' style='height:2px;background:$cap;font-size:0;line-height:0;'>&nbsp;</td></tr><tr><td height='$($h - 2)' bgcolor='#0097a7' style='height:$($h - 2)px;background:#0097a7;font-size:0;line-height:0;'>&nbsp;</td></tr></table></td>")
    }
    [void]$sb.Append('</tr></table>')
    [void]$sb.Append("<table width='100%' cellpadding='0' cellspacing='0' border='0' style='border-collapse:collapse;'><tr><td width='25%' style='font-size:9px;color:#80cbc4;'>00h</td><td width='25%' style='font-size:9px;color:#80cbc4;'>06h</td><td width='25%' style='font-size:9px;color:#80cbc4;'>12h</td><td width='25%' style='font-size:9px;color:#80cbc4;'>18h</td></tr></table>")
    return $sb.ToString()
}

# ─── Tide coefficient level (colour + label of the header badge) ───────────────
function Get-TideCoeffLevel([int]$Coeff) {
    if ($Coeff -lt 45) { return [PSCustomObject]@{ Key = 'low';   Label = (Tr 'tide.level.low');   Bg = '#1565c0'; Border = '#90caf9' } }
    if ($Coeff -lt 70) { return [PSCustomObject]@{ Key = 'mid';   Label = (Tr 'tide.level.mid');   Bg = '#00838f'; Border = '#b2ebf2' } }
    if ($Coeff -lt 95) { return [PSCustomObject]@{ Key = 'high';  Label = (Tr 'tide.level.high');  Bg = '#ef6c00'; Border = '#ffcc80' } }
    return [PSCustomObject]@{ Key = 'xhigh'; Label = (Tr 'tide.level.xhigh'); Bg = '#c62828'; Border = '#ff8a80' }
}

# ─── Weather units (issue #4) ──────────────────────────────────────────────────
# Open-Meteo is always read in metric and the alert thresholds stay in °C, km/h and mm: only the
# display is converted. weather_units: metric | imperial | auto (default: from the country).
function Get-WeatherUnits {
    param([PSCustomObject]$Profile)
    $set = if ($Profile.PSObject.Properties['weather_units'] -and $Profile.weather_units) { "$($Profile.weather_units)".ToLowerInvariant() } else { '' }
    if ($set -in 'metric', 'imperial') { return $set }
    $cc = if ($Profile.PSObject.Properties['weather_country_code'] -and $Profile.weather_country_code) { "$($Profile.weather_country_code)".ToUpperInvariant() } else { '' }
    if ($cc -in 'US', 'LR', 'MM') { return 'imperial' }
    'metric'
}
# A metric value as shown to the reader: "18.1°C" / "65°F", "25.2 km/h" / "16 mph", "3.1 mm" / "0.12 in".
# -NoUnit: temperature with "°" only (low end of a range).
function Format-WeatherValue {
    param([ValidateSet('temp', 'wind', 'precip')][string]$Kind, [double]$Value, [string]$Units = 'metric', [switch]$NoUnit)
    $away = [MidpointRounding]::AwayFromZero
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    if ($Units -eq 'imperial') {
        switch ($Kind) {
            'temp'   { $v = [math]::Round($Value * 9 / 5 + 32, $away); $u = '°F' }
            'wind'   { $v = [math]::Round($Value * 0.621371, $away); $u = ' mph' }
            'precip' { $v = [math]::Round($Value / 25.4, 2, $away); $u = ' in' }
        }
    } else {
        $v = $Value
        $u = switch ($Kind) { 'temp' { '°C' } 'wind' { ' km/h' } 'precip' { ' mm' } }
    }
    $text = ([double]$v).ToString($inv)
    if ($NoUnit -and $Kind -eq 'temp') { return "$text°" }
    "$text$u"
}

# ─── Weather risk detection ────────────────────────────────────────────────────
function Get-WeatherRisks {
    param([PSCustomObject]$Weather, [string]$Units = 'metric')
    $risks = [System.Collections.Generic.List[string]]::new()
    if ($Weather.WeatherCode -in @(95, 96, 99)) { [void]$risks.Add((Tr 'risk.storm')) }
    if ($Weather.TempMax -ge 35)                { [void]$risks.Add((Tr 'risk.heat' (Format-WeatherValue temp $Weather.TempMax $Units))) }
    elseif ($Weather.TempMin -le -5)            { [void]$risks.Add((Tr 'risk.cold' (Format-WeatherValue temp $Weather.TempMin $Units))) }
    if ($Weather.WindMax -ge 80)                { [void]$risks.Add((Tr 'risk.wind_violent' (Format-WeatherValue wind $Weather.WindMax $Units))) }
    elseif ($Weather.WindMax -ge 50)            { [void]$risks.Add((Tr 'risk.wind_strong' (Format-WeatherValue wind $Weather.WindMax $Units))) }
    if ($Weather.PrecipSum -ge 30)              { [void]$risks.Add((Tr 'risk.rain' (Format-WeatherValue precip $Weather.PrecipSum $Units))) }
    if ($Weather.UvIndex -ge 8)                 { [void]$risks.Add((Tr 'risk.uv_very_high' $Weather.UvIndex)) }
    elseif ($Weather.UvIndex -ge 6)             { [void]$risks.Add((Tr 'risk.uv_high' $Weather.UvIndex)) }
    return $risks.ToArray()
}

# ─── E-mail-safe HTML of the daily info block ─────────────────────────────────
function Build-DailyInfoHtml {
    param(
        [string]$CityDisplay,
        [PSCustomObject]$Weather,
        [PSCustomObject]$MoonPhase,
        [string]$NameDay,
        [PSCustomObject]$TidesData,
        [string[]]$Risks,
        [bool]$ShowEphemeris,
        [bool]$ShowNameday,
        [bool]$EmbedInHeader = $false,
        [string]$Units = 'metric'
    )
    if (-not $Weather) { return [PSCustomObject]@{ IconCellHtml = ''; BodyHtml = '' } }

    $cd = Escape-Html $CityDisplay
    $sunriseDisp = try { ([datetime]::Parse($Weather.Sunrise)).ToString('HH:mm') } catch { '' }
    $sunsetDisp  = try { ([datetime]::Parse($Weather.Sunset)).ToString('HH:mm')  } catch { '' }

    # ── Icon cell (right-hand column of the title) ───────────────────────────
    $iconCell = [System.Text.StringBuilder]::new()
    [void]$iconCell.AppendLine("        <div style=`"font-size:80px;line-height:1;`">$($Weather.WeatherEmoji)</div>")
    [void]$iconCell.AppendLine("        <div style=`"font-size:11px;color:#b2ebf2;font-weight:bold;margin-top:4px;`">$(Escape-Html $Weather.WeatherLabel)</div>")

    # ── Data strip (4 columns) ───────────────────────────────────────────────
    $body = [System.Text.StringBuilder]::new()
    [void]$body.AppendLine('    <table width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;border-top:1px solid rgba(255,255,255,0.15);">')
    [void]$body.AppendLine('      <tr>')
    [void]$body.AppendLine('        <td class="d6-data" style="padding:10px 12px;text-align:center;vertical-align:middle;border-right:1px solid rgba(255,255,255,0.1);">')
    [void]$body.AppendLine('          <div style="font-size:20px;">🌡️</div>')
    [void]$body.AppendLine("          <div style=`"font-size:13px;font-weight:bold;color:#e0f7fa;margin-top:3px;`">$(Format-WeatherValue temp $Weather.TempMin $Units -NoUnit) / $(Format-WeatherValue temp $Weather.TempMax $Units)</div>")
    [void]$body.AppendLine("          <div style=`"font-size:10px;color:#80cbc4;`">$(Tr 'weather.temps')</div>")
    [void]$body.AppendLine('        </td>')
    [void]$body.AppendLine('        <td class="d6-data" style="padding:10px 12px;text-align:center;vertical-align:middle;border-right:1px solid rgba(255,255,255,0.1);">')
    [void]$body.AppendLine('          <div style="font-size:20px;">💨</div>')
    [void]$body.AppendLine("          <div style=`"font-size:13px;font-weight:bold;color:#e0f7fa;margin-top:3px;`">$(Format-WeatherValue wind $Weather.WindMax $Units)</div>")
    [void]$body.AppendLine("          <div style=`"font-size:10px;color:#80cbc4;`">$(Tr 'weather.wind')</div>")
    [void]$body.AppendLine('        </td>')
    [void]$body.AppendLine('        <td class="d6-data" style="padding:10px 12px;text-align:center;vertical-align:middle;border-right:1px solid rgba(255,255,255,0.1);">')
    [void]$body.AppendLine('          <div style="font-size:20px;">🌧️</div>')
    [void]$body.AppendLine("          <div style=`"font-size:13px;font-weight:bold;color:#e0f7fa;margin-top:3px;`">$(Format-WeatherValue precip $Weather.PrecipSum $Units)</div>")
    [void]$body.AppendLine("          <div style=`"font-size:10px;color:#80cbc4;`">$(Tr 'weather.precip')</div>")
    [void]$body.AppendLine('        </td>')
    [void]$body.AppendLine('        <td class="d6-data" style="padding:10px 12px;text-align:center;vertical-align:middle;">')
    [void]$body.AppendLine('          <div style="font-size:20px;">☀️</div>')
    [void]$body.AppendLine("          <div style=`"font-size:13px;font-weight:bold;color:#ffb74d;margin-top:3px;`">$($Weather.UvIndex)</div>")
    [void]$body.AppendLine("          <div style=`"font-size:10px;color:#80cbc4;`">$(Tr 'weather.uv')</div>")
    [void]$body.AppendLine('        </td>')
    [void]$body.AppendLine('      </tr>')
    [void]$body.AppendLine('    </table>')

    # ── Risks ────────────────────────────────────────────────────────────────
    if ($Risks -and $Risks.Count -gt 0) {
        $risksStr = Escape-Html ($Risks -join ' · ')
        [void]$body.AppendLine('    <div style="background:rgba(100,30,0,0.7);padding:4px 20px;border-top:1px solid rgba(255,150,0,0.3);">')
        [void]$body.AppendLine("      <span style=`"font-size:11px;color:#ffcc80;font-weight:bold;`">⚠️ $risksStr</span>")
        [void]$body.AppendLine('    </div>')
    }

    # ── Ephemeris + name day ─────────────────────────────────────────────────
    $ephemCells = [System.Collections.Generic.List[string]]::new()
    if ($ShowEphemeris -and $sunriseDisp) {
        [void]$ephemCells.Add("          <td class=`"ephem-cell`" style=`"text-align:center;padding:5px 8px;font-size:11px;color:#80cbc4;border-right:1px solid rgba(255,255,255,0.1);`">$(Tr 'ephem.sunrise')<br><strong style=`"color:#b2ebf2;`">$sunriseDisp</strong></td>")
        [void]$ephemCells.Add("          <td class=`"ephem-cell`" style=`"text-align:center;padding:5px 8px;font-size:11px;color:#80cbc4;border-right:1px solid rgba(255,255,255,0.1);`">$(Tr 'ephem.sunset')<br><strong style=`"color:#b2ebf2;`">$sunsetDisp</strong></td>")
    }
    if ($ShowEphemeris -and $MoonPhase) {
        $moonEsc = Escape-Html $MoonPhase.Label
        [void]$ephemCells.Add("          <td class=`"ephem-cell`" style=`"text-align:center;padding:5px 8px;font-size:11px;color:#80cbc4;border-right:1px solid rgba(255,255,255,0.1);`">$($MoonPhase.Emoji) $(Tr 'ephem.moon')<br><strong style=`"color:#b2ebf2;`">$moonEsc</strong> ($(Tr 'ephem.moon_age' $MoonPhase.AgeDays))</td>")
    }
    if ($ShowNameday -and $NameDay) {
        $ndEsc = Escape-Html $NameDay
        [void]$ephemCells.Add("          <td class=`"fete-cell`" style=`"text-align:center;padding:5px 8px;font-size:11px;color:#80cbc4;`">$(Tr 'ephem.nameday')<br><strong style=`"color:#b2ebf2;`">$ndEsc</strong></td>")
    }
    if ($ephemCells.Count -gt 0) {
        [void]$body.AppendLine('    <table width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;border-top:1px solid rgba(255,255,255,0.1);">')
        [void]$body.AppendLine('      <tr>')
        foreach ($cell in $ephemCells) { [void]$body.AppendLine($cell) }
        [void]$body.AppendLine('      </tr>')
        [void]$body.AppendLine('    </table>')
    }

    # ── Tides (cells + source strip + curve link) ────────────────────────────
    if ($TidesData -and $TidesData.Extremes -and $TidesData.Extremes.Count -gt 0) {
        $portDisp   = Escape-Html $TidesData.PortName
        if ($TidesData.PSObject.Properties['RefNote'] -and $TidesData.RefNote) { $portDisp += " <span style='font-weight:normal;color:#80cbc4;'>($(Escape-Html $TidesData.RefNote))</span>" }
        $curveLink  = if ($TidesData.ShomUrl) { "<a href='$($TidesData.ShomUrl)' style='color:#4dd0e1;font-size:10px;text-decoration:none;float:right;padding-right:8px;' target='_blank'>$(Tr 'tide.shom_link')</a>" } else { '' }
        $hasCoeff   = [bool]$TidesData.Coefficient
        [void]$body.AppendLine('    <table width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;border-top:1px solid rgba(255,255,255,0.1);">')
        [void]$body.AppendLine('      <tr>')
        [void]$body.AppendLine("        <td style='background:rgba(0,131,143,0.25);padding:6px 20px;font-size:10px;color:#80cbc4;'>$(Tr 'tide.title') &middot; <strong style='color:#b2ebf2;'>$portDisp</strong>$curveLink</td>")
        if ($hasCoeff) {
            $lv   = Get-TideCoeffLevel -Coeff ([int]$TidesData.Coefficient)
            $size = if ([int]$TidesData.Coefficient -ge 100) { 17 } else { 20 }
            [void]$body.AppendLine("        <td rowspan='2' width='84' align='center' valign='middle' style='padding:6px 8px;'><div style='font-size:9px;color:#80cbc4;letter-spacing:1px;'>$(Tr 'tide.coeff')</div><table cellpadding='0' cellspacing='0' border='0' align='center' style='margin:2px auto;'><tr><td width='50' height='50' align='center' valign='middle' style='width:50px;height:50px;border-radius:25px;background:$($lv.Bg);border:2px solid $($lv.Border);color:#ffffff;font-size:${size}px;line-height:1;font-weight:800;white-space:nowrap;word-break:keep-all;-webkit-text-size-adjust:none;text-size-adjust:none;'><span style='white-space:nowrap;'>$($TidesData.Coefficient)</span></td></tr></table><div style='font-size:10px;font-weight:700;color:$($lv.Border);margin-top:3px;'>$($lv.Label)</div></td>")
        }
        [void]$body.AppendLine('      </tr>')
        [void]$body.AppendLine('      <tr><td>')
        if ($TidesData.PSObject.Properties['Heights'] -and $TidesData.Heights) {
            $curveOffset = if ($TidesData.PSObject.Properties['OffsetMin']) { [int]$TidesData.OffsetMin } else { 0 }
            $curveHtml = Build-TideCurveHtml -Heights ([double[]]$TidesData.Heights) -OffsetMin $curveOffset -Extremes $TidesData.Extremes
            if ($curveHtml) { [void]$body.AppendLine("        <div style='padding:8px 20px 2px;'>$curveHtml</div>") }
        }
        [void]$body.AppendLine('        <table width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;"><tr>')
        $exArr = $TidesData.Extremes
        for ($idx = 0; $idx -lt 4; $idx++) {
            $br = if ($idx -lt 3) { 'border-right:1px solid rgba(255,255,255,0.1);' } else { '' }
            if ($idx -lt $exArr.Count) {
                $e = $exArr[$idx]
                [void]$body.AppendLine("          <td style='text-align:center;padding:6px 8px;${br}width:25%;'><div style='font-size:14px;'>$($e.Icon)</div><div style='font-size:12px;font-weight:700;color:#e0f7fa;'>$($e.Time)</div><div style='font-size:9px;color:#80cbc4;'>$(Tr "tide.$($e.Type)") $($e.Height)</div></td>")
            } else {
                [void]$body.AppendLine("          <td style='width:25%;${br}'></td>")
            }
        }
        [void]$body.AppendLine('        </tr></table>')
        [void]$body.AppendLine('      </td></tr></table>')
    }

    return [PSCustomObject]@{
        IconCellHtml = $iconCell.ToString()
        BodyHtml     = $body.ToString()
    }
}

# ─── Orchestrator: builds and returns the HTML block (or "" when disabled) ───
function Build-DailyInfoBlock {
    param([PSCustomObject]$Profile)

    # Gate
    $enabled = $Profile.PSObject.Properties['weather_enabled'] -and $Profile.weather_enabled
    if (-not $enabled) { return '' }
    $city = if ($Profile.PSObject.Properties['weather_city'] -and $Profile.weather_city) {
        $Profile.weather_city.Trim() } else { '' }
    if (-not $city) { return '' }
    $cc = if ($Profile.PSObject.Properties['weather_country_code'] -and $Profile.weather_country_code) {
        $Profile.weather_country_code } else { 'FR' }

    # Geocoding
    $geo = Get-GeoCoordinates -City $city -CountryCode $cc
    if (-not $geo) { return '' }

    # Weather
    $weather = Get-OpenMeteoWeather -Lat $geo.Lat -Lon $geo.Lon
    if (-not $weather) { return '' }

    # Options
    $showEphemeris = -not ($Profile.PSObject.Properties['weather_ephemeris']) -or $Profile.weather_ephemeris
    $showNameday   = -not ($Profile.PSObject.Properties['weather_nameday'])   -or $Profile.weather_nameday
    $showTides     = $Profile.PSObject.Properties['weather_tides'] -and $Profile.weather_tides

    $moonPhase = if ($showEphemeris) { Get-MoonPhase } else { $null }
    $nameDay   = if ($showNameday -and $script:StringsLang -eq 'fr') { Get-NameDuJour } else { '' }

    $tidesData = $null
    if ($showTides) {
        $tidesCity = if ($Profile.PSObject.Properties['weather_tides_city'] -and $Profile.weather_tides_city) {
            $Profile.weather_tides_city.Trim() } else { '' }
        if ($tidesCity) {
            # Port set explicitly — geocode it separately
            $tidesGeo = Get-GeoCoordinates -City $tidesCity -CountryCode 'FR'
            $tidesLat = if ($tidesGeo) { $tidesGeo.Lat } else { $geo.Lat }
            $tidesLon = if ($tidesGeo) { $tidesGeo.Lon } else { $geo.Lon }
        } else {
            # Empty → automatic detection from the weather town (already geocoded)
            $tidesLat = $geo.Lat
            $tidesLon = $geo.Lon
        }
        $tidesOffset = if ($Profile.PSObject.Properties['weather_tides_offset_min']) { $Profile.weather_tides_offset_min } else { $null }
        $tidesData = Get-TidesData -Lat $tidesLat -Lon $tidesLon -City $tidesCity -OffsetMin $tidesOffset
    }

    $units = Get-WeatherUnits $Profile
    $risks = Get-WeatherRisks -Weather $weather -Units $units
    $cityDisplay = if ($geo.Region) { "$($geo.CityName), $($geo.Region)" } else { $geo.CityName }

    return Build-DailyInfoHtml -CityDisplay $cityDisplay -Weather $weather `
                               -MoonPhase $moonPhase -NameDay $nameDay `
                               -TidesData $tidesData -Risks $risks `
                               -ShowEphemeris $showEphemeris -ShowNameday $showNameday `
                               -EmbedInHeader $true -Units $units
}


# ─── Article index (keyMap + formatted text) — shared by passes 1 and 2 ──
function Build-ArticleIndex {
    param(
        [System.Collections.Specialized.OrderedDictionary]$ArticlesByCategory,
        [switch]$IncludeSourceDate,
        [hashtable]$Scores = $null,
        [switch]$MarkUnknownLanguage          # "LANGUAGE: ?" on items of unknown language (issue #11)
    )
    $sb  = [System.Text.StringBuilder]::new()
    $map = [ordered]@{}
    $n   = 0
    foreach ($cat in $ArticlesByCategory.Keys) {
        $arts = $ArticlesByCategory[$cat]
        if (-not $arts -or $arts.Count -eq 0) { continue }
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("### $((Get-CategoryMeta $cat).Label)")
        foreach ($a in $arts) {
            $n++
            $key      = if ($a.Link) { $a.Link } else { $a.Title }
            $shortKey = "C{0:D2}" -f $n
            $map[$shortKey] = $key
            [void]$sb.AppendLine("- $(Tr 'llm.idx.key'): $shortKey")
            [void]$sb.AppendLine("  $(Tr 'llm.idx.title'): $($a.Title)")
            if ($MarkUnknownLanguage -and -not ($a.PSObject.Properties['Language'] -and $a.Language)) {
                [void]$sb.AppendLine("  $(Tr 'llm.idx.language'): ?")
            }
            if ($a.PSObject.Properties['Candidates'] -and @($a.Candidates).Count -gt 1) {
                [void]$sb.AppendLine("  $(Tr 'llm.idx.categories'): $((@($a.Candidates) | ForEach-Object { (Get-CategoryMeta $_).Label }) -join ' | ')")
            }
            if ($Scores -and $Scores.ContainsKey($key)) {
                [void]$sb.AppendLine("  SCORE: $($Scores[$key])/10")
            }
            if ($IncludeSourceDate) {
                [void]$sb.AppendLine("  SOURCE: $($a.Feed) | DATE: $($a.Date.ToString((Tr 'date.short'), $script:Culture))")
            }
            if ($a.Summary) { [void]$sb.AppendLine("  $(Tr 'llm.idx.context'): $($a.Summary)") }
        }
    }
    return [PSCustomObject]@{ KeyMap = $map; Text = $sb.ToString(); Count = $n }
}

# ─── Per-user deduplication ────────────────────────────────────────────
function Get-UserSeenUrls([string]$UserPath) {
    $seen = [System.Collections.Generic.HashSet[string]]::new()
    $seenFile = "$UserPath/seen_articles.json"
    if (-not (Test-Path $seenFile)) { return $seen }
    try {
        $data = Get-Content $seenFile -Raw | ConvertFrom-Json
        $cutoff = (Get-Date).AddDays(-7)
        foreach ($e in $data) {
            if (-not [string]::IsNullOrWhiteSpace($e.date) -and [datetime]::Parse($e.date) -gt $cutoff) { [void]$seen.Add($e.url) }
        }
    } catch { Write-Log "Cannot read seen_articles: $_" -Level "WARN" }
    return $seen
}

function Save-UserSeenUrls([string]$UserPath, [System.Collections.Specialized.OrderedDictionary]$Articles) {
    $seenFile = "$UserPath/seen_articles.json"
    $today    = Get-Date -Format 'yyyy-MM-dd'
    $existing = @()
    if (Test-Path $seenFile) {
        try {
            $cutoff  = (Get-Date).AddDays(-7)
            $existing = @(Get-Content $seenFile -Raw | ConvertFrom-Json |
                Where-Object { [datetime]::Parse($_.date) -gt $cutoff })
        } catch { }
    }
    $newEntries = foreach ($cat in $Articles.Keys) {
        foreach ($a in $Articles[$cat]) {
            if ($a.Link) { [PSCustomObject]@{ url = $a.Link; date = $today } }
        }
    }
    @($existing) + @($newEntries) | ConvertTo-Json | Out-File $seenFile -Encoding UTF8
}

# ─── Fetch RSS/Atom ───────────────────────────────────────────────────────────
function Get-FeedItems {
    param([string]$Url, [string]$FeedName, [int]$HoursBack, [int]$MaxItems, [string]$FeedType = "RSS", [string]$Language = '')

    $items = [System.Collections.Generic.List[PSCustomObject]]::new()
    try {
        if ($FeedType -eq 'YouTube') {
            $yt = Get-YoutubeFeedContent -Url $Url -CacheDir $script:YtCacheDir -PreferHours $script:YtCachePreferHours -MaxHours $script:YtCacheMaxHours
            if ($null -eq $yt.Content) { throw $yt.Error }     # same error message as before (404…)
            if ($yt.Source -eq 'fallback') {
                Write-Log "[YouTube] ${FeedName}: feed unavailable ($($yt.Error)) — using a $([math]::Round($yt.AgeHours, 1)) h old cache" -Level "WARN"
            }
            [xml]$xml = $yt.Content
        } else {
            $resp = Invoke-WebRequest -Uri $Url -TimeoutSec 20 -UseBasicParsing `
                        -Headers @{ 'User-Agent' = 'Mozilla/5.0 Newsletter-Bot/1.0' }
            [xml]$xml = $resp.Content
        }

        $rssEntries  = $xml.SelectNodes("//channel/item")
        $atomEntries = $xml.SelectNodes("//*[local-name()='entry']")
        $entries = if ($rssEntries -and $rssEntries.Count -gt 0)   { $rssEntries }
                   elseif ($atomEntries -and $atomEntries.Count -gt 0) { $atomEntries }
                   else { @() }

        # Language of the items (issue #11): declared in feeds.json, else RSS <language> or Atom xml:lang
        $langNode = $xml.SelectSingleNode("//channel/*[local-name()='language']")
        $feedLang = if ($langNode) { $langNode.InnerText } elseif ($xml.DocumentElement) { $xml.DocumentElement.GetAttribute('xml:lang') } else { '' }
        $itemLang = Get-FeedLanguage -Declared $Language -FeedLanguage $feedLang

        $cutoff = (Get-Date).ToUniversalTime().AddHours(-$HoursBack)

        foreach ($entry in $entries) {
            if ($items.Count -ge $MaxItems) { break }

            $dateNode = $entry.SelectSingleNode(
                "*[local-name()='pubDate' or local-name()='updated' or local-name()='published' or local-name()='date']")
            $pubDate = [datetime]::UtcNow
            if ($dateNode -and $dateNode.InnerText) {
                try { $pubDate = [System.DateTimeOffset]::Parse($dateNode.InnerText).UtcDateTime } catch { }
            }
            if ($pubDate -lt $cutoff) { continue }

            $titleNode = $entry.SelectSingleNode("*[local-name()='title']")
            $title = if ($titleNode) { (Remove-HtmlTags $titleNode.InnerText).Trim() } else { "Sans titre" }

            $link = ""
            $linkNodes = $entry.SelectNodes("*[local-name()='link']")
            foreach ($ln in $linkNodes) {
                $href = $ln.GetAttribute("href")
                if ($href -match "^https?://") { $link = $href; break }
                if ($ln.InnerText -match "^https?://") { $link = $ln.InnerText.Trim(); break }
            }

            $descNode = $entry.SelectSingleNode(
                "*[local-name()='description' or local-name()='summary' or local-name()='content']")
            $desc = if ($descNode) { Remove-HtmlTags $descNode.InnerText } else { "" }
            if ($desc.Length -gt $script:DescMaxLen) { $desc = $desc.Substring(0, $script:DescMaxLen) + "…" }

            $items.Add([PSCustomObject]@{
                Feed    = $FeedName; FeedUrl = $Url; Title = $title; Link = $link
                Date    = $pubDate;  Summary = $desc
                IsVideo = ($link -match 'youtube\.com/(watch\?v=|shorts/)')
                Language = $itemLang
            })
        }
        $unit = if ($FeedType -eq "YouTube") { "video(s)" } else { "article(s)" }
        Write-Log "[$FeedType] ${FeedName}: $($items.Count) $unit"
    }
    catch { Write-Log "Fetch error [$FeedType] ${FeedName}: $($_.Exception.Message)" -Level "WARN" }

    return ,$items
}

# ─── Source languages (issue #11) ────────────────────────────────────────────
# Language code of a feed or of an answer: "fr-FR", "en_GB", "zh-Hans" → "fr", "en", "zh".
# "auto", an empty value or anything else → "" (unknown).
function ConvertTo-LanguageCode([string]$Value) {
    $v = "$Value".Trim().ToLowerInvariant()
    if ($v -match '^([a-z]{2,3})(?:[-_][a-z0-9]{2,8})*$') { return $Matches[1] }
    ''
}

# Language given to the items of a feed: the one declared in feeds.json, else the feed's own
# (RSS <language>, Atom xml:lang). "auto" leaves it unknown: the scoring pass names it per item.
function Get-FeedLanguage([string]$Declared, [string]$FeedLanguage) {
    if ("$Declared".Trim() -ieq 'auto') { return '' }
    $code = ConvertTo-LanguageCode $Declared
    if ($code) { return $code }
    ConvertTo-LanguageCode $FeedLanguage
}

# The reader's choice: source_languages (none = every language, no filter) and
# include_unknown_language (default true: an item whose language stays unknown is kept).
function Get-SourceLanguageFilter([PSCustomObject]$Profile) {
    $langs = @()
    if ($Profile.PSObject.Properties['source_languages'] -and $Profile.source_languages) {
        $langs = @(@($Profile.source_languages) | ForEach-Object { ConvertTo-LanguageCode $_ } | Where-Object { $_ } | Select-Object -Unique)
    }
    $include = $true
    if ($Profile.PSObject.Properties['include_unknown_language'] -and $null -ne $Profile.include_unknown_language) {
        $include = "$($Profile.include_unknown_language)" -notin @('False', 'false', '0', '')
    }
    [PSCustomObject]@{ Active = ($langs.Count -gt 0); Languages = $langs; IncludeUnknown = $include }
}

# Keeps the items in the reader's languages. Before scoring, only items of a known language are
# judged (unknown ones go to the scoring pass, which names their language). With -Final (after
# scoring), $Detected (item key → code) gives the language of the unknown ones; those still unknown
# are kept only when the reader includes them. Dropped: item, category, language ("?" unknown), stage.
function Select-ItemsByLanguage {
    param(
        [System.Collections.Specialized.OrderedDictionary]$ArticlesByCategory,
        [PSCustomObject]$Filter,
        [hashtable]$Detected = @{},
        [switch]$Final
    )
    if (-not $Filter -or -not $Filter.Active) {
        return [PSCustomObject]@{ Articles = $ArticlesByCategory; Dropped = @(); UnknownCount = 0 }
    }
    $stage   = if ($Final) { 'after' } else { 'before' }
    $result  = [System.Collections.Specialized.OrderedDictionary]::new()
    $dropped = [System.Collections.Generic.List[object]]::new()
    $unknown = 0
    foreach ($cat in $ArticlesByCategory.Keys) {
        $keep = [System.Collections.Generic.List[object]]::new()
        foreach ($a in @($ArticlesByCategory[$cat])) {
            if ($null -eq $a) { continue }
            $key  = if ($a.Link) { $a.Link } else { $a.Title }
            $lang = if ($a.PSObject.Properties['Language']) { "$($a.Language)" } else { '' }
            if (-not $lang -and $Final -and $Detected -and $Detected.ContainsKey($key)) { $lang = $Detected[$key] }
            if ($lang) {
                if ($lang -in $Filter.Languages) { $keep.Add($a) }
                else { $dropped.Add([PSCustomObject]@{ Item = $a; Category = $cat; Language = $lang; Stage = $stage }) }
                continue
            }
            if ($Final -and -not $Filter.IncludeUnknown) {
                $dropped.Add([PSCustomObject]@{ Item = $a; Category = $cat; Language = '?'; Stage = $stage })
                continue
            }
            $unknown++
            $keep.Add($a)
        }
        if ($keep.Count -gt 0) { $result[$cat] = @($keep) }
    }
    [PSCustomObject]@{ Articles = $result; Dropped = @($dropped); UnknownCount = $unknown }
}

# Reads the "languages" part of the scoring answer: short key → language code. Returns item key → code.
function Resolve-DetectedLanguages {
    param($Answer, [System.Collections.Specialized.OrderedDictionary]$KeyMap)
    $found = @{}
    if (-not $Answer) { return $found }
    foreach ($p in $Answer.PSObject.Properties) {
        if (-not $KeyMap.Contains($p.Name)) { continue }
        $code = ConvertTo-LanguageCode "$($p.Value)"
        if ($code) { $found[$KeyMap[$p.Name]] = $code }
    }
    $found
}

# ─── Filtering by the user's categories ──────────────────────────────────────
# ─── Duplicates across categories (issue #6) ───────────────────────────────────
# Identity of an item within one run: YouTube video id, or the URL without scheme, "www.",
# fragment, trailing slash and tracking parameters (utm_*, fbclid, gclid…).
function ConvertTo-NormalizedUrl([string]$Url) {
    if ([string]::IsNullOrWhiteSpace($Url)) { return '' }
    $u = $Url.Trim()
    if ($u -match '(?i)(?:youtube\.com/(?:watch\?(?:.*&)?v=|shorts/|embed/|live/)|youtu\.be/)([A-Za-z0-9_-]{11})') { return "youtube:$($Matches[1])" }
    $u = $u -replace '#.*$', ''
    $query = ''
    if ($u -match '^([^?]*)\?(.*)$') {
        $u = $Matches[1]
        $kept = @($Matches[2] -split '&' | Where-Object { $_ -and $_ -notmatch '(?i)^(utm_[^=]*|fbclid|gclid|mc_cid|mc_eid|ref|ref_src|cmpid|xtor)(=|$)' })
        if ($kept.Count -gt 0) { $query = '?' + ($kept -join '&') }
    }
    $u = $u -replace '(?i)^https?://', '' -replace '(?i)^www\.', ''
    $slash = $u.IndexOf('/')
    $hostPart = if ($slash -ge 0) { $u.Substring(0, $slash) } else { $u }
    $path     = if ($slash -ge 0) { $u.Substring($slash) } else { '' }
    $path = $path.TrimEnd('/')
    return $hostPart.ToLowerInvariant() + $path + $query
}

# Keeps each item once, in the first category where it appears (in the reader's order), and
# records every category it was found in as its candidates (property Candidates).
function Merge-DuplicateItems {
    param([System.Collections.Specialized.OrderedDictionary]$ArticlesByCategory)
    $byId   = @{}
    $result = [System.Collections.Specialized.OrderedDictionary]::new()
    $merged = 0
    foreach ($cat in $ArticlesByCategory.Keys) {
        $list = [System.Collections.Generic.List[object]]::new()
        foreach ($a in @($ArticlesByCategory[$cat])) {
            if ($null -eq $a) { continue }
            $id = ConvertTo-NormalizedUrl $a.Link
            if (-not $id) { $id = "title:" + "$($a.Title)".Trim().ToLowerInvariant() }
            if ($byId.ContainsKey($id)) {
                $first = $byId[$id]
                if ($cat -notin $first.Candidates) { $first.Candidates = @($first.Candidates) + $cat }
                $merged++
                continue
            }
            $copy = $a.PSObject.Copy()
            $copy | Add-Member -NotePropertyName Candidates -NotePropertyValue @($cat) -Force
            $byId[$id] = $copy
            $list.Add($copy)
        }
        $result[$cat] = @($list)
    }
    return [PSCustomObject]@{ Articles = $result; Merged = $merged }
}

# Moves each item with several candidate categories to the one chosen at scoring
# ($Chosen: item key → category name). An answer outside the candidates is ignored: the
# item stays in its first candidate. Category order is that of $ArticlesByCategory.
function Set-ChosenCategories {
    param(
        [System.Collections.Specialized.OrderedDictionary]$ArticlesByCategory,
        [hashtable]$Chosen
    )
    $target = [ordered]@{}
    foreach ($cat in $ArticlesByCategory.Keys) { $target[$cat] = [System.Collections.Generic.List[object]]::new() }
    foreach ($cat in $ArticlesByCategory.Keys) {
        foreach ($a in @($ArticlesByCategory[$cat])) {
            if ($null -eq $a) { continue }
            $key  = if ($a.Link) { $a.Link } else { $a.Title }
            $dest = $cat
            if ($Chosen -and $Chosen.ContainsKey($key) -and $a.PSObject.Properties['Candidates'] -and
                $Chosen[$key] -in @($a.Candidates)) { $dest = $Chosen[$key] }
            if (-not $target.Contains($dest)) { $target[$dest] = [System.Collections.Generic.List[object]]::new() }
            $target[$dest].Add($a)
        }
    }
    $result = [System.Collections.Specialized.OrderedDictionary]::new()
    foreach ($cat in $target.Keys) { if ($target[$cat].Count -gt 0) { $result[$cat] = @($target[$cat]) } }
    return $result
}

# Reads the "categories" part of the scoring answer: short key → category label or name.
# Keeps only answers that name one of the item's candidates; returns item key → category name.
function Resolve-ChosenCategories {
    param(
        $Answer,                                   # the "categories" object of the JSON answer
        [System.Collections.Specialized.OrderedDictionary]$KeyMap,
        [System.Collections.Specialized.OrderedDictionary]$ArticlesByCategory,
        [hashtable]$Labels = @{}                   # category name → label shown to the model
    )
    $chosen = @{}
    if (-not $Answer) { return $chosen }
    $byKey = @{}
    foreach ($cat in $ArticlesByCategory.Keys) {
        foreach ($a in @($ArticlesByCategory[$cat])) {
            $k = if ($a.Link) { $a.Link } else { $a.Title }
            if ($a.PSObject.Properties['Candidates'] -and @($a.Candidates).Count -gt 1) { $byKey[$k] = @($a.Candidates) }
        }
    }
    foreach ($p in $Answer.PSObject.Properties) {
        if (-not $KeyMap.Contains($p.Name)) { continue }
        $key = $KeyMap[$p.Name]
        if (-not $byKey.ContainsKey($key)) { continue }
        $said = "$($p.Value)".Trim()
        foreach ($cand in $byKey[$key]) {
            $label = if ($Labels.ContainsKey($cand)) { $Labels[$cand] } else { $cand }
            if ($said -ieq $cand -or $said -ieq $label) { $chosen[$key] = $cand; break }
        }
    }
    return $chosen
}

# Categories of the profile against feeds.json (issue #1): names the unknown ones (deleted category,
# feeds.json edited by hand) and says plainly why nothing is sent. $false: no newsletter for this reader.
function Test-ProfileCategories {
    param(
        [PSCustomObject]$Profile,
        [string[]]$KnownNames
    )
    $selected = @($Profile.categories | Where-Object { $_ })
    if ($selected.Count -eq 0) {
        Write-Log "No category selected in the profile — newsletter skipped" -Level "WARN" -UserName $Profile.name
        return $false
    }
    # Same matching as Get-UserArticles (-notin: case ignored)
    $unknown = @($selected | Where-Object { $_ -notin $KnownNames })
    if ($unknown.Count -gt 0) {
        Write-Log "Unknown categories ignored: $($unknown -join ', ')" -Level "WARN" -UserName $Profile.name
    }
    if ($unknown.Count -eq $selected.Count) {
        Write-Log "None of the categories of the profile exists in feeds.json — newsletter skipped" -Level "WARN" -UserName $Profile.name
        return $false
    }
    $true
}

function Get-UserArticles {
    param(
        [System.Collections.Specialized.OrderedDictionary]$AllArticles,
        [PSCustomObject]$Profile,
        [System.Collections.Generic.HashSet[string]]$SeenUrls
    )

    $unordered    = [System.Collections.Specialized.OrderedDictionary]::new()
    # A category is active ONLY when it is explicitly listed in the profile

    foreach ($catName in $AllArticles.Keys) {
        if (-not $Profile.categories -or $catName -notin $Profile.categories) { continue }

        # feed_overrides: filter by feed URL when a partial selection is set
        $enabledFeedUrls = $null
        if ($Profile.feed_overrides -and
            $Profile.feed_overrides.PSObject.Properties.Name -contains $catName) {
            $enabledFeedUrls = @($Profile.feed_overrides.$catName)
        }

        $catItems = $AllArticles[$catName]
        $filtered = @($catItems | Where-Object {
            (-not $_.Link -or ($null -eq $SeenUrls) -or -not $SeenUrls.Contains($_.Link)) -and
            (-not $enabledFeedUrls -or $_.FeedUrl -in $enabledFeedUrls)
        } | Sort-Object Date -Descending)

        $dupes = $catItems.Count - $filtered.Count
        if ($dupes -gt 0) { Write-Log "[$catName] $dupes duplicate(s) removed" -UserName $Profile.name }

        $unordered[$catName] = $filtered
        Write-Log "[$catName] → $($filtered.Count) articles" -UserName $Profile.name
    }

    $userArticles = [System.Collections.Specialized.OrderedDictionary]::new()
    $catOrder = if ($Profile.category_order) { @($Profile.category_order) } else { $null }
    if ($catOrder) {
        foreach ($catName in $catOrder) {
            if ($unordered.Contains($catName)) { $userArticles[$catName] = $unordered[$catName] }
        }
        foreach ($catName in $unordered.Keys) {
            if (-not $userArticles.Contains($catName)) { $userArticles[$catName] = $unordered[$catName] }
        }
    } else {
        $userArticles = $unordered
    }

    # The same item reached through several categories is kept once (issue #6)
    $dedup = Merge-DuplicateItems -ArticlesByCategory $userArticles
    if ($dedup.Merged -gt 0) { Write-Log "$($dedup.Merged) item(s) found in several categories: kept once, category chosen at scoring" -UserName $Profile.name }

    return $dedup.Articles
}

# ─── LLM call: JSON summaries ─────────────────────────────────
# ─── LLM abstraction: native Ollama, OpenRouter, or any OpenAI-compatible server ─────────────
function Invoke-LLMCall {
    param(
        [string]$Provider    = 'ollama',
        [string]$Model,
        [string]$Prompt,
        [double]$Temperature = 0.3,
        [object]$Think = $null,  # $false/$true: reasoning off/on (Ollama); $null: model default
        [int]$NumCtx = 0         # Ollama context window; 0 = model setting
    )
    if ($Provider -eq 'ollama') {
        $payload = [ordered]@{
            model   = $Model
            prompt  = $Prompt
            stream  = $false
            options = [ordered]@{ temperature = $Temperature; num_predict = -1 }
        }
        if ($NumCtx -gt 0) { $payload.options['num_ctx'] = $NumCtx }
        if ($script:OllamaNumThread -gt 0) { $payload.options['num_thread'] = $script:OllamaNumThread }
        if ($Think -is [bool]) { $payload['think'] = $Think }
        $body = $payload | ConvertTo-Json -Depth 4
        $resp = Invoke-RestMethod -Uri $script:OllamaUrl `
            -Method POST `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) `
            -ContentType 'application/json; charset=utf-8' `
            -TimeoutSec 0
        return $resp.response
    }
    elseif ($Provider -in 'openrouter', 'openai') {
        $headers = @{}
        if ($Provider -eq 'openrouter') {
            if (-not $script:OpenRouterApiKey) { throw "OPENROUTER_API_KEY missing from .env" }
            $baseUrl = $script:OpenRouterUrl
            $timeout = 300
            $headers['Authorization'] = "Bearer $script:OpenRouterApiKey"
            $headers['X-Title']       = 'Mosaic'
        } else {
            $baseUrl = $script:OpenAIBaseUrl
            $timeout = $script:OpenAITimeoutSec
            if ($script:OpenAIApiKey) { $headers['Authorization'] = "Bearer $script:OpenAIApiKey" }
        }
        $body = @{
            model       = $Model
            messages    = @(@{ role = 'user'; content = $Prompt })
            temperature = $Temperature
        } | ConvertTo-Json -Depth 5
        $resp = Invoke-RestMethod -Uri "$baseUrl/chat/completions" `
            -Method POST `
            -Headers $headers `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) `
            -ContentType 'application/json; charset=utf-8' `
            -TimeoutSec $timeout
        return $resp.choices[0].message.content
    }
    else {
        throw "Unknown LLM provider: '$Provider' (expected 'ollama', 'openai' or 'openrouter')"
    }
}

# ─── Model variants of a profile: one newsletter per variant ──────────────────
function Get-ModelVariants {
    param($Profile)
    # Priority: (1) per-user model override, (2) compare_variants (any list, set by hand), (3) global default
    # Override: or_provider (openrouter|openai), or_*_model, or_enabled, or_mode
    #   replace (default) = the override models INSTEAD of the global ones (1 newsletter)
    #   compare           = global models AND override models (2 newsletters, for comparison)
    $orProvider = if ($Profile.PSObject.Properties['or_provider'] -and $Profile.or_provider -in 'openrouter', 'openai') { $Profile.or_provider } else { 'openrouter' }
    $orMode     = if ($Profile.PSObject.Properties['or_mode'] -and $Profile.or_mode -eq 'compare') { 'compare' } else { 'replace' }
    $orScoringModel = if ($Profile.PSObject.Properties['or_scoring_model'] -and $Profile.or_scoring_model) { $Profile.or_scoring_model } else { '' }
    $orResumesModel = if ($Profile.PSObject.Properties['or_resumes_model'] -and $Profile.or_resumes_model) { $Profile.or_resumes_model } elseif ($orScoringModel) { $orScoringModel } else { '' }
    $orEnabled      = if ($Profile.PSObject.Properties['or_enabled'] -and $Profile.or_enabled) { [bool]$Profile.or_enabled } else { $false }

    $localScoringModel  = if ($Profile.PSObject.Properties['model_scoring'] -and $Profile.model_scoring) { $Profile.model_scoring } else { $script:OllamaModelScoring }
    $localResumesModel  = if ($Profile.PSObject.Properties['model_resumes'] -and $Profile.model_resumes) { $Profile.model_resumes } else { $script:OllamaModelResumes }

    if ($orScoringModel -and $orEnabled -and $orMode -eq 'replace') {
        # Override models instead of the global ones (one newsletter)
        @([PSCustomObject]@{
            Name            = 'default'
            ScoringProvider = $orProvider
            ScoringModel    = $orScoringModel
            ResumesProvider = $orProvider
            ResumesModel    = $orResumesModel
        })
    } elseif ($orScoringModel -and $orEnabled) {
        # Comparison: global models AND override models (2 newsletters)
        $orVariant = [PSCustomObject]@{
            Name            = $orProvider
            ScoringProvider = $orProvider
            ScoringModel    = $orScoringModel
            ResumesProvider = $orProvider
            ResumesModel    = $orResumesModel
        }
        $localVariant = [PSCustomObject]@{
            Name            = 'local'
            ScoringProvider = $script:DefaultScoringProvider
            ScoringModel    = $localScoringModel
            ResumesProvider = $script:DefaultResumesProvider
            ResumesModel    = $localResumesModel
        }
        @($orVariant, $localVariant)
    } elseif ($Profile.PSObject.Properties['compare_variants'] -and $Profile.compare_variants) {
        # compare_variants: one newsletter per listed provider/model pair (advanced, profile.json only)
        @($Profile.compare_variants | ForEach-Object {
            [PSCustomObject]@{
                Name            = if ($_.PSObject.Properties['name']             -and $_.name)             { $_.name }             else { 'default' }
                ScoringProvider = if ($_.PSObject.Properties['scoring_provider'] -and $_.scoring_provider) { $_.scoring_provider } else { 'ollama' }
                ScoringModel    = if ($_.PSObject.Properties['scoring_model']    -and $_.scoring_model)    { $_.scoring_model }    else { $script:OllamaModelScoring }
                ResumesProvider = if ($_.PSObject.Properties['resumes_provider'] -and $_.resumes_provider) { $_.resumes_provider } else { 'ollama' }
                ResumesModel    = if ($_.PSObject.Properties['resumes_model']    -and $_.resumes_model)    { $_.resumes_model }    else { $script:OllamaModelResumes }
            }
        })
    } else {
        @([PSCustomObject]@{
            Name            = 'default'
            ScoringProvider = $script:DefaultScoringProvider
            ScoringModel    = $localScoringModel
            ResumesProvider = $script:DefaultResumesProvider
            ResumesModel    = $localResumesModel
        })
    }
}

function Invoke-OllamaResumes {
    param(
        [System.Collections.Specialized.OrderedDictionary]$ArticlesByCategory,
        [string]$PromptTemplate,
        [PSCustomObject]$Profile,
        [hashtable]$Scores = $null,  # pass 1 scores, injected as metadata
        [string]$OverrideProvider = 'ollama',
        [string]$OverrideModel    = '',
        [switch]$NoTargetedRetry   # internal: a targeted retry is running, do not start another one
    )

    # Batching: too many articles are split into batches to avoid retries
    $totalArticles = ($ArticlesByCategory.Values | ForEach-Object { $_.Count } | Measure-Object -Sum).Sum
    if ($totalArticles -gt $script:ResumeBatchSize -and -not $script:MockAI.IsPresent) {
        Write-Log "Summary batching: $totalArticles articles -> batches of $($script:ResumeBatchSize)" -UserName $Profile.name
        $mergedResumes = @{}
        $mergedRetenir = [System.Collections.Generic.List[string]]::new()
        $buffer        = [ordered]@{}
        $bufferCount   = 0

        foreach ($cat in @($ArticlesByCategory.Keys)) {
            foreach ($art in @($ArticlesByCategory[$cat])) {
                if (-not $buffer.Contains($cat)) { $buffer[$cat] = [System.Collections.Generic.List[object]]::new() }
                $buffer[$cat].Add($art)
                $bufferCount++
                if ($bufferCount -ge $script:ResumeBatchSize) {
                    $batchDict = [ordered]@{}
                    foreach ($bk in $buffer.Keys) { $batchDict[$bk] = @($buffer[$bk]) }
                    $br = Invoke-OllamaResumes -ArticlesByCategory $batchDict -PromptTemplate $PromptTemplate `
                        -Profile $Profile -Scores $Scores -OverrideProvider $OverrideProvider -OverrideModel $OverrideModel
                    foreach ($kv in $br.ResumesMap.GetEnumerator()) { $mergedResumes[$kv.Key] = $kv.Value }
                    foreach ($r in $br.ARetenir) { [void]$mergedRetenir.Add($r) }
                    $buffer = [ordered]@{}; $bufferCount = 0
                }
            }
        }
        if ($bufferCount -gt 0) {
            $batchDict = [ordered]@{}
            foreach ($bk in $buffer.Keys) { $batchDict[$bk] = @($buffer[$bk]) }
            $br = Invoke-OllamaResumes -ArticlesByCategory $batchDict -PromptTemplate $PromptTemplate `
                -Profile $Profile -Scores $Scores -OverrideProvider $OverrideProvider -OverrideModel $OverrideModel
            foreach ($kv in $br.ResumesMap.GetEnumerator()) { $mergedResumes[$kv.Key] = $kv.Value }
            foreach ($r in $br.ARetenir) { [void]$mergedRetenir.Add($r) }
        }
        Write-Log "Batching done -- $($mergedResumes.Count) summaries merged" -UserName $Profile.name
        return [PSCustomObject]@{ ARetenir = @(); ResumesMap = $mergedResumes }
    }

    # MockAI: instant answer without any LLM call
    if ($script:MockAI.IsPresent) {
        $mockMap = @{}
        foreach ($cat in $ArticlesByCategory.Keys) {
            foreach ($a in @($ArticlesByCategory[$cat])) {
                $key = if ($a.Link) { $a.Link } else { $a.Title }
                $mockMap[$key] = Tr 'llm.mock_summary'
            }
        }
        Write-Log "MockAI — simulated summaries ($($mockMap.Count) articles)" -UserName $Profile.name
        return [PSCustomObject]@{
            ARetenir   = @((Tr 'llm.mock_highlight.1'), (Tr 'llm.mock_highlight.2'), (Tr 'llm.mock_highlight.3'))
            ResumesMap = $mockMap
        }
    }

    $effectiveModel    = if ($OverrideModel) { $OverrideModel } elseif ($Profile.PSObject.Properties['model_resumes'] -and $Profile.model_resumes) { $Profile.model_resumes } else { $script:OllamaModelResumes }
    $effectiveProvider = $OverrideProvider
    $idx          = Build-ArticleIndex -ArticlesByCategory $ArticlesByCategory -IncludeSourceDate -Scores $Scores
    $keyMap       = $idx.KeyMap
    $articleCount = $idx.Count

    $prompt = $PromptTemplate
    $prompt = $prompt.Replace('{{ARTICLE_COUNT}}', [string]$articleCount)
    $lang    = Get-LanguageName $Profile.language
    # Inject scoring guidance when scores are available
    $articlesBlock = $idx.Text
    if ($Scores) {
        $scoringNote = (Tr 'llm.score_rule') + "`n`n"
        $articlesBlock = $scoringNote + $articlesBlock
    }
    $prompt = $prompt.Replace('{{ARTICLES}}',      $articlesBlock)
    $prompt = $prompt.Replace('{{MAX_PER_CAT}}',   [string]$Profile.max_per_cat)
    $prompt = $prompt.Replace('{{USER_NAME}}',     $Profile.name)
    $prompt = $prompt.Replace('{{LANGUAGE}}',      $lang)

    $maxAttempts          = 3
    $missingKeysFromPrev  = @()  # Cnn keys missing from the previous attempt

    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        # Prompt of this attempt (progressively reinforced)
        $effectivePrompt = $prompt
        if ($missingKeysFromPrev.Count -gt 0) {
            $effectivePrompt += "`n`n" + (Tr 'llm.retry_missing' ($missingKeysFromPrev -join ', ') $articleCount)
        }
        if ($attempt -eq 3) {
            $effectivePrompt += "`n`n" + (Tr 'llm.retry_json')
        }
        $effectiveTemp = if ($attempt -eq 3 -or $missingKeysFromPrev.Count -gt 0) { 0.1 } else { 0.3 }
        Write-Log "LLM summaries call ($effectiveProvider/$effectiveModel, $articleCount articles, attempt $attempt/$maxAttempts)..." -UserName $Profile.name
        $rawOrig = (Invoke-LLMCall -Provider $effectiveProvider -Model $effectiveModel -Prompt $effectivePrompt -Temperature $effectiveTemp -Think (Get-EffectiveThink $Profile 'think_resumes' $script:OllamaThinkResumes) -NumCtx $script:OllamaNumCtxResumes).Trim()
        Write-Log "DEBUG summaries — raw LLM answer ($($rawOrig.Length) chars):`n$rawOrig" -Level "DEBUG" -UserName $Profile.name
        $raw = $rawOrig
        $raw = $raw -replace '(?s)^```json\s*', '' -replace '(?s)^```\s*', '' -replace '(?s)\s*```$', ''
        # Keep only the JSON block between { } (ignores text before/after)
        if ($raw -match '(?s)(\{.*\})') { $raw = $Matches[1] }
        # Remove JS-style comments
        $raw = $raw -replace '(?m)//[^\n]*', ''
        # Remove non-JSON control characters (U+0000-U+001F except \t \n \r)
        $raw = $raw -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]', ''
        Write-Log "LLM OK — $($raw.Length) chars of JSON" -UserName $Profile.name

        try {
            $result    = $raw | ConvertFrom-Json
            $resumesHt = @{}
            $providedShortKeys = @()
            if ($result.resumes) {
                $result.resumes.PSObject.Properties | ForEach-Object {
                    $providedShortKeys += $_.Name
                    $matched = $keyMap.Contains($_.Name)
                    $originalKey = if ($matched) { $keyMap[$_.Name] } else { $_.Name }
                    $resumesHt[$originalKey] = $_.Value
                }
            }
            Write-Log "DEBUG summaries — ResumesMap parsed ($($resumesHt.Count) entries)" -Level "DEBUG" -UserName $Profile.name

            # ── VALIDATION: every article must have a summary ─────────────────────
            $expectedKeys     = @($keyMap.Keys)  # C01, C02, ...
            $missingShortKeys = @($expectedKeys | Where-Object { $_ -notin $providedShortKeys })

            # Targeted retry: when the model answered for part of the articles only, ask again for the missing
            # articles alone (a short call) instead of sending the whole batch again. When no summary is usable
            # (e.g. "resumes" wrapper forgotten), fall back to the full retry below.
            if ($missingShortKeys.Count -gt 0 -and $missingShortKeys.Count -lt $expectedKeys.Count -and -not $NoTargetedRetry) {
                $missingOriginal = @($missingShortKeys | ForEach-Object { $keyMap[$_] })
                Write-Log "Missing summaries: $($missingShortKeys.Count)/$articleCount keys ($($missingShortKeys -join ',')) — targeted retry on these articles only" -Level "WARN" -UserName $Profile.name
                $subDict = [ordered]@{}
                foreach ($cat in $ArticlesByCategory.Keys) {
                    $picked = @($ArticlesByCategory[$cat] | Where-Object { $ak = if ($_.Link) { $_.Link } else { $_.Title }; $missingOriginal -contains $ak })
                    if ($picked.Count -gt 0) { $subDict[$cat] = $picked }
                }
                $sub = Invoke-OllamaResumes -ArticlesByCategory $subDict -PromptTemplate $PromptTemplate -Profile $Profile `
                    -Scores $Scores -OverrideProvider $OverrideProvider -OverrideModel $OverrideModel -NoTargetedRetry
                foreach ($kv in $sub.ResumesMap.GetEnumerator()) {
                    if ($kv.Value) { $resumesHt[$kv.Key] = $kv.Value }
                }
                $stillMissing = @($missingOriginal | Where-Object { -not $resumesHt.ContainsKey($_) -or -not $resumesHt[$_] })
                if ($stillMissing.Count -gt 0) {
                    Write-Log "Summaries still missing after the targeted retry: $($stillMissing.Count) article(s) — title only" -Level "WARN" -UserName $Profile.name
                }
                Write-Log "Summaries received: $($resumesHt.Count)/$articleCount" -UserName $Profile.name
                return [PSCustomObject]@{
                    ARetenir   = @()
                    ResumesMap = $resumesHt
                }
            }
            if ($missingShortKeys.Count -gt 0 -and $attempt -lt $maxAttempts) {
                Write-Log "Missing summaries: $($missingShortKeys.Count)/$articleCount keys ($($missingShortKeys -join ',')) — retrying with a reinforced prompt" -Level "WARN" -UserName $Profile.name
                $missingKeysFromPrev = $missingShortKeys
                continue
            }
            if ($missingShortKeys.Count -gt 0) {
                Write-Log "Summaries still missing after $maxAttempts attempts: $($missingShortKeys -join ',')" -Level "WARN" -UserName $Profile.name
            }
            Write-Log "Summaries received: $($resumesHt.Count)/$articleCount" -UserName $Profile.name

            return [PSCustomObject]@{
                ARetenir   = @()
                ResumesMap = $resumesHt
            }
        } catch {
            $missingKeysFromPrev = @()  # reset: parsing failure, not a missing-keys case
            if ($attempt -lt $maxAttempts) {
                Write-Log "Invalid summaries JSON (attempt $attempt/$maxAttempts): $_ — retrying..." -Level "WARN" -UserName $Profile.name
                Write-Log "Raw JSON (500c): $($raw.Substring(0, [Math]::Min(500, $raw.Length)))" -Level "DEBUG" -UserName $Profile.name
            } else {
                Write-Log "Summaries JSON parsing error after $maxAttempts attempts: $_ — falling back to titles only" -Level "WARN" -UserName $Profile.name
                Write-Log "Raw JSON (500c): $($raw.Substring(0, [Math]::Min(500, $raw.Length)))" -Level "DEBUG" -UserName $Profile.name
            }
        }
    }

    # Fallback: reached only when every attempt failed (invalid JSON)
    # Returns a map with every input article and no summary.
    $fallbackMap = @{}
    foreach ($cat in $ArticlesByCategory.Keys) {
        foreach ($a in @($ArticlesByCategory[$cat])) {
            $key = if ($a.Link) { $a.Link } else { $a.Title }
            $fallbackMap[$key] = ""
        }
    }
    return [PSCustomObject]@{
        ARetenir   = @()
        ResumesMap = $fallbackMap
    }
}

# ─── Algorithmic pick of the top articles for the highlights ────────────────────────────
function Get-ARetenirArticles {
    param(
        [System.Collections.Specialized.OrderedDictionary]$FilteredArticles,
        [hashtable]$Scores,
        [int]$Max = 3
    )
    $bestPerCat = [System.Collections.Generic.List[PSCustomObject]]::new()
    foreach ($cat in $FilteredArticles.Keys) {
        $bestScore = -1
        $best = $null
        foreach ($a in @($FilteredArticles[$cat])) {
            if ($a.Link -match 'youtube\.com|youtu\.be') { continue }
            $key   = if ($a.Link) { $a.Link } else { $a.Title }
            $score = if ($Scores -and $Scores.ContainsKey($key)) { [int]$Scores[$key] } else { 0 }
            if ($score -gt $bestScore) { $bestScore = $score; $best = [PSCustomObject]@{ Article = $a; Category = $cat; Score = $score; Key = $key } }
        }
        if ($best -and $best.Score -ge 7) { $bestPerCat.Add($best) }
    }
    return @($bestPerCat | Sort-Object Score -Descending | Select-Object -First ([math]::Max(1, $Max)))
}


# ─── Targeted LLM call: key takeaways of the top articles ─────────────────────
function Invoke-OllamaFaitsMarquants {
    param(
        [object[]]$TopArticles,
        [hashtable]$ResumesMap,
        [PSCustomObject]$Profile,
        [string]$OverrideProvider = 'ollama',
        [string]$OverrideModel    = ''
    )
    if (-not $TopArticles -or $TopArticles.Count -eq 0) { return @() }
    $lang  = Get-LanguageName $Profile.language
    $count = $TopArticles.Count
    $articlesText = ""
    for ($i = 0; $i -lt $count; $i++) {
        $a      = $TopArticles[$i]
        $resume = if ($ResumesMap -and $ResumesMap.ContainsKey($a.Key)) { $ResumesMap[$a.Key] } else { $a.Article.Title }
        $articlesText += (Tr 'llm.highlight_line' ($i + 1) (Get-CategoryMeta $a.Category).Label $resume) + "`n"
    }
    $templateFile = Get-PromptPath -BaseDir $script:BaseDir -Lang $Profile.language -Name 'highlights.txt'
    if (-not (Test-Path $templateFile)) { throw "Highlights prompt missing: $templateFile" }
    $prompt = (Get-Content $templateFile -Raw -Encoding UTF8).Replace('{{COUNT}}', [string]$count).Replace('{{LANGUAGE}}', $lang).Replace('{{ARTICLES}}', $articlesText)
    $effectiveProvider = if ($OverrideProvider) { $OverrideProvider } else { $script:DefaultProvider }
    $effectiveModel    = if ($OverrideModel)    { $OverrideModel }    else { $script:DefaultModel }
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        try {
            Write-Log "Highlights ($effectiveProvider/$effectiveModel, $count articles, attempt $attempt/2)..." -UserName $Profile.name
            $raw = (Invoke-LLMCall -Provider $effectiveProvider -Model $effectiveModel -Prompt $prompt -Temperature 0.4 -Think (Get-EffectiveThink $Profile 'think_resumes' $script:OllamaThinkResumes) -NumCtx $script:OllamaNumCtxResumes).Trim()
            $raw = $raw -replace '(?s)^```json\s*', '' -replace '(?s)^```\s*', '' -replace '(?s)\s*```$', ''
            if ($raw -match '(?s)(\{.*\})') { $raw = $Matches[1] }
            $raw = $raw -replace '(?m)//[^\n]*', ''
            $raw = $raw -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]', ''
            $result = $raw | ConvertFrom-Json
            $faits  = @($result.faits | Where-Object { $_ })
            if ($faits.Count -gt 0) {
                Write-Log "Highlights generated: $($faits.Count)" -UserName $Profile.name
                return $faits
            }
        } catch {
            Write-Log "Highlights error, attempt $attempt/2: $_" -Level "WARN" -UserName $Profile.name
        }
    }
    Write-Log "Highlights: empty fallback" -Level "WARN" -UserName $Profile.name
    return @()
}

# ─── Markdown scoring report ────────────────────────────────────────────
function Save-ScoringReport {
    param(
        [string]$UserPath,
        [PSCustomObject]$Profile,
        [System.Collections.Specialized.OrderedDictionary]$UserArticles,
        [hashtable]$Scores,
        [hashtable]$ResumesMap,
        [System.Collections.Specialized.OrderedDictionary]$TopVideos,
        [string]$Timestamp,
        [hashtable]$ChosenCategories = @{},
        [object[]]$LanguageDropped = @(),         # items dropped by source language (issue #11)
        [int]$UnknownLanguageKept = 0
    )
    # "found in A, B → B" for an item reached through several categories (issue #6)
    $catNote = {
        param($a, $key)
        if (-not $a.PSObject.Properties['Candidates'] -or @($a.Candidates).Count -lt 2) { return '' }
        $dest = if ($ChosenCategories.ContainsKey($key)) { $ChosenCategories[$key] } else { @($a.Candidates)[0] }
        " _(found in $(@($a.Candidates) -join ', ') → $dest)_"
    }

    $reportsDir = Join-Path $UserPath "reports"
    if (-not (Test-Path $reportsDir)) { New-Item -ItemType Directory -Path $reportsDir -Force | Out-Null }

    $threshold = ($null -ne $Profile.score_threshold) ? [int]$Profile.score_threshold : $script:DefaultScoreThreshold

    # Counts
    $totalArts = 0; $retenuArts = 0; $totalVids = 0; $retenuVids = 0
    foreach ($cat in $UserArticles.Keys) {
        foreach ($a in @($UserArticles[$cat])) {
            $key = if ($a.Link) { $a.Link } else { $a.Title }
            if ($a.IsVideo) {
                $totalVids++
                if ($TopVideos) {
                    foreach ($catV in $TopVideos.Values) {
                        if (@($catV) | Where-Object { $(if ($_.Link) { $_.Link } else { $_.Title }) -eq $key }) { $retenuVids++; break }
                    }
                }
            } else {
                $totalArts++
                if ($ResumesMap -and $ResumesMap.ContainsKey($key)) { $retenuArts++ }
            }
        }
    }

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine("# Generation report — $($Profile.name) — $Timestamp")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("| | |")
    [void]$sb.AppendLine("|---|---|")
    [void]$sb.AppendLine("| **Scoring model** | ``$($script:OllamaModelScoring)`` |")
    [void]$sb.AppendLine("| **Score threshold** | $threshold / 10 |")
    [void]$sb.AppendLine("| **Articles kept** | $retenuArts / $totalArts |")
    if ($totalVids -gt 0) {
        [void]$sb.AppendLine("| **Videos selected** | $retenuVids / $totalVids |")
    }
    $langLabel = { param($l) if ($l -eq '?') { 'unknown' } else { $l } }
    if ($LanguageDropped.Count -gt 0) {
        $byLang = [ordered]@{}
        foreach ($d in $LanguageDropped) { $l = & $langLabel $d.Language; $byLang[$l] = 1 + [int]$byLang[$l] }
        [void]$sb.AppendLine("| **Dropped (source language)** | $($LanguageDropped.Count): $(($byLang.Keys | ForEach-Object { "$_ $($byLang[$_])" }) -join ', ') |")
    }
    if ($UnknownLanguageKept -gt 0) {
        [void]$sb.AppendLine("| **Unknown language, kept** | $UnknownLanguageKept |")
    }
    [void]$sb.AppendLine("")

    # Articles by category
    [void]$sb.AppendLine("---")
    [void]$sb.AppendLine("")
    foreach ($catName in $UserArticles.Keys) {
        $catArts  = @($UserArticles[$catName] | Where-Object { -not $_.IsVideo })
        $catVids  = @($UserArticles[$catName] | Where-Object { $_.IsVideo })
        if ($catArts.Count -eq 0 -and $catVids.Count -eq 0) { continue }

        if ($catArts.Count -gt 0) {
            $catRetenu = ($catArts | Where-Object {
                $key = if ($_.Link) { $_.Link } else { $_.Title }
                $ResumesMap -and $ResumesMap.ContainsKey($key)
            }).Count
            [void]$sb.AppendLine("## $catName ($catRetenu / $($catArts.Count) kept)")
            [void]$sb.AppendLine("")
            [void]$sb.AppendLine("| Title | Source | Score | Status |")
            [void]$sb.AppendLine("|-------|--------|:-----:|:------:|")
            foreach ($a in $catArts) {
                $key      = if ($a.Link) { $a.Link } else { $a.Title }
                $scoreStr = if ($Scores -and $Scores.ContainsKey($key)) { "$($Scores[$key])/10" } else { "—" }
                $retained = if ($ResumesMap -and $ResumesMap.ContainsKey($key)) { "✅" } else { "❌" }
                $titleMd  = $a.Title -replace '\|', '｜' -replace '\[', '﹇' -replace '\]', '﹈'
                $titleStr = if ($a.Link) { "[$titleMd]($($a.Link))" } else { $titleMd }
                $feedStr  = $a.Feed -replace '\|', '｜'
                [void]$sb.AppendLine("| $titleStr$(& $catNote $a $key) | $feedStr | $scoreStr | $retained |")
            }
            [void]$sb.AppendLine("")

            # Summaries of the kept articles
            $resumesRetenu = @($catArts | Where-Object {
                $key = if ($_.Link) { $_.Link } else { $_.Title }
                $ResumesMap -and $ResumesMap.ContainsKey($key) -and $ResumesMap[$key]
            })
            if ($resumesRetenu.Count -gt 0) {
                [void]$sb.AppendLine("**Summaries:**")
                [void]$sb.AppendLine("")
                foreach ($a in $resumesRetenu) {
                    $key    = if ($a.Link) { $a.Link } else { $a.Title }
                    $resume = $ResumesMap[$key]
                    $titleMd = $a.Title -replace '\|', '｜'
                    [void]$sb.AppendLine("**$titleMd**  ")
                    [void]$sb.AppendLine("$resume")
                    [void]$sb.AppendLine("")
                }
            }
        }

        # Videos
        if ($catVids.Count -gt 0) {
            [void]$sb.AppendLine("### YouTube videos — $catName")
            [void]$sb.AppendLine("")
            [void]$sb.AppendLine("| Title | Channel | Score | Status |")
            [void]$sb.AppendLine("|-------|--------|:-----:|:------:|")
            foreach ($a in $catVids) {
                $key      = if ($a.Link) { $a.Link } else { $a.Title }
                $scoreStr = if ($Scores -and $Scores.ContainsKey($key)) { "$($Scores[$key])/10" } else { "—" }
                $retained = "❌"
                if ($TopVideos) {
                    foreach ($catV in $TopVideos.Values) {
                        if (@($catV) | Where-Object { $(if ($_.Link) { $_.Link } else { $_.Title }) -eq $key }) { $retained = "✅"; break }
                    }
                }
                $titleMd  = $a.Title -replace '\|', '｜' -replace '\[', '﹇' -replace '\]', '﹈'
                $titleStr = if ($a.Link) { "[$titleMd]($($a.Link))" } else { $titleMd }
                $feedStr  = $a.Feed -replace '\|', '｜'
                [void]$sb.AppendLine("| $titleStr$(& $catNote $a $key) | $feedStr | $scoreStr | $retained |")
            }
            [void]$sb.AppendLine("")
        }
        [void]$sb.AppendLine("---")
        [void]$sb.AppendLine("")
    }

    if ($LanguageDropped.Count -gt 0) {
        [void]$sb.AppendLine("## Dropped by source language")
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("| Title | Source | Language | When |")
        [void]$sb.AppendLine("|-------|--------|:--------:|------|")
        foreach ($d in $LanguageDropped) {
            $titleMd  = $d.Item.Title -replace '\|', '｜' -replace '\[', '﹇' -replace '\]', '﹈'
            $titleStr = if ($d.Item.Link) { "[$titleMd]($($d.Item.Link))" } else { $titleMd }
            [void]$sb.AppendLine("| $titleStr | $($d.Item.Feed -replace '\|', '｜') | $(& $langLabel $d.Language) | $($d.Stage) scoring |")
        }
        [void]$sb.AppendLine("")
    }

    $reportFile = Join-Path $reportsDir "scoring-$Timestamp.md"
    [System.IO.File]::WriteAllText($reportFile, $sb.ToString(), [System.Text.Encoding]::UTF8)
    Write-Log "Scoring report → $reportFile" -UserName $Profile.name
}

# ─── Pass 1: relevance scoring ─────────────────────────────────────────
function Invoke-OllamaScoring {
    param(
        [System.Collections.Specialized.OrderedDictionary]$ArticlesByCategory,
        [string]$PromptTemplate,
        [PSCustomObject]$Profile,
        [string]$UserPath = "",
        [string]$OverrideProvider = 'ollama',
        [string]$OverrideModel    = '',
        [switch]$DetectLanguage                 # ask the language of the items of unknown language (issue #11)
    )

    # MockAI: random scores 5-9 without any LLM call
    if ($script:MockAI.IsPresent) {
        $mockScores = @{}
        foreach ($cat in $ArticlesByCategory.Keys) {
            foreach ($a in @($ArticlesByCategory[$cat])) {
                $key = if ($a.Link) { $a.Link } else { $a.Title }
                $mockScores[$key] = Get-Random -Minimum 5 -Maximum 10
            }
        }
        Write-Log "MockAI — simulated scoring ($($mockScores.Count) articles, scores 5-9)" -UserName $Profile.name
        return [PSCustomObject]@{ Scores = $mockScores; Categories = @{}; Languages = @{} }
    }

    $effectiveModel    = if ($OverrideModel) { $OverrideModel } elseif ($Profile.PSObject.Properties['model_scoring'] -and $Profile.model_scoring) { $Profile.model_scoring } else { $script:OllamaModelScoring }
    $effectiveProvider = $OverrideProvider
    $idx          = Build-ArticleIndex -ArticlesByCategory $ArticlesByCategory -MarkUnknownLanguage:$DetectLanguage
    $keyMap       = $idx.KeyMap
    $articleCount = $idx.Count

    # Scoring template in the subscriber's language (prompts/<lang>/scoring.txt, English otherwise)
    $scoringFile = Get-PromptPath -BaseDir $script:BaseDir -Lang $Profile.language -Name 'scoring.txt'
    if (-not (Test-Path $scoringFile)) { throw "Scoring prompt missing: $scoringFile" }
    $prompt = Get-Content $scoringFile -Raw -Encoding UTF8
    $profileDesc = if ($Profile.PSObject.Properties['description'] -and $Profile.description) { $Profile.description.Trim() } else { "" }
    $prompt = $prompt.Replace('{{USER_PROFILE}}',   $profileDesc)
    $prompt = $prompt.Replace('{{USER_NAME}}',      $Profile.name)
    $prompt = $prompt.Replace('{{LANGUAGE}}',       (Get-LanguageName $Profile.language))
    $prompt = $prompt.Replace('{{ARTICLE_COUNT}}',  [string]$articleCount)
    $prompt = $prompt.Replace('{{ARTICLES}}',       $idx.Text)
    $hasChoice = $idx.Text.Contains("  $(Tr 'llm.idx.categories'): ")
    $prompt = $prompt.Replace('{{CATEGORY_RULE}}',  $(if ($hasChoice) { Tr 'llm.scoring.category_rule' } else { '' }))
    $hasUnknownLang = $DetectLanguage -and $idx.Text.Contains("  $(Tr 'llm.idx.language'): ?")
    $languageRule   = if ($hasUnknownLang) { Tr 'llm.scoring.language_rule' } else { '' }
    # A prompt edited before 1.2.0 has no {{LANGUAGE_RULE}}: the rule goes at the end
    if ($prompt.Contains('{{LANGUAGE_RULE}}')) { $prompt = $prompt.Replace('{{LANGUAGE_RULE}}', $languageRule) }
    elseif ($languageRule) { $prompt = $prompt.TrimEnd() + "`n" + $languageRule }

    Write-Log "Scoring LLM ($effectiveProvider/$effectiveModel, $articleCount articles)..." -UserName $Profile.name
    $rawOrig = (Invoke-LLMCall -Provider $effectiveProvider -Model $effectiveModel -Prompt $prompt -Temperature 0.2 -Think (Get-EffectiveThink $Profile 'think_scoring' $script:OllamaThinkScoring) -NumCtx $script:OllamaNumCtxScoring).Trim()
    Write-Log "DEBUG scoring — raw LLM answer ($($rawOrig.Length) chars):`n$rawOrig" -Level "DEBUG" -UserName $Profile.name
    $raw = $rawOrig
    $raw = $raw -replace '(?s)^```json\s*', '' -replace '(?s)^```\s*', '' -replace '(?s)\s*```$', ''
    # Keep only the JSON block between { } (ignores text before/after)
    if ($raw -match '(?s)(\{.*\})') { $raw = $Matches[1] }
    # Remove JS-style comments (// ... to end of line)
    $raw = $raw -replace '(?m)//[^\n]*', ''
    Write-Log "Scoring OK — $($raw.Length) chars JSON" -UserName $Profile.name
    Write-Log "DEBUG scoring — keyMap ($($keyMap.Count) entries): $(($keyMap.Keys | ForEach-Object { "$_ → $($keyMap[$_].Substring(0,[Math]::Min(60,$keyMap[$_].Length)))" }) -join ' | ')" -Level "DEBUG" -UserName $Profile.name

    try {
        $result   = $raw | ConvertFrom-Json
        $scoresHt = @{}
        $scoreOffset = Get-EffectiveScoreOffset $Profile
        if ($scoreOffset -ne 0) { Write-Log "Scoring: scores shifted by $($scoreOffset.ToString('+0;-0')) (profile setting or SCORE_OFFSET)" -UserName $Profile.name }
        if ($result.scores) {
            $result.scores.PSObject.Properties | ForEach-Object {
                $matched = $keyMap.Contains($_.Name)
                $originalKey = if ($matched) { $keyMap[$_.Name] } else { $_.Name }
                Write-Log "DEBUG scoring — LLM key '$($_.Name)' score=$($_.Value) → keyMap match=$matched → originalKey='$($originalKey.Substring(0,[Math]::Min(80,$originalKey.Length)))'" -Level "DEBUG" -UserName $Profile.name
                $noteBrute = [int]$_.Value
                $scoresHt[$originalKey] = if ($scoreOffset -ne 0) { [Math]::Min(10, [Math]::Max(1, $noteBrute + $scoreOffset)) } else { $noteBrute }
            }
        }
        Write-Log "DEBUG scoring — final scores ($($scoresHt.Count) entries)" -Level "DEBUG" -UserName $Profile.name
        $labels = @{}
        foreach ($c in $ArticlesByCategory.Keys) { $labels[$c] = (Get-CategoryMeta $c).Label }
        $catAnswer = if ($result.PSObject.Properties['categories']) { $result.categories } else { $null }
        $chosen = Resolve-ChosenCategories -Answer $catAnswer -KeyMap $keyMap -ArticlesByCategory $ArticlesByCategory -Labels $labels
        if ($hasChoice) { Write-Log "Scoring: category chosen for $($chosen.Count) item(s) found in several categories (others stay in their first one)" -UserName $Profile.name }
        $languages = @{}
        if ($hasUnknownLang) {
            $langAnswer = if ($result.PSObject.Properties['languages']) { $result.languages } else { $null }
            $languages = Resolve-DetectedLanguages -Answer $langAnswer -KeyMap $keyMap
            Write-Log "Scoring: language given for $($languages.Count) item(s) of unknown language" -UserName $Profile.name
        }
        return [PSCustomObject]@{ Scores = $scoresHt; Categories = $chosen; Languages = $languages }
    } catch {
        Write-Log "Scoring JSON parsing error: $_ — single-pass fallback" -Level "WARN" -UserName $Profile.name
        Write-Log "Raw JSON (500c): $($raw.Substring(0, [Math]::Min(500, $raw.Length)))" -Level "DEBUG" -UserName $Profile.name
        return $null
    }
}

# ─── Filters the articles by score ───────────────────────────────────────────
function Select-ArticlesByScore {
    param(
        [System.Collections.Specialized.OrderedDictionary]$ArticlesByCategory,
        [hashtable]$Scores,
        [PSCustomObject]$Profile
    )

    $threshold = ($null -ne $Profile.score_threshold) ? [int]$Profile.score_threshold : $script:DefaultScoreThreshold
    $minArticles = ($null -ne $Profile.min_articles_kept) ? [int]$Profile.min_articles_kept : $script:DefaultMinArticlesKept

    # Collect all articles with their scores
    $allWithScore = [System.Collections.Generic.List[PSCustomObject]]::new()
    foreach ($cat in $ArticlesByCategory.Keys) {
        foreach ($a in @($ArticlesByCategory[$cat])) {
            $key   = if ($a.Link) { $a.Link } else { $a.Title }
            $score = if ($Scores.ContainsKey($key)) { $Scores[$key] } else { 5 }
            $allWithScore.Add([PSCustomObject]@{ Article = $a; Category = $cat; Key = $key; Score = $score })
        }
    }

    # Keep articles at or above threshold
    $kept = @($allWithScore | Where-Object { $_.Score -ge $threshold })

    # If below minimum, pad with top-scored articles (logged for traceability)
    if ($kept.Count -lt $minArticles) {
        $topN   = [Math]::Max($minArticles, $kept.Count)
        $padded = @($allWithScore | Sort-Object Score -Descending | Select-Object -First $topN)
        $belowThreshold = @($padded | Where-Object { $_.Score -lt $threshold })
        if ($belowThreshold.Count -gt 0) {
            $belowScores = ($belowThreshold | ForEach-Object { $_.Score }) -join ','
            Write-Log "Scores < $threshold accepted: $($belowThreshold.Count) article(s) added because only $($kept.Count)/$minArticles articles are ≥ $threshold (added scores: $belowScores)" -Level "WARN" -UserName $Profile.name
        }
        $kept = $padded
    }

    # Rebuild OrderedDictionary preserving original category order
    $filtered     = [ordered]@{}
    $totalCount   = $allWithScore.Count
    $keptCount    = $kept.Count
    foreach ($cat in $ArticlesByCategory.Keys) {
        $catArts = @($kept | Where-Object { $_.Category -eq $cat } | ForEach-Object { $_.Article })
        if ($catArts.Count -gt 0) { $filtered[$cat] = $catArts }
    }

    Write-Log "Scoring: $keptCount/$totalCount articles kept (threshold ≥ $threshold)" -UserName $Profile.name
    return [PSCustomObject]@{ Articles = $filtered; KeptCount = $keptCount; TotalCount = $totalCount }
}

# ─── Best YouTube videos per category ───────────────────
# Videos follow the reader's score threshold, like articles: a video below it, or that the
# model did not score, is left out. Only when scoring failed entirely (no score at all) are
# the most recent videos kept, so a newsletter still has its videos.
function Select-TopVideos {
    param(
        [System.Collections.Specialized.OrderedDictionary]$VideosByCategory,
        [hashtable]$Scores,
        [int]$MaxPerCat = 3,
        [int]$Threshold = 7
    )
    $noScores = -not $Scores -or $Scores.Count -eq 0
    $result = [ordered]@{}
    foreach ($cat in $VideosByCategory.Keys) {
        $ranked = @($VideosByCategory[$cat]) | ForEach-Object {
            $key   = if ($_.Link) { $_.Link } else { $_.Title }
            $score = if (-not $noScores -and $Scores.ContainsKey($key)) { [int]$Scores[$key] } else { $null }
            [PSCustomObject]@{ Video = $_; Score = $score; Date = $_.Date }
        }
        $ranked = if ($noScores) {
            @($ranked | Sort-Object Date -Descending)
        } else {
            @($ranked | Where-Object { $null -ne $_.Score -and $_.Score -ge $Threshold } |
                Sort-Object @{ Expression = 'Score'; Descending = $true }, @{ Expression = 'Date'; Descending = $true })
        }
        $top = @($ranked | Select-Object -First $MaxPerCat | ForEach-Object { $_.Video })
        if ($top.Count -gt 0) { $result[$cat] = $top }
    }
    return $result
}

# ─── Construction HTML newsletter ────────────────────────────────────────────
function Build-NewsletterHtml {
    param(
        [System.Collections.Specialized.OrderedDictionary]$ArticlesByCategory,
        [PSCustomObject]$AiResult,
        [PSCustomObject]$Profile,
        [string]$TimingStr,
        [System.Collections.Specialized.OrderedDictionary]$VideosByCategory = $null,
        [string]$DailyInfoIconHtml = "",
        [string]$DailyInfoBodyHtml = "",
        [string]$ModelInfo         = ""
    )

    $dateStr    = (Get-Date).ToString((Tr 'date.long'), $script:Culture)
    $resumesMap = $AiResult.ResumesMap
    $aRetenir   = $AiResult.ARetenir

    $html = [System.Text.StringBuilder]::new()

    [void]$html.AppendLine('<!DOCTYPE html>')
    [void]$html.AppendLine("<html lang=`"$(Tr 'html_lang')`">")
    [void]$html.AppendLine('<head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light dark"><style>@media (max-width:600px){.d6-title-left{display:block!important;width:100%!important}.d6-title-right{display:block!important;width:100%!important;text-align:center!important;border-left:none!important;border-top:1px solid rgba(255,255,255,0.15)!important;padding:12px!important}.d6-data{width:50%!important;display:inline-block!important;box-sizing:border-box!important;vertical-align:top!important}.ephem-cell{width:50%!important;display:inline-block!important;box-sizing:border-box!important;vertical-align:top!important}.fete-cell{width:100%!important;display:block!important}}@media (prefers-color-scheme:dark){body{background:#0f0f1a!important}.nl-header{background-color:#1a1a2e!important;background:linear-gradient(160deg,#1a1a2e 45%,#005f73 100%)!important}.nl-header h1{color:#ffffff!important}.nl-header p{color:#b0bec5!important}.nl-header-city{color:#80cbc4!important}.nl-content{background:#1e1e2e!important}.nl-retenir{background:#162033!important;border-left-color:#4a9eff!important}.nl-retenir-title{color:#7ab3f5!important}.nl-retenir-list{color:#c8d0e0!important}.nl-article{border-bottom-color:#2d2d3d!important}.nl-link{color:#7ab3f5!important}.nl-yt-link{color:#e0e0e0!important}.nl-text{color:#c8c8c8!important}.nl-meta{color:#999!important}.nl-footer{background:#141422!important;border-top-color:#2d2d3d!important}.nl-footer-text{color:#777!important}}</style></head>')
    [void]$html.AppendLine('<body style="margin:0;padding:20px;background:#f0f2f5;font-family:Arial,sans-serif;">')
    [void]$html.AppendLine('<div style="max-width:700px;margin:0 auto;">')

    # ── Header: dark→teal gradient, title on the left + icon on the right ─────────
    $hasWeather = -not [string]::IsNullOrWhiteSpace($DailyInfoIconHtml)
    $gradient = 'linear-gradient(160deg,#1a1a2e 45%,#005f73 100%)'
    [void]$html.AppendLine("  <div class=`"nl-header`" data-ogsc=`"#1a1a2e`" style=`"background-color:#1a1a2e;background:$gradient;border-radius:8px 8px 0 0;overflow:hidden;`">")
    [void]$html.AppendLine('    <table width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;">')
    [void]$html.AppendLine('      <tr>')
    # Title cell (left)
    [void]$html.AppendLine('        <td class="d6-title-left" style="padding:20px 24px 14px;vertical-align:top;">')
    [void]$html.AppendLine("          <h1 style=`"color:#ffffff;margin:0 0 6px;font-size:22px;`">$(Escape-Html (Tr 'header.title' $dateStr))</h1>")
    [void]$html.AppendLine("          <p style=`"color:#b0bec5;margin:0;font-size:12px;`">$(Escape-Html (Tr 'header.subtitle' $Profile.name))</p>")
    if ($hasWeather -and $Profile.PSObject.Properties['weather_city'] -and $Profile.weather_city) {
        $cityEsc = [System.Web.HttpUtility]::HtmlEncode($Profile.weather_city)
        [void]$html.AppendLine("          <p class=`"nl-header-city`" style=`"color:#80cbc4;margin:4px 0 0;font-size:11px;`">📍 $cityEsc</p>")
    }
    [void]$html.AppendLine('        </td>')
    # Icon cell (right) — absent without weather
    if ($hasWeather) {
        [void]$html.AppendLine('        <td class="d6-title-right" style="padding:16px 20px;text-align:center;vertical-align:middle;border-left:1px solid rgba(255,255,255,0.1);white-space:nowrap;width:1%;">')
        [void]$html.Append($DailyInfoIconHtml)
        [void]$html.AppendLine('        </td>')
    }
    [void]$html.AppendLine('      </tr>')
    [void]$html.AppendLine('    </table>')
    # Weather body (data + risks + ephemeris + tides)
    if ($hasWeather) {
        [void]$html.Append($DailyInfoBodyHtml)
    }
    [void]$html.AppendLine('  </div>')

    if ($aRetenir -and $aRetenir.Count -gt 0) {
        [void]$html.AppendLine('  <div class="nl-retenir" style="background:#e8f4fd;border-left:4px solid #1a73e8;padding:15px 20px;margin:0;">')
        [void]$html.AppendLine("    <p class=`"nl-retenir-title`" style=`"margin:0 0 8px;font-weight:bold;color:#1a73e8;font-size:14px;`">$(Escape-Html (Tr 'highlights.title'))</p>")
        [void]$html.AppendLine('    <ul class="nl-retenir-list" style="margin:0;padding-left:18px;color:#333;font-size:14px;line-height:1.8;">')
        foreach ($point in $aRetenir) {
            [void]$html.AppendLine("      <li>$(Escape-Html $point)</li>")
        }
        [void]$html.AppendLine('    </ul>')
        [void]$html.AppendLine('  </div>')
    }

    [void]$html.AppendLine('  <div class="nl-content" style="background:#ffffff;padding:10px 30px 20px;">')

    # Categories with articles or videos, in the order set by category_order
    $allCatNames = [System.Collections.Generic.List[string]]::new()
    $profileCatOrder = if ($Profile.category_order) { @($Profile.category_order) } else { @() }
    foreach ($c in $profileCatOrder) {
        $hasContent = $ArticlesByCategory.Contains($c) -or ($VideosByCategory -and $VideosByCategory.Contains($c))
        if ($hasContent -and -not $allCatNames.Contains($c)) { $allCatNames.Add($c) }
    }
    foreach ($c in $ArticlesByCategory.Keys) { if (-not $allCatNames.Contains($c)) { $allCatNames.Add($c) } }
    if ($VideosByCategory) { foreach ($c in $VideosByCategory.Keys) { if (-not $allCatNames.Contains($c)) { $allCatNames.Add($c) } } }

    foreach ($catName in $allCatNames) {
        $articles = if ($ArticlesByCategory.Contains($catName)) { $ArticlesByCategory[$catName] } else { @() }
        $vids     = if ($VideosByCategory -and $VideosByCategory.Contains($catName)) { @($VideosByCategory[$catName]) } else { @() }

        $selected = @($articles | Where-Object { $_.Link -notmatch 'youtube\.com|youtu\.be' })

        if ($selected.Count -eq 0 -and $vids.Count -eq 0) { continue }

        $meta = Get-CategoryMeta $catName

        [void]$html.AppendLine("")
        [void]$html.AppendLine("    <h2 style=`"color:$($meta.Color);border-bottom:2px solid $($meta.Color);padding-bottom:6px;font-size:16px;margin-top:25px;`">$($meta.Emoji) $(Escape-Html $meta.Label)</h2>")

        foreach ($article in $selected) {
            $key       = if ($article.Link) { $article.Link } else { $article.Title }
            $resume    = $resumesMap[$key]
            $titleEsc  = Escape-Html $article.Title
            $resumeEsc = Escape-Html $resume
            $sourceEsc = Escape-Html $article.Feed
            $dateDisp  = $article.Date.ToString((Tr 'date.short'), $script:Culture)
            $hrefAttr  = if ($article.Link) { " href=`"$(Escape-Html $article.Link)`"" } else { "" }

            [void]$html.AppendLine('    <div class="nl-article" style="padding:12px 0;border-bottom:1px solid #f5f5f5;">')
            [void]$html.AppendLine("      <a class=`"nl-link`"$hrefAttr style=`"color:#1a73e8;font-weight:bold;font-size:14px;text-decoration:none;`">$titleEsc</a>")
            [void]$html.AppendLine("      <span class=`"nl-meta`" style=`"color:#888;font-size:12px;margin-left:8px;`">$sourceEsc · $dateDisp</span>")
            if ($resumeEsc) {
                [void]$html.AppendLine("      <p class=`"nl-text`" style=`"margin:6px 0 0;color:#444;font-size:13px;line-height:1.6;`">$resumeEsc</p>")
            }
            [void]$html.AppendLine('    </div>')
        }

        # YouTube videos inline after the articles of the category
        if ($vids.Count -gt 0) {
            [void]$html.AppendLine('    <div style="margin-top:8px;">')
            foreach ($vid in $vids) {
                $key       = if ($vid.Link) { $vid.Link } else { $vid.Title }
                $resume    = $resumesMap[$key]
                $titleEsc  = Escape-Html $vid.Title
                $resumeEsc = Escape-Html $resume
                $sourceEsc = Escape-Html $vid.Feed
                $dateDisp  = $vid.Date.ToString((Tr 'date.short'), $script:Culture)
                $hrefAttr  = if ($vid.Link) { " href=`"$(Escape-Html $vid.Link)`"" } else { "" }

                [void]$html.AppendLine('    <div class="nl-article" style="padding:10px 0;border-bottom:1px solid #f5f5f5;">')
                [void]$html.AppendLine("      $script:YtIcon<a class=`"nl-yt-link`"$hrefAttr style=`"color:#1a1a1a;font-weight:bold;font-size:13px;text-decoration:none;`">$titleEsc</a>")
                [void]$html.AppendLine("      <span class=`"nl-meta`" style=`"color:#888;font-size:12px;margin-left:8px;`">$sourceEsc · $dateDisp</span>")
                if ($resumeEsc) {
                    [void]$html.AppendLine("      <p class=`"nl-text`" style=`"margin:6px 0 0;color:#444;font-size:13px;line-height:1.6;`">$resumeEsc</p>")
                }
                [void]$html.AppendLine('    </div>')
            }
            [void]$html.AppendLine('    </div>')
        }
    }

    [void]$html.AppendLine('  </div>')

    [void]$html.AppendLine('  <div class="nl-footer" style="background:#f8f9fa;border-radius:0 0 8px 8px;padding:12px 20px;border-top:1px solid #e0e0e0;">')
    [void]$html.AppendLine("    <p class=`"nl-footer-text`" style=`"color:#888;font-size:11px;margin:0;text-align:center;`">$(Escape-Html $TimingStr)</p>")
    if ($ModelInfo) {
        [void]$html.AppendLine("    <p style=`"color:#aaa;font-size:10px;margin:4px 0 0;text-align:center;`">$(Escape-Html $ModelInfo)</p>")
    }
    [void]$html.AppendLine("    <p style=`"color:#ddd;font-size:9px;margin:3px 0 0;text-align:center;`">v$($script:ScriptVersion)</p>")
    [void]$html.AppendLine('  </div>')
    [void]$html.AppendLine('</div>')
    [void]$html.AppendLine('</body>')
    [void]$html.AppendLine('</html>')

    return $html.ToString()
}

# ─── Markdown archive ─────────────────────────────────────────────────────────
function Save-MarkdownArchive {
    param([string]$HtmlContent, [string]$TimingStr, [PSCustomObject]$Profile, [string]$Suffix = "")

    # Archives follow the subscriber's folder name (users/<folder>), as the UI does: renaming moves both
    $archiveName = if ($script:CurrentUserFolder) { $script:CurrentUserFolder } else { $Profile.name.ToLower() }
    $archiveDir = "$script:ArchiveBase/$archiveName"
    if (-not (Test-Path $archiveDir)) { New-Item -ItemType Directory -Path $archiveDir | Out-Null }
    $date    = Get-Date -Format 'yyyy-MM-dd'
    $fileSuffix = if ($Suffix) { "-$Suffix" } else { "" }
    $dateStr = (Get-Date).ToString((Tr 'date.long'), $script:Culture)

    $md = $HtmlContent
    $md = [regex]::Replace($md, '(?si)<head>.*?</head>', '')
    $md = [regex]::Replace($md, '(?si)<h1[^>]*>(.*?)</h1>',  '# $1')
    $md = [regex]::Replace($md, '(?si)<h2[^>]*>(.*?)</h2>',  '## $1')
    $md = [regex]::Replace($md, '(?si)<a\s+href="([^"]*)"[^>]*>(.*?)</a>', '[$2]($1)')
    $md = [regex]::Replace($md, '(?si)<strong>(.*?)</strong>', '**$1**')
    $md = [regex]::Replace($md, '(?si)<li[^>]*>(.*?)</li>',  '- $1')
    $md = [regex]::Replace($md, '(?si)<p[^>]*>(.*?)</p>',    "$1`n")
    $md = [regex]::Replace($md, '<[^>]+>', '')
    $md = $md -replace '&amp;','&' -replace '&lt;','<' -replace '&gt;','>' -replace '&quot;','"'
    $md = [regex]::Replace($md, '\n{3,}', "`n`n")
    $md = $md.Trim()

    $header = "$(Tr 'archive.title' $dateStr $Profile.name)`n`n$(Tr 'archive.meta' $date $TimingStr $script:ScriptVersion)`n`n---`n`n"
    ($header + $md) | Out-File "$archiveDir/$date$fileSuffix.md" -Encoding UTF8
    [System.IO.File]::WriteAllText("$archiveDir/$date$fileSuffix.html", $HtmlContent, [System.Text.Encoding]::UTF8)
    Write-Log "Archive → $archiveDir/$date$fileSuffix.md + $date$fileSuffix.html" -UserName $Profile.name
}

# ─── E-mail open tracking pixel ──────────────────────────────────────────
function Get-TrackingPixel([string]$UserName, [string]$Date) {
    if (-not $script:TrackingUrl) { return '' }
    $raw   = [System.Text.Encoding]::UTF8.GetBytes("${UserName}:${Date}")
    $token = [Convert]::ToBase64String($raw) -replace '\+','-' -replace '/','_' -replace '=',''
    return "<img src='$($script:TrackingUrl)/t/$token' width='1' height='1' style='display:none;' alt='' />"
}

# ─── Weekly digest cache ──────────────────────────────────
function Save-DigestCache {
    param(
        [string]$UserPath,
        [System.Collections.Specialized.OrderedDictionary]$FilteredArticles,
        [hashtable]$Scores,
        [hashtable]$ResumesMap
    )
    $cacheFile = "$UserPath/weekly_digest_cache.json"
    $today     = Get-Date
    $weekNum   = [int](Get-Date -UFormat "%V")
    $year      = $today.Year

    # Load the existing cache when it is the same week
    $cache = [PSCustomObject]@{ week = $weekNum; year = $year; articles = @() }
    if (Test-Path $cacheFile) {
        try {
            $existing = Get-Content $cacheFile -Raw | ConvertFrom-Json
            if ($existing.week -eq $weekNum -and $existing.year -eq $year) {
                $cache = $existing
                $cache.articles = @($cache.articles)
            }
        } catch {}
    }

    $existingUrls = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($a in @($cache.articles)) { [void]$existingUrls.Add($a.url) }

    $newArticles = [System.Collections.Generic.List[object]]::new()
    foreach ($cat in $FilteredArticles.Keys) {
        foreach ($a in @($FilteredArticles[$cat])) {
            # No videos in the digest
            if ($a.Link -match 'youtube\.com|youtu\.be') { continue }
            $key = if ($a.Link) { $a.Link } else { $a.Title }
            if ($existingUrls.Contains($key)) { continue }
            $score = if ($Scores -and $Scores.ContainsKey($key)) { [int]$Scores[$key] } else { 0 }
            if ($score -lt 7) { continue }  # digest threshold: score >= 7
            $resume = if ($ResumesMap -and $ResumesMap.ContainsKey($key)) { $ResumesMap[$key] } else { "" }
            $newArticles.Add([PSCustomObject]@{
                url      = $key
                title    = $a.Title
                category = $cat
                score    = $score
                resume   = $resume
                feed     = $a.Feed
                date     = $today.ToString('yyyy-MM-dd')
            })
        }
    }

    if ($newArticles.Count -eq 0) { return }
    $cache.articles = @($cache.articles) + @($newArticles)
    $cache | ConvertTo-Json -Depth 5 | Out-File $cacheFile -Encoding UTF8
    Write-Log "DigestCache: $($newArticles.Count) article(s) added (week total: $($cache.articles.Count))" -UserName (Split-Path $UserPath -Leaf)
}

# ─── Newsletter e-mail sending ───────────────────────────────────────────────────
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
        $items = Get-FeedItems -Url $feed.url -FeedName $feed.name `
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

        if (-not (Test-ProfileCategories -Profile $profile -KnownNames @($feedsConfig.categories.name))) { continue }

        $promptTemplate = Get-UserPromptTemplate $userDir.FullName $profile
        $seenUrls       = Get-UserSeenUrls $userDir.FullName
        $userArticles   = Get-UserArticles -AllArticles $allArticles -Profile $profile -SeenUrls $seenUrls

        # Source languages of the reader (issue #11): items of a known language not chosen are dropped here,
        # before scoring; the unknown ones get their language from the scoring pass
        $langFilter = Get-SourceLanguageFilter $profile
        $langDroppedBefore = @()
        if ($langFilter.Active) {
            $langSel = Select-ItemsByLanguage -ArticlesByCategory $userArticles -Filter $langFilter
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
            $scoringResult = Invoke-OllamaScoring -ArticlesByCategory $userArticles `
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
        $varArticles = Set-ChosenCategories -ArticlesByCategory $pureArticles -Chosen $chosenCats
        $varVideos   = Set-ChosenCategories -ArticlesByCategory $allVideos    -Chosen $chosenCats

        # ── Source languages after scoring: the language the model gave to the unknown items (issue #11) ──
        $langDropped = @($langDroppedBefore); $unknownKept = 0
        if ($langFilter.Active) {
            $detected = if ($scoringResult -and $scoringResult.PSObject.Properties['Languages']) { $scoringResult.Languages } else { @{} }
            $langArts = Select-ItemsByLanguage -ArticlesByCategory $varArticles -Filter $langFilter -Detected $detected -Final
            $langVids = Select-ItemsByLanguage -ArticlesByCategory $varVideos   -Filter $langFilter -Detected $detected -Final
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
            Select-TopVideos -VideosByCategory $varVideos `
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
            Select-ArticlesByScore -ArticlesByCategory $varArticles `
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
                $aiResult = Invoke-OllamaResumes -ArticlesByCategory $articlesOnly `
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
            $topArticlesRetenir = Get-ARetenirArticles -FilteredArticles $filteredArticles `
                                                        -Scores $(if ($scoringResult) { $scoringResult.Scores } else { @{} }) `
                                                        -Max $maxRetenir
            if ($topArticlesRetenir.Count -gt 0) {
                $faitsMarquants = Invoke-OllamaFaitsMarquants -TopArticles $topArticlesRetenir `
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
        $labelScoring = if ($variant.ScoringProvider -eq 'ollama') { Get-OllamaModelLabel -ModelName $effModelScoring -EffectiveTemp 0.2 } else { $effModelScoring }
        $labelResumes = if ($variant.ResumesProvider -eq 'ollama') { Get-OllamaModelLabel -ModelName $effModelResumes -EffectiveTemp 0.3 } else { $effModelResumes }
        $modelInfo  = Get-ModelsFooterText -Variant $variant -Profile $profile -GlobalThinkScoring $script:OllamaThinkScoring -GlobalThinkResumes $script:OllamaThinkResumes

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
            # Mark the articles as seen before the FIRST sending only
            if (-not $seenSaved) {
                Save-UserSeenUrls -UserPath $userDir.FullName -Articles $userArticles
                $seenSaved = $true
            }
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
            if (-not (Test-MailConfigured -Config $script:cfg)) {
                Write-Log "No e-mail settings (SMTP_HOST or msmtp): newsletter archived only, readable in the interface" -Level "WARN" -UserName $userName
                Save-DeliveryStatus -ArchiveDir $deliveryDir -Key $deliveryKey -Status 'archived'
            } else {
                try {
                    Send-Newsletter -HtmlContent $html -Profile $profile -SubjectSuffix $subjectSuffix -SubjectOverride $subjectOverride
                    Save-DeliveryStatus -ArchiveDir $deliveryDir -Key $deliveryKey -Status 'sent'
                } catch {
                    Save-DeliveryStatus -ArchiveDir $deliveryDir -Key $deliveryKey -Status 'failed'
                    Write-Log "E-mail sending failed for variant '$($variant.Name)': $_" -Level "ERROR" -UserName $userName
                    throw
                }
            }
            # Feed the digest cache (every daily user, automatic)
            if (-not $TestMode -and ($profile.frequency -ne "weekly") -and $variant.Name -eq 'default') {
                try {
                    $scoresForDigest = if ($scoringResult -and $scoringResult.Scores) { $scoringResult.Scores } else { @{} }
                    Save-DigestCache -UserPath $userDir.FullName `
                                     -FilteredArticles $filteredArticles `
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



