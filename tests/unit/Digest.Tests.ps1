#Requires -Version 7.4
# Sunday digest (issue #7): the whole week in one e-mail. Every item of the weekly cache was already
# selected and summarised during the week; the digest only sorts them, and one optional LLM call
# writes the editorial.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot
    . "$script:repo/lib/Mosaic.I18n.ps1"
    . "$script:repo/lib/Mosaic.Llm.ps1"
    . (Get-ScriptFunction 'Invoke-DigestGeneration.ps1' 'Select-DigestContent', 'Get-YoutubeVideoId', 'Get-DigestEditorialPrompt',
        'ConvertTo-DigestEditorialText', 'Invoke-DigestEditorial', 'Build-DigestHtml', 'Get-DigestHtml')
    . "$(Get-RepoRoot)/lib/Mosaic.Storage.ps1"
    . "$(Get-RepoRoot)/lib/Mosaic.Delivery.ps1"
    . "$(Get-RepoRoot)/lib/Mosaic.Storage.ps1"
    . "$(Get-RepoRoot)/lib/Mosaic.State.ps1"   # digest cache in the state database (issue #22)
    Add-Type -AssemblyName System.Web
    Import-MosaicString -BaseDir $script:repo -Lang 'en'
    Import-CategoryMeta -FeedsFile "$script:repo/feeds.example.json"
    $script:ScriptVersion = 'test'
    $script:logged = [System.Collections.Generic.List[string]]::new()
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = '') $script:logged.Add("[$Level] $Message") }

    function New-Item7 {
        param([string]$Url, [string]$Category = 'Tech', [int]$Score = 8, [string]$Date = '2026-12-15', [string]$Kind = '', [string]$Title = '')
        $o = [ordered]@{ url = $Url; title = $(if ($Title) { $Title } else { "Title of $Url" }); category = $Category; score = $Score
                         summary = "Summary of $Url."; feed = 'Feed'; date = $Date }
        if ($Kind) { $o['kind'] = $Kind }
        [pscustomobject]$o
    }
}

Describe 'Select-DigestContent: which articles' {
    It 'keeps every article at or above the reader threshold, with no cap by default' {
        $items = 1..40 | ForEach-Object { New-Item7 "https://a/$_" -Category "C$($_ % 5)" -Score 7 }
        $r = Select-DigestContent -Items $items -Threshold 7
        ($r.Top.Count + @($r.Rest.Values | ForEach-Object { $_ }).Count) | Should-Be 40
        $r.ArticleCount | Should-Be 40
    }

    It 'leaves out articles below the threshold (padding articles of quiet days)' {
        $items = @((New-Item7 'https://a/keep' -Score 7), (New-Item7 'https://a/pad' -Score 5))
        $r = Select-DigestContent -Items $items -Threshold 7
        $urls = @($r.Top.url) + @($r.Rest.Values | ForEach-Object { $_.url })
        $urls | Should-ContainCollection 'https://a/keep'
        $urls | Should-NotContainCollection 'https://a/pad'
    }

    It 'follows the reader own threshold, not a fixed 7' {
        $items = @((New-Item7 'https://a/six' -Score 6), (New-Item7 'https://a/five' -Score 5))
        $r = Select-DigestContent -Items $items -Threshold 6
        $r.ArticleCount | Should-Be 1
        $r.Top[0].url | Should-Be 'https://a/six'
    }

    It 'treats cache entries without a kind as articles (caches written before this version)' {
        $r = Select-DigestContent -Items @(New-Item7 'https://a/old') -Threshold 7
        $r.Top.Count | Should-Be 1
        $r.Videos.Count | Should-Be 0
    }
}

