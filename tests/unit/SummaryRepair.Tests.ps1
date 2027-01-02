#Requires -Version 7.4
# Summaries answer that is not valid JSON: read again entry by entry (Read-SummaryAnswer) instead of asking the whole
# batch again. The shapes are those small models really write: bare double quotes inside a summary, final brace
# forgotten, answer cut short. Model calls are fakes; no Ollama, provider, network, or e-mail is used.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $repo = Get-RepoRoot
    $script:Logs = [System.Collections.Generic.List[string]]::new()
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = ''); $script:Logs.Add("$Level $Message") }
    foreach ($lib in 'I18n', 'Llm', 'Selection', 'Feeds', 'Scoring') { . (Join-Path $repo "lib/Mosaic.$lib.ps1") }
    Import-LlmSetting -Config @{ OLLAMA_MODEL_SCORING = 'test-model'; OLLAMA_MODEL_SUMMARIES = 'test-model' }
    $script:MockAI = [System.Management.Automation.SwitchParameter]::new($false)
    $script:SummaryBatchSize = 15
    $script:BaseDir = $repo
    Import-MosaicString -BaseDir $repo -Lang 'en'

    $script:Keys = 'C01', 'C02', 'C03'
    function Read-Test([string]$Raw) { Read-SummaryAnswer -Raw $Raw -Keys $script:Keys }
}

Describe 'Read-SummaryAnswer' {
    It 'reads a valid answer strictly' {
        $r = Read-Test '{ "summaries": { "C01": "One.", "C02": "He said \"no\".", "C03": "Three." } }'
        $r.Strict | Should-BeTrue
        $r.Summaries.Count | Should-Be 3
        $r.Summaries['C02'] | Should-BeString 'He said "no".'
    }

    It 'gives the same texts as the strict reading when it has to repair' {
        $valid = '{ "summaries": { "C01": "Path C:\\temp, \"quoted\", 5\u20ac.", "C02": "Line\nbreak.", "C03": "Three." } }'
        $strict = Read-Test $valid
        $repaired = Read-Test ($valid -replace '\}\s*\}$', '}')     # final brace forgotten
        $strict.Strict | Should-BeTrue
        $repaired.Strict | Should-BeFalse
        foreach ($k in $script:Keys) { $repaired.Summaries[$k] | Should-BeString $strict.Summaries[$k] -CaseSensitive }
    }

    It 'keeps every summary when one holds bare quotes: <Name>' -ForEach @(
        @{ Name = 'in the middle'; Text = 'The report "State of Gardens" is out.' }
        @{ Name = 'at the start'; Text = '"No case" for a change, he says.' }
        @{ Name = 'at the end'; Text = 'He calls it "a mistake"' }
        @{ Name = 'followed by a comma'; Text = 'Known as "bread", it is a "fungus", they say.' }
        @{ Name = 'mixed with escaped quotes'; Text = 'A "first" and a \"second\" word.' }
    ) {
        $expected = $Text.Replace('\"', '"')
        foreach ($i in 0..2) {
            $texts = @('One.', 'Two.', 'Three.'); $texts[$i] = $Text
            $r = Read-Test ("{`n  `"summaries`": {`n    `"C01`": `"$($texts[0])`",`n    `"C02`": `"$($texts[1])`",`n    `"C03`": `"$($texts[2])`"`n  }`n}")
            $r.Strict | Should-BeFalse
            $r.Summaries.Count | Should-Be 3
            $r.Summaries[$script:Keys[$i]] | Should-BeString $expected
            $r.Summaries[$script:Keys[($i + 1) % 3]] | Should-BeString (@('One.', 'Two.', 'Three.')[($i + 1) % 3])
        }
    }

    It 'reads an answer without its final brace' {
        (Read-Test '{ "summaries": { "C01": "One.", "C02": "Two.", "C03": "Three." }').Summaries.Count | Should-Be 3
    }

    It 'does not take the last summary of an answer cut short, even cut on a quote' -ForEach @(
        @{ End = 'The report' }, @{ End = 'The report "' }
    ) {
        $r = Read-Test ('{ "summaries": { "C01": "One.", "C02": "Two.", "C03": "' + $End)
        @($r.Summaries.Keys | Sort-Object) | Should-BeCollection @('C01', 'C02')
    }

    It 'reads the other summaries when a comma is missing between two of them' {
        (Read-Test "{ `"summaries`": { `"C01`": `"One.`"`n`"C02`": `"Two.`", `"C03`": `"Three.`" } }").Summaries.Count | Should-Be 3
    }

    It 'takes only the keys it was asked for' {
        $r = Read-Test '{ "summaries": { "C01": "A "b" c.", "C09": "Not asked.", "C02": "Two." } }'
        @($r.Summaries.Keys | Sort-Object) | Should-BeCollection @('C01', 'C02')
        $r.Summaries['C01'] | Should-BeString 'A "b" c.'
    }

    It 'returns nothing, without an error, for an answer with no summary in it: <Raw>' -ForEach @(
        @{ Raw = '' }, @{ Raw = 'Sorry, I cannot do that.' }, @{ Raw = '{ "summaries": { "C01": ' }
    ) {
        $r = Read-Test $Raw
        $r.Strict | Should-BeFalse
        $r.Summaries.Count | Should-Be 0
    }

    It 'keeps a web address whole, in a valid answer and in a repaired one' {
        $r = Read-Test '{ "summaries": { "C01": "See https://example.org/a, it is free.", "C02": "Two.", "C03": "Three." } }'
        $r.Strict | Should-BeTrue
        $r.Summaries['C01'] | Should-BeString 'See https://example.org/a, it is free.'
        $r = Read-Test '{ "summaries": { "C01": "See https://example.org/a, it is "free".", "C02": "Two.", "C03": "Three." } }'
        $r.Summaries['C01'] | Should-BeString 'See https://example.org/a, it is "free".'
    }

    It 'still accepts comments after the summaries' {
        $valid = "{ `"summaries`": {`n`"C01`": `"One.`", // first`n`"C02`": `"Two.`",`n`"C03`": `"Three.`" // last`n} }"
        (Read-Test $valid).Strict | Should-BeTrue
        (Read-Test $valid).Summaries.Count | Should-Be 3
        $r = Read-Test ($valid.Replace('One.', 'The "one".'))
        $r.Summaries.Count | Should-Be 3
        $r.Summaries['C01'] | Should-BeString 'The "one".'
        $r.Summaries['C03'] | Should-BeString 'Three.'
    }

    It 'takes an answer inside a code fence, and the old "resumes" key' {
        (Read-Test "``````json`n{ `"resumes`": { `"C01`": `"One.`", `"C02`": `"Two.`", `"C03`": `"Three.`" } }`n``````").Summaries.Count | Should-Be 3
    }
}

