# LLM passes of the newsletter (dot-sourced by Invoke-NewsletterGeneration.ps1): article index, scoring,
# summaries (the list is already selected: invariant 1), highlights, scoring report, and the model names shown
# in the footer. Every provider goes through Invoke-LLMCall (Mosaic.Llm.ps1). Functions only: the settings
# they use come from the script that loads this file and are read when a function runs.

# Reasoning setting of a pass as shown in the footer (issue #3). Only Ollama receives "think":
# nothing is shown for the other providers.
function Get-ThinkLabel {
    param([string]$Provider, $Think)
    if ($Provider -ne 'ollama') { return '' }
    if ($Think -is [bool]) { if ($Think) { return (Tr 'footer.think.on') } else { return (Tr 'footer.think.fast') } }
    return (Tr 'footer.think.default')
}

# Footer line: model, provider and reasoning setting of each pass of a variant
function Get-ModelFooterText {
    param($Variant, $Profile, $GlobalThinkScoring, $GlobalThinkSummary)
    $passes = foreach ($p in @(
            @{ Provider = $Variant.ScoringProvider; Think = (Get-EffectiveThink $Profile 'think_scoring' $GlobalThinkScoring) },
            @{ Provider = $Variant.SummaryProvider; Think = (Get-EffectiveThink $Profile 'think_summaries' $GlobalThinkSummary) })) {
        $provider = Tr "provider.$($p.Provider)"
        $think = Get-ThinkLabel -Provider $p.Provider -Think $p.Think
        if ($think) { Tr 'footer.provider_think' $provider $think } else { $provider }
    }
    Tr 'footer.models' $Variant.ScoringModel $passes[0] $Variant.SummaryModel $passes[1]
}