Describe 'Select-DigestContent: top stories' {
    BeforeAll {
        $script:items = @(
            (New-Item7 'https://a/ai1' -Category 'AI' -Score 10)
            (New-Item7 'https://a/ai2' -Category 'AI' -Score 10)
            (New-Item7 'https://a/ai3' -Category 'AI' -Score 10)
            (New-Item7 'https://a/ai4' -Category 'AI' -Score 9)
            (New-Item7 'https://a/sc1' -Category 'Science' -Score 9 -Date '2026-12-14')
            (New-Item7 'https://a/sc2' -Category 'Science' -Score 9 -Date '2026-12-18')
            (New-Item7 'https://a/sc3' -Category 'Science' -Score 8)
            (New-Item7 'https://a/sp1' -Category 'Space' -Score 8)
            (New-Item7 'https://a/sp2' -Category 'Space' -Score 7)
            (New-Item7 'https://a/hi1' -Category 'History' -Score 7)
        )
        $script:r = Select-DigestContent -Items $script:items -Threshold 7
    }

    It 'takes 6 articles by default' {
        $script:r.Top.Count | Should-Be 6
    }

    It 'takes at most 2 articles of the same category' {
        foreach ($g in ($script:r.Top | Group-Object category)) { $g.Count | Should-BeLessThanOrEqual 2 }
    }

    It 'orders them by score, then by the most recent date' {
        @($script:r.Top.url) | Should-BeCollection @('https://a/ai1', 'https://a/ai2', 'https://a/sc2', 'https://a/sc1', 'https://a/sp1', 'https://a/sp2')
    }

    It 'puts every other article in the rest, never twice' {
        $rest = @($script:r.Rest.Values | ForEach-Object { $_.url })
        $rest.Count | Should-Be 4
        foreach ($u in $script:r.Top.url) { $rest | Should-NotContainCollection $u }
    }

    It 'orders the rest categories by their best score, and each category by score' {
        @($script:r.Rest.Keys) | Should-BeCollection @('AI', 'Science', 'History')
        @($script:r.Rest['AI'].url) | Should-BeCollection @('https://a/ai3', 'https://a/ai4')
    }

    It 'takes the number of top stories it is given' {
        (Select-DigestContent -Items $script:items -Threshold 7 -TopCount 3).Top.Count | Should-Be 3
    }
}

Describe 'Select-DigestContent: order of the categories' {
    BeforeAll {
        $script:items = @(@('A', 9), @('B', 8), @('C', 7)) | ForEach-Object { $c, $s = $_; 1..3 | ForEach-Object { New-Item7 "https://$c/$_" -Category $c -Score $s } }
    }

    It 'puts the best score first by default (<Name>)' -ForEach @(@{ Name = 'no order'; Order = @() }, @{ Name = 'null in the profile'; Order = @($null) }) {
        ((Select-DigestContent -Items $script:items -TopPerCategory 1 -CategoryOrder $Order).Rest.Keys -join ' ') | Should-BeString 'A B C'
    }

    It 'follows the order of the subscriber, then the best score' {
        ((Select-DigestContent -Items $script:items -TopPerCategory 1 -CategoryOrder 'C', 'Ghost', 'B').Rest.Keys -join ' ') | Should-BeString 'C B A'
    }
}

Describe 'Select-DigestContent: optional caps' {
    BeforeAll {
        $script:items = 1..30 | ForEach-Object { New-Item7 "https://a/$_" -Category "C$($_ % 3)" -Score (5 + ($_ % 6)) }
    }

    It 'caps the number of articles when DIGEST_MAX_ARTICLES is set, dropping the lowest scores' {
        $r = Select-DigestContent -Items $script:items -Threshold 5 -MaxArticles 10
        $r.ArticleCount | Should-Be 10
        $kept = @($r.Top) + @($r.Rest.Values | ForEach-Object { $_ })
        ($kept | Measure-Object score -Minimum).Minimum | Should-BeGreaterThanOrEqual 8
    }

    It 'caps each category when DIGEST_MAX_PER_CAT is set' {
        $r = Select-DigestContent -Items $script:items -Threshold 5 -MaxPerCategory 4
        $all = @($r.Top) + @($r.Rest.Values | ForEach-Object { $_ })
        foreach ($g in ($all | Group-Object category)) { $g.Count | Should-BeLessThanOrEqual 4 }
    }
}

Describe 'Select-DigestContent: videos of the week' {
    BeforeAll {
        $script:items = @(
            (New-Item7 'https://a/art' -Score 9)
            (1..5 | ForEach-Object { New-Item7 "https://www.youtube.com/watch?v=tech$_" -Category 'Tech' -Score (10 - $_) -Kind 'video' })
            (1..5 | ForEach-Object { New-Item7 "https://www.youtube.com/watch?v=sci$_" -Category 'Science' -Score (10 - $_) -Kind 'video' })
            (1..5 | ForEach-Object { New-Item7 "https://www.youtube.com/watch?v=spa$_" -Category 'Space' -Score 7 -Kind 'video' })
            (1..5 | ForEach-Object { New-Item7 "https://www.youtube.com/watch?v=his$_" -Category 'History' -Score 7 -Kind 'video' })
            (New-Item7 'https://www.youtube.com/watch?v=low' -Category 'Food' -Score 4 -Kind 'video')
        )
        $script:r = Select-DigestContent -Items $script:items -Threshold 7
    }

    It 'keeps videos apart from the articles' {
        $script:r.ArticleCount | Should-Be 1
        @($script:r.Top.url) | Should-BeCollection @('https://a/art')
    }

    It 'takes the 8 best videos, at most 2 per category' {
        $script:r.Videos.Count | Should-Be 8
        foreach ($g in ($script:r.Videos | Group-Object category)) { $g.Count | Should-BeLessThanOrEqual 2 }
        @($script:r.Videos.url) | Should-NotContainCollection 'https://www.youtube.com/watch?v=low'
        $script:r.Videos[0].url | Should-Be 'https://www.youtube.com/watch?v=tech1'
    }

    It 'takes the number of videos it is given, 0 for none' {
        (Select-DigestContent -Items $script:items -Threshold 7 -MaxVideos 3).Videos.Count | Should-Be 3
        (Select-DigestContent -Items $script:items -Threshold 7 -MaxVideos 0).Videos.Count | Should-Be 0
    }
}

