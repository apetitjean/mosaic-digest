# Feeds of the newsletter (dot-sourced by Invoke-NewsletterGeneration.ps1): RSS and YouTube collection,
# source languages, URL normalisation, items found in several categories, and the memory of the articles
# already sent (state database, issue #22). Functions only: the settings they use ($DescMaxLen, $YtCacheDir…) come
# from the script that loads this file and are read when a function runs.

# How Mosaic introduces itself to the sites it reads (same text in ui/routers/feeds.py, so that the Test button
# gets the answer a newsletter gets). Not "Mozilla/…": some sites send a browser a page to solve, with a 429.
$script:FeedUserAgent = 'mosaic-digest (+https://github.com/apetitjean/mosaic-digest)'

# Memory of the articles sent (issue #22: table "seen" of the state database; an old seen_articles.json is
# imported the first time, then kept as seen_articles.json.migrated). 7-day window.
function Get-UserSeenUrl([string]$UserPath) {
    $seen = [System.Collections.Generic.HashSet[string]]::new()
    $user = Split-Path $UserPath -Leaf
    $urls = Invoke-StateDb -Root (Get-StateRoot $UserPath) -Command 'seen-get' -Data @{
        user = $user; days = 7; legacy = (Join-Path $UserPath 'seen_articles.json') }
    foreach ($u in @($urls)) { if ($u) { [void]$seen.Add([string]$u) } }
    return , $seen
}

function Save-UserSeenUrl([string]$UserPath, [System.Collections.Specialized.OrderedDictionary]$Articles) {
    $urls = [System.Collections.Generic.List[string]]::new()
    foreach ($cat in $Articles.Keys) {
        foreach ($a in $Articles[$cat]) { if ($a.Link) { $urls.Add([string]$a.Link) } }
    }
    [void](Invoke-StateDb -Root (Get-StateRoot $UserPath) -Command 'seen-add' -Data @{
        user = (Split-Path $UserPath -Leaf); urls = @($urls); days = 7; legacy = (Join-Path $UserPath 'seen_articles.json') })
}

# Text of a feed -> XmlDocument. Some feeds have a bare "&" (<category>FM&M</category>), which is not
# well-formed XML: those are escaped and the text is read again. A feed still unreadable throws a short
# message (line and position), never its content: the [xml] cast put the whole feed in the log. Blank lines
# before the XML declaration, which some sites leave, are refused by the parser: they are dropped.
function ConvertFrom-FeedXml {
    param([string]$Content)
    $Content = $Content.TrimStart([char[]]" `t`r`n$([char]0xFEFF)")
    $doc = [System.Xml.XmlDocument]::new()
    try { $doc.LoadXml($Content); return $doc }
    catch [System.Xml.XmlException] { $reason = $_.Exception.Message }
    $fixed = [regex]::Replace($Content, '&(?!(?:[A-Za-z][A-Za-z0-9._-]*|#[0-9]+|#x[0-9A-Fa-f]+);)', '&amp;')
    if ($fixed -ne $Content) {
        $doc = [System.Xml.XmlDocument]::new()
        try { $doc.LoadXml($fixed); return $doc }
        catch [System.Xml.XmlException] { $reason = $_.Exception.Message }
    }
    throw "not a valid RSS/Atom feed: $reason"
}

# One line of at most 300 characters for the log
function Get-ShortErrorText {
    param([string]$Text)
    $line = (("$Text" -split '\r?\n') | Where-Object { $_.Trim() } | Select-Object -First 1)
    $line = "$line".Trim()
    if ($line.Length -gt 300) { $line = $line.Substring(0, 300) + '…' }
    $line
}

# A failure that may be over a minute later: no answer in time, no connection, site overloaded (5xx) or asked too
# often (429). Not a refusal (403), a missing page (404) or a text that is not a feed.
function Test-PassingFeedError([System.Exception]$Exception) {
    if ($Exception -is [System.OperationCanceledException]) { return $true }
    if ($Exception -isnot [System.Net.Http.HttpRequestException]) { return $false }
    $code = [int]($Exception.Response ? $Exception.Response.StatusCode : $Exception.StatusCode)
    $code -in 0, 408, 425, 429 -or $code -ge 500
}

