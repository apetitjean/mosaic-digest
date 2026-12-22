#Requires -Version 7.4
# Feedback (issue #13): a "Give feedback" link in the footer opens a form that leads to a pre-filled
# GitHub issue (Mosaic sends nothing itself), a one-time dashboard invitation after three weeks of
# newsletters, and the issue templates of the repository.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Issue templates (issue #13)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $script:dir = Join-Path (Get-RepoRoot) '.github/ISSUE_TEMPLATE'
    }

    It '<File> has a name, a description and a label' -ForEach @(@{ File = 'feedback.md'; Label = 'feedback' }, @{ File = 'bug_report.md'; Label = 'bug' }) {
        $text = Get-Content (Join-Path $script:dir $File) -Raw
        $text | Should-MatchString ('(?s)^---\s*\nname: .+\nabout: .+\n.*labels: .*\b' + $Label + '\b.*\n---')
    }
}

Describe 'Give feedback (issue #13)' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $repo = Get-RepoRoot
        $script:current = [regex]::Match((Get-Content "$repo/ui/config.py" -Raw), 'APP_VERSION = "([^"]+)"').Groups[1].Value
        $script:mock = Start-MockLlmServer -Port 18631
        function Set-TestOllamaProcess([long]$Size, [long]$Vram) {
            $script:mock.Routes['/api/ps'] = (@{ models = @(@{ name = 'gemma4:e4b'; size = $Size; size_vram = $Vram }) } | ConvertTo-Json -Depth 4 -Compress)
        }
        Set-TestOllamaProcess 1000 1000

        $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-feedback-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        New-Item -ItemType Directory -Path "$script:data/users/olga", "$script:data/archives/olga" -Force | Out-Null
        Copy-Item "$repo/prompts" $script:data -Recurse
        Copy-Item "$repo/feeds.example.json" "$script:data/feeds.json"
        (Get-Content "$repo/.env.example") -replace '^OLLAMA_URL=.*', "OLLAMA_URL=$($script:mock.Url)" | Set-Content "$script:data/.env"
        @{ name = 'Olga'; email = 'olga.secret@example.com'; enabled = $true; categories = @('Science') } | ConvertTo-Json | Set-Content "$script:data/users/olga/profile.json"
        $script:ui = Start-MosaicUi -DataDir $script:data -Port 18630 -Username 'fb' -Password 'fb-test'

        function Get-Page([string]$Path = '/', [string]$Lang = 'en') { (Invoke-MosaicUi $script:ui -Path $Path -Lang $Lang).Content }
        # The GitHub address the form leads to, and its decoded title and body
        function Send-Feedback([object[]]$Form) {
            $r = Invoke-MosaicUi $script:ui -Method POST -Path '/feedback' -Lang 'en' -Form $Form
            $q = @{}
            if ($r.Location -match '\?(.*)$') {
                foreach ($kv in $Matches[1] -split '&') { $k, $v = $kv -split '=', 2; $q[$k] = [uri]::UnescapeDataString(($v -replace '\+', ' ')) }
            }
            [pscustomobject]@{ Response = $r; Query = $q }
        }
        function Set-TestDelivery([int]$FirstDaysAgo, [int]$Count) {
            $d = [ordered]@{}
            for ($i = 0; $i -lt $Count; $i++) { $d[(Get-Date).AddDays(-$FirstDaysAgo + $i).ToString('yyyy-MM-dd')] = 'sent' }
            $d[(Get-Date).AddDays(-1).ToString('yyyy-MM-dd') + '-digest'] = 'failed'
            # An old delivery.json, imported by the interface into a new state database (issue #22)
            Remove-Item "$script:data/state" -Recurse -Force -ErrorAction SilentlyContinue
            $d | ConvertTo-Json | Set-Content "$script:data/archives/olga/delivery.json"
        }
    }
    AfterAll {
        Stop-MosaicUi $script:ui
        Stop-MockLlmServer $script:mock
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context 'the link and the form' {
        It 'every page has the link in its footer' {
            foreach ($p in '/', '/feeds', '/settings') { Get-Page $p | Should-MatchString '(?s)<footer.*href="/feedback".*</footer>' }
        }

        It 'the form shows the details it will add, before anything is sent' {
            $page = Get-Page '/feedback'
            $page | Should-MatchString "Mosaic $([regex]::Escape($script:current))"
            $page | Should-MatchString 'Scoring: ollama / gemma4:e4b'
            $page | Should-MatchString 'Summaries: ollama / gemma4:e2b'
            $page | Should-MatchString 'Ollama hardware: GPU'
        }

        It 'reads CPU when the model is not in video memory' {
            Set-TestOllamaProcess 1000 0
            Get-Page '/feedback' | Should-MatchString 'Ollama hardware: CPU'
        }

        It 'and a split between both' {
            Set-TestOllamaProcess 1000 400
            Get-Page '/feedback' | Should-MatchString 'Ollama hardware: GPU 40 % / CPU 60 %'
        }

        It 'stays usable when Ollama does not answer' {
            $script:mock.Routes['/api/ps'] = '!500'
            $r = Invoke-MosaicUi $script:ui -Path '/feedback' -Lang 'en'
            $r.StatusCode | Should-Be 200
            $r.Content | Should-MatchString 'Ollama hardware: unknown'
            Set-TestOllamaProcess 1000 1000
        }

        It 'is translated in French' {
            Get-Page '/feedback' 'fr' | Should-MatchString 'Donner mon avis'
        }
    }

    Context 'sending' {
        BeforeAll {
            $script:fb = Send-Feedback @(@('kind', 'feedback'), @('works', 'The digest is great.'), @('not_working', 'Slow on CPU.'),
                @('idea', 'Dark mode'), @('include_details', 'on'))
        }

        It 'leads to a new issue of the repository (Mosaic sends nothing itself)' {
            $script:fb.Response.StatusCode | Should-Be 303
            $script:fb.Response.Location | Should-MatchString '^https://github\.com/apetitjean/mosaic-digest/issues/new\?'
        }

        It 'with a title from the kind and the text' {
            $script:fb.Query['title'] | Should-BeString 'Feedback: Dark mode'
        }

        It 'with what was typed and the details shown on the form' {
            $body = $script:fb.Query['body']
            $body | Should-MatchString '(?s)### What works well\s+The digest is great\.'
            $body | Should-MatchString '(?s)### What does not work\s+Slow on CPU\.'
            $body | Should-MatchString '(?s)### Idea\s+Dark mode'
            $body | Should-MatchString "- Mosaic $([regex]::Escape($script:current))"
            $body | Should-MatchString '- Ollama hardware: GPU'
        }

        It 'never with the readers, their addresses or the feeds' {
            $script:fb.Response.Location | Should-NotMatchString 'olga'
            $script:fb.Response.Location | Should-NotMatchString 'Science'
        }

        It 'without the details when the box is unchecked' {
            $r = Send-Feedback @(@('kind', 'feedback'), @('works', 'Nice'))
            $r.Query['body'] | Should-NotMatchString 'Mosaic \d'
            $r.Query['body'] | Should-NotMatchString 'Ollama'
        }

        It 'a bug report has its own title and headings' {
            $r = Send-Feedback @(@('kind', 'bug'), @('not_working', "The weather block is empty`nsince Monday"))
            $r.Query['title'] | Should-BeString 'Bug: The weather block is empty'
            $r.Query['body'] | Should-MatchString '(?s)### What happened\s+The weather block is empty'
        }

        It 'an empty form goes back to the form' {
            $r = Invoke-MosaicUi $script:ui -Method POST -Path '/feedback' -Lang 'en' -Form @(@('kind', 'feedback'))
            $r.StatusCode | Should-Be 303
            $r.Location | Should-MatchString '^/feedback'
        }

        It 'keeps the address short enough for GitHub' {
            $long = 'x' * 20000
            $r = Send-Feedback @(@('kind', 'feedback'), @('works', $long), @('not_working', $long), @('idea', $long), @('include_details', 'on'))
            $r.Response.Location.Length | Should-BeLessThan 8000
        }
    }

    Context 'dashboard invitation' {
        BeforeAll {
            Remove-Item "$script:data/archives/olga/delivery.json" -ErrorAction SilentlyContinue
            Remove-Item "$script:data/state" -Recurse -Force -ErrorAction SilentlyContinue
            (Get-Content "$script:data/.env") | Where-Object { $_ -notmatch '^FEEDBACK_INVITE=' } | Set-Content "$script:data/.env"
        }

        It 'not before any newsletter' {
            Get-Page '/' | Should-NotMatchString 'Tell us how it goes'
        }

        It 'not before three weeks' {
            Set-TestDelivery -FirstDaysAgo 10 -Count 8
            Get-Page '/' | Should-NotMatchString 'Tell us how it goes'
        }

        It 'after three weeks, with the number of newsletters sent' {
            Set-TestDelivery -FirstDaysAgo 30 -Count 12
            Get-Page '/' | Should-MatchString 'Mosaic has sent 12 newsletters\. Tell us how it goes\?'
        }

        It 'dismissed for good' {
            $r = Invoke-MosaicUi $script:ui -Method POST -Path '/feedback/dismiss' -Lang 'en' -Form @()
            $r.StatusCode | Should-Be 303
            Get-Page '/' | Should-NotMatchString 'Tell us how it goes'
            Get-Content "$script:data/.env" | Should-ContainCollection 'FEEDBACK_INVITE=done'
        }

        It 'sending feedback also ends it' {
            (Get-Content "$script:data/.env") | Where-Object { $_ -notmatch '^FEEDBACK_INVITE=' } | Set-Content "$script:data/.env"
            Get-Page '/' | Should-MatchString 'Tell us how it goes'
            $null = Send-Feedback @(@('kind', 'feedback'), @('works', 'Fine'))
            Get-Page '/' | Should-NotMatchString 'Tell us how it goes'
        }
    }
}
