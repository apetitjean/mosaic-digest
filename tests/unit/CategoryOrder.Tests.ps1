#Requires -Version 7.4
# The newsletter shows the categories in the order chosen by the subscriber (category_order in profile.json).

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot
    . "$script:repo/lib/Mosaic.I18n.ps1"
    . "$script:repo/lib/Mosaic.Render.ps1"
    . "$script:repo/lib/Mosaic.Feeds.ps1"
    . "$script:repo/lib/Mosaic.Selection.ps1"
    Import-MosaicString -BaseDir $script:repo -Lang 'en'
    $script:ScriptVersion = 'test'
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = '') }

    function Get-HeadingText($Order) {
        $all = [System.Collections.Specialized.OrderedDictionary]::new()
        foreach ($c in 'Alpha', 'Beta', 'Gamma', 'Delta') {
            $all[$c] = @([pscustomobject]@{ Title = "About $c"; Link = "https://example.test/$c"; Feed = 'F'; FeedUrl = 'https://example.test/rss'; IsVideo = $false; Date = Get-Date })
        }
        $reader = [pscustomobject]@{ name = 'Ann'; categories = @('Gamma', 'Alpha', 'Beta'); category_order = $Order }
        $articles = Get-UserArticle -AllArticles $all -Profile $reader -SeenUrls ([System.Collections.Generic.HashSet[string]]::new())
        $html = Build-NewsletterHtml -ArticlesByCategory $articles -AiResult ([pscustomobject]@{ SummaryMap = @{}; Highlights = @() }) -Profile $reader
        ([regex]::Matches($html, '<h2[^>]*>[^<]*?(\w+)</h2>') | ForEach-Object { $_.Groups[1].Value }) -join ' '
    }
}

Describe 'Order of the categories in the newsletter' {
    It '<Name>' -ForEach @(
        @{ Name = 'is the one of feeds.json when none was chosen'; Order = $null; Expected = 'Alpha Beta Gamma' }
        @{ Name = 'is the one chosen'; Order = @('Gamma', 'Beta', 'Alpha'); Expected = 'Gamma Beta Alpha' }
        @{ Name = 'puts last a category without a place, and ignores those not followed or unknown'; Order = @('Ghost', 'Gamma', 'Delta', 'Beta'); Expected = 'Gamma Beta Alpha' }
    ) {
        Get-HeadingText $Order | Should-BeString $Expected
    }
}