# Every feed of feeds.json, one after the other, then a second try for those that failed for a passing reason.
# Returns the articles by category, one entry per feed (Url, Type, Category, Failed) and the totals.
function Read-FeedCategory {
    param([object[]]$Category, [int]$HoursBack, [int]$HoursBackYoutube, [int]$MaxPerFeed, [int]$RetryWaitSec = 10)

    $articles = [System.Collections.Specialized.OrderedDictionary]::new()
    $reads    = [System.Collections.Generic.List[object]]::new()
    foreach ($cat in $Category) {
        $articles[$cat.name] = [System.Collections.Generic.List[PSCustomObject]]::new()
        Write-Log "── 📂 $($cat.name) ──"
        foreach ($feed in $cat.feeds) {
            # Skip non-RSS YouTube URLs (@handle pages, etc.)
            if ($feed.url -match 'youtube\.com' -and $feed.url -notmatch 'youtube\.com/feeds/videos\.xml') {
                Write-Log "  [WARN] Feed skipped (non-RSS YouTube URL): $($feed.name) — $($feed.url)" -Level WARN
                continue
            }
            $isYt = $feed.url -match 'youtube\.com/feeds/videos\.xml'
            $read = @{
                Category = [string]$cat.name; Outcome = @{}; Items = $null; Time = $null
                Request  = @{
                    Url = $feed.url; FeedName = $feed.name; HoursBack = ($isYt ? $HoursBackYoutube : $HoursBack); MaxItems = $MaxPerFeed
                    FeedType = ($isYt ? 'YouTube' : 'RSS'); Language = "$($feed.language)"
                }
            }
            $request = $read.Request
            $read.Items = Get-FeedItem @request -Outcome $read.Outcome -MayAskAgain
            $read.Time  = Get-Date
            $reads.Add($read)
        }
    }

    $inARow = 0
    foreach ($read in $reads | Where-Object { $_.Outcome.AskAgain }) {
        $request = $read.Request
        if ($inARow -ge 5) {   # the connection is probably down: asking every site again would take as long as the collection
            Write-Log "Fetch error [$($request.FeedType)] $($request.FeedName): $($read.Outcome.Error)" -Level "WARN"
            continue
        }
        $wait = $RetryWaitSec - ((Get-Date) - $read.Time).TotalSeconds
        if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]($wait * 1000)) }
        $read.Outcome = @{}
        $read.Items   = Get-FeedItem @request -Outcome $read.Outcome
        $inARow = $read.Outcome.Error ? $inARow + 1 : 0
    }

    $total = @{ RSS = 0; YouTube = 0 }; $withItems = @{ RSS = 0; YouTube = 0 }
    foreach ($read in $reads | Where-Object { $_.Items.Count -gt 0 }) {
        foreach ($item in $read.Items) { $articles[$read.Category].Add($item) }
        $total[$read.Request.FeedType] += $read.Items.Count
        $withItems[$read.Request.FeedType]++
    }
    [pscustomobject]@{
        Articles = $articles
        Sources  = @($reads | ForEach-Object { [pscustomobject]@{ Url = [string]$_.Request.Url; Type = $_.Request.FeedType; Category = $_.Category; Failed = [bool]$_.Outcome.Error } })
        RssArticles = $total.RSS; RssFeeds = $withItems.RSS; Videos = $total.YouTube; YoutubeFeeds = $withItems.YouTube
    }
}

