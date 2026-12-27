# Rendering of the newsletter (dot-sourced by Invoke-NewsletterGeneration.ps1): HTML of the e-mail, Markdown
# archive (regexes with inline (?si): invariant 3), tracking pixel, and small text helpers. Functions only: the
# settings they use come from the script that loads this file and are read when a function runs.

function Format-Elapsed([System.TimeSpan]$ts) {
    if ($ts.TotalSeconds -lt 60) { return "$([math]::Round($ts.TotalSeconds))s" }
    return "$([math]::Floor($ts.TotalMinutes))min $($ts.Seconds)s"
}

function ConvertTo-HtmlEncoded([string]$Text) {
    if (-not $Text) { return "" }
    return $Text -replace '&','&amp;' -replace '<','&lt;' -replace '>','&gt;' -replace '"','&quot;'
}

function Remove-HtmlTag {
    param([string]$Text)
    if (-not $Text) { return "" }
    $Text = [regex]::Replace($Text, '<[^>]+>', ' ')
    $Text = $Text -replace '&amp;','&' -replace '&lt;','<' -replace '&gt;','>' `
                  -replace '&quot;','"' -replace '&#39;',"'" -replace '&nbsp;',' '
    return ([regex]::Replace($Text, '\s+', ' ')).Trim()
}

function Get-NewsletterItemCount {
    param(
        [System.Collections.Specialized.OrderedDictionary]$Items,
        [bool]$Video
    )
    $count = 0
    if ($Items) {
        foreach ($category in @($Items.Keys)) {
            foreach ($item in @($Items[$category])) {
                $isVideo = if ($item.PSObject.Properties['IsVideo']) { [bool]$item.IsVideo } else { $false }
                if ($isVideo -eq $Video) { $count++ }
            }
        }
    }
    $count
}

function New-NewsletterSourceStat {
    <#
    .SYNOPSIS
        Builds the source/item counts shared by the newsletter footer and generation report (issue #27).
    .DESCRIPTION
        SourceResults contains one entry per feed attempted during collection: Url, Type (RSS or YouTube),
        Category and Failed. When Profile is supplied, only its enabled categories and feed_overrides count.
        AnalysedArticles is the post-deduplication/post-seen selection sent to scoring. KeptArticles and
        KeptVideos are the final selections rendered in the newsletter.
    #>
    param(
        [object[]]$SourceResults = @(),
        [System.Collections.Specialized.OrderedDictionary]$AnalysedArticles,
        [System.Collections.Specialized.OrderedDictionary]$KeptArticles,
        [System.Collections.Specialized.OrderedDictionary]$KeptVideos = $null,
        [PSCustomObject]$Profile = $null
    )

    $sources = @{}
    foreach ($result in @($SourceResults)) {
        if (-not $result.Url) { continue }
        if ($Profile) {
            if (-not $Profile.categories -or $result.Category -notin $Profile.categories) { continue }
            if ($Profile.feed_overrides -and
                $Profile.feed_overrides.PSObject.Properties.Name -contains $result.Category) {
                $enabled = @($Profile.feed_overrides.($result.Category))
                if ($enabled.Count -gt 0 -and $result.Url -notin $enabled) { continue }
            }
        }
        $type = if ($result.Type -eq 'YouTube') { 'YouTube' } else { 'RSS' }
        if (-not $sources.ContainsKey($result.Url)) {
            $sources[$result.Url] = [pscustomobject]@{ Type = $type; Failed = [bool]$result.Failed; Succeeded = -not $result.Failed }
        }
        # A source present in several categories is read once. Any successful read clears its error.
        if (-not $result.Failed) {
            $sources[$result.Url].Failed = $false
            $sources[$result.Url].Succeeded = $true
        }
        elseif (-not $sources[$result.Url].Succeeded) {
            $sources[$result.Url].Failed = $true
        }
    }

    $rss = @($sources.Values | Where-Object Type -eq 'RSS')
    $youtube = @($sources.Values | Where-Object Type -eq 'YouTube')
    [pscustomobject]@{
        RssSources = $rss.Count
        RssFailed = @($rss | Where-Object Failed).Count
        YoutubeSources = $youtube.Count
        YoutubeFailed = @($youtube | Where-Object Failed).Count
        ArticlesAnalysed = Get-NewsletterItemCount -Items $AnalysedArticles -Video $false
        VideosAnalysed = Get-NewsletterItemCount -Items $AnalysedArticles -Video $true
        ArticlesKept = Get-NewsletterItemCount -Items $KeptArticles -Video $false
        VideosKept = Get-NewsletterItemCount -Items $KeptVideos -Video $true
    }
}

function Get-NewsletterSourceStatText {
    param([PSCustomObject]$SourceStat)
    if (-not $SourceStat) { return @() }
    $parts = @()
    if ($SourceStat.RssSources -gt 0 -or $SourceStat.ArticlesAnalysed -gt 0) {
        $key = if ($SourceStat.RssSources -eq 1) { 'footer.rss_source_one' } else { 'footer.rss_source_many' }
        $source = Tr $key $SourceStat.RssSources
        if ($SourceStat.RssFailed -gt 0) { $source = Tr 'footer.source_failed' $source $SourceStat.RssFailed }
        $parts += Tr 'footer.rss_counts' $source $SourceStat.ArticlesAnalysed $SourceStat.ArticlesKept
    }
    if ($SourceStat.YoutubeSources -gt 0) {
        $key = if ($SourceStat.YoutubeSources -eq 1) { 'footer.youtube_source_one' } else { 'footer.youtube_source_many' }
        $source = Tr $key $SourceStat.YoutubeSources
        if ($SourceStat.YoutubeFailed -gt 0) { $source = Tr 'footer.source_failed' $source $SourceStat.YoutubeFailed }
        $parts += Tr 'footer.youtube_counts' $source $SourceStat.VideosAnalysed $SourceStat.VideosKept
    }
    $parts
}

function Build-NewsletterHtml {
    param(
        [System.Collections.Specialized.OrderedDictionary]$ArticlesByCategory,
        [PSCustomObject]$AiResult,
        [PSCustomObject]$Profile,
        [string]$TimingStr,
        [System.Collections.Specialized.OrderedDictionary]$VideosByCategory = $null,
        [string]$DailyInfoIconHtml = "",
        [string]$DailyInfoBodyHtml = "",
        [string]$ModelInfo         = "",
        [PSCustomObject]$SourceStat = $null
    )

    $dateStr    = (Get-Date).ToString((Tr 'date.long'), $script:Culture)
    $summaryMap = $AiResult.SummaryMap
    $highlights   = $AiResult.Highlights

    $html = [System.Text.StringBuilder]::new()

    [void]$html.AppendLine('<!DOCTYPE html>')
    [void]$html.AppendLine("<html lang=`"$(Tr 'html_lang')`">")
    [void]$html.AppendLine('<head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light dark"><style>@media (max-width:600px){.d6-title-left{display:block!important;width:100%!important}.d6-title-right{display:block!important;width:100%!important;text-align:center!important;border-left:none!important;border-top:1px solid rgba(255,255,255,0.15)!important;padding:12px!important}.d6-data{width:50%!important;display:inline-block!important;box-sizing:border-box!important;vertical-align:top!important}.ephem-cell{width:50%!important;display:inline-block!important;box-sizing:border-box!important;vertical-align:top!important}.fete-cell{width:100%!important;display:block!important}}@media (prefers-color-scheme:dark){body{background:#0f0f1a!important}.nl-header{background-color:#1a1a2e!important;background:linear-gradient(160deg,#1a1a2e 45%,#005f73 100%)!important}.nl-header h1{color:#ffffff!important}.nl-header p{color:#b0bec5!important}.nl-header-city{color:#80cbc4!important}.nl-content{background:#1e1e2e!important}.nl-highlights{background:#162033!important;border-left-color:#4a9eff!important}.nl-highlights-title{color:#7ab3f5!important}.nl-highlights-list{color:#c8d0e0!important}.nl-article{border-bottom-color:#2d2d3d!important}.nl-link{color:#7ab3f5!important}.nl-yt-link{color:#e0e0e0!important}.nl-text{color:#c8c8c8!important}.nl-meta{color:#999!important}.nl-footer{background:#141422!important;border-top-color:#2d2d3d!important}.nl-footer-text{color:#777!important}}</style></head>')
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
    [void]$html.AppendLine("          <h1 style=`"color:#ffffff;margin:0 0 6px;font-size:22px;`">$(ConvertTo-HtmlEncoded (Tr 'header.title' $dateStr))</h1>")
    [void]$html.AppendLine("          <p style=`"color:#b0bec5;margin:0;font-size:12px;`">$(ConvertTo-HtmlEncoded (Tr 'header.subtitle' $Profile.name))</p>")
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

    if ($highlights -and $highlights.Count -gt 0) {
        [void]$html.AppendLine('  <div class="nl-highlights" style="background:#e8f4fd;border-left:4px solid #1a73e8;padding:15px 20px;margin:0;">')
        [void]$html.AppendLine("    <p class=`"nl-highlights-title`" style=`"margin:0 0 8px;font-weight:bold;color:#1a73e8;font-size:14px;`">$(ConvertTo-HtmlEncoded (Tr 'highlights.title'))</p>")
        [void]$html.AppendLine('    <ul class="nl-highlights-list" style="margin:0;padding-left:18px;color:#333;font-size:14px;line-height:1.8;">')
        foreach ($point in $highlights) {
            [void]$html.AppendLine("      <li>$(ConvertTo-HtmlEncoded $point)</li>")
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
        [void]$html.AppendLine("    <h2 style=`"color:$($meta.Color);border-bottom:2px solid $($meta.Color);padding-bottom:6px;font-size:16px;margin-top:25px;`">$($meta.Emoji) $(ConvertTo-HtmlEncoded $meta.Label)</h2>")

        foreach ($article in $selected) {
            $key       = if ($article.Link) { $article.Link } else { $article.Title }
            $summary    = $summaryMap[$key]
            $titleEsc  = ConvertTo-HtmlEncoded $article.Title
            $summaryEsc = ConvertTo-HtmlEncoded $summary
            $sourceEsc = ConvertTo-HtmlEncoded $article.Feed
            $dateDisp  = $article.Date.ToString((Tr 'date.short'), $script:Culture)
            $hrefAttr  = if ($article.Link) { " href=`"$(ConvertTo-HtmlEncoded $article.Link)`"" } else { "" }

            [void]$html.AppendLine('    <div class="nl-article" style="padding:12px 0;border-bottom:1px solid #f5f5f5;">')
            [void]$html.AppendLine("      <a class=`"nl-link`"$hrefAttr style=`"color:#1a73e8;font-weight:bold;font-size:14px;text-decoration:none;`">$titleEsc</a>")
            [void]$html.AppendLine("      <span class=`"nl-meta`" style=`"color:#888;font-size:12px;margin-left:8px;`">$sourceEsc · $dateDisp</span>")
            if ($summaryEsc) {
                [void]$html.AppendLine("      <p class=`"nl-text`" style=`"margin:6px 0 0;color:#444;font-size:13px;line-height:1.6;`">$summaryEsc</p>")
            }
            [void]$html.AppendLine('    </div>')
        }

        # YouTube videos inline after the articles of the category
        if ($vids.Count -gt 0) {
            [void]$html.AppendLine('    <div style="margin-top:8px;">')
            foreach ($vid in $vids) {
                $key       = if ($vid.Link) { $vid.Link } else { $vid.Title }
                $summary    = $summaryMap[$key]
                $titleEsc  = ConvertTo-HtmlEncoded $vid.Title
                $summaryEsc = ConvertTo-HtmlEncoded $summary
                $sourceEsc = ConvertTo-HtmlEncoded $vid.Feed
                $dateDisp  = $vid.Date.ToString((Tr 'date.short'), $script:Culture)
                $hrefAttr  = if ($vid.Link) { " href=`"$(ConvertTo-HtmlEncoded $vid.Link)`"" } else { "" }

                [void]$html.AppendLine('    <div class="nl-article" style="padding:10px 0;border-bottom:1px solid #f5f5f5;">')
                [void]$html.AppendLine("      $script:YtIcon<a class=`"nl-yt-link`"$hrefAttr style=`"color:#1a1a1a;font-weight:bold;font-size:13px;text-decoration:none;`">$titleEsc</a>")
                [void]$html.AppendLine("      <span class=`"nl-meta`" style=`"color:#888;font-size:12px;margin-left:8px;`">$sourceEsc · $dateDisp</span>")
                if ($summaryEsc) {
                    [void]$html.AppendLine("      <p class=`"nl-text`" style=`"margin:6px 0 0;color:#444;font-size:13px;line-height:1.6;`">$summaryEsc</p>")
                }
                [void]$html.AppendLine('    </div>')
            }
            [void]$html.AppendLine('    </div>')
        }
    }

    [void]$html.AppendLine('  </div>')

    [void]$html.AppendLine('  <div class="nl-footer" style="background:#f8f9fa;border-radius:0 0 8px 8px;padding:12px 20px;border-top:1px solid #e0e0e0;">')
    foreach ($line in @(Get-NewsletterSourceStatText -SourceStat $SourceStat)) {
        [void]$html.AppendLine("    <p class=`"nl-footer-text`" style=`"color:#888;font-size:11px;margin:0 0 4px;text-align:center;`">$(ConvertTo-HtmlEncoded $line)</p>")
    }
    [void]$html.AppendLine("    <p class=`"nl-footer-text`" style=`"color:#888;font-size:11px;margin:0;text-align:center;`">$(ConvertTo-HtmlEncoded $TimingStr)</p>")
    if ($ModelInfo) {
        [void]$html.AppendLine("    <p style=`"color:#aaa;font-size:10px;margin:4px 0 0;text-align:center;`">$(ConvertTo-HtmlEncoded $ModelInfo)</p>")
    }
    [void]$html.AppendLine("    <p style=`"color:#ddd;font-size:9px;margin:3px 0 0;text-align:center;`">v$($script:ScriptVersion)</p>")
    [void]$html.AppendLine('  </div>')
    [void]$html.AppendLine('</div>')
    [void]$html.AppendLine('</body>')
    [void]$html.AppendLine('</html>')

    return $html.ToString()
}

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
    $md = [regex]::Replace($md, '(?si)<span class="nl-yt-mark"[^>]*>.*?</span>', '')   # drawn mark of the videos
    $md = [regex]::Replace($md, '(?si)<h1[^>]*>(.*?)</h1>',  '# $1')
    $md = [regex]::Replace($md, '(?si)<h2[^>]*>(.*?)</h2>',  '## $1')
    $md = [regex]::Replace($md, '(?si)<a\s[^>]*?\bhref="([^"]*)"[^>]*>(.*?)</a>', '[$2]($1)')   # href may follow other attributes
    $md = [regex]::Replace($md, '(?si)<strong>(.*?)</strong>', '**$1**')
    $md = [regex]::Replace($md, '(?si)<li[^>]*>(.*?)</li>',  '- $1')
    # Single quotes: in "$1`n" PowerShell would expand $1 itself (an empty variable) and drop every paragraph
    $md = [regex]::Replace($md, '(?si)<p[^>]*>(.*?)</p>',    ('$1' + "`n"))
    $md = [regex]::Replace($md, '<[^>]+>', '')
    $md = $md -replace '&amp;','&' -replace '&lt;','<' -replace '&gt;','>' -replace '&quot;','"'
    $md = [regex]::Replace($md, '(?m)^[ \t]+', '')   # HTML indentation: 4 spaces would make a code block
    $md = [regex]::Replace($md, '\n{3,}', "`n`n")
    $md = $md.Trim()

    $header = "$(Tr 'archive.title' $dateStr $Profile.name)`n`n$(Tr 'archive.meta' $date $TimingStr $script:ScriptVersion)`n`n---`n`n"
    ($header + $md) | Out-File "$archiveDir/$date$fileSuffix.md" -Encoding UTF8
    [System.IO.File]::WriteAllText("$archiveDir/$date$fileSuffix.html", $HtmlContent, [System.Text.Encoding]::UTF8)
    Write-Log "Archive → $archiveDir/$date$fileSuffix.md + $date$fileSuffix.html" -UserName $Profile.name
}

function Get-TrackingPixel([string]$UserName, [string]$Date) {
    if (-not $script:TrackingUrl) { return '' }
    $raw   = [System.Text.Encoding]::UTF8.GetBytes("${UserName}:${Date}")
    $token = [Convert]::ToBase64String($raw) -replace '\+','-' -replace '/','_' -replace '=',''
    return "<img src='$($script:TrackingUrl)/t/$token' width='1' height='1' style='display:none;' alt='' />"
}
