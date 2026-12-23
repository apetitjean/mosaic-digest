#Requires -Version 7.4
# Reference newsletter (issue #19): the whole pipeline of Invoke-NewsletterGeneration.ps1 on frozen data (local
# feeds, YouTube cache, fake LLM), compared with tests/fixtures/reference/expected.*. Moving or renaming code
# must leave the newsletter, its Markdown archive and the prompts sent to the LLM exactly as they were.
# A change meant to alter them: $env:MOSAIC_UPDATE_REFERENCE = '1', run this file, review the diff, commit it.

Describe 'Reference newsletter (issue #19)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/ReferenceNewsletter.ps1"
        $script:fixtures = (Resolve-Path "$PSScriptRoot/../fixtures/reference").Path
        $script:out = Invoke-ReferenceNewsletter -Port 18700
        $script:files = [ordered]@{ 'expected.html' = $script:out.Html; 'expected.md' = $script:out.Markdown; 'expected-prompts.txt' = $script:out.Prompts }
        $script:updating = $env:MOSAIC_UPDATE_REFERENCE -eq '1'
        if ($script:updating -and $script:out.ExitCode -eq 0 -and $script:out.Html) {
            foreach ($k in $script:files.Keys) { Set-Content "$script:fixtures/$k" $script:files[$k] -NoNewline -Encoding utf8NoBOM }
        }
    }
    AfterAll { if ($script:out) { Remove-Item $script:out.Root -Recurse -Force -ErrorAction SilentlyContinue } }

    It 'runs without error' {
        $script:out.ExitCode | Should-Be 0
        $script:out.Log | Should-NotMatchString '\[ERROR\]'
        $script:out.Html.Length | Should-BeGreaterThan 1000
    }

    It 'reads nothing from the network but the local server' {
        @($script:out.Requests | Where-Object Path -like '/feeds/*').Count | Should-Be 4
        $script:out.Log | Should-MatchString 'feeds: 1 from cache, 0 live'
    }

    It 'records the run for the administrator: counts, times and models, no name (issue #29)' {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $runs = @(Invoke-TestStateDb -Root $script:out.Root -Command 'runs-between' -Data @{ start = '2000-01-01'; end = '2100-01-01' } | ForEach-Object { $_ })
        $runs.Count | Should-Be 1
        $r = $runs[0]
        $r.user | Should-BeString 'reference'
        $r.result | Should-BeString 'dry-run'
        $r.sources.rss | Should-Be 4
        $r.sources.youtube | Should-Be 1
        $r.items.articles_analysed | Should-Be 9
        $r.items.articles_kept | Should-Be 6
        $r.items.videos_analysed | Should-Be 3
        $r.items.videos_kept | Should-Be 2
        $r.quality.scoring_status | Should-BeString 'Complete'
        $r.size.html_kb | Should-BeGreaterThan 1
        $r.times.total | Should-BeGreaterThanOrEqual $r.times.scoring
        @($r.llm.pass) | Should-BeCollection @('scoring', 'summaries', 'highlights')
        foreach ($l in $r.llm) {
            $l.provider | Should-BeString 'ollama'
            $l.model | Should-BeString 'reference-model'
            $l.calls | Should-BeGreaterThanOrEqual 1
        }
        # Counts, not names: no feed, channel, article or video name, title or link
        $json = $r | ConvertTo-Json -Depth 10
        $items = Get-Content "$script:fixtures/items.json" -Raw | ConvertFrom-Json -AsHashtable
        $names = @('AI Daily', 'Model Lab', 'Agent Talks', 'Tech Wire', 'Lab Notes', '/feeds/', 'http') +
                 @($items.Values | ForEach-Object { $_ } | ForEach-Object { $_.title } | Where-Object { $_ })
        foreach ($n in $names) { $json.Contains($n) | Should-BeFalse -Because "the record must not contain '$n'" }
    }

    It 'shows the same source counts in the generation report' {
        $script:out.Report | Should-MatchString '\*\*Sources read\*\* \| 4 RSS feeds, 1 YouTube channel'
        $script:out.Report | Should-MatchString '\*\*Articles analysed / kept\*\* \| 9 / 6'
        $script:out.Report | Should-MatchString '\*\*Videos analysed / kept\*\* \| 3 / 2'
    }

    It 'names the model that scored, not the global one, in the generation report' {
        # The reader has a scoring model of their own; .env names another one (other-model)
        $script:out.Report | Should-MatchString '\*\*Scoring model\*\* \| `reference-model` \(reasoning not specified\) \|'
    }

    It 'gives the newsletter <_> as recorded' -ForEach @('expected.html', 'expected.md', 'expected-prompts.txt') {
        if ($script:updating) { Set-ItResult -Skipped -Because 'MOSAIC_UPDATE_REFERENCE=1: the reference was rewritten, review the diff' }
        $expected = Get-Content "$script:fixtures/$_" -Raw
        $diff = Compare-ReferenceText -Expected $expected -Actual $script:files[$_] -Name $_
        if ($diff) { throw $diff }
    }
}

Describe 'Reference newsletter without YouTube (issue #27)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/ReferenceNewsletter.ps1"
        $script:out = Invoke-ReferenceNewsletter -Port 18701 -WithoutYouTube
    }
    AfterAll { if ($script:out) { Remove-Item $script:out.Root -Recurse -Force -ErrorAction SilentlyContinue } }

    It 'omits the YouTube chip and keeps the RSS counts' {
        $script:out.ExitCode | Should-Be 0
        $script:out.Html | Should-MatchString '📰 4 feeds · 9 new articles · 6 kept'
        $script:out.Html | Should-NotMatchString '▶️'
        $script:out.Html | Should-NotMatchString 'channels'
        $script:out.Markdown | Should-NotMatchString '▶️'
        $script:out.Report | Should-NotMatchString 'YouTube'
        $script:out.Report | Should-NotMatchString 'Videos analysed'
        $script:out.Report | Should-MatchString '\*\*Articles analysed / kept\*\* \| 9 / 6'
    }
}

Describe 'Reference newsletter comparison variants (issue #27)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/ReferenceNewsletter.ps1"
        $script:out = Invoke-ReferenceNewsletter -Port 18702 -WithVariants
    }
    AfterAll { if ($script:out) { Remove-Item $script:out.Root -Recurse -Force -ErrorAction SilentlyContinue } }

    It 'renders source counts in each variant footer' {
        $script:out.ExitCode | Should-Be 0
        $script:out.HtmlFiles.Count | Should-Be 2
        foreach ($file in $script:out.HtmlFiles) {
            $file.Content | Should-MatchString '📰 4 feeds · 9 new articles · 6 kept'
            $file.Content | Should-MatchString '▶️ 1 channel · 3 new videos · 2 kept'
            $file.Content | Should-MatchString 'Scoring: reference-model'
        }
        $names = $script:out.HtmlFiles.Name -join ' '
        $names | Should-MatchString 'alpha'
        $names | Should-MatchString 'beta'
    }
}
