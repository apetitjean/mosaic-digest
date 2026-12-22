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
              [double]$Temperature = 0.3, [object]$Think = $null, [int]$NumCtx = 0)
        $script:Calls.Add([pscustomobject]@{
            Prompt = $Prompt; Temperature = $Temperature; Provider = $Provider; Model = $Model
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
        $r.Status | Should-BeString 'Partial'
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
        $r.Scores.Count | Should-Be 2
        $r.Scores['https://test/1'] | Should-Be 8
        $r.Scores['https://test/2'] | Should-Be 9
        $script:Calls.Count | Should-Be 2
        @($script:Logs | Where-Object { $_ -match 'keeping recovered scores' }).Count | Should-Be 1
    }

    It 'stays Partial when a retry completes an initially incomplete valid answer' {
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02":9}}')
        $script:Answers.Enqueue('{"scores":{"C03":7,"C04":6}}')

        $r = Invoke-TestScoring

        $r.Status | Should-BeString 'Partial'
        $r.Scores.Count | Should-Be 4
        $script:Calls.Count | Should-Be 2
    }

    It 'does not retry a second time when scores are still missing' {
        $script:Answers.Enqueue('{"scores":{"C01":8,"C02":9,"C03" 7,"C04" 6}}')
        $script:Answers.Enqueue('{"scores":{"C03":7}}')

        $r = Invoke-TestScoring

        $r.Status | Should-BeString 'Partial'
        $r.Scores['https://test/1'] | Should-Be 8
        $r.Scores['https://test/3'] | Should-Be 7
        $r.Scores.ContainsKey('https://test/4') | Should-BeFalse
        $script:Calls.Count | Should-Be 2
        @($script:Logs | Where-Object { $_ -match 'still missing' }).Count | Should-BeGreaterThan 0
    }

    It 'keeps the current null fallback when no score is recoverable' {
        $script:Answers.Enqueue('{"scores":')

        $r = Invoke-TestScoring

        $r | Should-BeNull
        $script:Calls.Count | Should-Be 1
        @($script:Logs | Where-Object { $_ -match 'no usable score' }).Count | Should-BeGreaterThan 0
    }

    It 'keeps the current null fallback for an empty answer' {
        $script:Answers.Enqueue('')

        $r = Invoke-TestScoring

        $r | Should-BeNull
        $script:Calls.Count | Should-Be 1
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

        $r.Status | Should-BeString 'Partial'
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

        $r.Status | Should-BeString 'Partial'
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

    It 'marks missing scores in the administrator report' {
        $articles = New-ScoringArticle
        Save-ScoringReport -UserPath $script:dir `
            -Profile ([pscustomobject]@{ name = 'Test'; score_threshold = 7 }) `
            -UserArticles $articles -Scores @{} -SummaryMap @{} -TopVideos $null `
            -Timestamp 'missing' -ScoringStatus 'Missing'

        $report = Get-Content "$script:dir/reports/scoring-missing.md" -Raw
        $report | Should-MatchString '\*\*Scoring status\*\* \| Missing'
    }
}
