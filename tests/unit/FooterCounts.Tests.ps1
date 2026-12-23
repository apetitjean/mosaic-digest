#Requires -Version 7.4
# Issue #27: one set of source/item counts feeds the newsletter footer and generation report.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot
    . "$script:repo/lib/Mosaic.I18n.ps1"
    . "$script:repo/lib/Mosaic.Render.ps1"
    . "$script:repo/lib/Mosaic.Scoring.ps1"
    . "$script:repo/lib/Mosaic.Llm.ps1"
    Import-MosaicString -BaseDir $script:repo -Lang 'en'
    $script:ScriptVersion = '1.5.2'
    $script:DefaultScoreThreshold = 7
    $script:OllamaModelScoring = 'test-model'
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = '') }

    function New-FooterItem {
        param([string]$Id, [bool]$Video = $false, [string]$FeedUrl = '')
        [pscustomobject]@{
            Title = "Item $Id"; Link = "https://example.test/$Id"; Feed = "Source $Id"
            FeedUrl = $FeedUrl; IsVideo = $Video; Date = [datetime]'2026-12-22'
        }
    }

    function New-FooterStat {
        [pscustomobject]@{
            RssSources = 4; RssFailed = 1; ArticlesAnalysed = 12; ArticlesKept = 5
            YoutubeSources = 3; YoutubeFailed = 0; VideosAnalysed = 7; VideosKept = 2
        }
    }

    function New-FooterHtml {
        param([pscustomobject]$Stats, [string]$Language = 'en', [switch]$WithoutVideos)
        Import-MosaicString -BaseDir $script:repo -Lang $Language
        try {
            $articles = [ordered]@{ Tech = @(New-FooterItem 'a1') }
            $videos = if ($WithoutVideos) { $null } else { [ordered]@{ Tech = @(New-FooterItem 'v1' -Video $true) } }
            Build-NewsletterHtml -ArticlesByCategory $articles `
                -AiResult ([pscustomobject]@{ SummaryMap = @{}; Highlights = @() }) `
                -Profile ([pscustomobject]@{ name = 'Alice'; category_order = @('Tech') }) `
                -TimingStr 'Collection: 1s' -VideosByCategory $videos -SourceStat $Stats
        }
        finally { Import-MosaicString -BaseDir $script:repo -Lang 'en' }
    }
}

Describe 'Newsletter source counts (issue #27)' {
    It 'builds one stats object from source results and final selections' {
        $sourceResults = @(
            [pscustomobject]@{ Url = 'https://example.test/rss1'; Type = 'RSS'; Failed = $false; ItemCount = 0 },
            [pscustomobject]@{ Url = 'https://example.test/rss2'; Type = 'RSS'; Failed = $true; ItemCount = 0 },
            [pscustomobject]@{ Url = 'https://www.youtube.com/feeds/videos.xml?channel_id=UC1'; Type = 'YouTube'; Failed = $false; ItemCount = 2 }
        )
        $analysed = [ordered]@{
            Tech = @(
                (New-FooterItem 'a1'), (New-FooterItem 'a2'),
                (New-FooterItem 'v1' -Video $true), (New-FooterItem 'v2' -Video $true)
            )
        }
        $articles = [ordered]@{ Tech = @(New-FooterItem 'a1') }
        $videos = [ordered]@{ Tech = @(New-FooterItem 'v1' -Video $true) }

        $stats = New-NewsletterSourceStat -SourceResults $sourceResults -AnalysedArticles $analysed `
            -KeptArticles $articles -KeptVideos $videos

        $stats.RssSources | Should-Be 2
        $stats.RssFailed | Should-Be 1
        $stats.ArticlesAnalysed | Should-Be 2
        $stats.ArticlesKept | Should-Be 1
        $stats.YoutubeSources | Should-Be 1
        $stats.YoutubeFailed | Should-Be 0
        $stats.VideosAnalysed | Should-Be 2
        $stats.VideosKept | Should-Be 1
    }

    It 'filters sources by subscriber categories and feed overrides without double counting' {
        $sourceResults = @(
            [pscustomobject]@{ Url = 'https://example.test/shared'; Type = 'RSS'; Category = 'Tech'; Failed = $true },
            [pscustomobject]@{ Url = 'https://example.test/shared'; Type = 'RSS'; Category = 'AI'; Failed = $false },
            [pscustomobject]@{ Url = 'https://example.test/disabled'; Type = 'RSS'; Category = 'Science'; Failed = $false },
            [pscustomobject]@{ Url = 'https://example.test/other'; Type = 'RSS'; Category = 'Tech'; Failed = $false }
        )
        $profile = [pscustomobject]@{
            categories = @('Tech', 'AI')
            feed_overrides = [pscustomobject]@{ Tech = @('https://example.test/shared') }
        }
        $empty = [ordered]@{}
        $stats = New-NewsletterSourceStat -SourceResults $sourceResults -AnalysedArticles $empty `
            -KeptArticles $empty -Profile $profile

        $stats.RssSources | Should-Be 1
        $stats.RssFailed | Should-Be 0
        $stats.YoutubeSources | Should-Be 0
    }

    It 'counts kept items from the same selections as the HTML without double counting videos' {
        $emptySources = @()
        $analysed = [ordered]@{ Tech = @(New-FooterItem 'a1') }
        $filtered = [ordered]@{
            Tech = @(New-FooterItem 'a1'), (New-FooterItem 'v1' -Video $true)
        }
        $videos = [ordered]@{ Tech = @(New-FooterItem 'v1' -Video $true) }

        $stats = New-NewsletterSourceStat -SourceResults $emptySources -AnalysedArticles $analysed `
            -KeptArticles $filtered -KeptVideos $videos

        $stats.ArticlesKept | Should-Be 1
        $stats.VideosKept | Should-Be 1
    }

    It 'renders localized source chips before timings and models' {
        $html = New-FooterHtml -Stats (New-FooterStat)
        $html | Should-MatchString '📰 4 feeds \(1 failed\) · 12 new articles · 5 kept'
        $html | Should-MatchString '▶️ 3 channels · 7 new videos · 2 kept'
        $html.IndexOf('📰 4 feeds') | Should-BeLessThan $html.IndexOf('Collection: 1s')
        $html.IndexOf('Collection: 1s') | Should-BeLessThan $html.IndexOf('v1.5.2')
    }

    It 'uses the singular source label' {
        $stats = New-FooterStat
        $stats.RssSources = 1
        $stats.RssFailed = 0
        $stats.YoutubeSources = 1
        $html = New-FooterHtml -Stats $stats
        $html | Should-MatchString '📰 1 feed · 12 new articles · 5 kept'
        $html | Should-MatchString '▶️ 1 channel · 7 new videos · 2 kept'
        $html | Should-NotMatchString '1 feeds'
        $html | Should-NotMatchString '1 channels'
    }

    It 'omits the YouTube chip when the subscriber has no YouTube source' {
        $stats = New-FooterStat
        $stats.YoutubeSources = 0
        $stats.VideosAnalysed = 0
        $stats.VideosKept = 0
        $html = New-FooterHtml -Stats $stats -WithoutVideos
        $html | Should-MatchString '📰 4 feeds \(1 failed\) · 12 new articles · 5 kept'
        $html | Should-NotMatchString '▶️'
        $html | Should-NotMatchString '0 channels'
    }

    It 'renders the chips in French' {
        $html = New-FooterHtml -Stats (New-FooterStat) -Language 'fr'
        $html | Should-MatchString '📰 4 flux \(1 en erreur\) · 12 nouveaux articles · 5 retenus'
        $html | Should-MatchString '▶️ 3 chaînes · 7 nouvelles vidéos · 2 retenues'
    }

    It 'uses the same counts in the generation report' {
        $dir = Join-Path $TestDrive 'report'
        $analysed = [ordered]@{ Tech = @(New-FooterItem 'a1') }
        Save-ScoringReport -UserPath $dir `
            -Profile ([pscustomobject]@{ name = 'Alice'; score_threshold = 7 }) `
            -UserArticles $analysed -Scores @{} -SummaryMap @{} -TopVideos $null `
            -Timestamp 'footer' -SourceStat (New-FooterStat)
        $report = Get-Content "$dir/reports/scoring-footer.md" -Raw
        $report | Should-MatchString '\*\*Sources read\*\* \| 4 RSS feeds \(1 failed\), 3 YouTube channels'
        $report | Should-MatchString '\*\*Articles analysed / kept\*\* \| 12 / 5'
        $report | Should-MatchString '\*\*Videos analysed / kept\*\* \| 7 / 2'
    }
}
