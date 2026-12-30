#Requires -Version 7.4
# Reading of RSS/Atom feeds (Get-FeedItem, lib/Mosaic.Feeds.ps1) that are not well-formed XML, and the
# length of the "Fetch error" line, without network access.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $repo = Get-RepoRoot
    . (Join-Path $repo 'lib/Mosaic.I18n.ps1')
    $script:Logs = [System.Collections.Generic.List[string]]::new()
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = ''); $script:Logs.Add("$Level $Message") }
    . "$repo/lib/Mosaic.Feeds.ps1"
    . "$repo/lib/Mosaic.Render.ps1"
    $script:DescMaxLen = 500
    function Invoke-WebRequest { param($Uri, $TimeoutSec, [switch]$UseBasicParsing, $Headers, [switch]$AllowInsecureRedirect) $script:Sent = $PSBoundParameters; if ($script:Fail) { throw $script:Fail }; [pscustomobject]@{ Content = $script:Body } }
    function Get-TestItem { $script:Logs.Clear(); @(Get-FeedItem -Url 'https://ex.org/feed.xml' -FeedName 'Feed' -HoursBack 24 -MaxItems 10) }
    $script:Now = (Get-Date).ToUniversalTime().ToString('r')
}

Describe 'Get-FeedItem: a feed with a bare "&" (not valid XML)' {
    BeforeAll {
        $script:Fail = $null
        $script:Body = @"

  <rss version="2.0"><channel><title>T</title>
  <item><title>Robots &amp; people</title><link>https://ex.org/1</link><pubDate>$script:Now</pubDate><category>FM&M</category></item>
  <item><title>R&D at AT&T, it&#39;s &quot;big&quot;</title><link>https://ex.org/2?a=1&b=2</link><pubDate>$script:Now</pubDate></item>
  </channel></rss>
"@
        $script:items = Get-TestItem
    }

    It 'reads every item' {
        $script:items.Count | Should-Be 2
    }

    It 'keeps the text as written, valid entities included' {
        $script:items[0].Title | Should-BeString 'Robots & people'
        $script:items[1].Title | Should-BeString 'R&D at AT&T, it''s "big"'
        $script:items[1].Link | Should-BeString 'https://ex.org/2?a=1&b=2'
    }

    It 'logs no fetch error' {
        @($script:Logs | Where-Object { $_ -match 'Fetch error' }).Count | Should-Be 0
    }
}

Describe 'Get-FeedItem: the request sent to the site' {
    BeforeAll {
        $script:Fail = $null
        $script:Body = '<rss version="2.0"><channel><title>T</title></channel></rss>'
        $null = Get-TestItem
    }

    It 'says that it is Mosaic, not a browser: some sites send a browser a page to solve' {
        $script:Sent.Headers.'User-Agent' | Should-MatchString '^mosaic-digest'
        $script:Sent.Headers.'User-Agent' | Should-NotMatchString 'Mozilla'
    }

    It 'follows a site that redirects https to http and back' {
        [bool]$script:Sent.AllowInsecureRedirect | Should-BeTrue
    }
}

Describe 'Get-FeedItem: a feed that cannot be read' {
    It 'writes one short line, without the content of the feed (<Case>)' -ForEach @(
        @{ Case = 'broken XML'; Body = "<rss><channel>`n" + ('<item><title>Long text</title></item>' * 2000) + "`n<oops"; Fail = $null }
        @{ Case = 'HTML page'; Body = "<html><body>Redirecting...<br></body></html>`n" + ('x' * 50000); Fail = $null }
        @{ Case = 'long error'; Body = ''; Fail = "Server said:`n" + ('y' * 50000) }
    ) {
        $script:Body = $Body; $script:Fail = $Fail
        $items = Get-TestItem
        $items.Count | Should-Be 0
        $errors = @($script:Logs | Where-Object { $_ -match 'Fetch error \[RSS\] Feed: ' })
        $errors.Count | Should-Be 1
        $errors[0] | Should-NotMatchString "`n"
        $errors[0].Length | Should-BeLessThanOrEqual 400
        $errors[0] | Should-NotMatchString 'Long text'
    }
}