function Get-ModelLabel {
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

function Get-UserPromptTemplate([string]$UserPath, [object]$Profile) {
    $baseFile = Get-PromptPath -BaseDir $script:BaseDir -Lang $Profile.language -Name 'summaries.txt'
    if (-not (Test-Path $baseFile)) { throw "Summaries prompt missing: $baseFile" }
    $base = Get-Content $baseFile -Raw -Encoding UTF8
    $desc = if ($Profile.PSObject.Properties['description'] -and $Profile.description) { $Profile.description.Trim() } else { "" }
    return $base -replace '\{\{USER_PROFILE\}\}', $desc
}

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

function Invoke-LlmSummary {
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
    if ($totalArticles -gt $script:SummaryBatchSize -and -not $script:MockAI.IsPresent) {
        Write-Log "Summary batching: $totalArticles articles -> batches of $($script:SummaryBatchSize)" -UserName $Profile.name
        $mergedSummaries = @{}
        $mergedHighlights = [System.Collections.Generic.List[string]]::new()
        $buffer        = [ordered]@{}
        $bufferCount   = 0

        foreach ($cat in @($ArticlesByCategory.Keys)) {
            foreach ($art in @($ArticlesByCategory[$cat])) {
                if (-not $buffer.Contains($cat)) { $buffer[$cat] = [System.Collections.Generic.List[object]]::new() }
                $buffer[$cat].Add($art)
                $bufferCount++
                if ($bufferCount -ge $script:SummaryBatchSize) {
                    $batchDict = [ordered]@{}
                    foreach ($bk in $buffer.Keys) { $batchDict[$bk] = @($buffer[$bk]) }
                    $br = Invoke-LlmSummary -ArticlesByCategory $batchDict -PromptTemplate $PromptTemplate `
                        -Profile $Profile -Scores $Scores -OverrideProvider $OverrideProvider -OverrideModel $OverrideModel
                    foreach ($kv in $br.SummaryMap.GetEnumerator()) { $mergedSummaries[$kv.Key] = $kv.Value }
                    foreach ($r in $br.Highlights) { [void]$mergedHighlights.Add($r) }
                    $buffer = [ordered]@{}; $bufferCount = 0
                }
            }
        }
        if ($bufferCount -gt 0) {
            $batchDict = [ordered]@{}
            foreach ($bk in $buffer.Keys) { $batchDict[$bk] = @($buffer[$bk]) }
            $br = Invoke-LlmSummary -ArticlesByCategory $batchDict -PromptTemplate $PromptTemplate `
                -Profile $Profile -Scores $Scores -OverrideProvider $OverrideProvider -OverrideModel $OverrideModel
            foreach ($kv in $br.SummaryMap.GetEnumerator()) { $mergedSummaries[$kv.Key] = $kv.Value }
            foreach ($r in $br.Highlights) { [void]$mergedHighlights.Add($r) }
        }
        Write-Log "Batching done -- $($mergedSummaries.Count) summaries merged" -UserName $Profile.name
        return [PSCustomObject]@{ Highlights = @(); SummaryMap = $mergedSummaries }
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
            Highlights   = @((Tr 'llm.mock_highlight.1'), (Tr 'llm.mock_highlight.2'), (Tr 'llm.mock_highlight.3'))
            SummaryMap = $mockMap
        }
    }

    $effectiveModel    = if ($OverrideModel) { $OverrideModel } elseif ($Profile.PSObject.Properties['model_summaries'] -and $Profile.model_summaries) { $Profile.model_summaries } else { $script:OllamaModelSummary }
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
        $rawOrig = (Invoke-LLMCall -Provider $effectiveProvider -Model $effectiveModel -Prompt $effectivePrompt -Temperature $effectiveTemp -Think (Get-EffectiveThink $Profile 'think_summaries' $script:OllamaThinkSummary) -NumCtx $script:OllamaNumCtxSummary).Trim()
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
            $summaryHt = @{}
            $providedShortKeys = @()
            # "summaries"; "resumes" is the key of the prompts customised before issue #19
            $answered = if ($result.summaries) { $result.summaries } else { $result.resumes }
            if ($answered) {
                $answered.PSObject.Properties | ForEach-Object {
                    $providedShortKeys += $_.Name
                    $matched = $keyMap.Contains($_.Name)
                    $originalKey = if ($matched) { $keyMap[$_.Name] } else { $_.Name }
                    $summaryHt[$originalKey] = $_.Value
                }
            }
            Write-Log "DEBUG summaries — SummaryMap parsed ($($summaryHt.Count) entries)" -Level "DEBUG" -UserName $Profile.name

            # ── VALIDATION: every article must have a summary ─────────────────────
            $expectedKeys     = @($keyMap.Keys)  # C01, C02, ...
            $missingShortKeys = @($expectedKeys | Where-Object { $_ -notin $providedShortKeys })

            # Targeted retry: when the model answered for part of the articles only, ask again for the missing
            # articles alone (a short call) instead of sending the whole batch again. When no summary is usable
            # (e.g. "summaries" wrapper forgotten), fall back to the full retry below.
            if ($missingShortKeys.Count -gt 0 -and $missingShortKeys.Count -lt $expectedKeys.Count -and -not $NoTargetedRetry) {
                $missingOriginal = @($missingShortKeys | ForEach-Object { $keyMap[$_] })
                Write-Log "Missing summaries: $($missingShortKeys.Count)/$articleCount keys ($($missingShortKeys -join ',')) — targeted retry on these articles only" -Level "WARN" -UserName $Profile.name
                $subDict = [ordered]@{}
                foreach ($cat in $ArticlesByCategory.Keys) {
                    $picked = @($ArticlesByCategory[$cat] | Where-Object { $ak = if ($_.Link) { $_.Link } else { $_.Title }; $missingOriginal -contains $ak })
                    if ($picked.Count -gt 0) { $subDict[$cat] = $picked }
                }
                $sub = Invoke-LlmSummary -ArticlesByCategory $subDict -PromptTemplate $PromptTemplate -Profile $Profile `
                    -Scores $Scores -OverrideProvider $OverrideProvider -OverrideModel $OverrideModel -NoTargetedRetry
                foreach ($kv in $sub.SummaryMap.GetEnumerator()) {
                    if ($kv.Value) { $summaryHt[$kv.Key] = $kv.Value }
                }
                $stillMissing = @($missingOriginal | Where-Object { -not $summaryHt.ContainsKey($_) -or -not $summaryHt[$_] })
                if ($stillMissing.Count -gt 0) {
                    Write-Log "Summaries still missing after the targeted retry: $($stillMissing.Count) article(s) — title only" -Level "WARN" -UserName $Profile.name
                }
                Write-Log "Summaries received: $($summaryHt.Count)/$articleCount" -UserName $Profile.name
                return [PSCustomObject]@{
                    Highlights   = @()
                    SummaryMap = $summaryHt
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
            Write-Log "Summaries received: $($summaryHt.Count)/$articleCount" -UserName $Profile.name

            return [PSCustomObject]@{
                Highlights   = @()
                SummaryMap = $summaryHt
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
        Highlights   = @()
        SummaryMap = $fallbackMap
    }
}

function Invoke-LlmHighlight {
    param(
        [object[]]$TopArticles,
        [hashtable]$SummaryMap,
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
        $summary = if ($SummaryMap -and $SummaryMap.ContainsKey($a.Key)) { $SummaryMap[$a.Key] } else { $a.Article.Title }
        $articlesText += (Tr 'llm.highlight_line' ($i + 1) (Get-CategoryMeta $a.Category).Label $summary) + "`n"
    }
    $templateFile = Get-PromptPath -BaseDir $script:BaseDir -Lang $Profile.language -Name 'highlights.txt'
    if (-not (Test-Path $templateFile)) { throw "Highlights prompt missing: $templateFile" }
    $prompt = (Get-Content $templateFile -Raw -Encoding UTF8).Replace('{{COUNT}}', [string]$count).Replace('{{LANGUAGE}}', $lang).Replace('{{ARTICLES}}', $articlesText)
    $effectiveProvider = if ($OverrideProvider) { $OverrideProvider } else { $script:DefaultProvider }
    $effectiveModel    = if ($OverrideModel)    { $OverrideModel }    else { $script:DefaultModel }
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        try {
            Write-Log "Highlights ($effectiveProvider/$effectiveModel, $count articles, attempt $attempt/2)..." -UserName $Profile.name
            $raw = (Invoke-LLMCall -Provider $effectiveProvider -Model $effectiveModel -Prompt $prompt -Temperature 0.4 -Think (Get-EffectiveThink $Profile 'think_summaries' $script:OllamaThinkSummary) -NumCtx $script:OllamaNumCtxSummary).Trim()
            $raw = $raw -replace '(?s)^```json\s*', '' -replace '(?s)^```\s*', '' -replace '(?s)\s*```$', ''
            if ($raw -match '(?s)(\{.*\})') { $raw = $Matches[1] }
            $raw = $raw -replace '(?m)//[^\n]*', ''
            $raw = $raw -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]', ''
            $result = $raw | ConvertFrom-Json
            # "highlights"; "faits" is the key of the prompts customised before issue #19
            $highlights  = @($(if ($result.highlights) { $result.highlights } else { $result.faits }) | Where-Object { $_ })
            if ($highlights.Count -gt 0) {
                Write-Log "Highlights generated: $($highlights.Count)" -UserName $Profile.name
                return $highlights
            }
        } catch {
            Write-Log "Highlights error, attempt $attempt/2: $_" -Level "WARN" -UserName $Profile.name
        }
    }
    Write-Log "Highlights: empty fallback" -Level "WARN" -UserName $Profile.name
    return @()
}

