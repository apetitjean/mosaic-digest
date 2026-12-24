# Selection of the newsletter (dot-sourced by Invoke-NewsletterGeneration.ps1): the code decides, never the
# LLM (invariant 1). Articles of the reader by category, category and language chosen at scoring, score
# threshold with padding, cap per category, videos, top stories. Functions only: the settings they use come
# from the script that loads this file and are read when a function runs.

function Get-EffectiveScoreOffset {
    param($Profile)
    if ($Profile -and $Profile.PSObject.Properties['score_offset'] -and $null -ne $Profile.score_offset) { return [int]$Profile.score_offset }
    return [int]$script:ScoreOffset
}

# Reads the "languages" part of the scoring answer: short key → language code. Returns item key → code.
function Resolve-DetectedLanguage {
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

# Moves each item with several candidate categories to the one chosen at scoring
# ($Chosen: item key → category name). An answer outside the candidates is ignored: the
# item stays in its first candidate. Category order is that of $ArticlesByCategory.
function Set-ChosenCategory {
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
function Resolve-ChosenCategory {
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
function Test-ProfileCategory {
    param(
        [PSCustomObject]$Profile,
        [string[]]$KnownNames
    )
    $selected = @($Profile.categories | Where-Object { $_ })
    if ($selected.Count -eq 0) {
        Write-Log "No category selected in the profile — newsletter skipped" -Level "WARN" -UserName $Profile.name
        return $false
    }
    # Same matching as Get-UserArticle (-notin: case ignored)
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

function Get-UserArticle {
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
        $filtered = @($catItems | ForEach-Object {
            if ($_.PSObject.Properties['Releases']) { Select-UnseenRelease -Item $_ -SeenUrls $SeenUrls } else { $_ }     # issue #10
        } | Where-Object {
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
    $dedup = Merge-DuplicateItem -ArticlesByCategory $userArticles
    if ($dedup.Merged -gt 0) { Write-Log "$($dedup.Merged) item(s) found in several categories: kept once, category chosen at scoring" -UserName $Profile.name }

    return $dedup.Articles
}

function Select-TopStory {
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

function Select-ArticleByScore {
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

# Videos follow the reader's score threshold, like articles: a video below it, or that the
# model did not score, is left out. Only when scoring failed entirely (no score at all) are
# the most recent videos kept, so a newsletter still has its videos.
function Select-TopVideo {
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