Describe 'Get-YoutubeVideoId' {
    It 'reads the id of <Url>' -ForEach @(
        @{ Url = 'https://www.youtube.com/watch?v=dQw4w9WgXcQ'; Id = 'dQw4w9WgXcQ' }
        @{ Url = 'https://youtu.be/dQw4w9WgXcQ?t=3'; Id = 'dQw4w9WgXcQ' }
        @{ Url = 'https://www.youtube.com/shorts/dQw4w9WgXcQ'; Id = 'dQw4w9WgXcQ' }
        @{ Url = 'https://example.org/video'; Id = '' }
    ) {
        Get-YoutubeVideoId $Url | Should-Be $Id
    }
}

Describe 'Save-DigestCache (daily run)' {
    BeforeEach {
        $script:root = Join-Path $TestDrive ([guid]::NewGuid())
        $script:userDir = "$script:root/users/reader"
        New-Item -ItemType Directory -Path $script:userDir -Force | Out-Null
        # The week of the reader in the state database (issue #22)
        function Get-TestDigestCache { Invoke-TestStateDb -Root $script:root -Command 'digest-get' -Data @{ user = 'reader' } }
        $script:articles = [ordered]@{ 'Tech' = @(
            [pscustomobject]@{ Link = 'https://a/seven'; Title = 'Seven'; Feed = 'F' }
            [pscustomobject]@{ Link = 'https://a/six'; Title = 'Six'; Feed = 'F' }
        ) }
        $script:scores = @{ 'https://a/seven' = 7; 'https://a/six' = 6; 'https://www.youtube.com/watch?v=vid1' = 8 }
        $script:summaries = @{ 'https://a/seven' = 'S7'; 'https://a/six' = 'S6'; 'https://www.youtube.com/watch?v=vid1' = 'SV' }
    }

    It 'caches the articles at or above the reader threshold (<Threshold>)' -ForEach @(
        @{ Threshold = 7; Expected = @('https://a/seven') }
        @{ Threshold = 6; Expected = @('https://a/seven', 'https://a/six') }
    ) {
        $profile = [pscustomobject]@{ name = 'Reader'; score_threshold = $Threshold }
        Save-DigestCache -UserPath $script:userDir -Profile $profile -FilteredArticles $script:articles -Scores $script:scores -SummaryMap $script:summaries
        $cache = Get-TestDigestCache
        @($cache.articles.url) | Should-BeCollection $Expected
    }

    It 'caches the videos sent, marked as videos, with their summary' {
        $profile = [pscustomobject]@{ name = 'Reader'; score_threshold = 7 }
        $videos = [ordered]@{ 'Tech' = @([pscustomobject]@{ Link = 'https://www.youtube.com/watch?v=vid1'; Title = 'Vid'; Feed = 'Chan' }) }
        Save-DigestCache -UserPath $script:userDir -Profile $profile -FilteredArticles $script:articles -TopVideos $videos -Scores $script:scores -SummaryMap $script:summaries
        $cache = Get-TestDigestCache
        $v = @($cache.articles | Where-Object { $_.kind -eq 'video' })
        $v.Count | Should-Be 1
        $v[0].url | Should-Be 'https://www.youtube.com/watch?v=vid1'
        $v[0].summary | Should-Be 'SV'
        $v[0].category | Should-Be 'Tech'
    }

    It 'does not cache a video twice when it is also in the article list' {
        $profile = [pscustomobject]@{ name = 'Reader'; score_threshold = 7 }
        $vid = [pscustomobject]@{ Link = 'https://www.youtube.com/watch?v=vid1'; Title = 'Vid'; Feed = 'Chan' }
        $both = [ordered]@{ 'Tech' = @($script:articles['Tech']) + @($vid) }
        Save-DigestCache -UserPath $script:userDir -Profile $profile -FilteredArticles $both -TopVideos ([ordered]@{ 'Tech' = @($vid) }) -Scores $script:scores -SummaryMap $script:summaries
        $cache = Get-TestDigestCache
        @($cache.articles | Where-Object { $_.url -eq 'https://www.youtube.com/watch?v=vid1' }).Count | Should-Be 1
    }
}

