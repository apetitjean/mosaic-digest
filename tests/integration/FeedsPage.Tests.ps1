#Requires -Version 7.4
# Feeds page: order of the categories and feeds, counts, duplicates, categories without a reader.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Feeds page' -Tag 'Integration' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-feedspage-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        New-Item -ItemType Directory -Path "$script:data/users/alice" -Force | Out-Null
        @('SETUP_COMPLETED=true', 'UI_LANGUAGE=en') | Set-Content "$script:data/.env"
        @{ name = 'Alice'; email = 'alice@example.com'; enabled = $true; categories = @('Énergie', 'auto') } | ConvertTo-Json | Set-Content "$script:data/users/alice/profile.json"
        @{ categories = @(
                @{ name = 'Zoo'; emoji = '🦓'; feeds = @() }
                @{ name = 'Énergie'; emoji = '⚡'; feeds = @(
                        @{ name = 'Zeta'; url = 'https://www.zeta.example/feed/' }
                        @{ name = 'Écho'; url = 'https://echo.example/rss'; language = 'fr' }
                        @{ name = 'Broken'; url = 'https://broken.example/rss' }
                        @{ name = 'Channel'; url = 'https://www.youtube.com/feeds/videos.xml?channel_id=UC1' }) }
                @{ name = 'auto'; emoji = '🚗'; feeds = @(@{ name = 'Zeta again'; url = 'http://zeta.example/feed?utm_source=x' }) }
                @{ name = 'Pair'; emoji = '👯'; feeds = @(@{ name = 'One'; url = 'https://pair.example/rss' }, @{ name = 'Two'; url = 'https://pair.example/rss/' }) }
            ) } | ConvertTo-Json -Depth 6 | Set-Content "$script:data/feeds.json"
        $script:before = Get-Content "$script:data/feeds.json" -Raw
        $log = "$script:tmp/newsletter.log"
        $at = { param($hours) (Get-Date).AddHours(-$hours).ToString('yyyy-MM-dd HH:mm:ss') }
        @("$(& $at 5) [INFO] [RSS] Broken: 2 article(s)"
            "$(& $at 5) [WARN] Fetch error [RSS] Zeta: 503 (Service Unavailable)"
            "$(& $at 1) [WARN] Fetch error [RSS] Broken: 404 (Not Found)"
            "$(& $at 1) [INFO] [RSS] Zeta: 0 article(s)") | Set-Content $log
        $script:ui = Start-MosaicUi -DataDir $script:data -Port 18740 -LogFile $log
        $script:page = (Invoke-MosaicUi $script:ui -Path '/feeds' -Lang 'en').Content
        # The part of the page about one category
        function Get-CategoryPart([string]$Name) { ($script:page -split '<div class="feed-cat')[1..99] | Where-Object { $_ -match "data-name=`"$Name`"" } | Select-Object -First 1 }
    }
    AfterAll {
        Stop-MosaicUi $script:ui
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'sorts the categories and their feeds, without regard to accents and capitals, and leaves feeds.json as it is' {
        $names = [regex]::Matches($script:page, 'class="feed-cat[^>]*data-name="([^"]+)"') | ForEach-Object { $_.Groups[1].Value }
        ($names -join ', ') | Should-BeString 'auto, Énergie, Pair, Zoo'
        $feeds = [regex]::Matches((Get-CategoryPart 'Énergie'), 'class="feed-details[^>]*data-name="([^"]+)"') | ForEach-Object { $_.Groups[1].Value }
        ($feeds -join ', ') | Should-BeString 'Broken, Channel, Écho, Zeta'
        Get-Content "$script:data/feeds.json" -Raw | Should-BeString $script:before
    }

    It 'folds every category, with its counts on one line' {
        $part = Get-CategoryPart 'Énergie'
        $part | Should-MatchString 'aria-expanded="false"'
        $part | Should-MatchString '3 sites · 1 YouTube'
        $part | Should-MatchString '1 reader<'
        $part | Should-MatchString '⚠ <span class="error-count">1<'
    }

    It 'marks a feed whose last reading failed, not one read again since' {
        $rows = (Get-CategoryPart 'Énergie') -split '<div class="feed-row'
        $rows | Where-Object { $_ -match 'data-name="Broken"' } | Should-MatchString 'data-error="1"'
        $rows | Where-Object { $_ -match 'data-name="Zeta"' } | Should-NotMatchString 'data-error'
        $script:page | Should-MatchString 'In error \(<span class="error-count">1<'
    }

    It 'gives the reason of the error in the details of the feed' {
        $script:page | Should-MatchString 'data-name="Broken"[^>]*data-failure="[^"]*404 \(Not Found\)'
    }

    It 'marks a category that no reader has ticked' {
        Get-CategoryPart 'Zoo' | Should-MatchString 'no reader'
        Get-CategoryPart 'Zoo' | Should-MatchString 'No feed in this category'
        $script:page | Should-MatchString 'Without reader \(2\)'
    }

    It 'marks a feed present twice, even written differently' {
        Get-CategoryPart 'auto' | Should-MatchString 'also in “Énergie”'
        Get-CategoryPart 'Énergie' | Should-MatchString 'also in “auto”'
        Get-CategoryPart 'Pair' | Should-MatchString 'more than once here'
        $script:page | Should-MatchString 'Duplicates \(4\)'
    }

    It 'shows the site of each feed, and one language list for the whole page' {
        Get-CategoryPart 'Énergie' | Should-MatchString '>zeta\.example<'
        [regex]::Matches($script:page, '<select name="language"').Count | Should-Be 1
    }

    Context 'the Test button on a feed in error' {
        BeforeAll {
            . "$PSScriptRoot/../helpers/MockLlmServer.ps1"
            $script:mock = Start-MockLlmServer -Port 18742
            $script:mock.Routes['/ok.xml'] = '<?xml version="1.0"?><rss version="2.0"><channel><title>T</title><item><title>Un</title><link>https://example.org/1</link></item></channel></rss>'
            $script:mock.Routes['/no.xml'] = '!403'
            $file = "$script:data/feeds.json"
            $feeds = Get-Content $file -Raw | ConvertFrom-Json
            $feeds.categories += [pscustomobject]@{ name = 'Tested'; emoji = '🧪'; feeds = @(
                    @{ name = 'Back'; url = "$($script:mock.Url)/ok.xml" }, @{ name = 'Refused'; url = "$($script:mock.Url)/no.xml" }) }
            $feeds | ConvertTo-Json -Depth 6 | Set-Content $file
            @('Back', 'Refused') | ForEach-Object { "$((Get-Date).AddMinutes(-5).ToString('yyyy-MM-dd HH:mm:ss')) [WARN] Fetch error [RSS] $($_): 429 (Too Many Requests)" } | Add-Content "$script:tmp/newsletter.log"
            function Get-ErrorCount { $page = (Invoke-MosaicUi $script:ui -Path '/feeds' -Lang 'en').Content; [int][regex]::Match($page, 'In error \(<span class="error-count">(\d+)<').Groups[1].Value }
            function Test-Feed([string]$Path) { (Invoke-MosaicUi $script:ui -Method POST -Path '/feeds/test' -Json @{ url = "$($script:mock.Url)$Path" }).Content | ConvertFrom-Json }
        }
        AfterAll { Stop-MockLlmServer $script:mock }

        It 'ends the warning when the site answers, keeps it when the site refuses' {
            Get-ErrorCount | Should-Be 3
            (Test-Feed '/no.xml').ok | Should-BeFalse
            Get-ErrorCount | Should-Be 3
            (Test-Feed '/ok.xml').ok | Should-BeTrue
            Get-ErrorCount | Should-Be 2
        }

        It 'gives the warning back when a later newsletter cannot read the feed' {
            "$((Get-Date).AddMinutes(1).ToString('yyyy-MM-dd HH:mm:ss')) [WARN] Fetch error [RSS] Back: 429 (Too Many Requests)" | Add-Content "$script:tmp/newsletter.log"
            Get-ErrorCount | Should-Be 3
        }
    }
}
