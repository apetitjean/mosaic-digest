#Requires -Version 7.4
<#
.SYNOPSIS
    Reference newsletter (issue #19): a real run of Invoke-NewsletterGeneration.ps1 on frozen data, with no
    network and no real LLM, so that moving or renaming code can be checked to change nothing visible.

    - Feeds: tests/fixtures/reference/items.json, served as RSS by the fake LLM server (dates relative to now);
      a YouTube channel read from a fresh cache file (no request).
    - LLM: the fake server answers every call with the same JSON (scores, summaries, highlights), so the whole
      pipeline runs: prompts, parsing, threshold, caps, duplicates, HTML, Markdown archive.
    - Weather, tides and e-mail are off (-TestMode). Dates, times and durations are replaced by placeholders.

    Expected output: tests/fixtures/reference/expected.html, expected.md and expected-prompts.txt (what the
    LLM was asked). After a change meant to alter the
    newsletter, rewrite them with: $env:MOSAIC_UPDATE_REFERENCE = '1'; then run the test, and review the diff.
.EXAMPLE
    . ./tests/helpers/ReferenceNewsletter.ps1
    $out = Invoke-ReferenceNewsletter -Port 18700
    $out.Html; $out.Markdown; $out.ExitCode; $out.Log
#>

. "$PSScriptRoot/MockLlmServer.ps1"

$script:ReferenceDir = Join-Path $PSScriptRoot '../fixtures/reference' | Resolve-Path | Select-Object -ExpandProperty Path

function Get-ReferenceLlmAnswer {
    # Scores by index (C01, C02… in the order of the scoring prompt): ties above the cap of a category, so the
    # date decides; some under the threshold (7), so the filter and the padding play a part too
    $scores = [ordered]@{}; $summaries = [ordered]@{}
    $pattern = 8, 8, 8, 7, 9, 8, 6, 9, 9, 7, 4, 8, 5, 7, 3
    for ($i = 1; $i -le 40; $i++) {
        $key = 'C{0:D2}' -f $i
        $scores[$key] = $pattern[($i - 1) % $pattern.Count]
        $summaries[$key] = "Summary $key of the reference newsletter: two plain sentences. Nothing else happens."
    }
    $body = [ordered]@{
        scores     = $scores
        summaries  = $summaries
        highlights = @('First highlight of the day.', 'Second highlight of the day.', 'Third highlight of the day.')
    } | ConvertTo-Json -Depth 5 -Compress
    [ordered]@{ response = $body; done = $true } | ConvertTo-Json -Depth 5 -Compress
}

function ConvertTo-ReferenceRss([object[]]$Items, [datetime]$Now) {
    $sb = [System.Text.StringBuilder]::new('<?xml version="1.0" encoding="UTF-8"?><rss version="2.0"><channel><title>Reference</title>')
    foreach ($it in $Items) {
        $date = $Now.AddHours(-[double]$it.hours).ToString('R')
        $esc = { param($s) [System.Security.SecurityElement]::Escape([string]$s) }
        [void]$sb.Append("<item><title>$(& $esc $it.title)</title><link>$(& $esc $it.link)</link><description>$(& $esc $it.description)</description><pubDate>$date</pubDate></item>")
    }
    [void]$sb.Append('</channel></rss>')
    $sb.ToString()
}

function ConvertTo-ReferenceYoutubeFeed([object[]]$Videos, [datetime]$Now) {
    $sb = [System.Text.StringBuilder]::new('<?xml version="1.0" encoding="UTF-8"?><feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns:media="http://search.yahoo.com/mrss/" xmlns="http://www.w3.org/2005/Atom"><title>Agent Talks</title>')
    foreach ($v in $Videos) {
        $date = $Now.AddHours(-[double]$v.hours).ToString('yyyy-MM-ddTHH:mm:ss+00:00')
        $title = [System.Security.SecurityElement]::Escape([string]$v.title)
        [void]$sb.Append("<entry><yt:videoId>$($v.id)</yt:videoId><title>$title</title><link rel=`"alternate`" href=`"https://www.youtube.com/watch?v=$($v.id)`"/><published>$date</published><updated>$date</updated><media:group><media:title>$title</media:title><media:description>Video $($v.id).</media:description></media:group></entry>")
    }
    [void]$sb.Append('</feed>')
    $sb.ToString()
}

function ConvertTo-ReferenceText([string]$Text) {
    <# Placeholders for what changes from one run to the next: dates, times, durations, the temporary folder. #>
    $t = $Text -replace "`r`n", "`n"
    $t = $t -replace '\d{4}-\d{2}-\d{2}([T ]\d{2}:\d{2}(:\d{2})?)?', '<DATE>'
    $t = $t -replace '\b\d{1,2}:\d{2}(:\d{2})?\b', '<TIME>'
    $t = $t -replace '\b\d+(\.\d+)?\s?(min|ms|s|h)\b', '<DURATION>'
    $t = $t -replace '\b\d+\s?(min|h)\s?\d+\s?s\b', '<DURATION>'
    # Long dates of the header and of each article ("Sunday, December 20, 2026", "Dec 20", "20/12")
    $months = 'January|February|March|April|May|June|July|August|September|October|November|December|Jan|Feb|Mar|Apr|Jun|Jul|Aug|Sep|Sept|Oct|Nov|Dec'
    $days = 'Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday'
    $t = $t -replace "($days),?\s+($months)\.?\s+\d{1,2},?\s+\d{4}", '<LONGDATE>'
    $t = $t -replace "($days),?\s+\d{1,2}\s+($months)\.?\s+\d{4}", '<LONGDATE>'
    $t = $t -replace "\b($months)\.?\s+\d{1,2}\b", '<SHORTDATE>'
    $t = $t -replace "\b\d{1,2}\s+($months)\b", '<SHORTDATE>'
    $t = $t -replace '(?<=· )\d{1,2}/\d{1,2}(/\d{2,4})?\b', '<SHORTDATE>'
    # Scoring and summary prompts print numeric source dates (dd/MM in French, MM/dd in English).
    # These fixtures are generated relative to the current day: normalize this field, not article content.
    $t = $t -replace '(?m)^(\s*SOURCE: .*?\| DATE: )\d{1,2}/\d{1,2}(/\d{2,4})?(?=\r?$)', '$1<SHORTDATE>'
    $t = $t -replace '\bv\d+\.\d+\.\d+\b', 'v<VERSION>'
    $t = $t -replace '\bweek \d{1,2}\b', 'week <N>'
    $t
}

function Compare-ReferenceText {
    <# $null when equal, otherwise the first different line with its neighbours (readable in a test report). #>
    param([string]$Expected, [string]$Actual, [string]$Name)
    $e = $Expected -replace "`r`n", "`n" -split "`n"; $a = $Actual -replace "`r`n", "`n" -split "`n"
    $n = [math]::Max($e.Count, $a.Count)
    for ($i = 0; $i -lt $n; $i++) {
        if ($i -ge $e.Count -or $i -ge $a.Count -or $e[$i] -cne $a[$i]) {
            $from = [math]::Max(0, $i - 2)
            $ctx = { param($lines) ($from..[math]::Min($lines.Count - 1, $i + 2) | ForEach-Object { '{0,5}: {1}' -f ($_ + 1), $lines[$_] }) -join "`n" }
            return "$Name differs from line $($i + 1) (expected $($e.Count) lines, got $($a.Count)).`n--- expected`n$(& $ctx $e)`n--- got`n$(& $ctx $a)`nIf the change is meant, rewrite the reference: `$env:MOSAIC_UPDATE_REFERENCE = '1', run the test, review the diff."
        }
    }
    $null
}

function Invoke-ReferenceNewsletter {
    param(
        [int]$Port = 18700,
        [string]$Root = (Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-reference-$PID-$(Get-Random)"),
        [switch]$WithoutYouTube,
        [switch]$WithVariants
    )
    $repo = (Resolve-Path "$PSScriptRoot/../..").Path
    $now = [datetime]::UtcNow
    $items = Get-Content "$script:ReferenceDir/items.json" -Raw | ConvertFrom-Json
    $mock = Start-MockLlmServer -Port $Port
    try {
        $mock.Routes['/api/generate'] = Get-ReferenceLlmAnswer
        foreach ($p in $items.PSObject.Properties | Where-Object { $_.Name -like '*.xml' }) {
            $mock.Routes["/feeds/$($p.Name)"] = ConvertTo-ReferenceRss -Items @($p.Value) -Now $now
        }

        # A disposable Mosaic folder: code from the repository, data from the fixtures
        New-Item -ItemType Directory -Path "$Root/users/reference", "$Root/cache/youtube", "$Root/out" -Force | Out-Null
        foreach ($f in 'prompts', 'i18n') { Copy-Item "$repo/$f" $Root -Recurse }
        $feedsText = (Get-Content "$script:ReferenceDir/feeds.reference.json" -Raw).Replace('{{MOCK}}', $mock.Url)
        if ($WithoutYouTube) {
            $feeds = $feedsText | ConvertFrom-Json
            foreach ($category in $feeds.categories) {
                $category.feeds = @($category.feeds | Where-Object { $_.url -notmatch 'youtube\.com/feeds/videos\.xml' })
            }
            $feedsText = $feeds | ConvertTo-Json -Depth 10
        }
        $feedsText | Set-Content "$Root/feeds.json" -Encoding utf8NoBOM
        $profileText = Get-Content "$script:ReferenceDir/profile.json" -Raw
        if ($WithVariants) {
            $profile = $profileText | ConvertFrom-Json
            $profile | Add-Member -NotePropertyName compare_variants -NotePropertyValue @(
                [pscustomobject]@{ name = 'alpha'; scoring_provider = 'ollama'; scoring_model = 'reference-model'; summaries_provider = 'ollama'; summaries_model = 'reference-model' },
                [pscustomobject]@{ name = 'beta'; scoring_provider = 'ollama'; scoring_model = 'reference-model'; summaries_provider = 'ollama'; summaries_model = 'reference-model' }
            )
            $profileText = $profile | ConvertTo-Json -Depth 10
        }
        $profileText | Set-Content "$Root/users/reference/profile.json" -Encoding utf8NoBOM
        Set-Content "$Root/users/reference/seen_articles.json" '[]' -NoNewline
        if (-not $WithoutYouTube) {
            ConvertTo-ReferenceYoutubeFeed -Videos @($items.youtube) -Now $now | Set-Content "$Root/cache/youtube/UCreferenceAgentTalks.xml" -Encoding utf8NoBOM
        }
        @(
            "OLLAMA_URL=$($mock.Url)", 'OLLAMA_MODEL_SCORING=reference-model', 'OLLAMA_MODEL_SUMMARIES=reference-model',
            'DEFAULT_SCORING_PROVIDER=ollama', 'DEFAULT_SUMMARIES_PROVIDER=ollama', 'TRACKING_URL=', 'TIDES_API_KEY='
        ) | Set-Content "$Root/.env" -Encoding utf8NoBOM

        $log = "$Root/newsletter.log"
        $p = Start-Process pwsh -ArgumentList '-NoProfile', '-File', "$repo/Invoke-NewsletterGeneration.ps1", '-User', 'reference', '-TestMode' `
            -Environment @{ MOSAIC_DIR = $Root; MOSAIC_LOG_FILE = $log; MOSAIC_TEST_OUTPUT_DIR = "$Root/out"; MOSAIC_TIMEZONE = 'UTC' } `
            -WorkingDirectory $repo -Wait -PassThru -NoNewWindow -RedirectStandardOutput "$Root/stdout.txt" -RedirectStandardError "$Root/stderr.txt"
        $htmlFiles = @(Get-ChildItem "$Root/out" -Filter '*.html' | Sort-Object Name)
        $html = $htmlFiles | Select-Object -First 1
        $md = Get-ChildItem "$Root/archives" -Recurse -Filter '*.md' -ErrorAction SilentlyContinue | Select-Object -First 1
        $report = Get-ChildItem "$Root/users/reference/reports" -Filter '*.md' -ErrorAction SilentlyContinue | Select-Object -First 1
        [pscustomobject]@{
            ExitCode = $p.ExitCode
            Html     = $(if ($html) { ConvertTo-ReferenceText (Get-Content $html.FullName -Raw) } else { '' })
            Markdown = $(if ($md) { ConvertTo-ReferenceText (Get-Content $md.FullName -Raw) } else { '' })
            Report   = $(if ($report) { Get-Content $report.FullName -Raw } else { '' })
            Prompts  = ConvertTo-ReferenceText ((@($mock.Requests.ToArray()) | Where-Object Path -eq '/api/generate' | ForEach-Object {
                           try { ($_.Body | ConvertFrom-Json).prompt } catch { $_.Body } }) -join "`n`n===== next LLM call =====`n`n")
            Log      = $(if (Test-Path $log) { Get-Content $log -Raw } else { '' })
            Requests = @($mock.Requests.ToArray())
            HtmlFiles = @($htmlFiles | ForEach-Object {
                [pscustomobject]@{ Name = $_.Name; Content = ConvertTo-ReferenceText (Get-Content $_.FullName -Raw) }
            })
            Root     = $Root
        }
    } finally {
        Stop-MockLlmServer $mock
    }
}
