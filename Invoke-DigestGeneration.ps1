<#
.SYNOPSIS
    Mosaic Sunday digest — the whole week of a daily subscriber in one e-mail (issue #7): an editorial
    written by the summaries model, the top stories with their summary, the videos of the week, then every
    other article sent during the week, by category.
    On failure (empty cache, error) it generates a normal newsletter instead.
.NOTES
    Called by the scheduler on Sundays instead of the daily newsletter.
    Source: the articles of the week in the state database (table digest_cache, issue #22)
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
$ScriptVersion = "1.8.1"
$BaseDir       = if ($env:MOSAIC_DIR) { $env:MOSAIC_DIR.TrimEnd('/') } else { $PSScriptRoot }
. (Join-Path $PSScriptRoot 'lib/Mosaic.Mail.ps1')
. (Join-Path $PSScriptRoot 'lib/Mosaic.I18n.ps1')
. (Join-Path $PSScriptRoot 'lib/Mosaic.Llm.ps1')

# ─── Config ──────────────────────────────────────────────────────────────────
$EnvFile = "$BaseDir/.env"
if (-not (Test-Path $EnvFile)) { Write-Error "Missing config: $EnvFile"; exit 1 }

$cfg = @{}
Get-Content $EnvFile | Where-Object { $_ -match '^\s*[^#]' -and $_ -match '=' } | ForEach-Object {
    $k, $v = $_ -split '=', 2; $cfg[$k.Trim()] = $v.Trim()
}
# Old (French) setting names still read until Mosaic 2.0; the worker renames them in the files (issue #19)
. (Join-Path $PSScriptRoot 'lib/Mosaic.Config.ps1')
$null = Rename-SettingKey -Setting $cfg

$MailFrom      = if ($cfg["MAIL_FROM"])     { $cfg["MAIL_FROM"] }     else { "mosaic@localhost" }
# Digest content (issue #7): no cap by default; the optional caps drop the lowest scores
$DigestMaxArticles = if ($cfg["DIGEST_MAX_ARTICLES"] -match '^\d+$') { [int]$cfg["DIGEST_MAX_ARTICLES"] } else { 0 }
$DigestMaxPerCat   = if ($cfg["DIGEST_MAX_PER_CAT"]  -match '^\d+$') { [int]$cfg["DIGEST_MAX_PER_CAT"] }  else { 0 }
$DigestTop         = if ($cfg["DIGEST_TOP"]          -match '^\d+$') { [int]$cfg["DIGEST_TOP"] }          else { 6 }
$DigestMaxVideos   = if ($cfg["DIGEST_MAX_VIDEOS"]   -match '^\d+$') { [int]$cfg["DIGEST_MAX_VIDEOS"] }   else { 8 }
$DigestMaxBytes    = if ($cfg["DIGEST_MAX_BYTES"]    -match '^\d+$') { [int]$cfg["DIGEST_MAX_BYTES"] }    else { 95000 }
$DigestEditorial   = $cfg["DIGEST_EDITORIAL"] -ne 'false'
$script:DigestEditorialTimeoutSec = if ($cfg["DIGEST_EDITORIAL_TIMEOUT_SEC"] -match '^\d+$') { [int]$cfg["DIGEST_EDITORIAL_TIMEOUT_SEC"] } else { 300 }
$DefaultScoreThreshold = if ($cfg["DEFAULT_SCORE_THRESHOLD"] -match '^\d+$') { [int]$cfg["DEFAULT_SCORE_THRESHOLD"] } else { 7 }
Import-LlmSetting -Config $cfg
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

# ─── Digest content (issue #7) ───────────────────────────────────────────────
# Every item of the weekly cache was already selected and summarised during the week: the digest only
# sorts them. Articles at or above the reader's threshold, sorted by score then date:
#   Top    = the best ones, at most $TopPerCategory of the same category, shown with their summary
#   Rest   = every other article, by category (categories ordered by their best score), titles only
#   Videos = the best videos, at most $VideosPerCategory of the same category
# $MaxArticles / $MaxPerCategory: optional caps (0 = none) that drop the lowest scores.
function Select-DigestContent {
    param(
        [object[]]$Items,
        [int]$Threshold = 7,
        [int]$TopCount = 6,
        [int]$TopPerCategory = 2,
        [int]$MaxArticles = 0,
        [int]$MaxPerCategory = 0,
        [int]$MaxVideos = 8,
        [int]$VideosPerCategory = 2
    )
    $order = @(@{ Expression = { [int]$_.score }; Descending = $true }, @{ Expression = { [string]$_.date }; Descending = $true })
    $kept = @($Items | Where-Object { $_ -and [int]$_.score -ge $Threshold })
    $articles = @($kept | Where-Object { [string]$_.kind -ne 'video' } | Sort-Object -Property $order -Stable)
    $videos   = @($kept | Where-Object { [string]$_.kind -eq 'video' } | Sort-Object -Property $order -Stable)

    if ($MaxPerCategory -gt 0) {
        $perCat = @{}
        $articles = @($articles | Where-Object {
            $c = [string]$_.category; $perCat[$c] = 1 + [int]$perCat[$c]; $perCat[$c] -le $MaxPerCategory })
    }
    if ($MaxArticles -gt 0) { $articles = @($articles | Select-Object -First $MaxArticles) }

    $top = [System.Collections.Generic.List[object]]::new()
    $topCat = @{}
    foreach ($a in $articles) {
        if ($top.Count -ge $TopCount) { break }
        $c = [string]$a.category
        if ([int]$topCat[$c] -ge $TopPerCategory) { continue }
        $topCat[$c] = 1 + [int]$topCat[$c]
        $top.Add($a)
    }
    $rest = [ordered]@{}
    foreach ($a in $articles) {
        if ($top.Contains($a)) { continue }
        $c = [string]$a.category
        if (-not $rest.Contains($c)) { $rest[$c] = [System.Collections.Generic.List[object]]::new() }
        $rest[$c].Add($a)
    }
    $vids = [System.Collections.Generic.List[object]]::new()
    $vidCat = @{}
    foreach ($v in $videos) {
        if ($vids.Count -ge $MaxVideos) { break }
        $c = [string]$v.category
        if ([int]$vidCat[$c] -ge $VideosPerCategory) { continue }
        $vidCat[$c] = 1 + [int]$vidCat[$c]
        $vids.Add($v)
    }
    [pscustomobject]@{ Top = @($top); Rest = $rest; Videos = @($vids); ArticleCount = $articles.Count }
}

# Id of a YouTube video ('' when the address is not a YouTube video)
function Get-YoutubeVideoId([string]$Url) {
    $m = [regex]::Match([string]$Url, '(?:youtube\.com/(?:watch\?(?:.*&)?v=|shorts/|embed/)|youtu\.be/)([A-Za-z0-9_-]{11})')
    if ($m.Success) { $m.Groups[1].Value } else { '' }
}

# ─── Editorial of the week ───────────────────────────────────────────────────
# Prompt: the titles of the week, grouped by category. The model writes; it scores and selects nothing.
function Get-DigestEditorialPrompt {
    param([string]$Template, [object[]]$Articles, [string]$UserName, [string]$LanguageName)
    $byCat = [ordered]@{}
    foreach ($a in $Articles) {
        $c = [string]$a.category
        if (-not $byCat.Contains($c)) { $byCat[$c] = [System.Collections.Generic.List[string]]::new() }
        $byCat[$c].Add("- $(([string]$a.title) -replace '\s+', ' ')")
    }
    $list = ($byCat.Keys | ForEach-Object { "$_`n$($byCat[$_] -join "`n")" }) -join "`n`n"
    $Template.Replace('{{USER_NAME}}', $UserName).Replace('{{LANGUAGE}}', $LanguageName).
        Replace('{{COUNT}}', [string]@($Articles).Count).Replace('{{ARTICLES}}', $list)
}

# Plain text of the answer: no reasoning block, code fence, heading or markdown emphasis; at most 1200
# characters, cut at the end of a sentence
function ConvertTo-DigestEditorialText([string]$Raw) {
    $t = [regex]::Replace([string]$Raw, '(?si)<think>.*?</think>', '')
    $t = [regex]::Replace($t, '(?m)^\s*```.*$', '')
    $t = [regex]::Replace($t, '(?m)^\s*#+\s.*$', '')
    $t = $t -replace '\*\*|__', ''
    $paras = @([regex]::Split($t.Trim(), '\n\s*\n') | ForEach-Object { ($_ -replace '\s+', ' ').Trim() } | Where-Object { $_ })
    $t = $paras -join "`n`n"
    if ($t.Length -gt 1200) {
        $cut = $t.Substring(0, 1200)
        $end = [math]::Max($cut.LastIndexOf('. '), [math]::Max($cut.LastIndexOf('! '), $cut.LastIndexOf('? ')))
        $t = if ($end -gt 0) { $cut.Substring(0, $end + 1) } else { $cut.TrimEnd() }
    }
    $t
}

# One call with the model of the summaries pass (and its fast mode). Returns $null when the call fails
# or answers nothing: the digest is then sent without editorial.
function Invoke-DigestEditorial {
    param([object[]]$Articles, $Profile, [string]$Template, [string]$LanguageName)
    $v = Resolve-PassModel -Profile $Profile -Pass Summary
    $prompt = Get-DigestEditorialPrompt -Template $Template -Articles $Articles -UserName ([string]$Profile.name) -LanguageName $LanguageName
    try {
        $raw  = Invoke-LLMCall -Provider $v.Provider -Model $v.Model -Prompt $prompt -Temperature 0.5 `
                               -Think $v.Think -NumCtx $v.NumCtx -TimeoutSec ([int]$script:DigestEditorialTimeoutSec)
        $text = ConvertTo-DigestEditorialText ([string]$raw)
        if (-not $text) {
            Write-Log "Weekly editorial not written: empty answer from $($v.Model)" -Level 'WARN' -UserName $Profile.name
            return $null
        }
        Write-Log "Weekly editorial written by $($v.Model) ($($text.Length) characters)" -UserName $Profile.name
        return $text
    } catch {
        Write-Log "Weekly editorial not written ($($v.Model)): $_" -Level 'WARN' -UserName $Profile.name
        return $null
    }
}

# ─── HTML ─────────────────────────────────────────────────────────────────────
# Every style is inline (mail clients often ignore header style sheets);
# the <style> block only serves dark mode, with the same classes as the normal newsletter.
# $RestLimit: number of "everything else" articles shown (-1 = all); the others are counted in one line.
function Build-DigestHtml {
    param($Content, [string]$Editorial, $Profile, [string]$WeekLabel, [int]$RestLimit = -1)

    $userName = $Profile.name
    $esc      = { param($t) [System.Web.HttpUtility]::HtmlEncode([string]$t) }
    $escAttr  = { param($t) [System.Web.HttpUtility]::HtmlAttributeEncode([string]$t) }
    $fmtDate  = {
        param($d)
        try { return ([datetime]::Parse([string]$d, [System.Globalization.CultureInfo]::InvariantCulture)).ToString((Tr 'date.short'), $script:Culture) }
        catch { return [string]$d }
    }
    $metaOf = { param($cat) Get-CategoryMeta ([string]$cat) }
    $catLabel = {
        param($cat)
        $meta = & $metaOf $cat
        "<div class=`"nl-cat`" style=`"font-size:11px;font-weight:bold;color:$($meta.Color);margin-bottom:3px;`">$($meta.Emoji) $(& $esc $meta.Label)</div>"
    }

    $restAll   = @($Content.Rest.Values | ForEach-Object { $_ })
    $restCount = $restAll.Count
    $shown     = if ($RestLimit -ge 0) { [math]::Min($RestLimit, $restCount) } else { $restCount }
    $allCats   = @(@($Content.Top) + $restAll + @($Content.Videos) | ForEach-Object { [string]$_.category } | Select-Object -Unique)

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine("<!DOCTYPE html><html lang=`"$(Tr 'html_lang')`"><head>")
    [void]$sb.AppendLine('<meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light dark">')
    [void]$sb.AppendLine("<title>Mosaic Digest — $(& $esc $WeekLabel)</title>")
    [void]$sb.AppendLine('<style>@media (prefers-color-scheme:dark){body{background:#0f0f1a!important}.nl-header{background:#1a1a2e!important}.nl-header h1{color:#ffffff!important}.nl-header p{color:#b0bec5!important}.nl-stats{background:#16213e!important}.nl-content{background:#1e1e2e!important}.nl-highlights{background:#162033!important;border-left-color:#4a9eff!important}.nl-highlights-title{color:#7ab3f5!important}.nl-highlights-list{color:#c8d0e0!important}.nl-article{border-bottom-color:#2d2d3d!important}.nl-link{color:#7ab3f5!important}.nl-text{color:#c8c8c8!important}.nl-meta{color:#999!important}.nl-footer{background:#141422!important;border-top-color:#2d2d3d!important}.nl-footer-text{color:#777!important}.nl-cat{filter:brightness(1.9)!important}}</style></head>')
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
    [void]$sb.AppendLine("    $(& $stat $Content.ArticleCount (& $esc (Tr 'digest.stat_week')))")
    [void]$sb.AppendLine("    $(& $stat @($Content.Videos).Count (& $esc (Tr 'digest.stat_videos')))")
    [void]$sb.AppendLine("    $(& $stat $allCats.Count (& $esc (Tr 'digest.stat_categories')))")
    [void]$sb.AppendLine('  </tr></table>')

    # Introduction, then the editorial
    [void]$sb.AppendLine('  <div class="nl-content" style="background:#ffffff;padding:18px 30px 14px;">')
    [void]$sb.AppendLine("    <p class=`"nl-text`" style=`"margin:0;color:#444;font-size:13px;line-height:1.6;`">$(& $esc (Tr 'digest.intro' $userName))</p>")
    if ($Editorial) {
        [void]$sb.AppendLine("    <h2 class=`"nl-highlights-title`" style=`"margin:18px 0 6px;color:#1a73e8;font-size:15px;`">$(& $esc (Tr 'digest.editorial'))</h2>")
        foreach ($para in ($Editorial -split "\n\s*\n")) {
            [void]$sb.AppendLine("    <p class=`"nl-text`" style=`"margin:0 0 8px;color:#333;font-size:14px;line-height:1.7;`">$(& $esc $para.Trim())</p>")
        }
    }
    [void]$sb.AppendLine('  </div>')

    # Top stories, with their summary
    if (@($Content.Top).Count -gt 0) {
        [void]$sb.AppendLine('  <div class="nl-highlights" style="background:#e8f4fd;border-left:4px solid #1a73e8;padding:15px 20px;margin:0;">')
        [void]$sb.AppendLine("    <p class=`"nl-highlights-title`" style=`"margin:0 0 6px;font-weight:bold;color:#1a73e8;font-size:14px;`">$(& $esc (Tr 'digest.top'))</p>")
        $i = 0
        foreach ($a in @($Content.Top)) {
            $sep = if ($i -gt 0) { 'border-top:1px solid rgba(26,115,232,0.18);' } else { '' }
            [void]$sb.AppendLine("    <div style=`"padding:10px 0 4px;$sep`">")
            [void]$sb.AppendLine("      $(& $catLabel $a.category)")
            [void]$sb.AppendLine("      <a class=`"nl-link`" href=`"$(& $escAttr $a.url)`" style=`"color:#1a73e8;font-weight:bold;font-size:14px;text-decoration:none;`">$(& $esc $a.title)</a>")
            [void]$sb.AppendLine("      <span class=`"nl-meta`" style=`"color:#888;font-size:12px;margin-left:8px;`">$(& $esc $a.feed) · $(& $fmtDate $a.date)</span>")
            if ($a.summary) {
                [void]$sb.AppendLine("      <p class=`"nl-highlights-list`" style=`"margin:5px 0 0;color:#333;font-size:13px;line-height:1.6;`">$(& $esc $a.summary)</p>")
            }
            [void]$sb.AppendLine('    </div>')
            $i++
        }
        [void]$sb.AppendLine('  </div>')
    }

    # Videos of the week, with their thumbnail
    if (@($Content.Videos).Count -gt 0) {
        [void]$sb.AppendLine('  <div class="nl-content" style="background:#ffffff;padding:14px 30px 6px;">')
        [void]$sb.AppendLine("    <h2 style=`"color:#c4302b;border-bottom:2px solid #c4302b;padding-bottom:6px;font-size:16px;margin:6px 0 8px;`">$(& $esc (Tr 'digest.videos'))</h2>")
        foreach ($v in @($Content.Videos)) {
            $id = Get-YoutubeVideoId $v.url
            [void]$sb.AppendLine('    <table class="nl-article" role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-bottom:1px solid #f5f5f5;"><tr>')
            if ($id) {
                [void]$sb.AppendLine("      <td width=`"132`" style=`"padding:8px 12px 8px 0;vertical-align:top;`"><a href=`"$(& $escAttr $v.url)`"><img src=`"https://i.ytimg.com/vi/$id/mqdefault.jpg`" width=`"120`" height=`"68`" alt=`"`" style=`"display:block;border-radius:4px;border:0;`"></a></td>")
            }
            [void]$sb.AppendLine("      <td style=`"padding:8px 0;vertical-align:top;`">$(& $catLabel $v.category)<a class=`"nl-link`" href=`"$(& $escAttr $v.url)`" style=`"color:#1a73e8;font-weight:bold;font-size:14px;text-decoration:none;`">$(& $esc $v.title)</a><br><span class=`"nl-meta`" style=`"color:#888;font-size:12px;`">$(& $esc $v.feed) · $(& $fmtDate $v.date)</span></td>")
            [void]$sb.AppendLine('    </tr></table>')
        }
        [void]$sb.AppendLine('  </div>')
    }

    # Everything else: one line per article, by category
    if ($restCount -gt 0) {
        [void]$sb.AppendLine('  <div class="nl-content" style="background:#ffffff;padding:10px 30px 20px;">')
        [void]$sb.AppendLine("    <h2 style=`"color:#1a1a2e;font-size:16px;margin:14px 0 4px;`">$(& $esc (Tr 'digest.rest'))</h2>")
        $n = 0
        foreach ($cat in $Content.Rest.Keys) {
            if ($n -ge $shown) { break }
            $meta = & $metaOf $cat
            [void]$sb.AppendLine("    <h3 class=`"nl-cat`" style=`"color:$($meta.Color);border-bottom:1px solid $($meta.Color);padding-bottom:4px;font-size:14px;margin:18px 0 4px;`">$($meta.Emoji) $(& $esc $meta.Label)</h3>")
            foreach ($a in @($Content.Rest[$cat])) {
                if ($n -ge $shown) { break }
                [void]$sb.AppendLine("    <div class=`"nl-article`" style=`"padding:5px 0;border-bottom:1px solid #f5f5f5;font-size:13px;line-height:1.5;`"><a class=`"nl-link`" href=`"$(& $escAttr $a.url)`" style=`"color:#1a73e8;text-decoration:none;`">$(& $esc $a.title)</a> <span class=`"nl-meta`" style=`"color:#888;font-size:12px;`">· $(& $esc $a.feed) · $(& $fmtDate $a.date)</span></div>")
                $n++
            }
        }
        if ($shown -lt $restCount) {
            [void]$sb.AppendLine("    <p class=`"nl-meta`" style=`"color:#888;font-size:12px;margin:14px 0 0;`">$(& $esc (Tr 'digest.more' ($restCount - $shown)))</p>")
        }
        [void]$sb.AppendLine('  </div>')
    }

    # Footer
    [void]$sb.AppendLine('  <div class="nl-footer" style="background:#f8f9fa;border-radius:0 0 8px 8px;padding:12px 20px;border-top:1px solid #e0e0e0;">')
    [void]$sb.AppendLine("    <p class=`"nl-footer-text`" style=`"color:#888;font-size:11px;margin:0;text-align:center;`">$(& $esc (Tr 'digest.footer' $WeekLabel $Content.ArticleCount @($Content.Videos).Count))</p>")
    [void]$sb.AppendLine("    <p style=`"color:#ddd;font-size:9px;margin:3px 0 0;text-align:center;`">Digest v$ScriptVersion</p>")
    [void]$sb.AppendLine('  </div>')
    [void]$sb.AppendLine('</div></body></html>')

    return $sb.ToString()
}

# Size guard: Gmail clips messages above about 102 KB ("[Message clipped]"). Above $MaxBytes, the last
# articles of "everything else" are left out (the most shown that fits) and counted in one line.
function Get-DigestHtml {
    param($Content, [string]$Editorial, $Profile, [string]$WeekLabel, [int]$MaxBytes = 95000)
    $html = Build-DigestHtml -Content $Content -Editorial $Editorial -Profile $Profile -WeekLabel $WeekLabel
    if ($MaxBytes -le 0 -or [System.Text.Encoding]::UTF8.GetByteCount($html) -le $MaxBytes) { return $html }
    $lo = 0; $hi = @($Content.Rest.Values | ForEach-Object { $_ }).Count - 1
    $best = Build-DigestHtml -Content $Content -Editorial $Editorial -Profile $Profile -WeekLabel $WeekLabel -RestLimit 0
    while ($lo -le $hi) {
        $mid = [int][math]::Floor(($lo + $hi) / 2)
        $try = Build-DigestHtml -Content $Content -Editorial $Editorial -Profile $Profile -WeekLabel $WeekLabel -RestLimit $mid
        if ([System.Text.Encoding]::UTF8.GetByteCount($try) -le $MaxBytes) { $best = $try; $lo = $mid + 1 } else { $hi = $mid - 1 }
    }
    Write-Log "Digest above $MaxBytes bytes: the last articles of the rest are counted instead of listed" -Level 'WARN' -UserName $Profile.name
    return $best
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
$null = Rename-ProfileKey -Profile $profile   # old setting names (issue #19)
$language = if ($profile.PSObject.Properties['language'] -and $profile.language) { [string]$profile.language } else { $DefaultLanguage }
Import-MosaicString -BaseDir $BaseDir -Lang $language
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
$weekNum   = [int](Get-Date -UFormat "%V")
$year      = (Get-Date).Year

# The articles of the week: table digest_cache of the state database (issue #22; an old
# weekly_digest_cache.json is imported the first time), or, for a preview, an archived week (-CacheOverride)
$cache = $null
try {
    if ($CacheOverride) {
        if (-not (Test-Path $CacheOverride)) { Invoke-NewsletterFallback -Reason "no digest cache ($CacheOverride)"; exit 0 }
        $cache = Get-Content $CacheOverride -Raw | ConvertFrom-Json
    } else {
        $cache = Invoke-StateDb -Root $BaseDir -Command 'digest-get' -Data @{
            user = $userName; legacy = "$UsersDir/$userName/weekly_digest_cache.json" }
    }
} catch {
    Invoke-NewsletterFallback -Reason "unreadable digest cache: $_"
    exit 0
}
if (-not $cache) {
    Invoke-NewsletterFallback -Reason "no digest cache (first Sunday?)"
    exit 0
}
# Entries written before issue #19 have their summary under "resume"
foreach ($entry in @($cache.articles)) {
    if ($entry -and -not $entry.PSObject.Properties['summary'] -and $entry.PSObject.Properties['resume']) {
        $entry | Add-Member -NotePropertyName 'summary' -NotePropertyValue $entry.resume
    }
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

# ─── Digest content ──────────────────────────────────────────────────────────
$threshold = if ($null -ne $profile.score_threshold) { [int]$profile.score_threshold } else { $DefaultScoreThreshold }
$content = Select-DigestContent -Items $allArticles -Threshold $threshold -TopCount $DigestTop `
                                -MaxArticles $DigestMaxArticles -MaxPerCategory $DigestMaxPerCat -MaxVideos $DigestMaxVideos
if ($content.ArticleCount -eq 0 -and @($content.Videos).Count -eq 0) {
    Invoke-NewsletterFallback -Reason "no item at or above the threshold ($threshold) in the digest cache"
    exit 0
}
Write-Log "$($content.ArticleCount) article(s) (top $(@($content.Top).Count)) and $(@($content.Videos).Count) video(s) in the digest (threshold ≥ $threshold)" -UserName $profile.name

# ─── Week label ───────────────────────────────────────────────────────────────
$monday      = [System.Globalization.ISOWeek]::ToDateTime([int]$cache.year, [int]$cache.week, [DayOfWeek]::Monday)
$saturday    = $monday.AddDays(5)
$dayMonth    = Tr 'date.day_month'
$weekLabel   = Tr 'digest.week_label' $cache.week $monday.ToString($dayMonth, $Culture) $saturday.ToString($dayMonth, $Culture)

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

    # Same transport as the normal newsletter (lib/Mosaic.Mail.ps1): direct SMTP or msmtp
    Set-MailTransportEnv -Config $script:cfg
    $result = $script:SendMailPy | python3 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Digest e-mail sending failed: $result" }
    Remove-Item $tmpHtml -Force -ErrorAction SilentlyContinue
    Write-Log "Digest e-mail sent → $($Profile.email)" -UserName $Profile.name
}

# ─── Archive the cache ────────────────────────────────────────────────────────
function Backup-DigestCache {
    # The week sent is kept as users/<n>/digest_archives/digest_week_<week>_<year>.json (a preview can read it
    # again with -CacheOverride), then removed from the database
    param($Cache)
    $archiveDir = "$UsersDir/$userName/digest_archives"
    if (-not (Test-Path $archiveDir)) { New-Item -ItemType Directory -Path $archiveDir -Force | Out-Null }
    $archiveName = "digest_week_$($Cache.week)_$($Cache.year).json"
    Write-TextAtomic -Path "$archiveDir/$archiveName" -Text ($Cache | ConvertTo-Json -Depth 6)
    [void](Invoke-StateDb -Root $BaseDir -Command 'digest-clear' -Data @{ user = $userName; year = [int]$Cache.year; week = [int]$Cache.week })
}

# ─── Main pipeline ───────────────────────────────────────────────────────
try {
    Add-Type -AssemblyName System.Web -ErrorAction SilentlyContinue

    $editorial = $null
    if ($DigestEditorial -and $content.ArticleCount -gt 0) {
        $promptFile = Get-PromptPath -BaseDir $BaseDir -Lang $language -Name 'digest.txt'
        if (Test-Path $promptFile) {
            $articlesOfWeek = @($content.Top) + @($content.Rest.Values | ForEach-Object { $_ })
            $editorial = Invoke-DigestEditorial -Articles $articlesOfWeek -Profile $profile -Template (Get-Content $promptFile -Raw) `
                                                -LanguageName (Get-LanguageName $language)
        } else {
            Write-Log "Weekly editorial not written: no prompt $promptFile" -Level "WARN" -UserName $profile.name
        }
    }
    $html    = Get-DigestHtml -Content $content -Editorial $editorial -Profile $profile -WeekLabel $weekLabel -MaxBytes $DigestMaxBytes
    $subject = Tr 'digest.subject' $weekLabel

    if ($PreviewFile) {
        [System.IO.File]::WriteAllText($PreviewFile, $html, [System.Text.Encoding]::UTF8)
        Write-Log "Preview written: $PreviewFile ($($content.ArticleCount) articles, $(@($content.Videos).Count) videos) — nothing sent, cache not archived" -UserName $profile.name
        exit 0
    }

    $archiveDir = "$BaseDir/archives/$userName"
    $dayKey     = (Get-Date -Format 'yyyy-MM-dd') + '-digest'
    if (-not (Test-MailConfigured -Config $cfg)) {
        # No e-mail settings: the digest is kept in the archives, readable in the interface
        if (-not (Test-Path $archiveDir)) { New-Item -ItemType Directory -Path $archiveDir -Force | Out-Null }
        [System.IO.File]::WriteAllText("$archiveDir/$dayKey.html", $html, [System.Text.Encoding]::UTF8)
        Save-DeliveryStatus -ArchiveDir $archiveDir -Key $dayKey -Status 'archived'
        Backup-DigestCache -Cache $cache
        Write-Log "No e-mail settings: digest archived only ($archiveDir/$dayKey.html)" -Level "WARN" -UserName $profile.name
    } else {
        Send-DigestEmail -HtmlContent $html -Profile $profile -Subject $subject
        Save-DeliveryStatus -ArchiveDir $archiveDir -Key $dayKey -Status 'sent'

        Backup-DigestCache -Cache $cache

        Write-Log "Digest sent — $($content.ArticleCount) articles, $(@($content.Videos).Count) videos, subject: $subject" -UserName $profile.name
    }

} catch {
    Write-Log "Digest error: $_ — falling back to the normal newsletter" -Level "ERROR" -UserName $profile.name
    Invoke-NewsletterFallback -Reason "exception: $_"
}

Write-Log "════ End Digest v$ScriptVersion ════" -UserName $profile.name
