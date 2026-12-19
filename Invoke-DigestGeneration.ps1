<#
.SYNOPSIS
    Mosaic Sunday digest — sends the best of the week to a daily subscriber.
    On failure (empty cache, error) it generates a normal newsletter instead.
.NOTES
    Called by the scheduler on Sundays instead of the daily newsletter.
    Source cache: users/{user}/weekly_digest_cache.json
    E-mail text: i18n/newsletter.<language>.json (keys "digest.*")
#>

[CmdletBinding()]
param(
    # Subscriber folder name (users/<name>): letters, digits, "_" and "-" only, as the interface creates them
    [ValidatePattern('^[A-Za-z0-9_-]{0,64}$')]
    [string]$User = "",
    # Preview: writes the HTML to this file without sending, archiving the cache or falling back to the normal newsletter
    [string]$PreviewFile = "",
    # Preview: reads this cache file (e.g. a digest_archives/… archive) instead of this week's cache
    [string]$CacheOverride = ""
)

$ErrorActionPreference = 'Stop'
$ScriptVersion = "1.7.0"
$BaseDir       = if ($env:MOSAIC_DIR) { $env:MOSAIC_DIR.TrimEnd('/') } else { $PSScriptRoot }
. (Join-Path $PSScriptRoot 'Mail-Transport.ps1')
. (Join-Path $PSScriptRoot 'Mosaic-I18n.ps1')

# ─── Config ──────────────────────────────────────────────────────────────────
$EnvFile = "$BaseDir/.env"
if (-not (Test-Path $EnvFile)) { Write-Error "Missing config: $EnvFile"; exit 1 }

$cfg = @{}
Get-Content $EnvFile | Where-Object { $_ -match '^\s*[^#]' -and $_ -match '=' } | ForEach-Object {
    $k, $v = $_ -split '=', 2; $cfg[$k.Trim()] = $v.Trim()
}

$MailFrom      = if ($cfg["MAIL_FROM"])     { $cfg["MAIL_FROM"] }     else { "mosaic@localhost" }
$DigestMaxArticles = if ($cfg["DIGEST_MAX_ARTICLES"]) { [int]$cfg["DIGEST_MAX_ARTICLES"] } else { 15 }
$DigestMaxPerCat   = if ($cfg["DIGEST_MAX_PER_CAT"])  { [int]$cfg["DIGEST_MAX_PER_CAT"] }  else { 5 }
$MailFromName  = if ($cfg["MAIL_FROM_NAME"]) { $cfg["MAIL_FROM_NAME"] } else { "" }
$TrackingUrl   = if ($cfg["TRACKING_URL"])  { $cfg["TRACKING_URL"].TrimEnd("/") } else { "" }

$UsersDir = "$BaseDir/users"
$LogFile  = if ($env:MOSAIC_LOG_FILE) { $env:MOSAIC_LOG_FILE } else { "/var/log/newsletter.log" }

$DefaultLanguage = if ($cfg["DEFAULT_LANGUAGE"]) { $cfg["DEFAULT_LANGUAGE"].ToLowerInvariant() } else { "en" }
Import-CategoryMeta -FeedsFile "$BaseDir/feeds.json"

# ─── Logging ─────────────────────────────────────────────────────────────────
function Write-Log {
    param([string]$Message, [string]$Level = "INFO", [string]$UserName = "")
    $prefix = if ($UserName) { "[$UserName] " } else { "" }
    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    "$ts [$Level] [DIGEST] $prefix$Message" | Add-Content $LogFile
    Write-Host "$ts [$Level] [DIGEST] $prefix$Message"
}

# ─── Resolve the user ───────────────────────────────────────────────────
$userName = if ($User) { $User } else { "default" }
$userDir  = Get-Item "$UsersDir/$userName" -ErrorAction SilentlyContinue
if (-not $userDir) {
    Write-Log "User '$userName' not found." -Level "ERROR"
    exit 1
}

$profileFile = "$UsersDir/$userName/profile.json"
if (-not (Test-Path $profileFile)) {
    Write-Log "profile.json missing for '$userName'." -Level "ERROR"
    exit 1
}

$profile = Get-Content $profileFile -Raw | ConvertFrom-Json
$language = if ($profile.PSObject.Properties['language'] -and $profile.language) { [string]$profile.language } else { $DefaultLanguage }
Import-MosaicStrings -BaseDir $BaseDir -Lang $language
Write-Log "════ Digest v$ScriptVersion — started ════" -UserName $profile.name