function Save-ScoringReport {
    param(
        [string]$UserPath,
        [PSCustomObject]$Profile,
        [System.Collections.Specialized.OrderedDictionary]$UserArticles,
        [hashtable]$Scores,
        [hashtable]$SummaryMap,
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
                if ($SummaryMap -and $SummaryMap.ContainsKey($key)) { $retenuArts++ }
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
                $SummaryMap -and $SummaryMap.ContainsKey($key)
            }).Count
            [void]$sb.AppendLine("## $catName ($catRetenu / $($catArts.Count) kept)")
            [void]$sb.AppendLine("")
            [void]$sb.AppendLine("| Title | Source | Score | Status |")
            [void]$sb.AppendLine("|-------|--------|:-----:|:------:|")
            foreach ($a in $catArts) {
                $key      = if ($a.Link) { $a.Link } else { $a.Title }
                $scoreStr = if ($Scores -and $Scores.ContainsKey($key)) { "$($Scores[$key])/10" } else { "—" }
                $retained = if ($SummaryMap -and $SummaryMap.ContainsKey($key)) { "✅" } else { "❌" }
                $titleMd  = $a.Title -replace '\|', '｜' -replace '\[', '﹇' -replace '\]', '﹈'
                $titleStr = if ($a.Link) { "[$titleMd]($($a.Link))" } else { $titleMd }
                $feedStr  = $a.Feed -replace '\|', '｜'
                [void]$sb.AppendLine("| $titleStr$(& $catNote $a $key) | $feedStr | $scoreStr | $retained |")
            }
            [void]$sb.AppendLine("")

            # Summaries of the kept articles
            $topStoryItems = @($catArts | Where-Object {
                $key = if ($_.Link) { $_.Link } else { $_.Title }
                $SummaryMap -and $SummaryMap.ContainsKey($key) -and $SummaryMap[$key]
            })
            if ($topStoryItems.Count -gt 0) {
                [void]$sb.AppendLine("**Summaries:**")
                [void]$sb.AppendLine("")
                foreach ($a in $topStoryItems) {
                    $key    = if ($a.Link) { $a.Link } else { $a.Title }
                    $summary = $SummaryMap[$key]
                    $titleMd = $a.Title -replace '\|', '｜'
                    [void]$sb.AppendLine("**$titleMd**  ")
                    [void]$sb.AppendLine("$summary")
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

function Invoke-LlmScoring {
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
        $chosen = Resolve-ChosenCategory -Answer $catAnswer -KeyMap $keyMap -ArticlesByCategory $ArticlesByCategory -Labels $labels
        if ($hasChoice) { Write-Log "Scoring: category chosen for $($chosen.Count) item(s) found in several categories (others stay in their first one)" -UserName $Profile.name }
        $languages = @{}
        if ($hasUnknownLang) {
            $langAnswer = if ($result.PSObject.Properties['languages']) { $result.languages } else { $null }
            $languages = Resolve-DetectedLanguage -Answer $langAnswer -KeyMap $keyMap
            Write-Log "Scoring: language given for $($languages.Count) item(s) of unknown language" -UserName $Profile.name
        }
        return [PSCustomObject]@{ Scores = $scoresHt; Categories = $chosen; Languages = $languages }
    } catch {
        Write-Log "Scoring JSON parsing error: $_ — single-pass fallback" -Level "WARN" -UserName $Profile.name
        Write-Log "Raw JSON (500c): $($raw.Substring(0, [Math]::Min(500, $raw.Length)))" -Level "DEBUG" -UserName $Profile.name
        return $null
    }
}
