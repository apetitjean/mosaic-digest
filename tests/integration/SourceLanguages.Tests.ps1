#Requires -Version 7.4
# Source languages through the interface (issue #11): the language of each feed (Feeds page, read from
# the RSS <language> element when a feed is detected) and the choice of each reader (reader page).

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Source languages in the interface (issue #11)' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $repo = Get-RepoRoot
        $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-srclang-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        New-Item -ItemType Directory -Path "$script:data/users/ivan" -Force | Out-Null
        Copy-Item "$repo/prompts" $script:data -Recurse
        Copy-Item "$repo/.env.example" "$script:data/.env"
        @{ categories = @(
            @{ name = 'Science'; emoji = '🔬'; feeds = @(
                @{ name = 'Spektrum'; url = 'https://example.org/de.xml'; language = 'de' }
                @{ name = 'Plain'; url = 'https://example.org/plain.xml' }
                @{ name = 'NHK'; url = 'https://example.org/ja.xml'; language = 'ja' }) }) } | ConvertTo-Json -Depth 6 | Set-Content "$script:data/feeds.json"
        @{ name = 'Ivan'; email = 'ivan@example.com'; enabled = $true; language = 'ru'; categories = @('Science') } | ConvertTo-Json | Set-Content "$script:data/users/ivan/profile.json"

        $script:mock = Start-MockLlmServer -Port 18611
        $now = (Get-Date).ToUniversalTime().ToString('r')
        $script:mock.Routes['/fr.xml'] = "<?xml version=`"1.0`" encoding=`"utf-8`"?><rss version=`"2.0`"><channel><title>Le Flux</title><link>https://example.org</link><description>d</description><language>fr-FR</language><item><title>Un</title><link>https://example.org/1</link><pubDate>$now</pubDate></item></channel></rss>"
        $script:ui = Start-MosaicUi -DataDir $script:data -Port 18610 -Username 'lang' -Password 'lang-test'

        function Get-TestFeedList { (Get-Content "$script:data/feeds.json" -Raw | ConvertFrom-Json).categories[0].feeds }
        function Get-Profile { Get-Content "$script:data/users/ivan/profile.json" -Raw | ConvertFrom-Json }
        function Save-Reader([object[]]$Extra) {
            $form = @(@('email', 'ivan@example.com'), @('enabled', 'on'), @('language', 'ru'), @('feeds_selected', 'Science||https://example.org/de.xml')) + $Extra
            Invoke-MosaicUi $script:ui -Method POST -Path '/users/ivan' -Lang 'en' -Form $form
        }
    }
    AfterAll {
        Stop-MosaicUi $script:ui
        Stop-MockLlmServer $script:mock
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context 'Feeds page' {
        It 'gives the language of each feed to the window that changes it' {
            $page = (Invoke-MosaicUi $script:ui -Path '/feeds' -Lang 'en').Content
            $page | Should-MatchString 'data-url="https://example\.org/de\.xml"\s+data-language="de"'
            $page | Should-MatchString '<option value="de">'
            $page | Should-MatchString '<option value="auto">Detect per item \(AI\)</option>'
        }

        It 'changes the language of a feed' {
            $r = Invoke-MosaicUi $script:ui -Method POST -Path '/feeds/category/Science/feed/language' -Lang 'en' -Form @(@('feed_url', 'https://example.org/plain.xml'), @('language', 'auto'))
            $r.StatusCode | Should-Be 303
            (Get-TestFeedList | Where-Object name -eq 'Plain').language | Should-BeString 'auto'
        }

        It 'an empty value removes it (the RSS element is used)' {
            $null = Invoke-MosaicUi $script:ui -Method POST -Path '/feeds/category/Science/feed/language' -Lang 'en' -Form @(@('feed_url', 'https://example.org/plain.xml'), @('language', ''))
            (Get-TestFeedList | Where-Object name -eq 'Plain').PSObject.Properties.Name | Should-NotContainCollection 'language'
        }

        It 'refuses a value that is not a language code' {
            $null = Invoke-MosaicUi $script:ui -Method POST -Path '/feeds/category/Science/feed/language' -Lang 'en' -Form @(@('feed_url', 'https://example.org/de.xml'), @('language', '<b>x</b>'))
            (Get-TestFeedList | Where-Object name -eq 'Spektrum').language | Should-BeString 'de'
        }

        It 'stores the language of a new feed (region removed)' {
            $null = Invoke-MosaicUi $script:ui -Method POST -Path '/feeds/category/Science/feed' -Lang 'en' -Form @(@('feed_name', 'Le Monde'), @('feed_url', 'https://example.org/lemonde.xml'), @('feed_language', 'fr-FR'))
            (Get-TestFeedList | Where-Object name -eq 'Le Monde').language | Should-BeString 'fr'
        }

        It 'a new feed without a language has no language key' {
            $null = Invoke-MosaicUi $script:ui -Method POST -Path '/feeds/category/Science/feed' -Lang 'en' -Form @(@('feed_name', 'Bare'), @('feed_url', 'https://example.org/bare.xml'), @('feed_language', ''))
            (Get-TestFeedList | Where-Object name -eq 'Bare').PSObject.Properties.Name | Should-NotContainCollection 'language'
        }

        It 'detection returns the language of the RSS feed, to pre-fill the form' {
            $d = (Invoke-MosaicUi $script:ui -Method POST -Path '/feeds/detect' -Lang 'en' -Json @{ url = "$($script:mock.Url)/fr.xml" }).Content | ConvertFrom-Json
            $d.ok | Should-BeTrue
            $d.feeds[0].language | Should-BeString 'fr'
        }

        It 'the test of a feed returns it too' {
            $d = (Invoke-MosaicUi $script:ui -Method POST -Path '/feeds/test' -Lang 'en' -Json @{ url = "$($script:mock.Url)/fr.xml" }).Content | ConvertFrom-Json
            $d.language | Should-BeString 'fr'
        }

        It 'the test asks for the feed as the newsletter does: a site answers both alike' {
            . "$(Get-RepoRoot)/lib/Mosaic.Feeds.ps1"
            $script:mock.Requests | Where-Object Path -eq '/fr.xml' | ForEach-Object UserAgent | Sort-Object -Unique | Should-BeString $script:FeedUserAgent
        }
    }

    Context 'reader page' {
        It 'offers the newsletter languages and those of the feeds, none checked by default' {
            $page = (Invoke-MosaicUi $script:ui -Path '/users/ivan' -Lang 'en').Content
            $page | Should-MatchString 'name="source_languages" value="ru"'
            $page | Should-MatchString 'name="source_languages" value="ja"'
            $page | Should-NotMatchString 'name="source_languages" value="[a-z]+"[^>]*checked'
        }

        It 'unknown-language items are included by default' {
            (Invoke-MosaicUi $script:ui -Path '/users/ivan' -Lang 'en').Content | Should-MatchString '(?s)name="include_unknown_language"[^>]*checked'
        }

        It 'saves the chosen languages and the unknown-language box' {
            $r = Save-Reader @(@('source_languages_field', '1'), @('source_languages', 'fr'), @('source_languages', 'ru'), @('source_languages', 'not a code'))
            $r.StatusCode | Should-Be 303
            $p = Get-Profile
            @($p.source_languages) | Should-BeCollection @('fr', 'ru')
            $p.include_unknown_language | Should-BeFalse
        }

        It 'shows the saved choice' {
            $page = (Invoke-MosaicUi $script:ui -Path '/users/ivan' -Lang 'en').Content
            $page | Should-MatchString 'name="source_languages" value="ru"[^>]*checked'
            $page | Should-NotMatchString '(?s)name="include_unknown_language"[^>]*checked'
        }

        It 'a form without the fields (script, older page) keeps the choice' {
            $null = Save-Reader @()
            $p = Get-Profile
            @($p.source_languages) | Should-BeCollection @('fr', 'ru')
            $p.include_unknown_language | Should-BeFalse
        }

        It 'no language checked: every language again' {
            $null = Save-Reader @(@('source_languages_field', '1'), @('include_unknown_language', 'on'))
            $p = Get-Profile
            @($p.source_languages).Count | Should-Be 0
            $p.include_unknown_language | Should-BeTrue
        }

        It 'is translated in French' {
            (Invoke-MosaicUi $script:ui -Path '/users/ivan' -Lang 'fr').Content | Should-MatchString 'Langues des sources'
        }
    }
}
