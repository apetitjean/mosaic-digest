#Requires -Version 7.4
# Feed catalogue (issue #8): the Mosaic selection file, and the address comparison shared with the generator.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Mosaic selection (feeds.catalog.json)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        . "$(Get-RepoRoot)/lib/Mosaic.Feeds.ps1"
        $script:catalog = Get-Content "$(Get-RepoRoot)/feeds.catalog.json" -Raw | ConvertFrom-Json
        $script:example = Get-Content "$(Get-RepoRoot)/feeds.example.json" -Raw | ConvertFrom-Json
        $script:feeds = @($script:catalog.categories.feeds)
    }

    It 'gives a name, a web address and a language to every source' {
        $script:feeds.Count | Should-BeGreaterThan 90
        $bad = @($script:feeds | Where-Object { -not "$($_.name)".Trim() -or $_.url -notmatch '^https?://[^/\s]+\.[^/\s]+' -or $_.language -notmatch '^[a-z]{2}$' })
        ($bad.url -join ', ') | Should-BeString ''
    }

    It 'holds each source once, and each topic once' {
        $twice = @($script:feeds | Group-Object { ConvertTo-NormalizedUrl $_.url } | Where-Object Count -gt 1)
        ($twice.Name -join ', ') | Should-BeString ''
        @($script:catalog.categories.name | Select-Object -Unique).Count | Should-Be @($script:catalog.categories).Count
    }

    It 'has a French name for every topic' {
        @($script:catalog.categories | Where-Object { -not $_.labels.fr }).Count | Should-Be 0
    }

    It 'offers French sources in every topic except PowerShell' {
        $without = @($script:catalog.categories | Where-Object { 'fr' -notin $_.feeds.language })
        ($without.name -join ', ') | Should-BeString 'PowerShell & DSC v3'
    }

    It 'contains every source of the starting list, in the same topic' {
        $missing = foreach ($c in $script:example.categories) {
            $topic = $script:catalog.categories | Where-Object name -EQ $c.name
            $c.feeds.url | Where-Object { $_ -notin $topic.feeds.url }
        }
        (@($missing) -join ', ') | Should-BeString ''
    }
}

Describe 'Address comparison: same rules as the generator' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    It 'gives the same result in Python and in PowerShell' {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        . "$(Get-RepoRoot)/lib/Mosaic.Feeds.ps1"
        $urls = @(
            'https://www.Example.org/Feed/', 'http://example.org/Feed', 'https://example.org/feed?b=2&utm_source=x&a=1#top', 'https://example.org/?ref=home'
            'https://example.org/?reference=1', 'https://news.google.com/rss/search?q=AI&hl=en-US', 'https://example.org', '  https://example.org/a//  '
            'https://www.youtube.com/watch?v=abcdefghijk&t=3', 'https://www.youtube.com/feeds/videos.xml?channel_id=UCbfYPyITQ-7l4upoX8nvctg', ''
        )
        $expected = @($urls | ForEach-Object { ConvertTo-NormalizedUrl $_ }) -join "`n"
        $code = 'import json, sys; sys.path.insert(0, sys.argv[1]); import feed_catalog; print("\n".join(feed_catalog.normalized_url(u) for u in json.loads(sys.argv[2])))'
        $actual = & (Get-PythonCommand) -c $code "$(Get-RepoRoot)/ui" (ConvertTo-Json $urls -Compress)
        (@($actual) -join "`n").TrimEnd() | Should-BeString $expected.TrimEnd()
    }
}

Describe 'Feeds offered by the catalogue are readable by the generator' {
    It 'reads a feed that starts with <Case>' -ForEach @(
        @{ Case = 'blank lines'; Start = "`r`n `n" }
        @{ Case = 'a byte order mark'; Start = [string][char]0xFEFF }
        @{ Case = 'its declaration'; Start = '' }
    ) {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        . "$(Get-RepoRoot)/lib/Mosaic.Feeds.ps1"
        $xml = ConvertFrom-FeedXml ($Start + '<?xml version="1.0" encoding="UTF-8"?><rss version="2.0"><channel><item><title>A</title></item></channel></rss>')
        $xml.SelectNodes('//channel/item').Count | Should-Be 1
    }
}
