#Requires -Version 7.4
# Targeted summary retry, the think option, the score offset and the per-language prompts
# (lib/Mosaic.Scoring.ps1), without Ollama: the model call is replaced by fakes whose answers are controlled.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $repo = Get-RepoRoot

    $script:Logs = [System.Collections.Generic.List[string]]::new()
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = ''); $script:Logs.Add("$Level $Message") }
    # Captures the body that the real Invoke-LLMCall sends to Ollama
    $script:LastBody = ''
    function Invoke-RestMethod { param($Uri, $Method, $Body, $ContentType, $TimeoutSec); $script:LastBody = [System.Text.Encoding]::UTF8.GetString($Body); [pscustomobject]@{ response = 'ok' } }

    . (Join-Path $repo 'lib/Mosaic.I18n.ps1')
    . "$(Get-RepoRoot)/lib/Mosaic.Llm.ps1"
    . "$(Get-RepoRoot)/lib/Mosaic.Selection.ps1"
    . "$(Get-RepoRoot)/lib/Mosaic.Scoring.ps1"
    $script:MockAI = [System.Management.Automation.SwitchParameter]::new($false)
    $script:SummaryBatchSize = 15
    $script:OllamaModelSummary = 'test-model'
    $script:OllamaModelScoring = 'test-model'
    $script:DefaultScoringProvider = 'ollama'; $script:DefaultSummaryProvider = 'ollama'
    $script:OllamaUrl = 'http://ollama.test/api/generate'
    $script:OllamaThinkSummary = $null
    $script:OllamaThinkScoring = $null
    $script:ScoreOffset = 0
    $script:BaseDir = $repo
    Import-MosaicString -BaseDir $repo -Lang 'fr'

    $script:Calls = [System.Collections.Generic.List[object]]::new()
    $script:template = "Summarise {{ARTICLE_COUNT}} articles for {{USER_NAME}} in {{LANGUAGE}}.`n{{ARTICLES}}`nMax {{MAX_PER_CAT}}"
    $script:testProfile = [pscustomobject]@{ name = 'Test'; language = 'fr'; max_per_cat = 6 }
    $script:pNone = [pscustomobject]@{ name = 'T'; language = 'fr'; max_per_cat = 6 }
    $script:pFalse = [pscustomobject]@{ name = 'T'; language = 'fr'; max_per_cat = 6; think_scoring = $false; think_summaries = $false; score_offset = 2 }
    $script:pTrue = [pscustomobject]@{ name = 'T'; language = 'fr'; max_per_cat = 6; think_scoring = $true }
    function New-Article([int]$i) { [pscustomobject]@{ Title = "Article $i"; Link = "https://test/$i"; Feed = 'Source'; Date = [datetime]'2026-10-03'; Summary = "context $i" } }
}

