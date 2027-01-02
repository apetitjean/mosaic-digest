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
        [switch]$MarkUnknownLanguage,         # "LANGUAGE: ?" on items of unknown language (issue #11)
        [System.Collections.Specialized.OrderedDictionary]$ExistingKeyMap = $null
    )
    $sb  = [System.Text.StringBuilder]::new()
    $map = [ordered]@{}
    $reverseMap = @{}
    if ($ExistingKeyMap) {
        foreach ($entry in $ExistingKeyMap.GetEnumerator()) { $reverseMap[$entry.Value] = $entry.Key }
    }
    $n   = 0
    foreach ($cat in $ArticlesByCategory.Keys) {
        $arts = $ArticlesByCategory[$cat]
        if (-not $arts -or $arts.Count -eq 0) { continue }
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("### $((Get-CategoryMeta $cat).Label)")
        foreach ($a in $arts) {
            $n++
            $key      = if ($a.Link) { $a.Link } else { $a.Title }
            $shortKey = if ($ExistingKeyMap) {
                $reverseMap[$key]
            } else { "C{0:D2}" -f $n }
            if (-not $shortKey) { throw "No existing key for article: $key" }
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

# JSON block of an answer: without code fence, text around it or control characters. Comments (// ...) stay:
# ConvertFrom-Json accepts them, and removing them would cut a web address inside a text.
function Get-AnswerJson {
    param([string]$Raw)
    $text = $Raw.Trim() -replace '(?s)^```json\s*', '' -replace '(?s)^```\s*', '' -replace '(?s)\s*```$', ''
    if ($text -match '(?s)(\{.*\})') { $text = $Matches[1] }
    return $text -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]', ''
}

function Read-SummaryAnswer {
    <#
    .SYNOPSIS
        Reads a summaries answer strictly, then entry by entry when it is not valid JSON.
    .DESCRIPTION
        Returns Summaries (short key -> text), Strict, Error (of the strict reading) and Json (the text read).
        Small models write bare double quotes inside a summary, or forget the final brace. Repair: a summary starts
        after "Cnn": " and ends at the quote followed by the next "Cnn": " or by the closing braces that end the
        answer. A last summary without them may have been cut: it is left out, so that it is asked for again.
        A JSON schema is not used here: it stops the summary at the first bare quote, and the text is cut silently.
    #>
    param([string]$Raw, [string[]]$Keys)

    $json = Get-AnswerJson $Raw
    $result = [PSCustomObject]@{ Summaries = @{}; Strict = $false; Error = ''; Json = $json }
    try {
        $answer = $json | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $answer) { throw 'empty answer' }
        $result.Strict = $true
        # "summaries"; "resumes" is the key of the prompts customised before issue #19
        $texts = if ($answer.summaries) { $answer.summaries } else { $answer.resumes }
        if ($texts) { foreach ($p in $texts.PSObject.Properties) { $result.Summaries[$p.Name] = $p.Value } }
        return $result
    }
    catch { $result.Error = "$_" }

    $comment = '(?://[^\n]*\n\s*)?'
    $entry = '(?s)"(C\d+)"\s*:\s*"(.*?)"\s*(?:,\s*)?' + $comment + '(?="C\d+"\s*:\s*"|\}[\s}]*\z)'
    foreach ($m in [regex]::Matches($json, $entry)) {
        $key = $m.Groups[1].Value
        if ($key -notin $Keys) { continue }
        # Escape the bare quotes only, then let the JSON reader decode the text (\n, \u20ac, \\)
        $text = [regex]::Replace($m.Groups[2].Value, '\\.|"', { param($q) if ($q.Value -eq '"') { '\"' } else { $q.Value } })
        try { $result.Summaries[$key] = [string]("`"$text`"" | ConvertFrom-Json -NoEnumerate -ErrorAction Stop) }
        catch { continue }   # unreadable text: a missing summary, asked for again
    }
    return $result
}

function Invoke-LlmSummary {
    param(
        [System.Collections.Specialized.OrderedDictionary]$ArticlesByCategory,
        [string]$PromptTemplate,
        [PSCustomObject]$Profile,
        [hashtable]$Scores = $null,  # pass 1 scores, injected as metadata
        $PassModel = $null           # Resolve-PassModel; by default the reader's main variant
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
                        -Profile $Profile -Scores $Scores -PassModel $PassModel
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
                -Profile $Profile -Scores $Scores -PassModel $PassModel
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

    if (-not $PassModel) { $PassModel = Resolve-PassModel -Profile $Profile -Pass Summary }
    $effectiveModel    = $PassModel.Model
    $effectiveProvider = $PassModel.Provider
    $lang              = Get-LanguageName $Profile.language
    $itemKey           = { param($a) if ($a.Link) { $a.Link } else { $a.Title } }

    # One call, then SUMMARY_RETRIES new attempts at most (issue #50): the missing articles only when part of the
    # summaries came back (a short call), the same list again when nothing was usable.
    $maxAttempts      = 1 + $script:SummaryRetries
    $summaryHt        = @{}
    $pending          = $ArticlesByCategory
    $total            = $totalArticles
    $readable         = $false        # at least one answer was valid JSON
    $missingShortKeys = @()           # keys to insist on: the previous answer was readable but held none of the summaries

    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        $lastChance   = $attempt -gt 1 -and $attempt -eq $maxAttempts
        $idx          = Build-ArticleIndex -ArticlesByCategory $pending -IncludeSourceDate -Scores $Scores
        $keyMap       = $idx.KeyMap
        $articleCount = $idx.Count
        # Inject scoring guidance when scores are available
        $articlesBlock = if ($Scores) { (Tr 'llm.score_rule') + "`n`n" + $idx.Text } else { $idx.Text }
        $prompt = $PromptTemplate.Replace('{{ARTICLE_COUNT}}', [string]$articleCount)
        $prompt = $prompt.Replace('{{ARTICLES}}',      $articlesBlock)
        $prompt = $prompt.Replace('{{MAX_PER_CAT}}',   [string]$Profile.max_per_cat)
        $prompt = $prompt.Replace('{{USER_NAME}}',     $Profile.name)
        $prompt = $prompt.Replace('{{LANGUAGE}}',      $lang)
        if ($missingShortKeys.Count -gt 0) { $prompt += "`n`n" + (Tr 'llm.retry_missing' ($missingShortKeys -join ', ') $articleCount) }
        if ($lastChance) { $prompt += "`n`n" + (Tr 'llm.retry_json') }
        $effectiveTemp = if ($lastChance -or $missingShortKeys.Count -gt 0) { 0.1 } else { 0.3 }
        $missingShortKeys = @()

        Write-Log "LLM summaries call ($effectiveProvider/$effectiveModel, $articleCount articles, attempt $attempt/$maxAttempts)..." -UserName $Profile.name
        $rawOrig = (Invoke-LLMCall -Provider $effectiveProvider -Model $effectiveModel -Prompt $prompt -Temperature $effectiveTemp -Think $PassModel.Think -NumCtx $PassModel.NumCtx).Trim()
        Write-Log "DEBUG summaries — raw LLM answer ($($rawOrig.Length) chars):`n$rawOrig" -Level "DEBUG" -UserName $Profile.name
        $answer = Read-SummaryAnswer -Raw $rawOrig -Keys @($keyMap.Keys)
        Write-Log "LLM OK — $($answer.Json.Length) chars of JSON" -UserName $Profile.name

        if (-not $answer.Strict) {
            if ($answer.Summaries.Count -eq 0) {
                $left = if ($attempt -lt $maxAttempts) { 'retrying...' } else { 'no attempt left' }
                Write-Log "Invalid summaries JSON (attempt $attempt/$maxAttempts): $($answer.Error) — $left" -Level "WARN" -UserName $Profile.name
                Write-Log "Raw JSON (500c): $($answer.Json.Substring(0, [Math]::Min(500, $answer.Json.Length)))" -Level "DEBUG" -UserName $Profile.name
                continue
            }
            Write-Log "Summaries JSON repaired: $($answer.Summaries.Count)/$articleCount recovered (attempt $attempt/$maxAttempts): $($answer.Error)" -UserName $Profile.name
        }
        foreach ($shortKey in $answer.Summaries.Keys) {
            $text = $answer.Summaries[$shortKey]
            if ([string]::IsNullOrWhiteSpace([string]$text)) { continue }   # an empty summary is a missing one
            $originalKey = if ($keyMap.Contains($shortKey)) { $keyMap[$shortKey] } else { $shortKey }
            $summaryHt[$originalKey] = $text
        }
        $readable = $true

        # ── VALIDATION: every article must have a summary (invariant 2) ─────────────────────
        $missing = @($keyMap.Keys | Where-Object { -not $summaryHt.ContainsKey($keyMap[$_]) })
        if ($missing.Count -eq 0) { break }
        if ($attempt -ge $maxAttempts) { continue }
        if ($missing.Count -lt $articleCount) {
            Write-Log "Missing summaries: $($missing.Count)/$articleCount keys ($($missing -join ',')) — targeted retry on these articles only" -Level "WARN" -UserName $Profile.name
            $missingOriginal = @($missing | ForEach-Object { $keyMap[$_] })
            $subDict = [ordered]@{}
            foreach ($cat in $pending.Keys) {
                $picked = @($pending[$cat] | Where-Object { $missingOriginal -contains (& $itemKey $_) })
                if ($picked.Count -gt 0) { $subDict[$cat] = $picked }
            }
            $pending = $subDict
        } else {
            # No summary usable (e.g. "summaries" wrapper forgotten): the same list again, insisting
            Write-Log "Missing summaries: $($missing.Count)/$articleCount keys ($($missing -join ',')) — retrying with a reinforced prompt" -Level "WARN" -UserName $Profile.name
            $missingShortKeys = $missing
        }
    }

    if (-not $readable) {
        # Every attempt failed (invalid JSON): every input article, without a summary
        Write-Log "Summaries JSON parsing error after $maxAttempts attempt(s) — falling back to titles only" -Level "WARN" -UserName $Profile.name
        foreach ($cat in $ArticlesByCategory.Keys) { foreach ($a in @($ArticlesByCategory[$cat])) { $summaryHt[(& $itemKey $a)] = "" } }
        return [PSCustomObject]@{ Highlights = @(); SummaryMap = $summaryHt }
    }
    $received = @($ArticlesByCategory.Values | ForEach-Object { $_ } | Where-Object { $summaryHt.ContainsKey((& $itemKey $_)) }).Count
    if ($received -lt $total) {
        Write-Log "Summaries still missing after $maxAttempts attempt(s): $($total - $received) article(s) — title only" -Level "WARN" -UserName $Profile.name
    }
    Write-Log "Summaries received: $received/$total" -UserName $Profile.name
    return [PSCustomObject]@{ Highlights = @(); SummaryMap = $summaryHt }
}

# Prompt of the highlights for a list of top articles (all of them, or those left without a sentence).
function New-HighlightPrompt {
    param([object[]]$Articles, [hashtable]$SummaryMap, [PSCustomObject]$Profile)
    $articlesText = ""
    for ($i = 0; $i -lt $Articles.Count; $i++) {
        $a       = $Articles[$i]
        $summary = if ($SummaryMap -and $SummaryMap.ContainsKey($a.Key)) { $SummaryMap[$a.Key] } else { $a.Article.Title }
        $articlesText += (Tr 'llm.highlight_line' ($i + 1) (Get-CategoryMeta $a.Category).Label $summary) + "`n"
    }
    $templateFile = Get-PromptPath -BaseDir $script:BaseDir -Lang $Profile.language -Name 'highlights.txt'
    if (-not (Test-Path $templateFile)) { throw "Highlights prompt missing: $templateFile" }
    return (Get-Content $templateFile -Raw -Encoding UTF8).Replace('{{COUNT}}', [string]$Articles.Count).Replace('{{LANGUAGE}}', (Get-LanguageName $Profile.language)).Replace('{{ARTICLES}}', $articlesText)
}

# Sentences of a highlights answer; throws when the answer is not readable JSON.
function Read-HighlightAnswer {
    param([string]$Raw)
    $result = Get-AnswerJson $Raw | ConvertFrom-Json
    # "highlights"; "faits" is the key of the prompts customised before issue #19
    return @(@($(if ($result.highlights) { $result.highlights } else { $result.faits })) | Where-Object { $_ } | ForEach-Object { [string]$_ })
}

# Highlights of the top articles: one sentence per article, in their order. HIGHLIGHTS_RETRIES new attempts at most
# (issues #30, #50): the whole call again after an empty or unreadable answer, or the articles left without a
# sentence only when the model wrote fewer sentences than articles (those received are taken as those of the first ones).
function Invoke-LlmHighlight {
    param(
        [object[]]$TopArticles,
        [hashtable]$SummaryMap,
        [PSCustomObject]$Profile,
        $PassModel = $null           # Resolve-PassModel; by default the reader's main variant
    )
    if (-not $TopArticles -or $TopArticles.Count -eq 0) { return @() }
    $count = $TopArticles.Count
    $prompt = New-HighlightPrompt -Articles $TopArticles -SummaryMap $SummaryMap -Profile $Profile
    if (-not $PassModel) { $PassModel = Resolve-PassModel -Profile $Profile -Pass Summary }
    $effectiveProvider = $PassModel.Provider
    $effectiveModel    = $PassModel.Model
    $invoke = { param([string]$Text) Invoke-LLMCall -Provider $effectiveProvider -Model $effectiveModel -Prompt $Text -Temperature 0.4 -Think $PassModel.Think -NumCtx $PassModel.NumCtx }

    $highlights = @()
    $maxAttempts = 1 + $script:HighlightRetries
    for ($attempt = 1; $attempt -le $maxAttempts -and $highlights.Count -lt $count; $attempt++) {
        $got  = $highlights.Count
        $asked = $prompt
        if ($got -gt 0) {
            $missingArticles = @($TopArticles[$got..($count - 1)])
            Write-Log "Highlights missing: $($missingArticles.Count)/$count — targeted retry" -Level "WARN" -UserName $Profile.name
            $asked = (New-HighlightPrompt -Articles $missingArticles -SummaryMap $SummaryMap -Profile $Profile) + "`n`n" + (Tr 'llm.highlights.retry' $got $count $missingArticles.Count)
        }
        try {
            Write-Log "Highlights ($effectiveProvider/$effectiveModel, $($count - $got) articles, attempt $attempt/$maxAttempts)..." -UserName $Profile.name
            $extra = @(Read-HighlightAnswer (& $invoke $asked))
            $highlights = @(@($highlights) + $extra | Select-Object -First $count)
        } catch {
            Write-Log "Highlights error, attempt $attempt/${maxAttempts}: $_" -Level "WARN" -UserName $Profile.name
        }
    }
    if ($highlights.Count -eq 0) {
        Write-Log "Highlights: empty fallback" -Level "WARN" -UserName $Profile.name
        return @()
    }
    if ($highlights.Count -lt $count) {
        Write-Log "Highlights still missing after $maxAttempts attempt(s): $($count - $highlights.Count)" -Level "WARN" -UserName $Profile.name
    }
    Write-Log "Highlights generated: $($highlights.Count)/$count" -UserName $Profile.name
    return $highlights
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
        [int]$UnknownLanguageKept = 0,
        [ValidateSet('Complete', 'Complete after retry', 'Partial', 'Missing')][string]$ScoringStatus = 'Complete',
        [int]$ScoredCount = 0,                 # with ExpectedCount: shown after a Partial status (issue #32)
        [int]$ExpectedCount = 0,
        [PSCustomObject]$SourceStat = $null,
        [string]$FailureReason = '',           # why the scores are missing (issue #28), shown at the top
        $PassModel = $null                     # Resolve-PassModel of the scoring; by default the reader's main variant
    )
    if (-not $PassModel) { $PassModel = Resolve-PassModel -Profile $Profile -Pass Scoring }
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
    # Missing or partial scores are said first, with the reason and what the newsletter got instead (issue #28)
    if ($ScoringStatus -eq 'Missing') {
        $why = if ($FailureReason) { " $FailureReason." } else { '' }
        [void]$sb.AppendLine("> ⚠️ **Scores missing**.$why The newsletter was built from the most recent articles and videos of each category, without highlights. The administrator is told by e-mail when ADMIN_EMAIL is set; subscribers are not.")
        [void]$sb.AppendLine("")
    } elseif ($ScoringStatus -eq 'Partial') {
        $counts = if ($ExpectedCount -gt 0) { " ($ScoredCount/$ExpectedCount)" } else { '' }
        [void]$sb.AppendLine("> ⚠️ **Scores partial**$counts. An article without a score counts as 5 (kept only to reach the minimum number of articles) and a video without a score is left out; the others were selected as usual. The administrator is told by e-mail when ADMIN_EMAIL is set; subscribers are not.")
        [void]$sb.AppendLine("")
    }
    [void]$sb.AppendLine("| | |")
    [void]$sb.AppendLine("|---|---|")
    $reasoning = if ($PassModel.Provider -ne 'ollama') { '' } elseif ($null -eq $PassModel.Think) { ' (reasoning not specified)' } elseif ($PassModel.Think) { ' (with reasoning)' } else { ' (without reasoning)' }
    [void]$sb.AppendLine("| **Scoring model** | ``$($PassModel.Model)``$reasoning |")
    $statusText = if ($ScoringStatus -eq 'Partial' -and $ExpectedCount -gt 0) { "Partial ($ScoredCount/$ExpectedCount)" } else { $ScoringStatus }
    [void]$sb.AppendLine("| **Scoring status** | $statusText |")
    [void]$sb.AppendLine("| **Score threshold** | $threshold / 10 |")
    if ($SourceStat) {
        $sourceParts = @()
        if ($SourceStat.RssSources -gt 0) {
            $rssText = "$($SourceStat.RssSources) RSS $(if ($SourceStat.RssSources -eq 1) { 'feed' } else { 'feeds' })"
            if ($SourceStat.RssFailed -gt 0) { $rssText += " ($($SourceStat.RssFailed) failed)" }
            $sourceParts += $rssText
        }
        if ($SourceStat.YoutubeSources -gt 0) {
            $ytText = "$($SourceStat.YoutubeSources) YouTube $(if ($SourceStat.YoutubeSources -eq 1) { 'channel' } else { 'channels' })"
            if ($SourceStat.YoutubeFailed -gt 0) { $ytText += " ($($SourceStat.YoutubeFailed) failed)" }
            $sourceParts += $ytText
        }
        if ($sourceParts.Count -gt 0) { [void]$sb.AppendLine("| **Sources read** | $($sourceParts -join ', ') |") }
        [void]$sb.AppendLine("| **Articles analysed / kept** | $($SourceStat.ArticlesAnalysed) / $($SourceStat.ArticlesKept) |")
        if ($SourceStat.YoutubeSources -gt 0 -or $SourceStat.VideosAnalysed -gt 0) {
            [void]$sb.AppendLine("| **Videos analysed / kept** | $($SourceStat.VideosAnalysed) / $($SourceStat.VideosKept) |")
        }
    }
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

# A score as the model wrote it → integer from 1 to 10, or $null (integer written as text or as 9.0 accepted).
function New-ScoringSchema {
    <#
    .SYNOPSIS
        JSON schema of a scoring answer (issue #28): every article key required, each an integer from 1 to 10.
        Ollama turns it into a grammar, so a small model can no longer forget a key or break the JSON.
        categories and languages are optional objects, added only when the prompt asks for them.
    #>
    param([string[]]$Keys, [switch]$WithCategories, [switch]$WithLanguages)
    $props = [ordered]@{}
    foreach ($k in $Keys) { $props[$k] = [ordered]@{ type = 'integer'; minimum = 1; maximum = 10 } }
    $root = [ordered]@{
        scores = [ordered]@{ type = 'object'; properties = $props; required = @($Keys); additionalProperties = $false }
    }
    if ($WithCategories) { $root['categories'] = [ordered]@{ type = 'object'; additionalProperties = [ordered]@{ type = 'string' } } }
    if ($WithLanguages)  { $root['languages']  = [ordered]@{ type = 'object'; additionalProperties = [ordered]@{ type = 'string' } } }
    [ordered]@{ type = 'object'; properties = $root; required = @('scores') }
}

function ConvertTo-ScoreValue {
    param($Value)
    if ($null -eq $Value -or $Value -is [bool]) { return $null }
    $text = "$Value".Trim()
    $number = 0.0
    if (-not [double]::TryParse($text, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$number)) { return $null }
    if ($number -ne [math]::Floor($number) -or $number -lt 1 -or $number -gt 10) { return $null }
    return [int]$number
}

function Read-ScoringAnswer {
    <#
    .SYNOPSIS
        Reads a scoring answer strictly, then recovers only unambiguous score entries when strict JSON fails.
    .DESCRIPTION
        Returns Scores (original article keys), Categories, Languages and Strict. Recovery accepts
        only "Cnn": integer from 1 to 10 delimited by a comma, closing brace or closing bracket. It never
        repairs arbitrary JSON and never guesses a malformed value. Categories and languages require strict JSON.
    #>
    param([string]$Raw, [System.Collections.Specialized.OrderedDictionary]$KeyMap)

    $result = [PSCustomObject]@{
        Scores = @{}; Categories = $null; Languages = $null; Strict = $true; Invalid = @()
    }
    try {
        $answer = $Raw | ConvertFrom-Json -ErrorAction Stop
        $result.Strict = $true
        if ($answer.PSObject.Properties['scores'] -and $answer.scores) {
            foreach ($property in $answer.scores.PSObject.Properties) {
                # Unknown keys are kept as before. A value that is not an integer from 1 to 10 (0, 12, 7.5,
                # "high") is left out for that key only, so the targeted retry asks for it again (issue #32).
                $key = if ($KeyMap.Contains($property.Name)) { $KeyMap[$property.Name] } else { $property.Name }
                $value = ConvertTo-ScoreValue $property.Value
                if ($null -eq $value) { $result.Invalid += "$($property.Name) ($($property.Value))"; continue }
                $result.Scores[$key] = $value
            }
        }
        if ($answer.PSObject.Properties['categories']) { $result.Categories = $answer.categories }
        if ($answer.PSObject.Properties['languages']) { $result.Languages = $answer.languages }
        return $result
    }
    catch {
        $result.Strict = $false
    }

    # Conservative recovery: inspect only the scores object, never another object in the answer.
    # Walk JSON strings and braces so a brace inside a quoted value cannot end the block early.
    $scoresBlock = $null
    $scoresMatch = [regex]::Match($Raw, '"scores"\s*:\s*\{')
    if ($scoresMatch.Success) {
        $start = $scoresMatch.Index + $scoresMatch.Length - 1
        $depth = 0
        $inString = $false
        $escaped = $false
        for ($i = $start; $i -lt $Raw.Length; $i++) {
            $char = $Raw[$i]
            if ($inString) {
                if ($escaped) { $escaped = $false; continue }
                if ($char -eq '\') { $escaped = $true; continue }
                if ($char -eq '"') { $inString = $false }
                continue
            }
            if ($char -eq '"') { $inString = $true; continue }
            if ($char -eq '{') { $depth++ }
            elseif ($char -eq '}') {
                $depth--
                if ($depth -eq 0) {
                    $scoresBlock = $Raw.Substring($start, $i - $start + 1)
                    break
                }
                if ($depth -lt 0) { break }
            }
        }
        if ($null -eq $scoresBlock -and $depth -gt 0 -and -not $inString) {
            # A truncated answer can still contain complete entries. Keep the open block, but only
            # entries ending at a comma or at the end of the available text are considered below.
            $scoresBlock = $Raw.Substring($start)
        }
    }
    if ($null -eq $scoresBlock) { return $result }

    # A complete entry ends at a JSON delimiter. A malformed entry such as
    # "C03" 7 is not guessed; its key remains missing and can be asked for in the targeted retry.
    $pattern = '(?m)"(C\d+)"\s*:\s*(\d{1,2})\s*(?=,|\}|\]|$)'
    foreach ($match in [regex]::Matches($scoresBlock, $pattern)) {
        $shortKey = $match.Groups[1].Value
        $value = [int]$match.Groups[2].Value
        if (-not $KeyMap.Contains($shortKey) -or $value -lt 1 -or $value -gt 10) { continue }
        $key = $KeyMap[$shortKey]
        if (-not $result.Scores.ContainsKey($key)) {
            $result.Scores[$key] = $value
        }
    }
    return $result
}

# Splits the items into even batches of $Size at most, in their order (no lone item in the last call)
function Split-ScoringBatch {
    param([System.Collections.Specialized.OrderedDictionary]$ArticlesByCategory, [int]$Size)
    $flat = @(foreach ($cat in $ArticlesByCategory.Keys) { foreach ($a in @($ArticlesByCategory[$cat])) { if ($a) { [pscustomobject]@{ Cat = $cat; Item = $a } } } })
    if ($Size -le 0 -or $flat.Count -le $Size) { return , @($ArticlesByCategory) }
    $number = [int][Math]::Ceiling($flat.Count / $Size)
    $base = [int][Math]::Floor($flat.Count / $number); $longer = $flat.Count % $number
    $batches = [System.Collections.Generic.List[object]]::new(); $at = 0
    for ($n = 0; $n -lt $number; $n++) {
        $take = $base + $(if ($n -lt $longer) { 1 } else { 0 })
        $batch = [ordered]@{}
        foreach ($x in $flat[$at..($at + $take - 1)]) {
            if (-not $batch.Contains($x.Cat)) { $batch[$x.Cat] = [System.Collections.Generic.List[object]]::new() }
            $batch[$x.Cat].Add($x.Item)
        }
        $batches.Add($batch); $at += $take
    }
    return , $batches.ToArray()
}

function Invoke-LlmScoring {
    <#
    .SYNOPSIS
        Scores every item, in batches of SCORING_BATCH_SIZE (issue #50), and merges the answers.
    .DESCRIPTION
        A small model gives nearly the same low score to everything when the list is long. A batch without a usable
        score, or in error, leaves the others as they are (status Partial); two batches in error in a row stop the
        scoring (server down). Throws when every call failed, returns $null when no score is usable.
    #>
    param(
        [System.Collections.Specialized.OrderedDictionary]$ArticlesByCategory,
        [string]$PromptTemplate,
        [PSCustomObject]$Profile,
        [string]$UserPath = "",
        $PassModel = $null,          # Resolve-PassModel; by default the reader's main variant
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

    $script:LastScoringFailure = ''      # why no score is usable, for the report and the alert (issue #28)
    if (-not $PassModel) { $PassModel = Resolve-PassModel -Profile $Profile -Pass Scoring }
    $scoreOffset = Get-EffectiveScoreOffset $Profile
    if ($scoreOffset -ne 0) { Write-Log "Scoring: scores shifted by $($scoreOffset.ToString('+0;-0')) (profile setting or SCORE_OFFSET)" -UserName $Profile.name }

    $batches = Split-ScoringBatch -ArticlesByCategory $ArticlesByCategory -Size $script:ScoringBatchSize
    if ($batches.Count -eq 1) {
        return Invoke-LlmScoringBatch -ArticlesByCategory $ArticlesByCategory -Profile $Profile -PassModel $PassModel -ScoreOffset $scoreOffset -DetectLanguage:$DetectLanguage
    }

    $total = @($ArticlesByCategory.Values | ForEach-Object { $_ }).Count
    Write-Log "Scoring: $total items in $($batches.Count) batches of $($script:ScoringBatchSize) at most" -UserName $Profile.name
    $scores = @{}; $categories = @{}; $languages = @{}
    $scored = 0; $retried = $false; $errorsInRow = 0; $lastError = $null
    for ($n = 0; $n -lt $batches.Count; $n++) {
        try {
            $r = Invoke-LlmScoringBatch -ArticlesByCategory $batches[$n] -Profile $Profile -PassModel $PassModel -ScoreOffset $scoreOffset -DetectLanguage:$DetectLanguage
            $errorsInRow = 0
        } catch {
            $lastError = $_; $errorsInRow++
            Write-Log "Scoring: batch $($n + 1)/$($batches.Count) failed: $_" -Level "WARN" -UserName $Profile.name
            if ($errorsInRow -ge 2) {
                Write-Log "Scoring: two batches in error in a row — the rest is not asked" -Level "WARN" -UserName $Profile.name
                break
            }
            continue
        }
        if (-not $r) { continue }
        foreach ($k in $r.Scores.Keys)     { $scores[$k] = $r.Scores[$k] }
        foreach ($k in $r.Categories.Keys) { $categories[$k] = $r.Categories[$k] }
        foreach ($k in $r.Languages.Keys)  { $languages[$k] = $r.Languages[$k] }
        $scored += $r.ScoredCount
        if ($r.Status -ne 'Complete') { $retried = $true }
    }
    if ($scores.Count -eq 0) {
        if ($lastError) { throw $lastError }
        return $null                     # the reason is in $script:LastScoringFailure
    }
    $script:LastScoringFailure = ''
    $status = if ($scored -lt $total) { 'Partial' } elseif ($retried) { 'Complete after retry' } else { 'Complete' }
    Write-Log "Scoring: $scored/$total score(s) received" -Level $(if ($status -eq 'Partial') { 'WARN' } else { 'INFO' }) -UserName $Profile.name
    return [PSCustomObject]@{ Scores = $scores; Categories = $categories; Languages = $languages; Status = $status
                              ScoredCount = $scored; ExpectedCount = $total }
}

# One scoring call and its new attempts (SCORING_RETRIES at most), for the items of one batch
function Invoke-LlmScoringBatch {
    param(
        [System.Collections.Specialized.OrderedDictionary]$ArticlesByCategory,
        [PSCustomObject]$Profile,
        $PassModel,
        [int]$ScoreOffset = 0,
        [switch]$DetectLanguage
    )
    $effectiveModel    = $PassModel.Model
    $effectiveProvider = $PassModel.Provider
    $idx          = Build-ArticleIndex -ArticlesByCategory $ArticlesByCategory -MarkUnknownLanguage:$DetectLanguage
    $keyMap       = $idx.KeyMap
    $articleCount = $idx.Count

    # Scoring template in the subscriber's language (prompts/<lang>/scoring.txt, English otherwise)
    $scoringFile = Get-PromptPath -BaseDir $script:BaseDir -Lang $Profile.language -Name 'scoring.txt'
    if (-not (Test-Path $scoringFile)) { throw "Scoring prompt missing: $scoringFile" }
    $promptTemplateText = Get-Content $scoringFile -Raw -Encoding UTF8
    $prompt = $promptTemplateText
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

    # The answer must follow a JSON schema with every key (issue #28), unless SCORING_STRUCTURED_OUTPUT=false
    $useSchema = $script:ScoringStructuredOutput -ne $false
    $schema = if ($useSchema) { New-ScoringSchema -Keys @($keyMap.Keys) -WithCategories:$hasChoice -WithLanguages:$hasUnknownLang } else { $null }
    $cleanAnswer = {
        param([string]$Text)
        $t = $Text -replace '(?s)^```json\s*', '' -replace '(?s)^```\s*', '' -replace '(?s)\s*```$', ''
        # Keep only the JSON block between { } (ignores text before/after)
        if ($t -match '(?s)(\{.*\})') { $t = $Matches[1] }
        # Remove JS-style comments (// ... to end of line)
        $t -replace '(?m)//[^\n]*', ''
    }

    Write-Log "Scoring LLM ($effectiveProvider/$effectiveModel, $articleCount articles$(if ($useSchema) { ', JSON schema' }))..." -UserName $Profile.name
    $rawOrig = ([string](Invoke-LLMCall -Provider $effectiveProvider -Model $effectiveModel -Prompt $prompt -Temperature 0.2 -Think $PassModel.Think -NumCtx $PassModel.NumCtx -JsonSchema $schema)).Trim()
    Write-Log "DEBUG scoring — raw LLM answer ($($rawOrig.Length) chars):`n$rawOrig" -Level "DEBUG" -UserName $Profile.name
    $raw = & $cleanAnswer $rawOrig
    Write-Log "Scoring OK — $($raw.Length) chars JSON" -UserName $Profile.name
    Write-Log "DEBUG scoring — keyMap ($($keyMap.Count) entries): $(($keyMap.Keys | ForEach-Object { "$_ → $($keyMap[$_].Substring(0,[Math]::Min(60,$keyMap[$_].Length)))" }) -join ' | ')" -Level "DEBUG" -UserName $Profile.name

    $answer = Read-ScoringAnswer -Raw $raw -KeyMap $keyMap
    if (-not $answer.Strict) {
        Write-Log "Scoring JSON parsing error: $($answer.Scores.Count)/$articleCount usable score(s) recovered from partial JSON" -Level "WARN" -UserName $Profile.name
        Write-Log "Raw JSON (500c): $($raw.Substring(0, [Math]::Min(500, $raw.Length)))" -Level "DEBUG" -UserName $Profile.name
    }
    # New attempts, SCORING_RETRIES at most in all (issues #28, #50), at temperature 0.1. Nothing usable (empty, cut
    # before the first score, not JSON): the whole batch again. A partial answer: the missing items only, further down.
    $retriesLeft = $script:ScoringRetries
    $wholeRetried = $false
    while ($answer.Scores.Count -eq 0 -and $articleCount -gt 0 -and $retriesLeft -gt 0) {
        $wholeRetried = $true; $retriesLeft--
        Write-Log "Scoring: no usable score in the answer ($($rawOrig.Length) chars) — whole scoring asked again" -Level "WARN" -UserName $Profile.name
        try {
            $rawOrig = ([string](Invoke-LLMCall -Provider $effectiveProvider -Model $effectiveModel -Prompt $prompt -Temperature 0.1 -Think $PassModel.Think -NumCtx $PassModel.NumCtx -JsonSchema $schema)).Trim()
            $raw = & $cleanAnswer $rawOrig
            $answer = Read-ScoringAnswer -Raw $raw -KeyMap $keyMap
            if (-not $answer.Strict) {
                Write-Log "Scoring JSON parsing error again: $($answer.Scores.Count)/$articleCount usable score(s) recovered" -Level "WARN" -UserName $Profile.name
            }
        }
        catch {
            Write-Log "Scoring: the new whole scoring failed: $_" -Level "WARN" -UserName $Profile.name
            $script:LastScoringFailure = "Scoring failed: no usable score, and the new attempt failed: $_"
            break
        }
    }

    $scoresHt = @{}
    $addScore = {
        param($Found)
        foreach ($entry in $Found.GetEnumerator()) {
            if ($scoresHt.ContainsKey($entry.Key)) { continue }
            $scoresHt[$entry.Key] = if ($ScoreOffset -ne 0) { [Math]::Min(10, [Math]::Max(1, [int]$entry.Value + $ScoreOffset)) } else { [int]$entry.Value }
        }
    }
    if (@($answer.Invalid).Count -gt 0) {
        Write-Log "Scores not an integer from 1 to 10: $(@($answer.Invalid) -join ', ')" -Level "WARN" -UserName $Profile.name
    }
    & $addScore $answer.Scores

    # Targeted attempts for the items left without a usable score. Never when every score is missing: that is the
    # total failure below, not a partial answer.
    $expectedShortKeys = @($keyMap.Keys)
    $missingShortKeys  = @($expectedShortKeys | Where-Object { -not $scoresHt.ContainsKey($keyMap[$_]) })
    $retryAnswers = [System.Collections.Generic.List[object]]::new()
    while ($missingShortKeys.Count -gt 0 -and $scoresHt.Count -gt 0 -and $retriesLeft -gt 0) {
        $retriesLeft--
        $missingOriginal = @($missingShortKeys | ForEach-Object { $keyMap[$_] })
        Write-Log "Scores missing: $($missingShortKeys.Count)/$articleCount ($($missingShortKeys -join ', ')) — targeted retry" -Level "WARN" -UserName $Profile.name
        $subDict = [ordered]@{}
        foreach ($cat in $ArticlesByCategory.Keys) {
            $picked = @($ArticlesByCategory[$cat] | Where-Object {
                $articleKey = if ($_.Link) { $_.Link } else { $_.Title }
                $missingOriginal -contains $articleKey
            })
            if ($picked.Count -gt 0) { $subDict[$cat] = $picked }
        }
        $subIndex = Build-ArticleIndex -ArticlesByCategory $subDict -MarkUnknownLanguage:$DetectLanguage -ExistingKeyMap $keyMap
        # Build the retry from the untouched template: replacing values in the resolved prompt could
        # also alter numbers or keys in its JSON example and rules.
        $retryPrompt = $promptTemplateText
        $retryPrompt = $retryPrompt.Replace('{{USER_PROFILE}}',   $profileDesc)
        $retryPrompt = $retryPrompt.Replace('{{USER_NAME}}',      $Profile.name)
        $retryPrompt = $retryPrompt.Replace('{{LANGUAGE}}',       (Get-LanguageName $Profile.language))
        $retryPrompt = $retryPrompt.Replace('{{ARTICLE_COUNT}}',  [string]$subIndex.Count)
        $retryPrompt = $retryPrompt.Replace('{{ARTICLES}}',       $subIndex.Text)
        $retryPrompt = $retryPrompt.Replace('{{CATEGORY_RULE}}',  $(if ($hasChoice) { Tr 'llm.scoring.category_rule' } else { '' }))
        if ($retryPrompt.Contains('{{LANGUAGE_RULE}}')) { $retryPrompt = $retryPrompt.Replace('{{LANGUAGE_RULE}}', $languageRule) }
        elseif ($languageRule) { $retryPrompt = $retryPrompt.TrimEnd() + "`n" + $languageRule }
        $retryPrompt += "`n`n" + (Tr 'llm.scoring.retry' ($missingShortKeys -join ', ') $subIndex.Count)
        try {
            $retrySchema = if ($useSchema) { New-ScoringSchema -Keys @($subIndex.KeyMap.Keys) -WithCategories:$hasChoice -WithLanguages:$hasUnknownLang } else { $null }
            $retryRaw = ([string](Invoke-LLMCall -Provider $effectiveProvider -Model $effectiveModel -Prompt $retryPrompt -Temperature 0.1 -Think $PassModel.Think -NumCtx $PassModel.NumCtx -JsonSchema $retrySchema)).Trim()
            $retryAnswer = Read-ScoringAnswer -Raw (& $cleanAnswer $retryRaw) -KeyMap $subIndex.KeyMap
            $retryAnswers.Add([pscustomobject]@{ Answer = $retryAnswer; KeyMap = $subIndex.KeyMap })
            & $addScore $retryAnswer.Scores
        }
        catch {
            Write-Log "Scoring targeted retry failed: $_ — keeping recovered scores" -Level "WARN" -UserName $Profile.name
            break
        }
        finally {
            $missingShortKeys = @($expectedShortKeys | Where-Object { -not $scoresHt.ContainsKey($keyMap[$_]) })
        }
    }
    if ($missingShortKeys.Count -gt 0 -and $scoresHt.Count -gt 0) {
        Write-Log "Scores still missing: $($missingShortKeys.Count) — no new attempt left" -Level "WARN" -UserName $Profile.name
    }

    if ($scoresHt.Count -eq 0) {
        Write-Log "Scoring failed: no usable score — single-pass fallback" -Level "WARN" -UserName $Profile.name
        if (-not $script:LastScoringFailure) {
            $script:LastScoringFailure = "Scoring failed: no usable score in $(if ($wholeRetried) { "$(1 + $script:ScoringRetries) answers" } else { "the answer" }) ($($rawOrig.Length) characters in the last one)"
        }
        return $null
    }

    $labels = @{}
    foreach ($c in $ArticlesByCategory.Keys) {       # and the candidates whose own items are in another batch
        $labels[$c] = (Get-CategoryMeta $c).Label
        foreach ($a in @($ArticlesByCategory[$c])) { if ($a.PSObject.Properties['Candidates']) { foreach ($o in @($a.Candidates)) { $labels[$o] = (Get-CategoryMeta $o).Label } } }
    }
    $chosen = Resolve-ChosenCategory -Answer $answer.Categories -KeyMap $keyMap -ArticlesByCategory $ArticlesByCategory -Labels $labels
    # Category and language of the retried items, from the retry answer, never over the first answer (issue #32)
    foreach ($extra in $retryAnswers) {
        $more = Resolve-ChosenCategory -Answer $extra.Answer.Categories -KeyMap $extra.KeyMap -ArticlesByCategory $ArticlesByCategory -Labels $labels
        foreach ($k in $more.Keys) { if (-not $chosen.ContainsKey($k)) { $chosen[$k] = $more[$k] } }
    }
    if ($hasChoice) { Write-Log "Scoring: category chosen for $($chosen.Count) item(s) found in several categories (others stay in their first one)" -UserName $Profile.name }
    $languages = @{}
    if ($hasUnknownLang) {
        $languages = Resolve-DetectedLanguage -Answer $answer.Languages -KeyMap $keyMap
        foreach ($extra in $retryAnswers) {
            $more = Resolve-DetectedLanguage -Answer $extra.Answer.Languages -KeyMap $extra.KeyMap
            foreach ($k in $more.Keys) { if (-not $languages.ContainsKey($k)) { $languages[$k] = $more[$k] } }
        }
        Write-Log "Scoring: language given for $($languages.Count) item(s) of unknown language" -UserName $Profile.name
    }
    $initiallyComplete = -not $wholeRetried -and $answer.Strict -and @($expectedShortKeys | Where-Object {
        -not $answer.Scores.ContainsKey($keyMap[$_])
    }).Count -eq 0
    $scored = @($expectedShortKeys | Where-Object { $scoresHt.ContainsKey($keyMap[$_]) }).Count
    $status = if ($initiallyComplete) { 'Complete' } elseif ($scored -eq $articleCount) { 'Complete after retry' } else { 'Partial' }
    if ($status -eq 'Partial') {
        Write-Log "Scoring partial: $scored/$articleCount score(s) available" -Level "WARN" -UserName $Profile.name
    }
    return [PSCustomObject]@{ Scores = $scoresHt; Categories = $chosen; Languages = $languages; Status = $status
                              ScoredCount = $scored; ExpectedCount = $articleCount }
}