Describe 'Editorial of the week' {
    BeforeAll {
        $script:template = Get-Content "$script:repo/prompts/en/digest.txt" -Raw
        $script:week = @(
            (New-Item7 'https://a/1' -Category 'AI' -Title 'Agents everywhere')
            (New-Item7 'https://a/2' -Category 'Space' -Title 'A new rocket')
        )
        $script:profile = [pscustomobject]@{ name = 'Alice'; language = 'en' }
        $script:OllamaModelSummary = 'summ-model'
        $script:OllamaModelScoring = 'score-model'
        $script:DefaultScoringProvider = 'ollama'
        $script:DefaultSummaryProvider = 'ollama'
        $script:OllamaThinkSummary = $false
        $script:OllamaNumCtxSummary = 20480
        $script:DigestEditorialTimeoutSec = 120
    }

    It 'has a prompt in English and in French with the placeholders it needs' -ForEach @(@{ Lang = 'en' }, @{ Lang = 'fr' }) {
        $text = Get-Content "$script:repo/prompts/$Lang/digest.txt" -Raw
        foreach ($ph in '{{USER_NAME}}', '{{LANGUAGE}}', '{{COUNT}}', '{{ARTICLES}}') { $text | Should-MatchString ([regex]::Escape($ph)) }
    }

    It 'fills the prompt with the titles of the week, grouped by category' {
        $p = Get-DigestEditorialPrompt -Template $script:template -Articles $script:week -UserName 'Alice' -LanguageName 'English'
        $p | Should-MatchString 'Agents everywhere'
        $p | Should-MatchString 'A new rocket'
        $p | Should-MatchString '(?m)^AI'
        $p | Should-MatchString 'English'
        $p | Should-NotMatchString '\{\{'
        $p | Should-NotMatchString 'Summary of'
    }

    It 'calls the summaries model, in fast mode when the summaries are, with a time limit' {
        $script:call = $null
        function Invoke-LLMCall { param($Provider, $Model, $Prompt, $Temperature, $Think, $NumCtx, $TimeoutSec) $script:call = $PSBoundParameters; 'The week was about agents.' }
        $text = Invoke-DigestEditorial -Articles $script:week -Profile $script:profile -Template $script:template -LanguageName 'English'
        $text | Should-Be 'The week was about agents.'
        $script:call.Provider | Should-Be 'ollama'
        $script:call.Model | Should-Be 'summ-model'
        $script:call.Think | Should-Be $false
        $script:call.TimeoutSec | Should-Be 120
    }

    It 'uses the reader own summaries model when set' {
        function Invoke-LLMCall { param($Provider, $Model, $Prompt, $Temperature, $Think, $NumCtx, $TimeoutSec) $script:call = $PSBoundParameters; 'Text.' }
        $p = [pscustomobject]@{ name = 'Bob'; model_summaries = 'own-model' }
        Invoke-DigestEditorial -Articles $script:week -Profile $p -Template $script:template -LanguageName 'English' | Out-Null
        $script:call.Model | Should-Be 'own-model'
    }

    It 'returns nothing, and logs a warning, when the call fails' {
        function Invoke-LLMCall { throw 'connection refused' }
        $script:logged.Clear()
        Invoke-DigestEditorial -Articles $script:week -Profile $script:profile -Template $script:template -LanguageName 'English' | Should-BeNull
        ($script:logged -join "`n") | Should-MatchString 'WARN.*editorial'
    }

    It 'returns nothing when the model answers nothing' {
        function Invoke-LLMCall { '   ' }
        Invoke-DigestEditorial -Articles $script:week -Profile $script:profile -Template $script:template -LanguageName 'English' | Should-BeNull
    }

    It 'cleans the answer: <Case>' -ForEach @(
        @{ Case = 'reasoning block'; Raw = "<think>hmm</think>`nThe week was busy."; Expected = 'The week was busy.' }
        @{ Case = 'code fence'; Raw = "``````text`nThe week was busy.`n``````"; Expected = 'The week was busy.' }
        @{ Case = 'markdown bold and heading'; Raw = "## Editorial`n**The week** was busy."; Expected = 'The week was busy.' }
    ) {
        ConvertTo-DigestEditorialText $Raw | Should-Be $Expected
    }

    It 'cuts a very long answer at the end of a sentence' {
        $raw = ('This is a sentence of the editorial. ' * 80).Trim()
        $t = ConvertTo-DigestEditorialText $raw
        $t.Length | Should-BeLessThanOrEqual 1200
        $t | Should-MatchString '\.$'
    }
}

