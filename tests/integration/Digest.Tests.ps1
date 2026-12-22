#Requires -Version 7.4
# Sunday digest end to end (issue #7): the real script in preview mode (nothing sent, cache kept), with a
# mock Ollama for the editorial; and the digest prompt in the Settings page.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Sunday digest preview (issue #7)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $script:repo = Get-RepoRoot
        $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-digest-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        New-Item -ItemType Directory -Path "$script:data/users/alice" -Force | Out-Null
        Copy-Item "$script:repo/prompts" $script:data -Recurse
        Copy-Item "$script:repo/i18n" $script:data -Recurse
        Copy-Item "$script:repo/feeds.example.json" "$script:data/feeds.json"
        @{ name = 'Alice'; email = 'alice@example.com'; enabled = $true; language = 'en'; score_threshold = 7 } | ConvertTo-Json | Set-Content "$script:data/users/alice/profile.json"
        $articles = @(
            1..20 | ForEach-Object { @{ url = "https://example.org/a$_"; title = "Article number $_"; category = "Cat $($_ % 4)"; score = 7 + ($_ % 4); summary = "Summary $_."; feed = 'Feed'; date = '2026-12-15' } }
            @{ url = 'https://example.org/padding'; title = 'Padding article'; category = 'Cat 1'; score = 5; summary = 'Pad.'; feed = 'Feed'; date = '2026-12-15' }
            @{ url = 'https://www.youtube.com/watch?v=abcdefghijk'; title = 'Video of the week'; category = 'Cat 1'; score = 9; summary = 'Vid.'; feed = 'Chan'; date = '2026-12-16'; kind = 'video' }
        )
        @{ week = 51; year = 2026; articles = $articles } | ConvertTo-Json -Depth 5 | Set-Content "$script:data/users/alice/weekly_digest_cache.json"
        $script:mock = Start-MockLlmServer -Port 18640

        function Invoke-DigestPreview([string]$OllamaUrl, [string]$Extra = '', [string]$CacheFile = '') {
            Set-Content "$script:data/.env" "OLLAMA_URL=$OllamaUrl`nOLLAMA_MODEL_SUMMARIES=mock-model`n$Extra"
            $out = Join-Path $script:tmp "preview-$(Get-Random).html"
            $p = Start-Process pwsh -ArgumentList '-NoProfile', '-File', "$script:repo/Invoke-DigestGeneration.ps1", '-User', 'alice', '-PreviewFile', $out, $(if ($CacheFile) { '-CacheOverride' }), $(if ($CacheFile) { $CacheFile }) `
                -Environment @{ MOSAIC_DIR = $script:data; MOSAIC_LOG_FILE = "$script:tmp/digest.log" } -Wait -PassThru -NoNewWindow `
                -RedirectStandardOutput "$script:tmp/out.txt" -RedirectStandardError "$script:tmp/err.txt"
            [pscustomobject]@{ ExitCode = $p.ExitCode; Html = $(if (Test-Path $out) { Get-Content $out -Raw } else { '' }) }
        }
        $script:ok = Invoke-DigestPreview $script:mock.Url
    }

    AfterAll {
        Stop-MockLlmServer $script:mock
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'writes the preview' {
        $script:ok.ExitCode | Should-Be 0
        $script:ok.Html | Should-MatchString '</html>'
    }

    It 'has the editorial written by the model' {
        $script:ok.Html | Should-MatchString 'ollama-ok'
        @($script:mock.Requests | Where-Object Path -eq '/api/generate').Count | Should-BeGreaterThanOrEqual 1
    }

    It 'has every article of the week, but not the padding article' {
        foreach ($n in 1..20) { $script:ok.Html | Should-MatchString "https://example.org/a$n`"" }
        $script:ok.Html | Should-NotMatchString 'Padding article'
    }

    It 'has the video of the week with its thumbnail' {
        $script:ok.Html | Should-MatchString 'Video of the week'
        $script:ok.Html | Should-MatchString ([regex]::Escape('https://i.ytimg.com/vi/abcdefghijk/mqdefault.jpg'))
    }

    It 'is still written, without editorial, when the model cannot be reached' {
        $r = Invoke-DigestPreview 'http://127.0.0.1:18649'
        $r.ExitCode | Should-Be 0
        $r.Html | Should-MatchString 'Article number 1'
        $r.Html | Should-NotMatchString 'ollama-ok'
        Get-Content "$script:tmp/digest.log" -Raw | Should-MatchString 'WARN.*editorial'
    }

    It 'makes no call when DIGEST_EDITORIAL=false' {
        $before = @($script:mock.Requests).Count
        $r = Invoke-DigestPreview $script:mock.Url 'DIGEST_EDITORIAL=false'
        $r.Html | Should-MatchString 'Article number 1'
        $r.Html | Should-NotMatchString 'ollama-ok'
        @($script:mock.Requests).Count | Should-Be $before
    }

    It 'shows the summaries of the top stories' {
        $script:ok.Html | Should-MatchString 'Summary 3\.'
    }

    It 'still shows them from a cache written before issue #19 ("resume" instead of "summary")' {
        $file = Join-Path $script:tmp 'week-before-19.json'
        Set-Content $file ((Get-Content "$script:data/users/alice/weekly_digest_cache.json.migrated" -Raw) -replace '"summary":', '"resume":')
        $r = Invoke-DigestPreview $script:mock.Url -CacheFile $file
        $r.Html | Should-MatchString 'Summary 3\.'
    }

    It 'imports the old cache file into the state database once (issue #22)' {
        Test-Path "$script:data/users/alice/weekly_digest_cache.json" | Should-BeFalse
        Test-Path "$script:data/users/alice/weekly_digest_cache.json.migrated" | Should-BeTrue
    }

    It 'keeps the cache in preview mode' {
        (Invoke-TestStateDb -Root $script:data -Command 'digest-get' -Data @{ user = 'alice' }).articles.Count | Should-Be 22
    }
}

Describe 'Digest prompt in the Settings page (issue #7)' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $repo = Get-RepoRoot
        $script:tmp2 = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-digest-ui-$PID-$(Get-Random)"
        $script:data2 = Join-Path $script:tmp2 'data'
        New-Item -ItemType Directory -Path "$script:data2/users" -Force | Out-Null
        Copy-Item "$repo/prompts" $script:data2 -Recurse
        Copy-Item "$repo/.env.example" "$script:data2/.env"
        Add-Content "$script:data2/.env" "SETUP_COMPLETED=true"
        Copy-Item "$repo/feeds.example.json" "$script:data2/feeds.json"
        $script:ui = Start-MosaicUi -DataDir $script:data2 -Port 18641 -Username 'dig' -Password 'dig-test'
    }

    AfterAll {
        Stop-MosaicUi $script:ui
        Remove-Item $script:tmp2 -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'shows the digest prompt with the other prompts' {
        $r = Invoke-MosaicUi $script:ui -Path '/settings?plang=en'
        $r.StatusCode | Should-Be 200
        $r.Content | Should-MatchString 'id="pane-digest"'
        $r.Content | Should-MatchString ([regex]::Escape('{{ARTICLES}}'))
    }

    It 'saves the digest prompt' {
        $r = Invoke-MosaicUi $script:ui -Method POST -Path '/settings/prompt/digest' -Form @{ plang = 'en'; content = "New digest prompt {{ARTICLES}}" }
        $r.StatusCode | Should-Be 303
        Get-Content "$script:data2/prompts/en/digest.txt" -Raw | Should-MatchString 'New digest prompt'
    }
}
