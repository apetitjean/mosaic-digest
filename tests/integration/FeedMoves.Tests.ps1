#Requires -Version 7.4
# Feeds page: several feeds moved to another category or deleted at once. Whatever the move, a reader keeps the
# feeds they received, and does not get one they had left out.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Moving and deleting several feeds' -Tag 'Integration' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-feedmoves-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        New-Item -ItemType Directory -Path "$script:data/users" -Force | Out-Null
        @('SETUP_COMPLETED=true', 'UI_LANGUAGE=en') | Set-Content "$script:data/.env"
        $script:ui = Start-MosaicUi -DataDir $script:data -Port 18741

        function Get-Url([string]$Name) { "https://$($Name.ToLowerInvariant()).example/rss" }
        function Set-Reader([string]$Name, [string[]]$Categories, [hashtable]$Overrides = @{}, [string[]]$Order = @()) {
            New-Item -ItemType Directory -Path "$script:data/users/$Name" -Force | Out-Null
            @{ name = $Name; email = "$Name@example.com"; enabled = $true; categories = $Categories; feed_overrides = $Overrides; category_order = $Order } |
                ConvertTo-Json -Depth 5 | Set-Content "$script:data/users/$Name/profile.json"
        }
        function Get-Reader([string]$Name) { Get-Content "$script:data/users/$Name/profile.json" -Raw | ConvertFrom-Json }
        function Get-FeedName([string]$Category) {
            $c = (Get-Content "$script:data/feeds.json" -Raw | ConvertFrom-Json).categories | Where-Object name -eq $Category
            ($c.feeds.name) -join ', '
        }
        function Reset-Feed {
            Remove-Item "$script:data/users/*" -Recurse -Force
            @{ categories = @(
                    @{ name = 'Tech'; emoji = '💻'; feeds = @('A', 'B', 'C' | ForEach-Object { @{ name = $_; url = (Get-Url $_); language = 'fr'; origin = 'kagi' } }) }
                    @{ name = 'Space'; emoji = '🚀'; feeds = @(@{ name = 'S'; url = (Get-Url 'S') }, @{ name = 'C too'; url = 'http://www.c.example/rss/' }) }
                    @{ name = 'Twins'; emoji = '👯'; feeds = @(@{ name = 'One'; url = (Get-Url 'T') }, @{ name = 'Two'; url = (Get-Url 'T') }) }
                    @{ name = 'TV/Cinema & co'; emoji = '🎬'; feeds = @(@{ name = 'M'; url = (Get-Url 'M') }) }
                ) } | ConvertTo-Json -Depth 6 | Set-Content "$script:data/feeds.json"
        }
        # -Feed: "Category|Name", or "Category|Name|Url" when the address is not the usual one
        function Send-Selection([string]$Action, [string[]]$Feed, [string]$Category = '', [string]$NewCategory = '') {
            $items = @($Feed | ForEach-Object { $c, $n, $u = $_ -split '\|'; @{ category = $c; name = $n; url = $u ? $u : (Get-Url $n) } })
            $r = Invoke-MosaicUi $script:ui -Method POST -Path "/feeds/selection/$Action" -Lang 'en' -Form @(
                , @('feeds', (ConvertTo-Json -InputObject $items -Compress))
                , @('category', $Category)
                , @('new_category', $NewCategory))
            $script:answer = $r
            $script:toast = [uri]::UnescapeDataString("$($r.Headers.Location)")
        }
    }
    BeforeEach { Reset-Feed }
    AfterAll {
        Stop-MosaicUi $script:ui
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context 'feeds.json' {
        It 'moves the feeds with everything known about them' {
            Send-Selection 'move' 'Tech|A', 'Tech|B' -Category 'Space'
            $script:answer.StatusCode | Should-Be 303
            $script:toast | Should-MatchString '2 feeds moved to “Space”'
            Get-FeedName 'Tech' | Should-BeString 'C'
            Get-FeedName 'Space' | Should-BeString 'S, C too, A, B'
            $a = ((Get-Content "$script:data/feeds.json" -Raw | ConvertFrom-Json).categories | Where-Object name -eq 'Space').feeds | Where-Object name -eq 'A'
            "$($a.language) $($a.origin)" | Should-BeString 'fr kagi'
        }

        It 'moves feeds of several categories, to a new one' {
            Send-Selection 'move' 'Tech|A', 'Space|S' -NewCategory ' Best  of '
            Get-FeedName 'Best of' | Should-BeString 'A, S'
            Get-FeedName 'Tech' | Should-BeString 'B, C'
        }

        It 'keeps one feed when the category already has it, even written differently' {
            Send-Selection 'move' 'Tech|C' -Category 'Space'
            Get-FeedName 'Space' | Should-BeString 'S, C too'
            Get-FeedName 'Tech' | Should-BeString 'A, B'
            $script:toast | Should-MatchString '1 was already in “Space”'
        }

        It 'moves nothing to the category the feed is in' {
            Send-Selection 'move' 'Tech|A' -Category 'Tech'
            Get-FeedName 'Tech' | Should-BeString 'A, B, C'
        }

        It 'refuses a category that does not exist, and no category at all' {
            Send-Selection 'move' 'Tech|A' -Category 'Unknown'
            $script:answer.StatusCode | Should-Be 400
            Send-Selection 'move' 'Tech|A'
            $script:answer.StatusCode | Should-Be 400
            Get-FeedName 'Tech' | Should-BeString 'A, B, C'
        }

        It 'refuses a selection that cannot be read (<Text>)' -ForEach @(@{ Text = 'oops' }, @{ Text = '{"a":1}' }, @{ Text = '[1]' }, @{ Text = '[{"category":["x"],"name":"A","url":"u"}]' }) {
            (Invoke-MosaicUi $script:ui -Method POST -Path '/feeds/selection/move' -Form @(@('feeds', $Text), @('category', 'Space'))).StatusCode | Should-Be 400
        }

        It 'says so when the feeds are not there any more' {
            Send-Selection 'delete' 'Tech|Gone'
            $script:toast | Should-MatchString 'reload the page'
        }

        It 'deletes the ticked feeds only' {
            Send-Selection 'delete' 'Tech|A', 'Space|S'
            Get-FeedName 'Tech' | Should-BeString 'B, C'
            Get-FeedName 'Space' | Should-BeString 'C too'
            $script:toast | Should-MatchString '2 feeds deleted'
        }

        It 'deletes one of two feeds that have the same address' {
            Send-Selection 'delete' "Twins|Two|$(Get-Url 'T')"
            Get-FeedName 'Twins' | Should-BeString 'One'
        }

        It 'deletes one of two feeds that have the same address, from its details too' {
            $null = Invoke-MosaicUi $script:ui -Method POST -Path '/feeds/category/Twins/feed/delete' -Form @(@('feed_url', (Get-Url 'T')), @('feed_name', 'One'))
            Get-FeedName 'Twins' | Should-BeString 'Two'
        }
    }

    Context 'what each reader receives' {
        It 'gives the new category to those who received the feeds, with these feeds only' {
            Set-Reader 'all' 'Tech' -Order 'Tech'
            Set-Reader 'other' 'Twins'
            Send-Selection 'move' 'Tech|A' -Category 'Space'
            $p = Get-Reader 'all'
            ($p.categories -join ', ') | Should-BeString 'Tech, Space'
            ($p.category_order -join ', ') | Should-BeString 'Tech, Space'
            ($p.feed_overrides.Space -join ', ') | Should-BeString (Get-Url 'A')
            $p.feed_overrides.PSObject.Properties.Name | Should-NotContainCollection 'Tech'
            ((Get-Reader 'other').categories -join ', ') | Should-BeString 'Twins'
            $script:toast | Should-MatchString '1 profile updated'
        }

        It 'follows a whole category without a choice feed by feed' {
            Set-Reader 'all' 'Tech'
            Send-Selection 'move' 'Tech|A', 'Tech|B' -NewCategory 'Fresh'
            $p = Get-Reader 'all'
            ($p.categories -join ', ') | Should-BeString 'Tech, Fresh'
            @($p.feed_overrides.PSObject.Properties).Count | Should-Be 0
        }

        It 'adds the feed to the choice made in the category that receives it' {
            Set-Reader 'both' 'Tech', 'Space' @{ Space = @((Get-Url 'S')) }
            Send-Selection 'move' 'Tech|A' -Category 'Space'
            ((Get-Reader 'both').feed_overrides.Space -join ', ') | Should-BeString "$(Get-Url 'S'), $(Get-Url 'A')"
        }

        It 'does not send a feed that the reader had left out' {
            Set-Reader 'picky' 'Tech', 'Space' @{ Tech = @((Get-Url 'B')) }
            Send-Selection 'move' 'Tech|A' -Category 'Space'
            $p = Get-Reader 'picky'
            ($p.feed_overrides.Space -join ', ') | Should-BeString "$(Get-Url 'S'), http://www.c.example/rss/"
            ($p.feed_overrides.Tech -join ', ') | Should-BeString (Get-Url 'B')
        }

        It 'does not open a whole category when the only feed chosen in it leaves' {
            Set-Reader 'one' 'Tech' @{ Tech = @((Get-Url 'A')) } -Order 'Tech'
            Send-Selection 'move' 'Tech|A' -Category 'Space'
            $p = Get-Reader 'one'
            ($p.categories -join ', ') | Should-BeString 'Space'
            ($p.category_order -join ', ') | Should-BeString 'Space'
            @($p.feed_overrides.PSObject.Properties.Name) -join ', ' | Should-BeString 'Space'
        }

        It 'follows the address kept when the category already had the feed' {
            Set-Reader 'dup' 'Tech' @{ Tech = @((Get-Url 'C'), (Get-Url 'A')) }
            Send-Selection 'move' 'Tech|C' -Category 'Space'
            $p = Get-Reader 'dup'
            ($p.feed_overrides.Space -join ', ') | Should-BeString 'http://www.c.example/rss/'
            ($p.feed_overrides.Tech -join ', ') | Should-BeString (Get-Url 'A')
        }

        It 'leaves alone the profile of a reader who follows both categories' {
            Set-Reader 'both' 'Tech', 'Space'
            $before = Get-Content "$script:data/users/both/profile.json" -Raw
            Send-Selection 'move' 'Tech|A' -Category 'Space'
            Get-Content "$script:data/users/both/profile.json" -Raw | Should-BeString $before
        }

        It 'does not open a whole category when the only feed chosen in it is deleted' {
            Set-Reader 'one' 'Tech' @{ Tech = @((Get-Url 'A')) }
            Send-Selection 'delete' 'Tech|A'
            (Get-Reader 'one').feed_overrides.Tech | Should-BeString (Get-Url 'A')
        }
    }

    Context 'a category with a "/" in its name' {
        It 'can be renamed' {
            $r = Invoke-MosaicUi $script:ui -Method POST -Path '/feeds/category/TV%2FCinema%20%26%20co/rename' -Form @(, @('new_name', 'Films/Series'))
            $r.StatusCode | Should-Be 303
            Get-FeedName 'Films/Series' | Should-BeString 'M'
        }

        It 'can lose a feed, then be deleted' {
            $null = Invoke-MosaicUi $script:ui -Method POST -Path '/feeds/category/TV%2FCinema%20%26%20co/feed/delete' -Form @(, @('feed_url', (Get-Url 'M')))
            Get-FeedName 'TV/Cinema & co' | Should-BeString ''
            $null = Invoke-MosaicUi $script:ui -Method POST -Path '/feeds/category/TV%2FCinema%20%26%20co/delete'
            (Get-Content "$script:data/feeds.json" -Raw | ConvertFrom-Json).categories.name | Should-NotContainCollection 'TV/Cinema & co'
        }
    }
}