Describe 'Build-DigestHtml' {
    BeforeAll {
        $items = @(
            (1..8 | ForEach-Object { New-Item7 "https://a/top$_" -Category "Cat$_" -Score 10 })
            (New-Item7 'https://a/rest1' -Category 'Cat1' -Score 7 -Title 'A rest article')
            (New-Item7 'https://www.youtube.com/watch?v=dQw4w9WgXcQ' -Category 'Cat1' -Score 9 -Kind 'video' -Title 'A great video')
        )
        $script:content = Select-DigestContent -Items $items -Threshold 7
        $script:profile = [pscustomobject]@{ name = 'Alice'; language = 'en' }
        $script:html = Build-DigestHtml -Content $script:content -Editorial 'The week <was> about agents.' -Profile $script:profile -WeekLabel 'Week 51'
    }

    It 'shows the editorial, escaped' {
        $script:html | Should-MatchString ([regex]::Escape('The week &lt;was&gt; about agents.'))
        $script:html | Should-MatchString ([regex]::Escape([System.Web.HttpUtility]::HtmlEncode((Tr 'digest.editorial'))))
    }

    It 'has no editorial block when there is none' {
        $h = Build-DigestHtml -Content $script:content -Editorial $null -Profile $script:profile -WeekLabel 'Week 51'
        $h | Should-NotMatchString ([regex]::Escape([System.Web.HttpUtility]::HtmlEncode((Tr 'digest.editorial'))))
    }

    It 'shows the summary of the top stories only' {
        $script:html | Should-MatchString 'Summary of https://a/top1\.'
        $script:html | Should-MatchString 'A rest article'
        $script:html | Should-NotMatchString 'Summary of https://a/rest1'
    }

    It 'shows the videos with their thumbnail' {
        $script:html | Should-MatchString ([regex]::Escape('https://i.ytimg.com/vi/dQw4w9WgXcQ/mqdefault.jpg'))
        $script:html | Should-MatchString 'A great video'
        $script:html | Should-MatchString ([regex]::Escape([System.Web.HttpUtility]::HtmlEncode((Tr 'digest.videos'))))
    }

    It 'has the top stories and everything else headings' {
        $script:html | Should-MatchString ([regex]::Escape([System.Web.HttpUtility]::HtmlEncode((Tr 'digest.top'))))
        $script:html | Should-MatchString ([regex]::Escape([System.Web.HttpUtility]::HtmlEncode((Tr 'digest.rest'))))
    }
}

Describe 'Get-DigestHtml: size guard (Gmail clips messages above about 102 KB)' {
    BeforeAll {
        $items = 1..400 | ForEach-Object { New-Item7 "https://example.org/a-rather-long-address/for-article-$_" -Category "Category $($_ % 9)" -Score (7 + ($_ % 4)) -Title ("A long title for article $_ " * 3) }
        $script:content = Select-DigestContent -Items $items -Threshold 7
        $script:profile = [pscustomobject]@{ name = 'Alice'; language = 'en' }
    }

    It 'keeps a big week under the limit' {
        $h = Get-DigestHtml -Content $script:content -Editorial 'Editorial.' -Profile $script:profile -WeekLabel 'Week 51' -MaxBytes 95000
        [System.Text.Encoding]::UTF8.GetByteCount($h) | Should-BeLessThanOrEqual 95000
    }

    It 'says how many articles are not shown, and keeps the top stories' {
        $h = Get-DigestHtml -Content $script:content -Editorial 'Editorial.' -Profile $script:profile -WeekLabel 'Week 51' -MaxBytes 95000
        $h | Should-MatchString ([regex]::Escape(((Tr 'digest.more') -replace '\{0\}', 'XXX')).Replace('XXX', '\d+'))
        foreach ($t in $script:content.Top) { $h | Should-MatchString ([regex]::Escape($t.url)) }
    }

    It 'changes nothing when the digest is under the limit' {
        $small = Select-DigestContent -Items @(New-Item7 'https://a/1') -Threshold 7
        $a = Get-DigestHtml -Content $small -Editorial $null -Profile $script:profile -WeekLabel 'W' -MaxBytes 95000
        $b = Build-DigestHtml -Content $small -Editorial $null -Profile $script:profile -WeekLabel 'W'
        $a | Should-Be $b
    }
}
