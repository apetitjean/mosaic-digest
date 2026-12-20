# Delivery of the newsletter (dot-sourced by Invoke-NewsletterGeneration.ps1): sending through
# Mosaic.Mail.ps1, delivery status, articles remembered only once delivered (issue #16), and the cache the
# Sunday digest is built from. Functions only: the settings they use come from the script that loads this file
# and are read when a function runs.

# Weekly cache of the Sunday digest (issue #7): every article sent today at or above the reader's threshold
# (articles added only to reach min_articles_kept are left out), and the videos sent, marked "kind": "video".
function Save-DigestCache {
    param(
        [string]$UserPath,
        $Profile,
        [System.Collections.Specialized.OrderedDictionary]$FilteredArticles,
        [System.Collections.Specialized.OrderedDictionary]$TopVideos = $null,
        [hashtable]$Scores,
        [hashtable]$SummaryMap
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
        $summary = if ($SummaryMap -and $SummaryMap.ContainsKey($key)) { $SummaryMap[$key] } else { "" }
        $entry = [ordered]@{ url = $key; title = $Item.Title; category = $Category; score = $score; summary = $summary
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
