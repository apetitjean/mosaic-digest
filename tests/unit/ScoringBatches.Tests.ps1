#Requires -Version 7.4
# Issue #50: scoring in batches (SCORING_BATCH_SIZE) and number of new attempts of each pass (SCORING_RETRIES,
# SUMMARY_RETRIES, HIGHLIGHTS_RETRIES). Model calls are fakes; no Ollama, provider, network, or e-mail is used.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $repo = Get-RepoRoot
    $script:Logs = [System.Collections.Generic.List[string]]::new()
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = ''); $script:Logs.Add("$Level $Message") }
    foreach ($lib in 'I18n', 'Llm', 'Selection', 'Feeds', 'Scoring') { . (Join-Path $repo "lib/Mosaic.$lib.ps1") }
    Import-LlmSetting -Config @{ OLLAMA_MODEL_SCORING = 'test-model'; OLLAMA_MODEL_SUMMARIES = 'test-model' }
    $script:MockAI = [System.Management.Automation.SwitchParameter]::new($false)
    $script:SummaryBatchSize = 15
    $script:ScoreOffset = 0
    $script:DefaultScoreThreshold = 7
    $script:BaseDir = $repo
    Import-MosaicString -BaseDir $repo -Lang 'en'

    # Each call takes the next behaviour of $script:Plan: 'ok' (default), 'empty', 'throw', 'skip:<n>' (the last n items left out)
    $script:Calls = [System.Collections.Generic.List[object]]::new()
    $script:Plan = [System.Collections.Generic.Queue[string]]::new()
    $script:Choice = $null
    function Invoke-LLMCall {
        param([string]$Provider, [string]$Model, [string]$Prompt, [double]$Temperature, [object]$Think, [int]$NumCtx, $JsonSchema)
        $items = @([regex]::Matches($Prompt, '(?m)^- KEY: (C\d+)\r?\n  TITLE: Article (\d+)') | ForEach-Object { [pscustomobject]@{ Key = $_.Groups[1].Value; N = [int]$_.Groups[2].Value } })
        $script:Calls.Add([pscustomobject]@{ Items = @($items.N); Temperature = $Temperature; Prompt = $Prompt })
        $what = if ($script:Plan.Count) { $script:Plan.Dequeue() } else { 'ok' }
        if ($what -eq 'throw') { throw 'server down' }
        if ($what -eq 'empty') { return '' }
        if ($what -like 'raw:*') { return $what.Substring(4) }
        $keep = $items.Count - $(if ($what -like 'skip:*') { [int]$what.Substring(5) } else { 0 })
        $kept = @($items | Select-Object -First $keep)
        if ($null -ne $JsonSchema) {
            $scores = [ordered]@{}; foreach ($i in $kept) { $scores[$i.Key] = 1 + ($i.N % 10) }
            $answer = [ordered]@{ scores = $scores }
            if ($script:Choice) { $answer.categories = [ordered]@{}; foreach ($i in $kept) { $answer.categories[$i.Key] = $script:Choice } }
            return $answer | ConvertTo-Json -Depth 5 -Compress
        }
        $texts = [ordered]@{}; foreach ($i in $kept) { $texts[$i.Key] = "Summary $($i.N)" }
        return @{ summaries = $texts } | ConvertTo-Json -Depth 5 -Compress
    }
    function New-Item3([int]$N, [string[]]$Candidates) {
        $a = [pscustomobject]@{ Title = "Article $N"; Link = "https://test/$N"; Feed = 'F'; Date = [datetime]'2026-12-23'; Summary = '' }
        if ($Candidates) { $a | Add-Member Candidates $Candidates }
        $a
    }
    function New-ArticleSet([int]$Count) {   # half in each category
        $half = [math]::Ceiling($Count / 2); $d = [ordered]@{}
        $d['Tech'] = @(1..$half | ForEach-Object { New-Item3 $_ })
        if ($Count -gt $half) { $d['Science'] = @(($half + 1)..$Count | ForEach-Object { New-Item3 $_ }) }
        $d
    }
    $script:reader = [pscustomobject]@{ name = 'Test'; language = 'en'; max_per_cat = 6; description = 'Reader.' }
    function Invoke-TestBatch([int]$Count) { Invoke-LlmScoring -ArticlesByCategory (New-ArticleSet $Count) -Profile $script:reader }
    function Reset-Fake {
        $script:Calls.Clear(); $script:Plan.Clear(); $script:Logs.Clear(); $script:Choice = $null
        Import-LlmSetting -Config @{ OLLAMA_MODEL_SCORING = 'test-model'; OLLAMA_MODEL_SUMMARIES = 'test-model' }
    }
    function Set-Plan([string[]]$What) { foreach ($w in $What) { $script:Plan.Enqueue($w) } }
}