# ─── Fallback to the normal newsletter ────────────────────────────────────
function Invoke-NewsletterFallback {
    param([string]$Reason)
    if ($PreviewFile) { Write-Host "Preview: fallback to the normal newsletter skipped — $Reason"; return }
    Write-Log "Falling back to the normal newsletter. Reason: $Reason" -Level "WARN" -UserName $profile.name
    $mainScript = "$BaseDir/Invoke-NewsletterGeneration.ps1"
    if (-not (Test-Path $mainScript)) {
        Write-Log "Main script not found: $mainScript" -Level "ERROR" -UserName $profile.name
        return
    }
    & /usr/bin/pwsh $mainScript -User $userName
}

# ─── Read the digest cache ────────────────────────────────────────────────────
$cacheFile = if ($CacheOverride) { $CacheOverride } else { "$UsersDir/$userName/weekly_digest_cache.json" }
$weekNum   = [int](Get-Date -UFormat "%V")
$year      = (Get-Date).Year

if (-not (Test-Path $cacheFile)) {
    Invoke-NewsletterFallback -Reason "no digest cache (first Sunday?)"
    exit 0
}

$cache = $null
try {
    $cache = Get-Content $cacheFile -Raw | ConvertFrom-Json
} catch {
    Invoke-NewsletterFallback -Reason "unreadable digest cache: $_"
    exit 0
}

# Check that the cache belongs to the current week
if (-not $PreviewFile -and ($cache.week -ne $weekNum -or $cache.year -ne $year)) {
    Invoke-NewsletterFallback -Reason "outdated digest cache (week $($cache.week)/$($cache.year) vs current $weekNum/$year)"
    exit 0
}

$allArticles = @($cache.articles)
if ($allArticles.Count -eq 0) {
    Invoke-NewsletterFallback -Reason "empty digest cache"
    exit 0
}

Write-Log "$($allArticles.Count) article(s) in the digest cache (week $weekNum)" -UserName $profile.name

# ─── Top articles ─────────────────────────────────────────────────────────────
# Sort by score desc, then keep at most $DigestMaxPerCat per category and $DigestMaxArticles in total
$byCategory = @{}
foreach ($a in ($allArticles | Sort-Object -Property score -Descending)) {
    $cat = $a.category
    if (-not $byCategory.ContainsKey($cat)) { $byCategory[$cat] = [System.Collections.Generic.List[object]]::new() }
    if ($byCategory[$cat].Count -lt $DigestMaxPerCat) {
        $byCategory[$cat].Add($a)
    }
}

$selected = [System.Collections.Generic.List[object]]::new()
# Round-robin over the categories for variety
# Deterministic order: categories sorted by their best score, then by name (hashtable order changes on every run)
$catKeys = @($byCategory.Keys | Sort-Object -Property @{ Expression = { [int]$byCategory[$_][0].score }; Descending = $true }, @{ Expression = { [string]$_ } })
$idx = 0
while ($selected.Count -lt $DigestMaxArticles) {
    $added = $false
    foreach ($cat in $catKeys) {
        if ($selected.Count -ge $DigestMaxArticles) { break }
        $pool = $byCategory[$cat]
        if ($idx -lt $pool.Count) {
            $selected.Add($pool[$idx])
            $added = $true
        }
    }
    if (-not $added) { break }
    $idx++
}

Write-Log "$($selected.Count) article(s) selected for the digest" -UserName $profile.name

# ─── Week label ───────────────────────────────────────────────────────────────
$monday      = [System.Globalization.ISOWeek]::ToDateTime([int]$cache.year, [int]$cache.week, [DayOfWeek]::Monday)
$saturday    = $monday.AddDays(5)
$dayMonth    = Tr 'date.day_month'
$weekLabel   = Tr 'digest.week_label' $cache.week $monday.ToString($dayMonth, $Culture) $saturday.ToString($dayMonth, $Culture)

