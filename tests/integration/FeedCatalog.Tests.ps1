#Requires -Version 7.4
# Feed catalogue (issue #8): the Mosaic selection and the Kagi News catalogue, read from a fake server (no network).
# The origin of each feed is shown, nothing is added without a click, and only addresses of a catalogue are accepted.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Feed catalogue (issue #8)' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $repo = Get-RepoRoot
        $script:mock = Start-MockLlmServer -Port 18595
        $m = $script:mock.Url
        $recent = [datetime]::UtcNow.AddHours(-2).ToString('r')
        $script:mock.Routes['/good.xml'] = "<?xml version=`"1.0`"?><rss version=`"2.0`"><channel><title>Good &lt;b&gt;Feed&lt;/b&gt;</title><language>fr-FR</language><item><title>First item</title><link>https://example.org/1</link><pubDate>$recent</pubDate></item><item><title>Second item</title><link>https://example.org/2</link></item></channel></rss>"
        $script:mock.Routes['/other.xml'] = "<?xml version=`"1.0`"?><rss version=`"2.0`"><channel><title>Other</title><item><title>One</title><link>https://example.org/3</link></item></channel></rss>"
        $script:mock.Routes['/dead.xml'] = '!404'
        $script:kagi = @{
            'Space' = @{ category_type = 'topic'; source_language = 'en'; display_names = @{ en = 'Space'; fr = 'Espace' }
                feeds = @("$m/good.xml", "$m/other.xml", "$m/dead.xml", 'https://news.google.com/rss/search?q=space', 'https://already.example/feed/', 'https://space.example/rss?type=News Item', 12, 'ftp://example.org/feed', 'javascript:alert(1)', 'http://192.168.1.1/admin', 'http://localhost/x', 'http://[::1]/x') }
            '<img src=x>' = @{ category_type = 'topic'; source_language = 'de'; display_names = @{}; feeds = @('https://german.example/feed') }
            'France' = @{ category_type = 'topic'; source_language = 'fr'; display_names = @{}; feeds = @('https://french.example/feed') }
            'Switzerland (FR)' = @{ category_type = 'topic'; source_language = 'fr'; display_names = @{}; feeds = @('https://swiss.example/feed') }
            'Atlantis | North' = @{ category_type = 'region'; source_language = 'en'; display_names = @{}; feeds = @('https://atlantis.example/feed') }
            'Healthcare | USA' = @{ category_type = 'topic'; source_language = 'en'; display_names = @{ fr = 'Économie de la santé' }; feeds = @('https://health.example/feed') }
            'Broken topic' = 'not a topic'
        } | ConvertTo-Json -Depth 5
        $script:mock.Routes['/kagi.json'] = $script:kagi

        $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-catalog-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        $script:cache = "$script:data/cache/feed-catalog.json"
        New-Item -ItemType Directory -Path "$script:data/users/alice" -Force | Out-Null
        Copy-Item "$repo/feeds.catalog.json" $script:data
        @('SETUP_COMPLETED=true', 'UI_LANGUAGE=en') | Set-Content "$script:data/.env"
        @{ name = 'Alice'; email = 'alice@example.com'; enabled = $true; categories = @('Mine') } | ConvertTo-Json | Set-Content "$script:data/users/alice/profile.json"
        $script:ui = Start-MosaicUi -DataDir $script:data -Port 18611 -Environment @{ FEED_CATALOG_URL = "$m/kagi.json" }

        function Reset-Feed {
            @{ categories = @(@{ name = 'Mine'; emoji = '📁'; feeds = @(@{ name = 'Already'; url = 'http://www.already.example/feed' }) }) } |
                ConvertTo-Json -Depth 6 | Set-Content "$script:data/feeds.json"
        }
        function Get-Category([string]$Name) { (Get-Content "$script:data/feeds.json" -Raw | ConvertFrom-Json).categories | Where-Object name -EQ $Name }
        function Get-CatalogPage([string]$Query = '', [string]$Lang = 'en') { Invoke-MosaicUi $script:ui -Path "/feeds/catalog$Query" -Lang $Lang }
        function Send-Import($Form) { Invoke-MosaicUi $script:ui -Method POST -Path '/feeds/catalog/import' -Lang 'en' -Form $Form }
        function Send-Check($Json) { Invoke-MosaicUi $script:ui -Method POST -Path '/feeds/catalog/check' -Lang 'en' -Json $Json }
        function Get-DownloadCount { @($script:mock.Requests.ToArray() | Where-Object Path -EQ '/kagi.json').Count }
    }
    AfterAll {
        Stop-MosaicUi $script:ui
        Stop-MockLlmServer $script:mock
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    BeforeEach {
        Reset-Feed
        $script:mock.Routes['/kagi.json'] = $script:kagi
    }

    Context 'Page' {
        It 'is linked from the Feeds page, which downloads nothing' {
            $before = Get-DownloadCount
            (Invoke-MosaicUi $script:ui -Path '/feeds' -Lang 'en').Content | Should-MatchString 'href="/feeds/catalog"'
            Get-DownloadCount | Should-Be $before
        }

        It 'shows both parts and where the Kagi list comes from' {
            $html = (Get-CatalogPage).Content
            $html | Should-MatchString 'Mosaic selection'
            $html | Should-MatchString 'not checked by Mosaic'
            $html | Should-MatchString 'https://github\.com/kagisearch/kite-public/blob/main/kite_feeds\.json'
            $html | Should-MatchString 'MIT'
            $html | Should-MatchString ([datetime]::Now.ToString('yyyy-MM-dd'))
        }

        It 'shows the topics in the language of the interface' {
            (Get-CatalogPage -Lang 'fr').Content | Should-MatchString 'Parcourir le catalogue'
            (Get-CatalogPage -Lang 'fr').Content | Should-MatchString '>\s*Espace\s*<'
            (Get-CatalogPage).Content | Should-MatchString '>\s*Space\s*<'
        }

        It 'sets the countries and regions apart, folded below the topics' {
            $topics, $places = (Get-CatalogPage).Content -split '<details[^>]*id="kagiPlaces"'
            foreach ($name in 'France', 'Switzerland (FR)', 'Atlantis | North') {
                $places | Should-BeLikeString "*<span>$name</span>*"
                $topics | Should-NotBeLikeString "*<span>$name</span>*"
            }
            $topics | Should-BeLikeString '*<span>Healthcare | USA</span>*'
            $places | Should-NotBeLikeString '*<span>Healthcare | USA</span>*'
        }

        It 'sorts the topics and the categories alphabetically, without regard to accents and capitals' {
            $html = ((Get-CatalogPage -Lang 'fr').Content -split 'id="kagiTopics"')[1]
            $html.IndexOf('<span>Économie de la santé</span>') | Should-BeLessThan $html.IndexOf('<span>Espace</span>')
            @{ categories = @('Zoo', 'Énergie', 'espace', 'Auto' | ForEach-Object { @{ name = $_; feeds = @() } }) } | ConvertTo-Json -Depth 6 | Set-Content "$script:data/feeds.json"
            $options = [regex]::Matches((Get-CatalogPage '?source=kagi&topic=Space').Content, '<option value="([^"]+)"') | ForEach-Object { $_.Groups[1].Value }
            ($options -join ', ') | Should-BeString 'Auto, Énergie, espace, Zoo'
        }

        It 'escapes what the list contains' {
            $html = (Get-CatalogPage).Content
            $html | Should-NotMatchString '<img src=x>'
            $html | Should-MatchString '&lt;img src=x&gt;'
        }

        It 'downloads the list once a day' {
            $null = Get-CatalogPage
            $before = Get-DownloadCount
            $null = Get-CatalogPage; $null = Get-CatalogPage '?source=kagi&topic=Space'
            Get-DownloadCount | Should-Be $before
            $c = Get-Content $script:cache -Raw | ConvertFrom-Json
            $c.fetched_at = $c.fetched_at - 90000
            $c | ConvertTo-Json -Depth 8 | Set-Content $script:cache
            $null = Get-CatalogPage
            Get-DownloadCount | Should-Be ($before + 1)
        }

        It 'shows the site and the full address of each feed, and keeps web addresses only' {
            $html = (Get-CatalogPage '?source=kagi&topic=Space').Content
            $html | Should-MatchString 'https://news\.google\.com/rss/search\?q=space'
            $html | Should-MatchString 'https://space\.example/rss\?type=News%20Item'
            $html | Should-MatchString 'aggregator'
            $html | Should-MatchString 'already present'
            foreach ($refused in 'ftp://', 'javascript:alert', '192\.168\.1\.1', 'http://localhost/', '\[::1\]') { $html | Should-NotMatchString $refused }
        }

        It 'opens a topic of the Mosaic selection' {
            $html = (Get-CatalogPage '?source=mosaic&topic=Science').Content
            $html | Should-MatchString 'nature\.com'
        }

        It 'answers 404 for an unknown topic' {
            (Get-CatalogPage '?source=kagi&topic=Nothing').StatusCode | Should-Be 404
            (Get-CatalogPage '?source=other&topic=Space').StatusCode | Should-Be 404
        }
    }

    Context 'Kagi cannot be read' {
        It 'uses the last copy and says so: <Case>' -ForEach @(
            @{ Case = 'server error'; Answer = '!500' }
            @{ Case = 'not JSON'; Answer = 'oops' }
            @{ Case = 'another format'; Answer = '{"version":2,"items":[]}' }
            @{ Case = 'too large'; Answer = $null }
        ) {
            $null = Get-CatalogPage
            $c = Get-Content $script:cache -Raw | ConvertFrom-Json
            $c.fetched_at = 1700000000
            $c | ConvertTo-Json -Depth 8 | Set-Content $script:cache
            $script:mock.Routes['/kagi.json'] = $Answer ? $Answer : ('{"a":"' + ('x' * 11MB) + '"}')
            $html = (Get-CatalogPage).Content
            $html | Should-MatchString 'could not be updated'
            $html | Should-MatchString '2023-11-14|2023-11-15'
            $html | Should-MatchString '>\s*Space\s*<'
        }

        It 'keeps the Mosaic selection when there is no copy' {
            Remove-Item $script:cache -Force
            $script:mock.Routes['/kagi.json'] = '!500'
            $r = Get-CatalogPage
            $r.StatusCode | Should-Be 200
            $r.Content | Should-MatchString 'could not be downloaded'
            $r.Content | Should-MatchString 'source=mosaic'
        }

        It 'ignores a damaged copy' {
            'not json' | Set-Content $script:cache
            (Get-CatalogPage).Content | Should-MatchString '>\s*Space\s*<'
        }
    }

    Context 'Reading the feeds of a topic' {
        BeforeAll { $null = Get-CatalogPage }

        It 'gives the name, language, date and latest titles, and the reason of a failure' {
            $m = $script:mock.Url
            $r = (Send-Check @{ source = 'kagi'; topic = 'Space'; urls = @("$m/good.xml", "$m/dead.xml") }).Content | ConvertFrom-Json
            $good, $dead = $r.feeds
            $good.ok | Should-BeTrue
            $good.name | Should-BeString 'Good <b>Feed</b>'
            $good.language | Should-BeString 'fr'
            ([datetime]$good.latest).Date | Should-Be ([datetime]::UtcNow.AddHours(-2).Date)
            ($good.titles -join '|') | Should-BeString 'First item|Second item'
            $dead.ok | Should-BeFalse
            $dead.error | Should-MatchString '404'
        }

        It 'never contacts an address outside the catalogue' {
            $before = $script:mock.Requests.Count
            (Send-Check @{ source = 'kagi'; topic = 'Space'; urls = @("$($script:mock.Url)/secret.xml") }).StatusCode | Should-Be 400
            $script:mock.Requests.Count | Should-Be $before
        }

        It 'refuses a batch that is too large or malformed' {
            (Send-Check @{ source = 'kagi'; topic = 'Space'; urls = @(1..13 | ForEach-Object { "$($script:mock.Url)/good.xml" }) }).StatusCode | Should-Be 400
            (Send-Check @{ source = 'kagi'; topic = 'Space'; urls = 'text' }).StatusCode | Should-Be 400
        }
    }

    Context 'Import' {
        BeforeAll { $null = Get-CatalogPage }

        It 'adds the ticked sources only, with their origin, to an existing category' {
            $m = $script:mock.Url
            $r = Send-Import @{ source = 'kagi'; topic = 'Space'; category = 'Mine'; sel_0 = '1'; url_0 = "$m/good.xml"; name_0 = ' Good   Feed '; language_0 = 'fr'; url_1 = "$m/other.xml"; name_1 = 'Other' }
            $r.StatusCode | Should-Be 303
            $r.Location | Should-MatchString '^/feeds\?toast='
            $cat = Get-Category 'Mine'
            @($cat.feeds).Count | Should-Be 2
            $cat.feeds[1].name | Should-BeString 'Good Feed'
            $cat.feeds[1].language | Should-BeString 'fr'
            $cat.feeds[1].origin | Should-BeString 'kagi'
            (Invoke-MosaicUi $script:ui -Path '/feeds' -Lang 'en').Content | Should-MatchString 'Kagi News</span>'
        }

        It 'creates a new category with its French name, and reminds to tick it for the readers' {
            $r = Send-Import @{ source = 'kagi'; topic = 'Space'; category = ''; new_category = 'Space'; sel_0 = '1'; url_0 = "$($script:mock.Url)/other.xml"; name_0 = '' }
            [uri]::UnescapeDataString($r.Location) | Should-MatchString 'tick'
            $cat = Get-Category 'Space'
            $cat.labels.fr | Should-BeString 'Espace'
            $cat.feeds[0].name | Should-BeString '127.0.0.1'
        }

        It 'proposes the name of the category in the language of the interface: <Lang>' -ForEach @(
            @{ Lang = 'fr'; Name = 'Espace'; Other = 'en'; Translation = 'Space' }
            @{ Lang = 'en'; Name = 'Space'; Other = 'fr'; Translation = 'Espace' }
        ) {
            (Get-CatalogPage '?source=kagi&topic=Space' -Lang $Lang).Content | Should-MatchString "id=`"newCategory`"[^>]* value=`"$Name`""
            $null = Send-Import @{ source = 'kagi'; topic = 'Space'; new_category = $Name; sel_0 = '1'; url_0 = "$($script:mock.Url)/other.xml"; name_0 = '' }
            # The newsletters of the other language keep their own name
            $labels = (Get-Category $Name).labels
            @($labels.PSObject.Properties.Name) | Should-BeCollection @($Other)
            $labels.$Other | Should-BeString $Translation
            # The next time, this category is selected, whatever the language
            foreach ($l in 'fr', 'en') { (Get-CatalogPage '?source=kagi&topic=Space' -Lang $l).Content | Should-MatchString "<option value=`"$Name`" selected>" }
        }

        It 'gives no translation to a category named by hand' {
            $null = Send-Import @{ source = 'kagi'; topic = 'Space'; new_category = 'My stars'; sel_0 = '1'; url_0 = "$($script:mock.Url)/other.xml"; name_0 = '' }
            (Get-Category 'My stars').PSObject.Properties['labels'] | Should-BeNull
        }

        It 'takes the names and the languages of the Mosaic selection from its own file' {
            $url = 'https://www.nature.com/nature.rss'
            $null = Send-Import @{ source = 'mosaic'; topic = 'Science'; category = 'Mine'; sel_0 = '1'; url_0 = $url; name_0 = 'Changed' }
            $feed = (Get-Category 'Mine').feeds | Where-Object url -EQ $url
            $feed.name | Should-BeString 'Nature News'
            $feed.language | Should-BeString 'en'
            $feed.origin | Should-BeString 'mosaic'
        }

        It 'never adds a source twice, even written differently or in another category' {
            $r = Send-Import @{ source = 'kagi'; topic = 'Space'; new_category = 'Other'; sel_0 = '1'; url_0 = 'https://already.example/feed/'; name_0 = 'Again' }
            $r.StatusCode | Should-Be 303
            Get-Category 'Other' | Should-BeFalsy
            [uri]::UnescapeDataString($r.Location) | Should-MatchString 'already present'
        }

        It 'refuses <Case>, and changes nothing' -ForEach @(
            @{ Case = 'an address outside the catalogue'; Form = @{ category = 'Mine'; sel_0 = '1'; url_0 = 'https://evil.example/feed' } }
            @{ Case = 'an unknown category'; Form = @{ category = 'Nope'; sel_0 = '1'; url_0 = 'https://news.google.com/rss/search?q=space' } }
            @{ Case = 'no category'; Form = @{ sel_0 = '1'; url_0 = 'https://news.google.com/rss/search?q=space' } }
        ) {
            $before = Get-Content "$script:data/feeds.json" -Raw
            (Send-Import ($Form + @{ source = 'kagi'; topic = 'Space' })).StatusCode | Should-Be 400
            Get-Content "$script:data/feeds.json" -Raw | Should-BeString $before
        }

        It 'does nothing when no source is ticked' {
            $before = Get-Content "$script:data/feeds.json" -Raw
            (Send-Import @{ source = 'kagi'; topic = 'Space'; category = 'Mine' }).StatusCode | Should-Be 303
            Get-Content "$script:data/feeds.json" -Raw | Should-BeString $before
        }
    }
}