Describe 'Invoke-LlmSummary with an answer to repair' {
    BeforeAll {
        $script:Answers = [System.Collections.Generic.Queue[string]]::new()
        $script:Asked = [System.Collections.Generic.List[object]]::new()
        function Invoke-LLMCall {
            param([string]$Provider, [string]$Model, [string]$Prompt, [double]$Temperature, [object]$Think, [int]$NumCtx)
            $script:Asked.Add(@([regex]::Matches($Prompt, '(?m)TITLE: (Article \d+)') | ForEach-Object { $_.Groups[1].Value }))
            $script:Answers.Dequeue()
        }
        function Invoke-Test([string[]]$Answer) {
            $script:Answers.Clear(); $script:Asked.Clear(); $script:Logs.Clear()
            foreach ($a in $Answer) { $script:Answers.Enqueue($a) }
            $list = [ordered]@{ Tech = @(1..3 | ForEach-Object { [pscustomobject]@{ Title = "Article $_"; Link = "https://test/$_"; Feed = 'F'; Date = [datetime]'2027-01-01'; Summary = '' } }) }
            Invoke-LlmSummary -ArticlesByCategory $list -PromptTemplate '{{ARTICLES}}' -Profile ([pscustomobject]@{ name = 'Test'; language = 'en'; max_per_cat = 6 })
        }
    }

    It 'makes no new call when every summary is recovered, and says so in the log' {
        $r = Invoke-Test '{ "summaries": { "C01": "One.", "C02": "The "second" one.", "C03": "Three." } }'
        $script:Asked.Count | Should-Be 1
        $r.SummaryMap.Count | Should-Be 3
        $r.SummaryMap['https://test/2'] | Should-BeString 'The "second" one.'
        @($script:Logs | Where-Object { $_ -match 'Summaries JSON repaired: 3/3' }).Count | Should-Be 1
        @($script:Logs | Where-Object { $_ -match 'Invalid summaries JSON' }).Count | Should-Be 0
        @($script:Logs | Where-Object { $_ -match 'Summaries received: 3/3' }).Count | Should-Be 1
    }

    It 'asks again only for the summary that was cut' {
        $r = Invoke-Test '{ "summaries": { "C01": "One.", "C02": "Two.", "C03": "Thr', '{ "summaries": { "C01": "Three." } }'
        $script:Asked.Count | Should-Be 2
        $script:Asked[1] | Should-BeCollection @('Article 3')
        $r.SummaryMap['https://test/3'] | Should-BeString 'Three.'
        $r.SummaryMap.Count | Should-Be 3
    }

    It 'asks for the whole list again when nothing can be recovered' {
        $r = Invoke-Test 'Sorry.', '{ "summaries": { "C01": "One.", "C02": "Two.", "C03": "Three." } }'
        $script:Asked[1].Count | Should-Be 3
        $r.SummaryMap.Count | Should-Be 3
        @($script:Logs | Where-Object { $_ -match 'Invalid summaries JSON' }).Count | Should-Be 1
    }
}

Describe 'Read-HighlightAnswer' {
    It 'keeps a web address whole' {
        @(Read-HighlightAnswer '{ "highlights": ["See https://example.org/a now.", "Two."] }') | Should-BeCollection @('See https://example.org/a now.', 'Two.')
    }
}