# -Outcome receives Error (the reason of a failure) and, with -MayAskAgain, AskAgain when a second try is worth it:
# the failure is then not logged as an error yet.
function Get-FeedItem {
    param([string]$Url, [string]$FeedName, [int]$HoursBack, [int]$MaxItems, [string]$FeedType = "RSS", [string]$Language = '',
          [hashtable]$Outcome = @{}, [switch]$MayAskAgain)

    $items = [System.Collections.Generic.List[PSCustomObject]]::new()
    try {
        if ($FeedType -eq 'YouTube') {
            $yt = Get-YoutubeFeedContent -Url $Url -CacheDir $script:YtCacheDir -PreferHours $script:YtCachePreferHours -MaxHours $script:YtCacheMaxHours
            if ($null -eq $yt.Content) { throw $yt.Error }     # same error message as before (404…)
            if ($yt.Source -eq 'fallback') {
                Write-Log "[YouTube] ${FeedName}: feed unavailable ($($yt.Error)) — using a $([math]::Round($yt.AgeHours, 1)) h old cache" -Level "WARN"
            }
            $xml = ConvertFrom-FeedXml $yt.Content
        } else {
            # Some sites redirect https → http → https: PowerShell refuses it unless told otherwise
            $resp = Invoke-WebRequest -Uri $Url -TimeoutSec 20 -UseBasicParsing -AllowInsecureRedirect `
                        -Headers @{ 'User-Agent' = $script:FeedUserAgent }
            $xml = ConvertFrom-FeedXml $resp.Content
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

        # Before the cutoff: at its edge, the older of two versions would come back alone
        if ($Url -match '(?i)/releases\.(atom|rss)(\?|$)') { $entries = @(Select-LatestDailyRelease $entries) }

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
            $title = if ($titleNode) { (Remove-HtmlTag $titleNode.InnerText).Trim() } else { "Sans titre" }

            $link = ""
            $linkNodes = $entry.SelectNodes("*[local-name()='link']")
            foreach ($ln in $linkNodes) {
                $href = $ln.GetAttribute("href")
                if ($href -match "^https?://") { $link = $href; break }
                if ($ln.InnerText -match "^https?://") { $link = $ln.InnerText.Trim(); break }
            }

            $descNode = $entry.SelectSingleNode(
                "*[local-name()='description' or local-name()='summary' or local-name()='content']")
            $desc = if ($descNode) { Remove-HtmlTag $descNode.InnerText } else { "" }
            if ($FeedType -eq 'YouTube') {
                # The description of a video is in media:group (issue #20), under links and promotion
                $videoNode = $entry.SelectSingleNode("*[local-name()='group']/*[local-name()='description']")
                $desc = if ($videoNode) { Remove-HtmlTag (ConvertTo-VideoExcerpt -Description $videoNode.InnerText -Title $title) } else { "" }
            }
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
    catch {
        $Outcome.Error = Get-ShortErrorText $_.Exception.Message
        # YouTube has its own tries and its cache (lib/Mosaic.YouTube.ps1)
        if ($MayAskAgain -and $FeedType -ne 'YouTube' -and (Test-PassingFeedError $_.Exception)) {
            $Outcome.AskAgain = $true
            Write-Log "[$FeedType] ${FeedName}: no answer for now ($($Outcome.Error)), second try at the end of the collection"
        } else { Write-Log "Fetch error [$FeedType] ${FeedName}: $($Outcome.Error)" -Level "WARN" }
    }

    return ,$items
}

# Feed of releases (GitHub, GitLab, Gitea…), issue #10: of the versions of one branch (7.6.x) published the
# same day (UTC), keeps the latest: a stable one before a pre-release, then the highest number, whichever came out
# last. Two branches are two items: a project may maintain an LTS (7.6.x) next to its current one (7.7.x). The packages of one repository ("plugin@8.2.7") are kept apart.
function Select-LatestDailyRelease([object[]]$Entries) {
    $best = @{}; $order = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $Entries) {
        $link  = $entry.SelectSingleNode("*[local-name()='link']")
        $href  = if ($link) { "$($link.GetAttribute('href'))$($link.InnerText)" } else { '' }
        $title = $entry.SelectSingleNode("*[local-name()='title']")
        $tag   = if ($href -match '/releases/(?:tag/)?([^/?#]+)$') { [uri]::UnescapeDataString($Matches[1]) } elseif ($title) { $title.InnerText } else { '' }
        $date  = $entry.SelectSingleNode("*[local-name()='pubDate' or local-name()='updated' or local-name()='published']")
        $day   = ''
        if ($date) { try { $day = [System.DateTimeOffset]::Parse($date.InnerText).UtcDateTime.ToString('yyyy-MM-dd') } catch { } }
        $m = [regex]::Match($tag, '(?i)^(?<package>.*?)v?(?<number>\d+(\.\d+)*)(?<rest>.*)$')
        $parts = @($m.Groups['number'].Value -split '\.')
        $branch = ($parts | Select-Object -First ([math]::Min(2, $parts.Count - 1))) -join '.'
        # No date or no number: nothing to compare, the entry is kept
        $group = if ($day -and $m.Success) { "$day|$($m.Groups['package'].Value.ToLowerInvariant())|$branch" } else { "entry $($order.Count)" }
        $pre = [regex]::Match($m.Groups['rest'].Value, '(?i)^[._-]*(alpha|beta|rc|dev|preview|pre|nightly|canary|snapshot|[abm](?=\d))[._-]*(\d*)')
        $key = ($parts + @('') * 6 | Select-Object -First 6 | ForEach-Object { $_.PadLeft(15, '0') }) -join ''
        $key = if ($pre.Success) { "0$key$($pre.Groups[1].Value.ToLowerInvariant().PadRight(10, '0'))$($pre.Groups[2].Value.PadLeft(10, '0'))" } else { "1$key" }
        if (-not $best.ContainsKey($group)) { $order.Add($group) }
        elseif ([string]::CompareOrdinal($key, $best[$group].Key) -le 0) { continue }
        $best[$group] = @{ Key = $key; Entry = $entry }
    }
    foreach ($group in $order) { $best[$group].Entry }
}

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
function Select-ItemByLanguage {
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
function Merge-DuplicateItem {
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