Describe 'ConvertTo-OptionalBool' {
    It '''<Value>'' -> <Expected>' -ForEach @(
        @{ Value = 'true'; Expected = $true }
        @{ Value = 'TRUE'; Expected = $true }
        @{ Value = 'false'; Expected = $false }
        @{ Value = 'False'; Expected = $false }
        @{ Value = ''; Expected = $null }
        @{ Value = 'yes'; Expected = $null }
        @{ Value = 'xyz'; Expected = $null }
        @{ Value = $null; Expected = $null }
    ) {
        $r = ConvertTo-OptionalBool $Value
        if ($null -eq $Expected) { $r | Should-BeNull }
        else { $r | Should-HaveType ([bool]); $r | Should-Be $Expected }
    }
}

Describe 'Invoke-LLMCall: think parameter sent to Ollama' {
    It 'sends no think by default (model behaviour unchanged)' {
        $null = Invoke-LLMCall -Provider 'ollama' -Model 'm' -Prompt 'p'
        ($script:LastBody | ConvertFrom-Json).PSObject.Properties['think'] | Should-BeNull
    }

    It 'sends think=false' {
        $null = Invoke-LLMCall -Provider 'ollama' -Model 'm' -Prompt 'p' -Think $false
        ($script:LastBody | ConvertFrom-Json).think | Should-BeFalse
    }

    Context 'think=true' {
        BeforeAll {
            $null = Invoke-LLMCall -Provider 'ollama' -Model 'm' -Prompt 'p' -Think $true
            $script:body = $script:LastBody | ConvertFrom-Json
        }

        It 'sends think=true' {
            $script:body.think | Should-BeTrue
        }

        It 'keeps the rest of the body intact (model, temperature, stream)' {
            $script:body.model | Should-BeString 'm'
            $script:body.stream | Should-BeFalse
            $script:body.options.temperature | Should-Be 0.3
        }
    }
}

Describe 'Invoke-LlmSummary' {
    BeforeAll {
        # Fake model: answers one summary per article of the prompt, except the omitted ones
        $script:FirstCallOmit = @()        # titles omitted on the first call only
        $script:AlwaysOmit = @()           # titles omitted on every call
        $script:Mode = 'normal'            # normal | invalidfirst | flatfirst | oldkey
        $script:ItemRegex = '(?m)^- (?:CLE|KEY): (C\d+)\r?\n  (?:TITRE|TITLE): ([^\r\n]+)'
        function Invoke-LLMCall {
            param([string]$Provider = 'ollama', [string]$Model, [string]$Prompt, [double]$Temperature = 0.3, [object]$Think = $null)
            $items = @([regex]::Matches($Prompt, $script:ItemRegex) | ForEach-Object { [pscustomobject]@{ Key = $_.Groups[1].Value; Title = $_.Groups[2].Value.Trim() } })
            $script:Calls.Add([pscustomobject]@{ Titles = @($items.Title); Think = $Think; Temperature = $Temperature; Prompt = $Prompt })
            $n = $script:Calls.Count
            if ($script:Mode -eq 'invalidfirst' -and $n -eq 1) { return '{ "summaries": { "C01": "text with "unescaped" quotes" ' }
            $res = [ordered]@{}
            foreach ($it in $items) {
                if ($script:AlwaysOmit -contains $it.Title) { continue }
                if ($n -eq 1 -and $script:FirstCallOmit -contains $it.Title) { continue }
                $res[$it.Key] = "Summary of $($it.Title)"
            }
            if ($script:Mode -eq 'flatfirst' -and $n -eq 1) { return ($res | ConvertTo-Json -Compress) }
            if ($script:Mode -eq 'oldkey') { return (@{ resumes = $res } | ConvertTo-Json -Compress) }
            @{ summaries = $res } | ConvertTo-Json -Compress
        }
        function New-TestArticle {
            $d = [ordered]@{}
            $d['Cat A'] = @((New-Article 1), (New-Article 2), (New-Article 3))
            $d['Cat B'] = @((New-Article 4), (New-Article 5), (New-Article 6))
            $d
        }
        function Reset-Mock { $script:Calls.Clear(); $script:Logs.Clear(); $script:FirstCallOmit = @(); $script:AlwaysOmit = @(); $script:Mode = 'normal' }
        function Invoke-TestSummary { param([switch]$NoTargetedRetry, $Profile = $script:testProfile)
            Invoke-LlmSummary -ArticlesByCategory (New-TestArticle) -PromptTemplate $script:template -Profile $Profile -NoTargetedRetry:$NoTargetedRetry }
    }

    Context 'complete answer' {
        BeforeAll {
            Reset-Mock
            $script:r = Invoke-TestSummary
        }

        It 'makes a single model call' {
            $script:Calls.Count | Should-Be 1
        }

        It 'returns 6 summaries, keyed by the article link' {
            $script:r.SummaryMap.Count | Should-Be 6
            $script:r.SummaryMap['https://test/4'] | Should-BeString 'Summary of Article 4'
        }
    }

    Context 'answer with the old "resumes" key (a prompt customised before issue #19)' {
        It 'still reads every summary, without a retry' {
            Reset-Mock
            $script:Mode = 'oldkey'
            $r = Invoke-TestSummary
            $script:Calls.Count | Should-Be 1
            $r.SummaryMap.Count | Should-Be 6
        }
    }

    Context 'think option' {
        AfterAll {
            $script:OllamaThinkSummary = $null
        }

        It 'passes think=false to the model when OLLAMA_THINK_SUMMARIES=false' {
            Reset-Mock; $script:OllamaThinkSummary = $false
            $null = Invoke-TestSummary
            $script:Calls[0].Think | Should-HaveType ([bool])
            $script:Calls[0].Think | Should-BeFalse
        }

        It 'passes no think when the option is absent' {
            Reset-Mock; $script:OllamaThinkSummary = $null
            $null = Invoke-TestSummary
            $script:Calls[0].Think | Should-BeNull
        }
    }

    Context 'targeted retry on the missing articles' {
        BeforeAll {
            Reset-Mock; $script:FirstCallOmit = @('Article 2', 'Article 5')
            $script:r = Invoke-TestSummary
        }

        It 'makes two calls: the full batch, then the retry' {
            $script:Calls.Count | Should-Be 2
        }

        It 'covers the 6 articles in the first call' {
            $script:Calls[0].Titles.Count | Should-Be 6
        }

        It 'covers ONLY the 2 missing articles in the retry' {
            $script:Calls[1].Titles | Should-BeCollection @('Article 2', 'Article 5') -IgnoreOrder
        }

        It 'returns the 6 summaries, each on the right article' {
            $script:r.SummaryMap.Count | Should-Be 6
            $script:r.SummaryMap['https://test/2'] | Should-BeString 'Summary of Article 2'
            $script:r.SummaryMap['https://test/5'] | Should-BeString 'Summary of Article 5'
        }

        It 'does not overwrite the summaries of the first call' {
            $script:r.SummaryMap['https://test/1'] | Should-BeString 'Summary of Article 1'
            $script:r.SummaryMap['https://test/6'] | Should-BeString 'Summary of Article 6'
        }

        It 'logs the retry as targeted' {
            @($script:Logs | Where-Object { $_ -match 'targeted retry' }).Count | Should-Be 1
        }
    }

    Context 'article omitted on every call' {
        BeforeAll {
            Reset-Mock; $script:AlwaysOmit = @('Article 3')
            $script:r = Invoke-TestSummary
        }

        It 'stops after a bounded number of calls (1 call + at most 3 retries)' {
            $script:Calls.Count | Should-BeGreaterThanOrEqual 2
            $script:Calls.Count | Should-BeLessThanOrEqual 4
        }

        It 'keeps the 5 other summaries, without error' {
            $script:r.SummaryMap.Count | Should-Be 5
            $script:r.SummaryMap.ContainsKey('https://test/3') | Should-BeFalse
        }

        It 'logs the persistent failure' {
            @($script:Logs | Where-Object { $_ -match 'still missing' }).Count | Should-BeGreaterThanOrEqual 1
        }
    }

    It '-NoTargetedRetry: keeps the old full-batch retry' {
        Reset-Mock; $script:FirstCallOmit = @('Article 1')
        $r = Invoke-TestSummary -NoTargetedRetry
        $script:Calls.Count | Should-Be 2
        $script:Calls[1].Titles.Count | Should-Be 6
        $r.SummaryMap.Count | Should-Be 6
    }

    Context 'full retry kept when a targeted one makes no sense' {
        It 'retries the full batch after invalid JSON' {
            Reset-Mock; $script:Mode = 'invalidfirst'
            $r = Invoke-TestSummary
            $script:Calls.Count | Should-Be 2
            $script:Calls[1].Titles.Count | Should-Be 6
            $r.SummaryMap.Count | Should-Be 6
        }

        It 'retries the full batch, not a targeted one, after JSON without the "summaries" wrapper' {
            Reset-Mock; $script:Mode = 'flatfirst'
            $r = Invoke-TestSummary
            $script:Calls.Count | Should-Be 2
            $script:Calls[1].Titles.Count | Should-Be 6
            $r.SummaryMap.Count | Should-Be 6
        }
    }

    Context 'per-user setting' {
        It 'sends think=false for a profile with think_summaries=false (no global value)' {
            Reset-Mock; $script:OllamaThinkSummary = $null
            $null = Invoke-TestSummary -Profile $script:pFalse
            $script:Calls[0].Think | Should-BeFalse
        }

        It 'sends no think for a profile without setting (previous behaviour)' {
            Reset-Mock
            $null = Invoke-TestSummary
            $script:Calls[0].Think | Should-BeNull
        }
    }
}

Describe 'Get-EffectiveThink / Get-EffectiveScoreOffset' {
    AfterAll {
        $script:ScoreOffset = 0
    }

    It 'profile without setting: global setting (absent → $null)' {
        Get-EffectiveThink $script:pNone 'think_scoring' $null | Should-BeNull
    }

    It 'profile without setting: global setting (false)' {
        Get-EffectiveThink $script:pNone 'think_scoring' $false | Should-BeFalse
    }

    It 'profile think_scoring=false overrides global true' {
        Get-EffectiveThink $script:pFalse 'think_scoring' $true | Should-BeFalse
    }

    It 'profile think_scoring=true overrides global false' {
        Get-EffectiveThink $script:pTrue 'think_scoring' $false | Should-BeTrue
    }

    It 'ignores a non-boolean setting' {
        Get-EffectiveThink ([pscustomobject]@{ think_scoring = 'yes' }) 'think_scoring' $null | Should-BeNull
    }

    It 'offset: profile without setting → global (1)' {
        $script:ScoreOffset = 1
        Get-EffectiveScoreOffset $script:pNone | Should-Be 1
    }

    It 'offset: profile score_offset=2 wins' {
        $script:ScoreOffset = 1
        Get-EffectiveScoreOffset $script:pFalse | Should-Be 2
    }

    It 'offset: 0 by default' {
        $script:ScoreOffset = 0
        Get-EffectiveScoreOffset $script:pNone | Should-Be 0
    }
}

Describe 'Scoring, highlights and prompts' {
    BeforeAll {
        # Fake model: always answers $script:ScoreJson
        $script:ScoreJson = '{"scores": {"C01": 3, "C02": 9, "C03": 5, "C04": 1}}'
        function Invoke-LLMCall {
            param([string]$Provider = 'ollama', [string]$Model, [string]$Prompt, [double]$Temperature = 0.3, [object]$Think = $null)
            $script:Calls.Add([pscustomobject]@{ Think = $Think; Temperature = $Temperature; Model = $Model; Prompt = $Prompt; Provider = $Provider })
            $script:ScoreJson
        }
        function New-TestScoringArticle {
            $d = [ordered]@{}; $d['Cat A'] = @((New-Article 1), (New-Article 2)); $d['Cat B'] = @((New-Article 3), (New-Article 4)); $d
        }
        function Invoke-Scoring($Prof) { Invoke-LlmScoring -ArticlesByCategory (New-TestScoringArticle) -PromptTemplate $script:template -Profile $Prof }
        function Get-ScoreList($r) { @(1..4 | ForEach-Object { $r.Scores["https://test/$_"] }) }
        $script:top = @(
            [pscustomobject]@{ Article = [pscustomobject]@{ Title = 'A1' }; Category = 'Cat A'; Score = 9; Key = 'k1' },
            [pscustomobject]@{ Article = [pscustomobject]@{ Title = 'A2' }; Category = 'Cat B'; Score = 8; Key = 'k2' })
        $script:faits = '{"highlights": ["Fact one.", "Fact two."]}'
    }
    AfterAll {
        $script:OllamaThinkScoring = $null; $script:ScoreOffset = 0
    }

    Context 'scoring: global provider when no pass model is given' {
        It 'calls the provider of DEFAULT_SCORING_PROVIDER' {
            $script:Calls.Clear(); $script:DefaultScoringProvider = 'openai'
            try { $null = Invoke-Scoring $script:pNone } finally { $script:DefaultScoringProvider = 'ollama' }
            $script:Calls[0].Provider | Should-BeString 'openai'
        }
    }

    Context 'scoring: think and score offset' {
        Context 'no setting' {
            BeforeAll {
                $script:Calls.Clear(); $script:OllamaThinkScoring = $null; $script:ScoreOffset = 0
                $script:r = Invoke-Scoring $script:pNone
            }

            It 'keeps the scores and sends no think' {
                Get-ScoreList $script:r | Should-BeCollection @(3, 9, 5, 1)
                $script:Calls[0].Think | Should-BeNull
            }

            It 'keeps the scoring temperature (0.2)' {
                $script:Calls[0].Temperature | Should-Be 0.2
            }
        }

        Context 'profile think_scoring=false and score_offset=2' {
            BeforeAll {
                $script:Calls.Clear(); $script:Logs.Clear()
                $script:r = Invoke-Scoring $script:pFalse
            }

            It 'sends think=false' {
                $script:Calls[0].Think | Should-HaveType ([bool])
                $script:Calls[0].Think | Should-BeFalse
            }

            It 'shifts the scores by +2: 3→5, 9→10 (clamped), 5→7, 1→3' {
                Get-ScoreList $script:r | Should-BeCollection @(5, 10, 7, 3)
            }

            It 'logs the offset' {
                @($script:Logs | Where-Object { $_ -match 'scores shifted by \+2' }).Count | Should-BeGreaterThanOrEqual 1
            }
        }

        It 'global setting: think=false and offset −1 (1 stays clamped to 1)' {
            $script:Calls.Clear(); $script:OllamaThinkScoring = $false; $script:ScoreOffset = -1
            $r = Invoke-Scoring $script:pNone
            $script:OllamaThinkScoring = $null; $script:ScoreOffset = 0
            $script:Calls[0].Think | Should-BeFalse
            $r.Scores['https://test/2'] | Should-Be 8
            $r.Scores['https://test/4'] | Should-Be 1
        }
    }

    Context 'scoring: category choice for items found in several categories (issue #6)' {
        Context 'no candidates' {
            BeforeAll {
                $script:Calls.Clear()
                $script:r = Invoke-Scoring $script:pNone
            }

            It 'adds no category rule to the prompt' {
                $script:Calls[0].Prompt | Should-NotMatchString 'CATÉGORIES'
                $script:Calls[0].Prompt | Should-NotMatchString '\{\{CATEGORY_RULE\}\}'
            }

            It 'chooses nothing' {
                $script:r.Categories.Count | Should-Be 0
            }
        }

        Context 'one item in two categories' {
            BeforeAll {
                $d = New-TestScoringArticle
                $d['Cat A'][0] | Add-Member -NotePropertyName Candidates -NotePropertyValue @('Cat A', 'Cat B')
                $script:ScoreJson = '{"scores": {"C01": 8, "C02": 9, "C03": 5, "C04": 1}, "categories": {"C01": "Cat B", "C02": "Cat B"}}'
                $script:Calls.Clear()
                $script:r = Invoke-LlmScoring -ArticlesByCategory $d -PromptTemplate $script:template -Profile $script:pNone
            }
            AfterAll {
                $script:ScoreJson = '{"scores": {"C01": 3, "C02": 9, "C03": 5, "C04": 1}}'
            }

            It 'lists the candidates under the item' {
                $script:Calls[0].Prompt | Should-MatchString 'CATÉGORIES ?: Cat A \| Cat B'
            }

            It 'adds the category rule to the prompt' {
                $script:Calls[0].Prompt | Should-MatchString '"categories"'
            }

            It 'keeps the model''s choice' {
                $script:r.Categories['https://test/1'] | Should-BeString 'Cat B'
            }

            It 'ignores a choice for a single-category item' {
                $script:r.Categories.ContainsKey('https://test/2') | Should-BeFalse
            }

            It 'still reads the scores' {
                $script:r.Scores['https://test/1'] | Should-Be 8
            }
        }
    }

    Context 'highlights follow the think setting of the summaries' {
        BeforeAll {
            $script:ScoreJson = $script:faits
        }

        It 'reads the old "faits" key too (a prompt customised before issue #19)' {
            $script:ScoreJson = '{"faits": ["Old one.", "Old two."]}'
            try { $f = Invoke-LlmHighlight -TopArticles $script:top -SummaryMap @{ k1 = 'r1'; k2 = 'r2' } -Profile $script:pNone }
            finally { $script:ScoreJson = $script:faits }
            @($f).Count | Should-Be 2
        }

        It 'sends think=false for a profile with think_summaries=false' {
            $script:Calls.Clear()
            $f = Invoke-LlmHighlight -TopArticles $script:top -SummaryMap @{ k1 = 'r1'; k2 = 'r2' } -Profile $script:pFalse
            $script:Calls[0].Think | Should-BeFalse
            $script:Calls[0].Temperature | Should-Be 0.4
            @($f).Count | Should-Be 2
        }

        It 'uses the global summaries model when no pass model is given' {
            $script:Calls.Clear()
            $null = Invoke-LlmHighlight -TopArticles $script:top -SummaryMap @{ k1 = 'r1'; k2 = 'r2' } -Profile $script:pNone
            $script:Calls[0].Model | Should-BeString 'test-model'
        }

        It 'sends no think for a profile without setting' {
            $script:Calls.Clear()
            $null = Invoke-LlmHighlight -TopArticles $script:top -SummaryMap @{} -Profile $script:pNone
            $script:Calls[0].Think | Should-BeNull
        }
    }

    Context 'per-language prompts' {
        BeforeAll {
            $script:ScoreJson = $script:faits
            $script:pEn = [pscustomobject]@{ name = 'T'; language = 'en'; max_per_cat = 6 }
            $script:pRu = [pscustomobject]@{ name = 'T'; language = 'ru'; max_per_cat = 6 }
            function Get-Prompt([scriptblock]$Call) { $script:Calls.Clear(); $null = & $Call; $script:Calls[0].Prompt }
        }
        AfterAll {
            Import-MosaicString -BaseDir $script:BaseDir -Lang 'fr'
        }

        It 'French subscriber: French scoring prompt and French article labels' {
            Import-MosaicString -BaseDir $script:BaseDir -Lang 'fr'
            $p = Get-Prompt { Invoke-Scoring $script:pNone }
            $p | Should-MatchString 'Note chaque article'
            $p | Should-MatchString '- CLE: C01'
        }

        It 'French subscriber: French highlights prompt, language "français"' {
            Import-MosaicString -BaseDir $script:BaseDir -Lang 'fr'
            $p = Get-Prompt { Invoke-LlmHighlight -TopArticles $script:top -SummaryMap @{ k1 = 'r1'; k2 = 'r2' } -Profile $script:pNone }
            $p | Should-MatchString 'fait marquant'
            $p | Should-MatchString 'Langue : français'
            $p | Should-MatchString '\[Catégorie : Cat A\]'
        }

        It 'English subscriber: English scoring prompt and English article labels' {
            Import-MosaicString -BaseDir $script:BaseDir -Lang 'en'
            $p = Get-Prompt { Invoke-Scoring $script:pEn }
            $p | Should-MatchString 'Rate each article'
            $p | Should-MatchString '- KEY: C01'
            $p | Should-NotMatchString '- CLE:' -CaseSensitive
        }

        It 'English subscriber: English highlights prompt, language "English"' {
            Import-MosaicString -BaseDir $script:BaseDir -Lang 'en'
            $p = Get-Prompt { Invoke-LlmHighlight -TopArticles $script:top -SummaryMap @{ k1 = 'r1'; k2 = 'r2' } -Profile $script:pEn }
            $p | Should-MatchString 'key takeaway'
            $p | Should-MatchString 'Language: English'
        }

        It 'language without its own files: English prompt asking for Russian' {
            Import-MosaicString -BaseDir $script:BaseDir -Lang 'ru'
            $p = Get-Prompt { Invoke-LlmHighlight -TopArticles $script:top -SummaryMap @{ k1 = 'r1'; k2 = 'r2' } -Profile $script:pRu }
            $p | Should-MatchString 'key takeaway'
            $p | Should-MatchString 'Language: Russian'
        }
    }
}