Describe 'Settings of the batches and new attempts (issue #50)' {
    BeforeEach { Reset-Fake }

    It 'uses 40, 1, 2 and 1 by default' {
        $script:ScoringBatchSize | Should-Be 40
        $script:ScoringRetries | Should-Be 1
        $script:SummaryRetries | Should-Be 2
        $script:HighlightRetries | Should-Be 1
    }

    It 'has the same default and limits as the interface: <Key>' -ForEach @(
        @{ Key = 'SCORING_BATCH_SIZE'; Name = 'ScoringBatchSize' }, @{ Key = 'SCORING_RETRIES'; Name = 'ScoringRetries' }
        @{ Key = 'SUMMARY_RETRIES'; Name = 'SummaryRetries' }, @{ Key = 'HIGHLIGHTS_RETRIES'; Name = 'HighlightRetries' }
    ) {
        $config = Get-Content (Join-Path $repo 'ui/config.py') -Raw
        $config -match ('"' + $Key + '": \((\d+), (\d+), (\d+)\)') | Should-BeTrue
        $default, $low, $high = [int]$Matches[1], [int]$Matches[2], [int]$Matches[3]
        (Get-Variable $Name -Scope Script -ValueOnly) | Should-Be $default
        Import-LlmSetting -Config @{ $Key = '999999' }
        (Get-Variable $Name -Scope Script -ValueOnly) | Should-Be $high
        if ($low -gt 0) { Import-LlmSetting -Config @{ $Key = '1' }; (Get-Variable $Name -Scope Script -ValueOnly) | Should-Be $low }
    }

    It 'reads .env, and keeps each value within its limits: size ''<Size>'' -> <ExpectedSize>, attempts ''<Tries>'' -> <ExpectedTries>' -ForEach @(
        @{ Size = '25'; ExpectedSize = 25; Tries = '3'; ExpectedTries = 3 }
        @{ Size = '0'; ExpectedSize = 0; Tries = '0'; ExpectedTries = 0 }
        @{ Size = '3'; ExpectedSize = 10; Tries = '9'; ExpectedTries = 3 }
        @{ Size = '5000'; ExpectedSize = 200; Tries = '3'; ExpectedTries = 3 }
        @{ Size = 'many'; ExpectedSize = 40; Tries = ''; ExpectedTries = 1 }
    ) {
        Import-LlmSetting -Config @{ SCORING_BATCH_SIZE = $Size; SCORING_RETRIES = $Tries; HIGHLIGHTS_RETRIES = $Tries }
        $script:ScoringBatchSize | Should-Be $ExpectedSize
        $script:ScoringRetries | Should-Be $ExpectedTries
        $script:HighlightRetries | Should-Be $ExpectedTries
    }
}

