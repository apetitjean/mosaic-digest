#Requires -Version 7.4
# Issue #30: the highlights pass makes at most one new attempt per newsletter. When the model writes fewer
# sentences than articles, only the articles left without a sentence are asked again; an empty or unreadable
# answer is asked again in full, as before. Model calls are fakes; no Ollama, provider, network, or e-mail is used.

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

    $script:BaseDir = $repo
    Import-MosaicString -BaseDir $repo -Lang 'en'

    $script:Answers = [System.Collections.Generic.Queue[string]]::new()
    $script:Calls = [System.Collections.Generic.List[object]]::new()
    function Invoke-LLMCall {
        param([string]$Provider = 'ollama', [string]$Model, [string]$Prompt,
              [double]$Temperature = 0.3, [object]$Think = $null, [int]$NumCtx = 0)
        $script:Calls.Add([pscustomobject]@{ Prompt = $Prompt; Temperature = $Temperature })
        if ($script:Answers.Count -eq 0) { throw 'No fake answer left' }
        $answer = $script:Answers.Dequeue()
        if ($answer -eq '<throw>') { throw 'Simulated call failure' }
        return $answer
    }

    function New-TopArticle {
        param([int]$Count = 3)
        @(1..$Count | ForEach-Object {
            [pscustomobject]@{ Key = "A$_"; Category = 'Tech'; Score = 9; Article = [pscustomobject]@{ Title = "Title $_" } }
        })
    }
    function Invoke-TestHighlight {
        param([int]$Count = 3, [string]$Language = 'en')
        if ($Language -ne 'en') { Import-MosaicString -BaseDir $repo -Lang $Language }
        try {
            $map = @{}; 1..$Count | ForEach-Object { $map["A$_"] = "Summary number $_ ." }
            $passModel = [pscustomobject]@{ Provider = 'ollama'; Model = 'test-model'; Think = $null; NumCtx = 20480 }
            @(Invoke-LlmHighlight -TopArticles (New-TopArticle -Count $Count) -SummaryMap $map `
                -Profile ([pscustomobject]@{ name = 'Test'; language = $Language }) -PassModel $passModel)
        }
        finally {
            if ($Language -ne 'en') { Import-MosaicString -BaseDir $repo -Lang 'en' }
        }
    }
    function Set-Answer { param([string[]]$Answer) foreach ($a in $Answer) { $script:Answers.Enqueue($a) } }
    function ConvertTo-HighlightJson { param([string[]]$Sentence) ConvertTo-Json -InputObject @{ highlights = @($Sentence) } -Compress }
}

Describe 'Invoke-LlmHighlight: one new attempt at most (issue #30)' {
    BeforeEach { $script:Answers.Clear(); $script:Calls.Clear(); $script:Logs.Clear() }

    It 'makes no retry when every article has its sentence' {
        Set-Answer (ConvertTo-HighlightJson 'One.', 'Two.', 'Three.')
        $result = Invoke-TestHighlight
        $result | Should-BeCollection @('One.', 'Two.', 'Three.')
        $script:Calls.Count | Should-Be 1
    }

    It 'asks again only for the articles left without a sentence, and keeps the order' {
        Set-Answer (ConvertTo-HighlightJson 'One.', 'Two.'), (ConvertTo-HighlightJson 'Three.')
        $result = Invoke-TestHighlight
        $result | Should-BeCollection @('One.', 'Two.', 'Three.')
        $script:Calls.Count | Should-Be 2
        $retry = $script:Calls[1].Prompt
        $retry | Should-MatchString 'Summary number 3'
        $retry | Should-NotMatchString 'Summary number 1'
        $retry | Should-NotMatchString 'Summary number 2'
        $retry | Should-MatchString ([regex]::Escape((Tr 'llm.highlights.retry' 2 3 1)))
        ($script:Logs -join "`n") | Should-MatchString 'Highlights missing: 1/3 .*targeted retry'
    }

    It 'never makes a second retry, and keeps the sentences already received' {
        Set-Answer (ConvertTo-HighlightJson 'One.'), (ConvertTo-HighlightJson 'Two.')
        $result = Invoke-TestHighlight
        $result | Should-BeCollection @('One.', 'Two.')
        $script:Calls.Count | Should-Be 2
        ($script:Logs -join "`n") | Should-MatchString 'Highlights still missing after 2 attempt\(s\): 1'
    }

    It 'keeps the first sentences when the retry fails' {
        Set-Answer (ConvertTo-HighlightJson 'One.', 'Two.'), '<throw>'
        $result = Invoke-TestHighlight
        $result | Should-BeCollection @('One.', 'Two.')
        $script:Calls.Count | Should-Be 2
    }

    It 'asks again in full after an empty or unreadable answer, which is then the only retry' {
        Set-Answer 'not json at all', (ConvertTo-HighlightJson 'One.', 'Two.')
        $result = Invoke-TestHighlight
        $result | Should-BeCollection @('One.', 'Two.')
        $script:Calls.Count | Should-Be 2
        $script:Calls[1].Prompt | Should-MatchString 'Summary number 1'
    }

    It 'keeps no more sentences than articles' {
        Set-Answer (ConvertTo-HighlightJson 'One.', 'Two.', 'Three.', 'Four.')
        $result = Invoke-TestHighlight
        $result | Should-BeCollection @('One.', 'Two.', 'Three.')
        $script:Calls.Count | Should-Be 1
    }

    It 'writes the retry note in the language of the newsletter' {
        Set-Answer (ConvertTo-HighlightJson 'Un.'), (ConvertTo-HighlightJson 'Deux.', 'Trois.')
        $result = Invoke-TestHighlight -Language 'fr'
        $result | Should-BeCollection @('Un.', 'Deux.', 'Trois.')
        $script:Calls[1].Prompt | Should-MatchString 'faits marquants'
    }
}
