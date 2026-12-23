#Requires -Version 7.4
# Issue #28: malformed scoring answers must not silently lose every usable score.
# Model calls are fakes; no Ollama, provider, network, or e-mail is used.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $repo = Get-RepoRoot
    $script:Logs = [System.Collections.Generic.List[string]]::new()
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = '')
        $script:Logs.Add("$Level $Message")
    }

    . (Join-Path $repo 'lib/Mosaic.I18n.ps1')
    . (Join-Path $repo 'lib/Mosaic.Llm.ps1')
    . (Join-Path $repo 'lib/Mosaic.Selection.ps1')
    . (Join-Path $repo 'lib/Mosaic.Feeds.ps1')
    . (Join-Path $repo 'lib/Mosaic.Scoring.ps1')

    $script:MockAI = [System.Management.Automation.SwitchParameter]::new($false)
    $script:OllamaModelScoring = 'test-model'
    $script:OllamaModelSummary = 'test-model'
    $script:DefaultScoringProvider = 'ollama'
    $script:DefaultSummaryProvider = 'ollama'
    $script:OllamaThinkScoring = $null
    $script:OllamaThinkSummary = $null
    $script:OllamaNumCtxScoring = 48000
    $script:OllamaNumCtxSummary = 20480
    $script:ScoreOffset = 0
    $script:DefaultScoreThreshold = 7
    $script:BaseDir = $repo
    Import-MosaicString -BaseDir $repo -Lang 'en'

    $script:Answers = [System.Collections.Generic.Queue[string]]::new()
    $script:Calls = [System.Collections.Generic.List[object]]::new()
    function Invoke-LLMCall {
        param([string]$Provider = 'ollama', [string]$Model, [string]$Prompt,
              [double]$Temperature = 0.3, [object]$Think = $null, [int]$NumCtx = 0, $JsonSchema = $null)
        $script:Calls.Add([pscustomobject]@{
            Prompt = $Prompt; Temperature = $Temperature; Provider = $Provider; Model = $Model; JsonSchema = $JsonSchema
        })
        if ($script:Answers.Count -eq 0) { throw 'No fake answer left' }
        $answer = $script:Answers.Dequeue()
        if ($answer -eq '<throw>') { throw 'Simulated retry failure' }
        return $answer
    }

    function New-ScoringArticle {
        $d = [ordered]@{}
        $d['Tech'] = @(1..4 | ForEach-Object {
            [pscustomobject]@{
                Title = "Article $_"; Link = "https://test/$_"; Feed = 'Source'
                Date = [datetime]'2026-12-22'; Summary = "Context $_"
            }
        })
        $d
    }
    function Invoke-TestScoring {
        param([string]$Language = 'en')
        if ($Language -ne 'en') { Import-MosaicString -BaseDir $repo -Lang $Language }
        try {
            Invoke-LlmScoring -ArticlesByCategory (New-ScoringArticle) `
                -PromptTemplate 'unused' -Profile ([pscustomobject]@{ name = 'Test'; language = $Language })
        }
        finally {
            if ($Language -ne 'en') { Import-MosaicString -BaseDir $repo -Lang 'en' }
        }
    }
    function Reset-ScoringMock {
        $script:Answers.Clear(); $script:Calls.Clear(); $script:Logs.Clear()
    }
}

Describe 'Invoke-LlmScoring malformed answer recovery (issue #28)' {
    BeforeEach { Reset-ScoringMock }

    It 'keeps valid entries and retries only the missing items once' {
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02":9,"C03" 7,"C04" 6}}')
        $script:Answers.Enqueue('{"scores":{"C01":1,"C03":7,"C04":6}}')
        $r = Invoke-TestScoring

        $r | Should-NotBeNull
        $r.Status | Should-BeString 'Complete after retry'
        $r.Scores['https://test/1'] | Should-Be 8
        $r.Scores['https://test/2'] | Should-Be 9
        $r.Scores['https://test/3'] | Should-Be 7
        $r.Scores['https://test/4'] | Should-Be 6
        $script:Calls.Count | Should-Be 2
        $script:Calls[1].Temperature | Should-Be 0.1
        $script:Calls[1].Prompt | Should-MatchString 'C03'
        $script:Calls[1].Prompt | Should-MatchString 'C04'
        $script:Calls[1].Prompt | Should-NotMatchString 'Article 1'
        $script:Calls[1].Prompt | Should-NotMatchString 'Article 2'
        @($script:Logs | Where-Object { $_ -match 'recovered' }).Count | Should-BeGreaterThan 0
        @($script:Logs | Where-Object { $_ -match 'targeted retry' }).Count | Should-Be 1
    }

    It 'keeps recovered scores and Partial status when the retry throws' {
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02":9,"C03" 7,"C04" 6}}')
        $script:Answers.Enqueue('<throw>')

        $r = Invoke-TestScoring

        $r.Status | Should-BeString 'Partial'
        $r.ScoredCount | Should-Be 2
        $r.ExpectedCount | Should-Be 4
        $r.Scores.Count | Should-Be 2
        $r.Scores['https://test/1'] | Should-Be 8
        $r.Scores['https://test/2'] | Should-Be 9
        $script:Calls.Count | Should-Be 2
        @($script:Logs | Where-Object { $_ -match 'keeping recovered scores' }).Count | Should-Be 1
    }

    It 'is Complete after retry when a retry completes an initially incomplete valid answer (issue #32)' {
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02":9}}')
        $script:Answers.Enqueue('{"scores":{"C03":7,"C04":6}}')

        $r = Invoke-TestScoring

        $r.Status | Should-BeString 'Complete after retry'
        $r.ScoredCount | Should-Be 4
        $r.ExpectedCount | Should-Be 4
        $r.Scores.Count | Should-Be 4
        $script:Calls.Count | Should-Be 2
    }

    It 'does not retry a second time when scores are still missing' {
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02":9,"C03" 7,"C04" 6}}')
        $script:Answers.Enqueue('{"scores":{"C03":7}}')

        $r = Invoke-TestScoring

        $r.Status | Should-BeString 'Partial'
        $r.ScoredCount | Should-Be 3
        $r.ExpectedCount | Should-Be 4
        $r.Scores['https://test/1'] | Should-Be 8
        $r.Scores['https://test/3'] | Should-Be 7
        $r.Scores.ContainsKey('https://test/4') | Should-BeFalse
        $script:Calls.Count | Should-Be 2
        @($script:Logs | Where-Object { $_ -match 'still missing' }).Count | Should-BeGreaterThan 0
    }

    It 'scores everything again once when no score is recoverable, then falls back with the reason' {
        $script:Answers.Enqueue('{"scores":')
        $script:Answers.Enqueue('not json either')

        $r = Invoke-TestScoring

        $r | Should-BeNull
        $script:Calls.Count | Should-Be 2
        $script:Calls[1].Temperature | Should-Be 0.1
        @($script:Logs | Where-Object { $_ -match 'no usable score' }).Count | Should-BeGreaterThan 0
        $script:LastScoringFailure | Should-MatchString 'no usable score'
    }

    It 'scores everything again once after an empty answer, and keeps the second answer (issue #28)' {
        $script:Answers.Enqueue('')
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02":9,"C03":7,"C04":6}}')

        $r = Invoke-TestScoring

        $script:Calls.Count | Should-Be 2
        $r.Scores.Count | Should-Be 4
        $r.Status | Should-BeString 'Complete after retry'
        $script:LastScoringFailure | Should-BeString ''
    }

    It 'never scores everything a third time' {
        $script:Answers.Enqueue('')
        $script:Answers.Enqueue('')

        $r = Invoke-TestScoring

        $r | Should-BeNull
        $script:Calls.Count | Should-Be 2
    }

    It 'preserves the original strict behavior for an unknown key' {
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02":9,"C03":7,"C04":6,"C99":5}}')

        $r = Invoke-TestScoring

        $r.Status | Should-BeString 'Complete'
        $r.Scores['C99'] | Should-Be 5
        $script:Calls.Count | Should-Be 1
    }

    It 'recovers complete entries before a truncated answer' {
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02":9,"C03":7,"C04"')
        $script:Answers.Enqueue('{"scores":{"C04":6}}')

        $r = Invoke-TestScoring

        $r.Status | Should-BeString 'Complete after retry'
        $r.Scores.Count | Should-Be 4
        $r.Scores['https://test/1'] | Should-Be 8
        $r.Scores['https://test/2'] | Should-Be 9
        $r.Scores['https://test/3'] | Should-Be 7
        $r.Scores['https://test/4'] | Should-Be 6
        $script:Calls.Count | Should-Be 2
    }

    It 'does not recover score-like entries outside the scores object' {
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02" 9},"other":{"C03":7,"C04":6}}')
        $script:Answers.Enqueue('{"scores":{"C02":9}}')

        $r = Invoke-TestScoring

        $r.Status | Should-BeString 'Partial'
        $r.Scores.Count | Should-Be 2
        $r.Scores.ContainsKey('https://test/3') | Should-BeFalse
        $r.Scores.ContainsKey('https://test/4') | Should-BeFalse
        $script:Calls.Count | Should-Be 2
    }

    It 'uses the localized scoring retry instruction' {
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02":9}}')
        $script:Answers.Enqueue('{"scores":{"C03":7,"C04":6}}')

        $r = Invoke-TestScoring -Language 'fr'

        $r.Status | Should-BeString 'Complete after retry'
        $script:Calls[1].Prompt | Should-MatchString 'La réponse de notation précédente était incomplète'
        $script:Calls[1].Prompt | Should-MatchString 'C03, C04'
        $script:Calls[1].Prompt | Should-MatchString 'exactement 2 notes'
    }

    It 'returns Complete and makes one call for a valid complete answer' {
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02":9,"C03":7,"C04":6}}')

        $r = Invoke-TestScoring

        $r.Status | Should-BeString 'Complete'
        $r.Scores.Count | Should-Be 4
        $script:Calls.Count | Should-Be 1
    }
}

Describe 'Invoke-LlmScoring structured output (issue #28)' {
    BeforeEach { Reset-ScoringMock; $script:ScoringStructuredOutput = $true }
    AfterAll { $script:ScoringStructuredOutput = $true }

    It 'asks for a JSON schema that requires every article key, as an integer from 1 to 10' {
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02":9,"C03":7,"C04":6}}')
        $null = Invoke-TestScoring
        $schema = $script:Calls[0].JsonSchema
        @($schema.properties.scores.required) | Should-BeCollection @('C01', 'C02', 'C03', 'C04')
        $schema.properties.scores.properties.C03.type | Should-BeString 'integer'
        $schema.properties.scores.properties.C03.minimum | Should-Be 1
        $schema.properties.scores.properties.C03.maximum | Should-Be 10
        $schema.properties.Contains('categories') | Should-BeFalse
    }

    It 'asks the targeted retry for the missing keys only' {
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02":9}}')
        $script:Answers.Enqueue('{"scores":{"C03":7,"C04":6}}')
        $null = Invoke-TestScoring
        @($script:Calls[1].JsonSchema.properties.scores.required) | Should-BeCollection @('C03', 'C04')
    }

    It 'sends no schema when SCORING_STRUCTURED_OUTPUT is false' {
        $script:ScoringStructuredOutput = $false
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02":9,"C03":7,"C04":6}}')
        $null = Invoke-TestScoring
        $script:Calls[0].JsonSchema | Should-BeNull
    }

    It 'adds optional categories and languages objects when the prompt asks for them' {
        $s = New-ScoringSchema -Keys @('C01', 'C02') -WithCategories -WithLanguages
        $s.properties.categories.type | Should-BeString 'object'
        $s.properties.languages.type | Should-BeString 'object'
        @($s.required) | Should-BeCollection @('scores')
    }
}

Describe 'Save-ScoringReport scoring status (issue #28)' {
    BeforeEach {
        Reset-ScoringMock
        $script:dir = Join-Path $TestDrive ([guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:dir -Force | Out-Null
    }

    It 'marks partial scores in the administrator report' {
        $articles = New-ScoringArticle
        Save-ScoringReport -UserPath $script:dir `
            -Profile ([pscustomobject]@{ name = 'Test'; score_threshold = 7 }) `
            -UserArticles $articles -Scores @{ 'https://test/1' = 8 } -SummaryMap @{} -TopVideos $null `
            -Timestamp 'partial' -ScoringStatus 'Partial'

        $report = Get-Content "$script:dir/reports/scoring-partial.md" -Raw
        $report | Should-MatchString '\*\*Scoring status\*\* \| Partial'
    }

    It 'names the model that scored and its reasoning setting: <Text>' -ForEach @(
        @{ Provider = 'ollama'; Think = $false; Text = '`small-model` (without reasoning)' }
        @{ Provider = 'ollama'; Think = $true; Text = '`small-model` (with reasoning)' }
        @{ Provider = 'ollama'; Think = $null; Text = '`small-model` (reasoning not specified)' }
        @{ Provider = 'openrouter'; Think = $null; Text = '`small-model`' }
    ) {
        Save-ScoringReport -UserPath $script:dir -Profile ([pscustomobject]@{ name = 'Test' }) -UserArticles (New-ScoringArticle) `
            -Scores @{} -SummaryMap @{} -TopVideos $null -Timestamp 'model' `
            -PassModel ([pscustomobject]@{ Provider = $Provider; Model = 'small-model'; Think = $Think; NumCtx = 0 })
        Get-Content "$script:dir/reports/scoring-model.md" -Raw | Should-MatchString ([regex]::Escape("| **Scoring model** | $Text |"))
    }

    It 'marks missing scores in the administrator report' {
        $articles = New-ScoringArticle
        Save-ScoringReport -UserPath $script:dir `
            -Profile ([pscustomobject]@{ name = 'Test'; score_threshold = 7 }) `
            -UserArticles $articles -Scores @{} -SummaryMap @{} -TopVideos $null `
            -Timestamp 'missing' -ScoringStatus 'Missing'

        $report = Get-Content "$script:dir/reports/scoring-missing.md" -Raw
        $report | Should-MatchString '\*\*Scoring status\*\* \| Missing'
    }

    It 'says at the top that the scores are missing, why, and what was done' {
        Save-ScoringReport -UserPath $script:dir `
            -Profile ([pscustomobject]@{ name = 'Test'; score_threshold = 7 }) `
            -UserArticles (New-ScoringArticle) -Scores @{} -SummaryMap @{} -TopVideos $null `
            -Timestamp 'why' -ScoringStatus 'Missing' -FailureReason 'Scoring failed: no usable score'
        $report = Get-Content "$script:dir/reports/scoring-why.md" -Raw
        $top = ($report -split "`n" | Select-Object -First 6) -join "`n"
        $top | Should-MatchString '⚠️ \*\*Scores missing\*\*'
        $top | Should-MatchString 'Scoring failed: no usable score'
        $top | Should-MatchString 'most recent'
    }

    It 'says at the top that the scores are partial' {
        Save-ScoringReport -UserPath $script:dir `
            -Profile ([pscustomobject]@{ name = 'Test'; score_threshold = 7 }) `
            -UserArticles (New-ScoringArticle) -Scores @{ 'https://test/1' = 8 } -SummaryMap @{} -TopVideos $null `
            -Timestamp 'part' -ScoringStatus 'Partial' -ScoredCount 1 -ExpectedCount 4
        $top = ((Get-Content "$script:dir/reports/scoring-part.md" -Raw) -split "`n" | Select-Object -First 6) -join "`n"
        $top | Should-MatchString '⚠️ \*\*Scores partial\*\* \(1/4\)'
    }

    It 'adds no warning to a complete scoring' {
        Save-ScoringReport -UserPath $script:dir `
            -Profile ([pscustomobject]@{ name = 'Test'; score_threshold = 7 }) `
            -UserArticles (New-ScoringArticle) -Scores @{ 'https://test/1' = 8 } -SummaryMap @{} -TopVideos $null `
            -Timestamp 'ok' -ScoringStatus 'Complete'
        (Get-Content "$script:dir/reports/scoring-ok.md" -Raw) | Should-NotMatchString '⚠️'
    }
}

