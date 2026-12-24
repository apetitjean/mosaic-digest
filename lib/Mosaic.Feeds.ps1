# Feeds of the newsletter (dot-sourced by Invoke-NewsletterGeneration.ps1): RSS and YouTube collection,
# source languages, URL normalisation, items found in several categories, and the memory of the articles
# already sent (state database, issue #22). Functions only: the settings they use ($DescMaxLen, $YtCacheDir…) come
# from the script that loads this file and are read when a function runs.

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
        foreach ($a in $Articles[$cat]) {
            if ($a.Link) { $urls.Add([string]$a.Link) }
            # The other releases grouped in the item (issue #10), so that none comes back alone
            if ($a.PSObject.Properties['Releases']) { foreach ($r in $a.Releases) { if ($r.Link -and $r.Link -ne $a.Link) { $urls.Add([string]$r.Link) } } }
        }
    }
    [void](Invoke-StateDb -Root (Get-StateRoot $UserPath) -Command 'seen-add' -Data @{
        user = (Split-Path $UserPath -Leaf); urls = @($urls); days = 7; legacy = (Join-Path $UserPath 'seen_articles.json') })
}

# Text of a feed -> XmlDocument. Some feeds have a bare "&" (<category>FM&M</category>), which is not
# well-formed XML: those are escaped and the text is read again. A feed still unreadable throws a short
# message (line and position), never its content: the [xml] cast put the whole feed in the log.
function ConvertFrom-FeedXml {
    param([string]$Content)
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

function Get-FeedItem {
    param([string]$Url, [string]$FeedName, [int]$HoursBack, [int]$MaxItems, [string]$FeedType = "RSS", [string]$Language = '',
          [string]$Kind = '', [switch]$IncludePrerelease)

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
            $resp = Invoke-WebRequest -Uri $Url -TimeoutSec 20 -UseBasicParsing `
                        -Headers @{ 'User-Agent' = 'Mozilla/5.0 Newsletter-Bot/1.0' }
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

        $cutoff = (Get-Date).ToUniversalTime().AddHours(-$HoursBack)

        # The releases of a project make one item (issue #10)
        if ($FeedType -ne 'YouTube' -and (Test-ReleaseFeed -Url $Url -Kind $Kind)) {
            $releases = @(Get-FeedRelease -Entries $entries -Cutoff $cutoff -IncludePrerelease:$IncludePrerelease)
            if ($releases.Count) { $items.Add((New-ReleaseItem -Releases $releases -FeedName $FeedName -FeedUrl $Url -Language $itemLang)) }
            $entries = @()
        }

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
    catch { Write-Log "Fetch error [$FeedType] ${FeedName}: $(Get-ShortErrorText $_.Exception.Message)" -Level "WARN" }

    return ,$items
}

# ── Release feeds (issue #10): the releases of a project make one item, without the pre-releases ──

# A feed of releases: <host>/<owner>/<repo>/releases.atom (GitHub, GitLab, Gitea…), or "kind": "releases" in
# feeds.json. Any other kind reads such a feed as ordinary articles.
function Test-ReleaseFeed([string]$Url, [string]$Kind) {
    if ($Kind) { return $Kind -ieq 'releases' }
    $Url -match '(?i)^https?://[^/]+/[^/?]+/[^?]*[^/?]+/releases\.(atom|rss)(\?|$)'
}

# Version of a tag or of a title: name to show, branch (7.6 for 7.6.11), key to sort by, stable or not
function ConvertTo-ReleaseVersion([string]$Text) {
    $m = [regex]::Match("$Text".Trim(), '(?i)^(?<before>.*?)(?<!\d)v?(?<number>\d+(?:\.\d+)*)(?<after>.*)$')
    $before = if ($m.Success) { $m.Groups['before'].Value } else { "$Text" }
    $after  = $m.Groups['after'].Value
    $label  = [regex]::Match($after, '(?i)^[\s._(-]*(?:(?<name>alpha|beta|rc|dev|pre-?release|preview|pre|nightly|canary|snapshot|insiders?|edge|next)(?![a-z])|(?<name>[abcm])(?=\d))[\s._-]*(?<n>\d*)')
    $pre = $label.Success -or $before -match '(?i)(^|[^a-z])(alpha|beta|preview|nightly|canary|snapshot|insiders?)([^a-z]|$)'
    $parts = @(if ($m.Success) { $m.Groups['number'].Value -split '\.' })
    $branch = if ($parts.Count -ge 3) { $parts[0..1] -join '.' } elseif ($parts.Count -eq 2) { $parts[0] } else { '' }
    $key = (0..5 | ForEach-Object { "$(if ($_ -lt $parts.Count) { $parts[$_] })".PadLeft(15, '0') }) -join ''
    $key += if ($label.Success) { $label.Groups['name'].Value.ToLowerInvariant().PadRight(12, '0') + $label.Groups['n'].Value.PadLeft(12, '0') } else { 'z' * 24 }
    [PSCustomObject]@{
        Name         = if ($m.Success) { $m.Groups['number'].Value + [regex]::Match($after, '^[-.+_]\S+|^[a-z]+\d*(?=\s|$)').Value } else { "$Text".Trim() }
        Package      = ($before -replace '(?i)(^|[^a-z])(releases?|versions?|ver)([^a-z]|$)', '').Trim(' ', '@', '-', '_', '/', '.')
        Branch       = "$($before.ToLowerInvariant())|$branch"
        SortKey      = $key
        IsPrerelease = $pre
    }
}

# Release notes (HTML) → what changes, as "Section: change; change". Authors, issue numbers, links, hashes and
# the titles every release has say nothing to a reader; updates of dependencies are kept only when alone.
function ConvertTo-ReleaseNote([string]$Html) {
    if (-not $Html) { return '' }
    $text = $Html -replace '(?i)</h\d>|</summary>', ":`n" -replace '(?i)</(li|p|tr|div|pre|ul|ol)>|<br\s*/?>|<(li|h\d|ul|ol)[^>]*>', "`n"
    $kept = [System.Collections.Generic.List[string]]::new(); $minor = [System.Collections.Generic.List[string]]::new()
    foreach ($raw in $text -split "`n") {
        $line = Remove-HtmlTag $raw
        if ($line -match '(?i)^(full changelog|(sha-?\d* ?)?hash(es)?\b)|[0-9a-f]{40}|made their first contribution|^these release notes describe') { continue }
        $line = $line -replace '(?i)\s+by\s+[^;]{1,60}?\s+in\s+(https?://\S+|#\s?\d+)\s*$', '' -replace 'https?://\S+', '' -replace '(?<!\w)([\w./-]*#\d+|[#!@][\w-]+)', '' `
                      -replace '(?i)\(\s*([0-9a-f]{7,12}|dependency|[\w.-]+ docs|[-,;&\s]*)\s*\)', '' -replace '\s+([,;:.)])(?!\w)', '$1' -replace '\s+', ' ' -replace '(?i)\s+by\s*$', ''
        $line = $line.Trim(' ', '-', '–', '—', '*', '•', ',', ';', '.')
        if ($line -match '(?i)^(what.?s (changed|new)|new contributors|changelog|assets|contributors|merged pr \d+|v?\d+(\.\d+)+\S*)?:?$') { continue }
        if ($line.EndsWith(':') -and $kept.Count -and $kept[-1].EndsWith(':')) { $kept.RemoveAt($kept.Count - 1) }     # empty section
        if ($line -match '(?i)^bump\s|^(deps|chore|ci)(\([^)]*\))?:|^localized file check-in|update .*dependenc') { $minor.Add($line); continue }
        $kept.Add($line)
    }
    if ($kept.Count -and $kept[-1].EndsWith(':')) { $kept.RemoveAt($kept.Count - 1) }
    if (-not $kept.Count) { $kept = $minor }     # maintenance only: still better than nothing
    ($kept -join '; ') -replace ':; ', ': '
}

# Releases of a feed published since $Cutoff, the highest version first. An old version whose date was
# changed is not news: a higher version of the same branch is older than it.
function Get-FeedRelease {
    param([object[]]$Entries, [datetime]$Cutoff, [switch]$IncludePrerelease)
    $all = foreach ($entry in $Entries) {
        $date = [datetime]::MinValue
        $node = $entry.SelectSingleNode("*[local-name()='published' or local-name()='pubDate']")
        if (-not $node) { $node = $entry.SelectSingleNode("*[local-name()='updated' or local-name()='date']") }
        if ($node) { try { $date = [System.DateTimeOffset]::Parse($node.InnerText).UtcDateTime } catch { } }
        $link = ''
        foreach ($ln in $entry.SelectNodes("*[local-name()='link']")) {
            $link = @($ln.GetAttribute('href'), $ln.InnerText.Trim()) | Where-Object { $_ -match '^https?://' } | Select-Object -First 1
            if ($link) { break }
        }
        $titleNode = $entry.SelectSingleNode("*[local-name()='title']")
        $title = if ($titleNode) { Remove-HtmlTag $titleNode.InnerText } else { '' }
        $tag = if ($link -match '/releases/(?:tag/)?([^?#]+)$') { [uri]::UnescapeDataString($Matches[1]) } else { '' }
        $version = ConvertTo-ReleaseVersion $(if ($tag) { $tag } else { $title })
        if (-not $IncludePrerelease -and ($version.IsPrerelease -or (ConvertTo-ReleaseVersion $title).IsPrerelease)) { continue }
        $noteNode = $entry.SelectSingleNode("*[local-name()='content' or local-name()='description' or local-name()='summary']")
        # A repository may publish several packages ("plugin-legacy@8.2.7"): its own versions come first
        $package = if (-not $tag -or $link -match "(?i)/$([regex]::Escape($version.Package))/(-/)?releases/") { '' } else { $version.Package }
        [PSCustomObject]@{ Link = "$link"; Package = $package; Version = "$package $($version.Name)".Trim(); Branch = $version.Branch; SortKey = $version.SortKey; Date = $date
                           Notes = if ($noteNode) { ConvertTo-ReleaseNote $noteNode.InnerText } else { '' } }
    }
    @($all) | Where-Object {
        $r = $_
        $r -and $r.Date -ge $Cutoff -and
        -not @($all | Where-Object { $_.Branch -eq $r.Branch -and $_.Date -lt $r.Date -and [string]::CompareOrdinal($_.SortKey, $r.SortKey) -gt 0 }).Count
    } | Sort-Object @{ Expression = { $_.Package -ne '' } }, @{ Expression = 'SortKey'; Descending = $true }
}

# One item for several releases ($Releases: highest version first): "<project> <latest version>", with the notes of
# the latest one, then the start of the notes of the three next ones, in 3 × DESC_MAX_LEN characters
function New-ReleaseItem {
    param([object[]]$Releases, [string]$FeedName, [string]$FeedUrl, [string]$Language)
    $project = ($FeedName -replace '(?i)[\s:–—-]*\b(git(hub|lab|ea)\s+)?releases?\s*$', '').Trim()
    if (-not $project) { $project = $FeedName }
    $cut = { param($Text, $Max) if ($Text.Length -gt $Max) { $Text.Substring(0, $Max).TrimEnd() + '…' } else { $Text } }
    $label = { param($Release, $Notes) if ($Notes) { "$($Release.Version): $Notes" } else { $Release.Version } }
    $room = 3 * $script:DescMaxLen
    $others = foreach ($r in $Releases | Select-Object -Skip 1 -First 3) {
        $notes = & $cut $r.Notes ([int]($script:DescMaxLen * 0.6))
        $room -= $notes.Length
        & $label $r $notes
    }
    $texts = @(& $label $Releases[0] (& $cut $Releases[0].Notes $room)) + @($others | Where-Object { $_ })
    [PSCustomObject]@{
        Feed = $FeedName; FeedUrl = $FeedUrl; Title = "$project $($Releases[0].Version)"; Link = $Releases[0].Link
        Date = ($Releases.Date | Measure-Object -Maximum).Maximum; Summary = $texts -join ' — '
        IsVideo = $false; Language = $Language; Releases = @($Releases)
    }
}

# The item without the releases this reader already received; nothing when all of them were
function Select-UnseenRelease {
    param([PSCustomObject]$Item, [System.Collections.Generic.HashSet[string]]$SeenUrls)
    $new = @($Item.Releases | Where-Object { $null -eq $SeenUrls -or -not $_.Link -or -not $SeenUrls.Contains($_.Link) })
    if ($new.Count -eq $Item.Releases.Count) { return $Item }
    if ($new.Count) { New-ReleaseItem -Releases $new -FeedName $Item.Feed -FeedUrl $Item.FeedUrl -Language $Item.Language }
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