Describe 'Invoke-LlmScoring in batches (issue #50)' {
    BeforeEach { Reset-Fake }

    It 'splits a long list into even batches and merges the scores' {
        $r = Invoke-TestBatch 90
        $script:Calls.Count | Should-Be 3
        @($script:Calls | ForEach-Object { $_.Items.Count }) | Should-BeCollection @(30, 30, 30)
        @($script:Calls.Items) | Should-BeCollection @(1..90)
        $r.Scores.Count | Should-Be 90
        foreach ($n in 1, 31, 61, 90) { $r.Scores["https://test/$n"] | Should-Be (1 + ($n % 10)) }
        $r.Status | Should-BeString 'Complete'
        $r.ScoredCount | Should-Be 90
        $r.ExpectedCount | Should-Be 90
        ($script:Logs -join "`n") | Should-MatchString '90 items in 3 batches'
    }

    It 'makes one call for <Count> items with a size of <Size>' -ForEach @(@{ Count = 40; Size = '40' }, @{ Count = 90; Size = '0' }) {
        Import-LlmSetting -Config @{ SCORING_BATCH_SIZE = $Size }
        $null = Invoke-TestBatch $Count
        $script:Calls.Count | Should-Be 1
    }

    It 'asks again only for the missing items of the batch concerned' {
        Set-Plan 'ok', 'skip:2'
        $r = Invoke-TestBatch 90
        $script:Calls.Count | Should-Be 4
        $script:Calls[2].Items | Should-BeCollection @(59, 60)
        $r.Status | Should-BeString 'Complete after retry'
        $r.Scores.Count | Should-Be 90
    }

    It 'keeps the other scores when a batch stays unusable' {
        Set-Plan 'ok', 'empty', 'empty'
        $r = Invoke-TestBatch 90
        $r.Status | Should-BeString 'Partial'
        $r.ScoredCount | Should-Be 60
        $r.ExpectedCount | Should-Be 90
        $r.Scores.ContainsKey('https://test/45') | Should-BeFalse
    }

    It 'goes on after an error in one batch' {
        Set-Plan 'throw'
        $r = Invoke-TestBatch 90
        $script:Calls.Count | Should-Be 3
        $r.Status | Should-BeString 'Partial'
        $r.ScoredCount | Should-Be 60
    }

    It 'stops after two batches in error in a row, and keeps what was scored' {
        Set-Plan 'ok', 'throw', 'throw'
        $r = Invoke-TestBatch 160
        $script:Calls.Count | Should-Be 3
        $r.ScoredCount | Should-Be 40
        $r.ExpectedCount | Should-Be 160
    }

    It 'fails with the error when the server never answers' {
        Set-Plan 'throw', 'throw'
        { Invoke-TestBatch 90 } | Should-Throw -ExceptionMessage '*server down*'
        $script:Calls.Count | Should-Be 2
    }

    It 'returns nothing, with the reason, when no batch gives a score' {
        Set-Plan 'empty', 'empty', 'empty', 'empty'
        Invoke-TestBatch 80 | Should-BeNull
        $script:LastScoringFailure | Should-MatchString 'no usable score'
    }

    It 'forgets the failure of one batch when the others were scored' {
        Set-Plan 'empty', 'empty'
        $null = Invoke-TestBatch 80
        $script:LastScoringFailure | Should-BeString ''
    }

    It 'accepts a category whose own items are in another batch' {
        Import-LlmSetting -Config @{ SCORING_BATCH_SIZE = '10' }
        $script:CategoryMeta['Far'] = @{ Emoji = ''; Color = ''; Labels = @{ en = 'Far away' } }
        $script:Choice = 'Far away'
        $d = [ordered]@{ Tech = @(1..10 | ForEach-Object { New-Item3 $_ @('Tech', 'Far') }); Far = @(11..20 | ForEach-Object { New-Item3 $_ }) }
        $r = Invoke-LlmScoring -ArticlesByCategory $d -Profile $script:reader
        $script:Calls.Count | Should-Be 2
        $r.Categories['https://test/3'] | Should-BeString 'Far'
    }

    It 'shifts the scores and says so once' {
        $script:ScoreOffset = 2
        try { $r = Invoke-TestBatch 90 } finally { $script:ScoreOffset = 0 }
        $r.Scores['https://test/1'] | Should-Be 4
        @($script:Logs | Where-Object { $_ -match 'shifted by' }).Count | Should-Be 1
    }
}

