#Requires -Version 7.4
# Interface without Internet access (issue #61). Every outgoing request of the server goes to a "proxy" that accepts
# the connection and never answers, the worst case: nothing fails by itself, only the time limits end the wait.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
    $pageCases = foreach ($p in '/', '/feeds', '/settings', '/logs', '/tracking', '/stats', '/feedback', '/feeds/catalog', '/users/new', '/users/alice') { @{ Page = $p } }
}

Describe 'Interface without Internet access' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $repo = Get-RepoRoot
        $script:blackHole = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $script:blackHole.Start(200)
        $proxy = "http://127.0.0.1:$($script:blackHole.LocalEndpoint.Port)"

        $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-offline-$PID-$(Get-Random)"
        $data = Join-Path $script:tmp 'data'
        New-Item -ItemType Directory -Path "$data/users/alice" -Force | Out-Null
        Copy-Item "$repo/prompts" $data -Recurse
        Copy-Item "$repo/feeds.example.json", "$repo/feeds.catalog.json" $data
        # Everything that can call the Internet is configured: cloud models and open tracking
        @(
            'SETUP_COMPLETED=true', 'UI_LANGUAGE=en', 'OLLAMA_URL=http://ollama.example:11434'
            'DEFAULT_SCORING_PROVIDER=openrouter', 'DEFAULT_SUMMARIES_PROVIDER=openrouter', 'OPENROUTER_API_KEY=test-key'
            'OPENAI_BASE_URL=https://models.example/v1', 'OPENAI_API_KEY=test-key'
            'CF_ACCOUNT_ID=test', 'CF_KV_NAMESPACE_ID=test', 'CF_API_TOKEN=test'
        ) | Set-Content "$data/.env"
        @{ name = 'Alice'; email = 'alice@example.com'; enabled = $true } | ConvertTo-Json | Set-Content "$data/users/alice/profile.json"

        $script:ui = Start-MosaicUi -DataDir $data -Port 18610 -Environment @{
            HTTP_PROXY = $proxy; HTTPS_PROXY = $proxy; ALL_PROXY = $proxy
            NO_PROXY = $null; UPDATE_CHECK = 'true'; FEED_CATALOG_URL = $null
        }
        function Measure-Request([scriptblock]$Request) {
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $answer = & $Request
            [pscustomobject]@{ Answer = $answer; Seconds = $watch.Elapsed.TotalSeconds }
        }
        function Send-Json([string]$Path, $Json) { Invoke-MosaicUi $script:ui -Method POST -Path $Path -Lang 'en' -Json $Json }
    }
    AfterAll {
        Stop-MosaicUi $script:ui
        $script:blackHole.Stop()
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'shows <Page> in a few seconds' -ForEach $pageCases {
        $r = Measure-Request { Invoke-MosaicUi $script:ui -Path $Page -Lang 'en' }
        $r.Answer.StatusCode | Should-Be 200
        $r.Seconds | Should-BeLessThan 8
    }

    It 'keeps the Mosaic selection of the feed catalogue, and says that the other list cannot be read' {
        $html = (Invoke-MosaicUi $script:ui -Path '/feeds/catalog' -Lang 'en').Content
        $html | Should-MatchString 'source=mosaic'
        $html | Should-MatchString 'could not be downloaded'
    }

    It 'says that the opens cannot be read, rather than showing none: <Page>' -ForEach @(@{ Page = '/tracking' }, @{ Page = '/users/alice' }) {
        (Invoke-MosaicUi $script:ui -Path $Page -Lang 'en').Content | Should-MatchString 'The opens cannot be read'
    }

    It 'serves its style sheet and script, without sign-in (first-run page)' {
        $html = (Invoke-MosaicUi $script:ui -Path '/' -Lang 'en').Content
        $files = [regex]::Matches($html, '(?:href|src)="(/static/[^"]+)"') | ForEach-Object { $_.Groups[1].Value }
        @($files).Count | Should-Be 2
        foreach ($f in $files) { (Invoke-MosaicUi $script:ui -Path $f -Auth '').StatusCode | Should-Be 200 }
    }

    It 'gives a clear message in a few seconds: <Path>' -ForEach @(
        @{ Path = '/feeds/test'; Url = 'https://news.example/feed.xml'; SiteName = 'news.example' }
        @{ Path = '/feeds/detect'; Url = 'https://news.example/'; SiteName = 'news.example' }
        @{ Path = '/feeds/youtube-info'; Url = 'https://www.youtube.com/@example'; SiteName = 'www.youtube.com' }
    ) {
        $r = Measure-Request { Send-Json $Path @{ url = $Url } }
        $r.Seconds | Should-BeLessThan 12
        $body = $r.Answer.Content | ConvertFrom-Json
        $body.ok | Should-BeFalse
        $body.error | Should-MatchString ([regex]::Escape("No answer from $SiteName"))
    }

    It 'keeps answering while a feed is being tested' {
        $job = Start-ThreadJob -ArgumentList $script:ui, "$PSScriptRoot/../helpers/TestHelpers.ps1" -ScriptBlock {
            param($Ui, $Helpers)
            . $Helpers
            Invoke-MosaicUi $Ui -Method POST -Path '/feeds/test' -Lang 'en' -Json @{ url = 'https://news.example/feed.xml' }
        }
        try {
            Start-Sleep -Milliseconds 1500
            $r = Measure-Request { Invoke-MosaicUi $script:ui -Path '/logs' -Lang 'en' }
            $job.State | Should-BeString 'Running'
            $r.Seconds | Should-BeLessThan 2
        } finally { $job | Wait-Job -Timeout 60 | Remove-Job -Force }
    }
}