Describe 'Invoke-LlmScoring follow-up of the review of #31 (issue #32)' {
    BeforeEach { Reset-ScoringMock }

    It 'asks again for scores outside 1-10 in a valid answer, and keeps the others' {
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02":0,"C03":12,"C04":6}}')
        $script:Answers.Enqueue('{"scores":{"C02":3,"C03":9}}')

        $r = Invoke-TestScoring

        $r.Status | Should-BeString 'Complete after retry'
        $r.Scores['https://test/1'] | Should-Be 8
        $r.Scores['https://test/2'] | Should-Be 3
        $r.Scores['https://test/3'] | Should-Be 9
        $r.Scores['https://test/4'] | Should-Be 6
        $script:Calls.Count | Should-Be 2
        $script:Calls[1].Prompt | Should-MatchString 'C02, C03'
        @($script:Logs | Where-Object { $_ -match 'not an integer from 1 to 10: C02 \(0\), C03 \(12\)' }).Count | Should-Be 1
    }

    It 'asks again for values that are not integers, and keeps the rest of the valid answer' {
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02":"high","C03":7.5,"C04":6}}')
        $script:Answers.Enqueue('{"scores":{"C02":4,"C03":7}}')

        $r = Invoke-TestScoring

        $r.Status | Should-BeString 'Complete after retry'
        $r.Scores['https://test/1'] | Should-Be 8
        $r.Scores['https://test/2'] | Should-Be 4
        $r.Scores['https://test/3'] | Should-Be 7
        $r.Scores['https://test/4'] | Should-Be 6
        $script:Calls.Count | Should-Be 2
    }

    It 'keeps an integer written as text or as a whole number' {
        $script:Answers.Enqueue('{"scores":{"C01":"8","C02":9.0,"C03":7,"C04":6}}')

        $r = Invoke-TestScoring

        $r.Status | Should-BeString 'Complete'
        $r.Scores['https://test/1'] | Should-Be 8
        $r.Scores['https://test/2'] | Should-Be 9
        $script:Calls.Count | Should-Be 1
    }

    It 'takes the category and the language of a retried item from the retry answer, never over the first answer' {
        $d = [ordered]@{}
        $d['Tech'] = @(1..4 | ForEach-Object {
            $a = [pscustomobject]@{ Title = "Article $_"; Link = "https://test/$_"; Feed = 'Source'; Date = [datetime]'2026-12-22'; Summary = "Context $_"; Language = '' }
            $a | Add-Member -NotePropertyName Candidates -NotePropertyValue @('Tech', 'Science')
            $a
        })
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02":9,"C03":7},"categories":{"C01":"Science"},"languages":{"C01":"de"}}')
        $script:Answers.Enqueue('{"scores":{"C04":6},"categories":{"C04":"Science","C01":"Tech"},"languages":{"C04":"it","C01":"fr"}}')

        $r = Invoke-LlmScoring -ArticlesByCategory $d -PromptTemplate 'unused' -DetectLanguage `
            -Profile ([pscustomobject]@{ name = 'Test'; language = 'en' })

        $r.Status | Should-BeString 'Complete after retry'
        $r.Categories['https://test/1'] | Should-BeString 'Science'
        $r.Categories['https://test/4'] | Should-BeString 'Science'
        $r.Languages['https://test/1'] | Should-BeString 'de'
        $r.Languages['https://test/4'] | Should-BeString 'it'
    }
}

Describe 'Save-ScoringReport status (issue #32)' {
    It 'shows the counts of a partial scoring' {
        $dir = Join-Path $TestDrive 'user'; New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Save-ScoringReport -UserPath $dir -Profile ([pscustomobject]@{ name = 'Test'; language = 'en' }) -UserArticles ([ordered]@{}) `
            -Scores @{} -SummaryMap @{} -TopVideos ([ordered]@{}) -Timestamp 'x' -ScoringStatus 'Partial' -ScoredCount 157 -ExpectedCount 160
        $text = Get-Content (Get-ChildItem $dir -Recurse -File | Select-Object -First 1).FullName -Raw
        $text | Should-MatchString '\| \*\*Scoring status\*\* \| Partial \(157/160\) \|'
    }

    It 'accepts Complete after retry' {
        $dir = Join-Path $TestDrive 'user2'; New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Save-ScoringReport -UserPath $dir -Profile ([pscustomobject]@{ name = 'Test'; language = 'en' }) -UserArticles ([ordered]@{}) `
            -Scores @{} -SummaryMap @{} -TopVideos ([ordered]@{}) -Timestamp 'x' -ScoringStatus 'Complete after retry'
        $text = Get-Content (Get-ChildItem $dir -Recurse -File | Select-Object -First 1).FullName -Raw
        $text | Should-MatchString 'Scoring status\*\* \| Complete after retry \|'
    }
}