Describe 'Number of new attempts (issue #50)' {
    BeforeEach { Reset-Fake }

    It 'scoring: <Tries> new attempt(s) at most for missing scores' -ForEach @(@{ Tries = 0 }, @{ Tries = 1 }, @{ Tries = 3 }) {
        $script:ScoringRetries = $Tries
        Set-Plan 'skip:5', 'skip:4', 'skip:3', 'skip:2', 'skip:1'
        $r = Invoke-TestBatch 10
        $script:Calls.Count | Should-Be (1 + $Tries)
        $r.ScoredCount | Should-Be @(5, 6, 7, 8)[$Tries]
        $r.Status | Should-BeString 'Partial'
    }

    It 'scoring: whole and targeted attempts share the same total' {
        $script:ScoringRetries = 2
        Set-Plan 'empty', 'skip:2', 'ok'
        $r = Invoke-TestBatch 10
        @($script:Calls | ForEach-Object { $_.Items.Count }) | Should-BeCollection @(10, 10, 2)
        $r.Status | Should-BeString 'Complete after retry'
    }

    It 'scoring: an unusable answer is asked again <Tries> time(s) at most' -ForEach @(@{ Tries = 0 }, @{ Tries = 3 }) {
        $script:ScoringRetries = $Tries
        Set-Plan 'empty', 'empty', 'empty', 'empty', 'empty'
        Invoke-TestBatch 10 | Should-BeNull
        $script:Calls.Count | Should-Be (1 + $Tries)
    }

    It 'summaries: <Tries> new attempt(s) at most, for the missing ones only' -ForEach @(@{ Tries = 0 }, @{ Tries = 1 }, @{ Tries = 3 }) {
        $script:SummaryRetries = $Tries
        Set-Plan 'skip:5', 'skip:4', 'skip:3', 'skip:2', 'skip:1'
        $script:ScoringStructuredOutput = $true
        $r = Invoke-LlmSummary -ArticlesByCategory (New-ArticleSet 10) -PromptTemplate "{{ARTICLES}}" -Profile $script:reader
        $script:Calls.Count | Should-Be (1 + $Tries)
        $r.SummaryMap.Count | Should-Be @(5, 6, 7, 8)[$Tries]
        if ($Tries) { $script:Calls[1].Items.Count | Should-Be 5 }
    }

    It 'summaries: an empty summary counts as missing' {
        Set-Plan 'raw:{"summaries":{"C01":"One","C02":" "}}'
        $r = Invoke-LlmSummary -ArticlesByCategory (New-ArticleSet 2) -PromptTemplate "{{ARTICLES}}" -Profile $script:reader
        $script:Calls.Count | Should-Be 2
        $script:Calls[1].Items | Should-BeCollection @(2)
        $r.SummaryMap['https://test/2'] | Should-BeString 'Summary 2'
        $r.SummaryMap['https://test/1'] | Should-BeString 'One'
    }

    It 'summaries: without a readable answer, titles only after <Tries> new attempt(s)' -ForEach @(@{ Tries = 0 }, @{ Tries = 1 }) {
        $script:SummaryRetries = $Tries
        Set-Plan 'raw:{ broken', 'raw:{ broken', 'raw:{ broken'
        $r = Invoke-LlmSummary -ArticlesByCategory (New-ArticleSet 2) -PromptTemplate "{{ARTICLES}}" -Profile $script:reader
        $script:Calls.Count | Should-Be (1 + $Tries)
        $r.SummaryMap.Count | Should-Be 2
        $r.SummaryMap['https://test/1'] | Should-BeString ''
    }

    It 'highlights: <Tries> new attempt(s) at most' -ForEach @(@{ Tries = 0; Got = 1 }, @{ Tries = 1; Got = 2 }, @{ Tries = 3; Got = 4 }) {
        $script:HighlightRetries = $Tries
        Set-Plan (1..5 | ForEach-Object { "raw:{""highlights"":[""S$_""]}" })
        $top = @(1..5 | ForEach-Object { [pscustomobject]@{ Key = "A$_"; Category = 'Tech'; Score = 9; Article = [pscustomobject]@{ Title = "T$_" } } })
        $r = @(Invoke-LlmHighlight -TopArticles $top -SummaryMap @{} -Profile $script:reader)
        $script:Calls.Count | Should-Be (1 + $Tries)
        $r | Should-BeCollection @(1..$Got | ForEach-Object { "S$_" })
    }
}
