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

    It 'gives the newsletter <_> as recorded' -ForEach @('expected.html', 'expected.md', 'expected-prompts.txt') {
        if ($script:updating) { Set-ItResult -Skipped -Because 'MOSAIC_UPDATE_REFERENCE=1: the reference was rewritten, review the diff' }
        $expected = Get-Content "$script:fixtures/$_" -Raw
        $diff = Compare-ReferenceText -Expected $expected -Actual $script:files[$_] -Name $_
        if ($diff) { throw $diff }
    }
}