# ─── HTML ─────────────────────────────────────────────────────────────────────
# Every style is inline (mail clients often ignore header style sheets);
# the <style> block only serves dark mode, with the same classes as the normal newsletter.
function Build-DigestHtml {
    param($Articles, $Profile, $WeekLabel, [int]$TotalCount)

    $userName = $Profile.name
    $esc      = { param($t) [System.Web.HttpUtility]::HtmlEncode([string]$t) }
    $escAttr  = { param($t) [System.Web.HttpUtility]::HtmlAttributeEncode([string]$t) }
    $fmtDate  = {
        param($d)
        try { return ([datetime]::Parse([string]$d, [System.Globalization.CultureInfo]::InvariantCulture)).ToString((Tr 'date.short'), $script:Culture) }
        catch { return [string]$d }
    }
    $metaOf = { param($cat) Get-CategoryMeta ([string]$cat) }

    # The 3 best-rated articles are highlighted; the others stay grouped by category
    $ranked     = @($Articles | Sort-Object -Property @{ Expression = { [int]$_.score }; Descending = $true } -Stable)
    $highlights = @($ranked | Select-Object -First 3)
    $hlKeys     = @{}
    foreach ($h in $highlights) { $hlKeys[[string]$h.url] = $true }
    $rest       = @($Articles | Where-Object { -not $hlKeys.ContainsKey([string]$_.url) })

    $catOrder = [System.Collections.Specialized.OrderedDictionary]::new()
    foreach ($a in $rest) {
        if (-not $catOrder.Contains($a.category)) { $catOrder[$a.category] = [System.Collections.Generic.List[object]]::new() }
        $catOrder[$a.category].Add($a)
    }
    $catCount = @($Articles | ForEach-Object { $_.category } | Select-Object -Unique).Count

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine("<!DOCTYPE html><html lang=`"$(Tr 'html_lang')`"><head>")
    [void]$sb.AppendLine('<meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light dark">')
    [void]$sb.AppendLine("<title>Mosaic Digest — $(& $esc $WeekLabel)</title>")
    [void]$sb.AppendLine('<style>@media (prefers-color-scheme:dark){body{background:#0f0f1a!important}.nl-header{background:#1a1a2e!important}.nl-header h1{color:#ffffff!important}.nl-header p{color:#b0bec5!important}.nl-stats{background:#16213e!important}.nl-content{background:#1e1e2e!important}.nl-retenir{background:#162033!important;border-left-color:#4a9eff!important}.nl-retenir-title{color:#7ab3f5!important}.nl-retenir-list{color:#c8d0e0!important}.nl-article{border-bottom-color:#2d2d3d!important}.nl-link{color:#7ab3f5!important}.nl-text{color:#c8c8c8!important}.nl-meta{color:#999!important}.nl-footer{background:#141422!important;border-top-color:#2d2d3d!important}.nl-footer-text{color:#777!important}.nl-cat{filter:brightness(1.9)!important}}</style></head>')
    [void]$sb.AppendLine('<body style="margin:0;padding:20px;background:#f0f2f5;font-family:Arial,sans-serif;">')
    [void]$sb.AppendLine('<div style="max-width:700px;margin:0 auto;">')

    # Header
    [void]$sb.AppendLine('  <div class="nl-header" style="background:#1a1a2e;border-radius:8px 8px 0 0;padding:25px 30px;">')
    [void]$sb.AppendLine('    <h1 style="color:#ffffff;margin:0;font-size:22px;">📰 Mosaic Digest</h1>')
    [void]$sb.AppendLine("    <p style=`"color:#8892b0;margin:6px 0 0;font-size:12px;`">$(& $esc (Tr 'digest.subtitle' $WeekLabel $userName))</p>")
    [void]$sb.AppendLine('  </div>')

    # Figures strip
    $stat = {
        param($n, $label)
        "<td style=`"text-align:center;padding:12px 6px;width:33%;`"><div style=`"font-size:20px;font-weight:bold;color:#ffffff;`">$n</div><div style=`"font-size:11px;color:#8892b0;margin-top:2px;`">$label</div></td>"
    }
    [void]$sb.AppendLine('  <table class="nl-stats" role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#16213e;"><tr>')
    [void]$sb.AppendLine("    $(& $stat $TotalCount (Tr 'digest.stat_week'))")
    [void]$sb.AppendLine("    $(& $stat $Articles.Count (Tr 'digest.stat_digest'))")
    [void]$sb.AppendLine("    $(& $stat $catCount (Tr 'digest.stat_categories'))")
    [void]$sb.AppendLine('  </tr></table>')

    # Introduction
    [void]$sb.AppendLine('  <div class="nl-content" style="background:#ffffff;padding:18px 30px 14px;">')
    [void]$sb.AppendLine("    <p class=`"nl-text`" style=`"margin:0;color:#444;font-size:13px;line-height:1.6;`">$(& $esc (Tr 'digest.intro' $userName))</p>")
    [void]$sb.AppendLine('  </div>')

    # Don't miss
    $medals = @('🥇', '🥈', '🥉')
    [void]$sb.AppendLine('  <div class="nl-retenir" style="background:#e8f4fd;border-left:4px solid #1a73e8;padding:15px 20px;margin:0;">')
    [void]$sb.AppendLine("    <p class=`"nl-retenir-title`" style=`"margin:0 0 6px;font-weight:bold;color:#1a73e8;font-size:14px;`">$(& $esc (Tr 'digest.highlights'))</p>")
    for ($i = 0; $i -lt $highlights.Count; $i++) {
        $a    = $highlights[$i]
        $meta = & $metaOf $a.category
        $sep  = if ($i -gt 0) { 'border-top:1px solid rgba(26,115,232,0.18);' } else { '' }
        [void]$sb.AppendLine("    <div style=`"padding:10px 0 4px;$sep`">")
        [void]$sb.AppendLine("      <div class=`"nl-cat`" style=`"font-size:11px;font-weight:bold;color:$($meta.Color);margin-bottom:3px;`">$($meta.Emoji) $(& $esc $a.category)</div>")
        [void]$sb.AppendLine("      <span style=`"font-size:14px;`">$($medals[$i])</span> <a class=`"nl-link`" href=`"$(& $escAttr $a.url)`" style=`"color:#1a73e8;font-weight:bold;font-size:14px;text-decoration:none;`">$(& $esc $a.title)</a>")
        [void]$sb.AppendLine("      <span class=`"nl-meta`" style=`"color:#888;font-size:12px;margin-left:8px;`">$(& $esc $a.feed) · $(& $fmtDate $a.date)</span>")
        if ($a.resume) {
            [void]$sb.AppendLine("      <p class=`"nl-retenir-list`" style=`"margin:5px 0 0;color:#333;font-size:13px;line-height:1.6;`">$(& $esc $a.resume)</p>")
        }
        [void]$sb.AppendLine('    </div>')
    }
    [void]$sb.AppendLine('  </div>')

    # Sections by category
    if ($catOrder.Count -gt 0) {
        [void]$sb.AppendLine('  <div class="nl-content" style="background:#ffffff;padding:10px 30px 20px;">')
        foreach ($cat in $catOrder.Keys) {
            $meta = & $metaOf $cat
            [void]$sb.AppendLine("    <h2 class=`"nl-cat`" style=`"color:$($meta.Color);border-bottom:2px solid $($meta.Color);padding-bottom:6px;font-size:16px;margin-top:25px;`">$($meta.Emoji) $(& $esc $meta.Label)</h2>")
            foreach ($a in @($catOrder[$cat])) {
                [void]$sb.AppendLine('    <div class="nl-article" style="padding:12px 0;border-bottom:1px solid #f5f5f5;">')
                [void]$sb.AppendLine("      <a class=`"nl-link`" href=`"$(& $escAttr $a.url)`" style=`"color:#1a73e8;font-weight:bold;font-size:14px;text-decoration:none;`">$(& $esc $a.title)</a>")
                [void]$sb.AppendLine("      <span class=`"nl-meta`" style=`"color:#888;font-size:12px;margin-left:8px;`">$(& $esc $a.feed) · $(& $fmtDate $a.date)</span>")
                if ($a.resume) {
                    [void]$sb.AppendLine("      <p class=`"nl-text`" style=`"margin:6px 0 0;color:#444;font-size:13px;line-height:1.6;`">$(& $esc $a.resume)</p>")
                }
                [void]$sb.AppendLine('    </div>')
            }
        }
        [void]$sb.AppendLine('  </div>')
    }

    # Footer
    [void]$sb.AppendLine('  <div class="nl-footer" style="background:#f8f9fa;border-radius:0 0 8px 8px;padding:12px 20px;border-top:1px solid #e0e0e0;">')
    [void]$sb.AppendLine("    <p class=`"nl-footer-text`" style=`"color:#888;font-size:11px;margin:0;text-align:center;`">$(& $esc (Tr 'digest.footer' $WeekLabel $Articles.Count $TotalCount))</p>")
    [void]$sb.AppendLine("    <p style=`"color:#ddd;font-size:9px;margin:3px 0 0;text-align:center;`">Digest v$ScriptVersion</p>")
    [void]$sb.AppendLine('  </div>')
    [void]$sb.AppendLine('</div></body></html>')

    return $sb.ToString()
}

# ─── E-mail sending ─────────────────────────────────────────────────────────────
function Send-DigestEmail {
    param([string]$HtmlContent, [PSCustomObject]$Profile, [string]$Subject)

    $tmpHtml = "/tmp/digest-$($Profile.name.ToLower())-$(Get-Date -Format 'yyyyMMddHHmm').html"

    # Tracking pixel
    if ($script:TrackingUrl) {
        $raw   = [System.Text.Encoding]::UTF8.GetBytes("$($Profile.name.ToLower()):$(Get-Date -Format 'yyyy-MM-dd')-digest")
        $token = [Convert]::ToBase64String($raw) -replace '\+','-' -replace '/','_' -replace '=',''
        $pixel = "<img src='$($script:TrackingUrl)/t/$token' width='1' height='1' style='display:none;' alt='' />"
        $HtmlContent = $HtmlContent -replace '(?i)</body>', "$pixel</body>"
    }

    [System.IO.File]::WriteAllText($tmpHtml, $HtmlContent, [System.Text.Encoding]::UTF8)

    $env:MOSAIC_HTML_FILE      = $tmpHtml
    $env:MOSAIC_MAIL_FROM      = $script:MailFrom
    $env:MOSAIC_MAIL_FROM_NAME = $script:MailFromName
    $env:MOSAIC_MAIL_TO        = $Profile.email
    $env:MOSAIC_SUBJECT    = $Subject

    # Same transport as the normal newsletter (Mail-Transport.ps1): direct SMTP or msmtp
    Set-MailTransportEnv -Config $script:cfg
    $result = $script:SendMailPy | python3 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Digest e-mail sending failed: $result" }
    Remove-Item $tmpHtml -Force -ErrorAction SilentlyContinue
    Write-Log "Digest e-mail sent → $($Profile.email)" -UserName $Profile.name
}

# ─── Archive the cache ────────────────────────────────────────────────────────
function Archive-DigestCache {
    param([string]$CacheFile)
    $archiveDir = "$(Split-Path $CacheFile -Parent)/digest_archives"
    if (-not (Test-Path $archiveDir)) { New-Item -ItemType Directory -Path $archiveDir -Force | Out-Null }
    $archiveName = "digest_week_${weekNum}_${year}.json"
    Copy-Item $CacheFile "$archiveDir/$archiveName" -Force
    Remove-Item $CacheFile -Force
}

# ─── Main pipeline ───────────────────────────────────────────────────────
try {
    Add-Type -AssemblyName System.Web -ErrorAction SilentlyContinue

    $html    = Build-DigestHtml -Articles $selected -Profile $profile -WeekLabel $weekLabel -TotalCount $allArticles.Count
    $subject = Tr 'digest.subject' $weekLabel

    if ($PreviewFile) {
        [System.IO.File]::WriteAllText($PreviewFile, $html, [System.Text.Encoding]::UTF8)
        Write-Log "Preview written: $PreviewFile ($($selected.Count) articles) — nothing sent, cache not archived" -UserName $profile.name
        exit 0
    }

    $archiveDir = "$BaseDir/archives/$userName"
    $dayKey     = (Get-Date -Format 'yyyy-MM-dd') + '-digest'
    if (-not (Test-MailConfigured -Config $cfg)) {
        # No e-mail settings: the digest is kept in the archives, readable in the interface
        if (-not (Test-Path $archiveDir)) { New-Item -ItemType Directory -Path $archiveDir -Force | Out-Null }
        [System.IO.File]::WriteAllText("$archiveDir/$dayKey.html", $html, [System.Text.Encoding]::UTF8)
        Save-DeliveryStatus -ArchiveDir $archiveDir -Key $dayKey -Status 'archived'
        Archive-DigestCache -CacheFile $cacheFile
        Write-Log "No e-mail settings: digest archived only ($archiveDir/$dayKey.html)" -Level "WARN" -UserName $profile.name
    } else {
        Send-DigestEmail -HtmlContent $html -Profile $profile -Subject $subject
        Save-DeliveryStatus -ArchiveDir $archiveDir -Key $dayKey -Status 'sent'

        Archive-DigestCache -CacheFile $cacheFile

        Write-Log "Digest sent — $($selected.Count) articles, subject: $subject" -UserName $profile.name
    }

} catch {
    Write-Log "Digest error: $_ — falling back to the normal newsletter" -Level "ERROR" -UserName $profile.name
    Invoke-NewsletterFallback -Reason "exception: $_"
}

Write-Log "════ End Digest v$ScriptVersion ════" -UserName $profile.name
