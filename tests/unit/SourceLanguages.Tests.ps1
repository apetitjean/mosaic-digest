#Requires -Version 7.4
# Source languages chosen by each reader (issue #11): the language of a feed (declared in feeds.json,
# else the RSS <language> element), the LLM's answer for items of unknown language, the filtering
# before and after scoring, and the scoring report.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $repo = Get-RepoRoot
    . (Join-Path $repo 'Mosaic-I18n.ps1')
    $script:Logs = [System.Collections.Generic.List[string]]::new()
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = ''); $script:Logs.Add("$Level $Message") }
    . (Get-ScriptFunction 'Invoke-NewsletterGeneration.ps1' 'Remove-HtmlTags', 'Get-FeedItems', 'ConvertTo-LanguageCode', 'Get-FeedLanguage',
        'Get-SourceLanguageFilter', 'Select-ItemsByLanguage', 'Resolve-DetectedLanguages', 'Build-ArticleIndex', 'Invoke-OllamaScoring',
        'ConvertTo-OptionalBool', 'Get-EffectiveThink', 'Get-EffectiveScoreOffset', 'Resolve-ChosenCategories', 'Save-ScoringReport')
    $script:BaseDir = $repo
    $script:DescMaxLen = 500
    $script:MockAI = [System.Management.Automation.SwitchParameter]::new($false)
    $script:OllamaModelScoring = 'test-model'
    $script:OllamaThinkScoring = $null
    $script:OllamaNumCtxScoring = 0
    $script:ScoreOffset = 0
    $script:DefaultScoreThreshold = 7
    Import-MosaicStrings -BaseDir $repo -Lang 'en'

    function New-Item2([int]$N, [string]$Language = '', [switch]$Video) {
        [pscustomobject]@{ Feed = "Feed $N"; FeedUrl = "https://feed/$N"; Title = "Title $N"; Link = "https://test/$N"; Date = [datetime]'2026-12-19'
            Summary = "Text $N"; IsVideo = [bool]$Video; Language = $Language }
    }
    function Get-Titles($Dict) { @($Dict.Keys | ForEach-Object { @($Dict[$_]) } | ForEach-Object { $_.Title }) }
}

Describe 'ConvertTo-LanguageCode' {
    It '<In> → "<Out>"' -ForEach @(
        @{ In = 'fr'; Out = 'fr' }, @{ In = 'fr-FR'; Out = 'fr' }, @{ In = 'EN-us'; Out = 'en' }, @{ In = 'en_GB'; Out = 'en' }
        @{ In = 'zh-Hans'; Out = 'zh' }, @{ In = ' de '; Out = 'de' }, @{ In = 'fil'; Out = 'fil' }
        @{ In = ''; Out = '' }, @{ In = 'auto'; Out = '' }, @{ In = 'English'; Out = '' }, @{ In = '?'; Out = '' }, @{ In = 'x1'; Out = '' }
    ) {
        ConvertTo-LanguageCode $In | Should-BeString $Out
    }
}

Describe 'Get-FeedLanguage: the language given to the items of a feed' {
    It 'the language declared in feeds.json wins over the RSS element' {
        Get-FeedLanguage -Declared 'de' -FeedLanguage 'en-US' | Should-BeString 'de'
    }

    It '"auto" leaves the language unknown, for detection per item' {
        Get-FeedLanguage -Declared 'auto' -FeedLanguage 'en-US' | Should-BeString ''
    }

    It 'without a declared language, the RSS element' {
        Get-FeedLanguage -Declared '' -FeedLanguage 'fr-FR' | Should-BeString 'fr'
    }

    It 'neither: unknown' {
        Get-FeedLanguage -Declared '' -FeedLanguage '' | Should-BeString ''
    }
}

Describe 'Get-FeedItems: language of each item' {
    BeforeAll {
        $script:Rss = @'
<?xml version="1.0"?>
<rss version="2.0"><channel><title>T</title><language>fr-FR</language>
<item><title>Un</title><link>https://ex.org/1</link><pubDate>{0}</pubDate></item>
</channel></rss>
'@ -f (Get-Date).ToUniversalTime().ToString('r')
        $script:Atom = @'
<?xml version="1.0"?>
<feed xmlns="http://www.w3.org/2005/Atom" xml:lang="ru"><title>T</title>
<entry><title>Odin</title><link href="https://ex.org/2"/><updated>{0}</updated></entry>
</feed>
'@ -f (Get-Date).ToUniversalTime().ToString('o')
        function Invoke-WebRequest { param($Uri, $TimeoutSec, [switch]$UseBasicParsing, $Headers) [pscustomobject]@{ Content = $script:Body } }
    }

    It 'takes the RSS <language> element' {
        $script:Body = $script:Rss
        (Get-FeedItems -Url 'https://ex.org/rss' -FeedName 'F' -HoursBack 24 -MaxItems 5)[0].Language | Should-BeString 'fr'
    }

    It 'takes the xml:lang of an Atom feed' {
        $script:Body = $script:Atom
        (Get-FeedItems -Url 'https://ex.org/atom' -FeedName 'F' -HoursBack 24 -MaxItems 5)[0].Language | Should-BeString 'ru'
    }

    It 'the declared language wins' {
        $script:Body = $script:Rss
        (Get-FeedItems -Url 'https://ex.org/rss' -FeedName 'F' -HoursBack 24 -MaxItems 5 -Language 'de')[0].Language | Should-BeString 'de'
    }

    It '"auto" leaves it unknown' {
        $script:Body = $script:Rss
        (Get-FeedItems -Url 'https://ex.org/rss' -FeedName 'F' -HoursBack 24 -MaxItems 5 -Language 'auto')[0].Language | Should-BeString ''
    }
}

Describe 'Get-SourceLanguageFilter: the choice of the reader' {
    It 'no language chosen: no filter (today''s behaviour)' {
        (Get-SourceLanguageFilter ([pscustomobject]@{ name = 'A' })).Active | Should-BeFalse
        (Get-SourceLanguageFilter ([pscustomobject]@{ name = 'A'; source_languages = @() })).Active | Should-BeFalse
    }

    It 'normalises the codes and keeps unknown items by default' {
        $f = Get-SourceLanguageFilter ([pscustomobject]@{ name = 'A'; source_languages = @('FR', 'ru-RU', 'bad value') })
        $f.Active | Should-BeTrue
        $f.Languages | Should-BeCollection @('fr', 'ru')
        $f.IncludeUnknown | Should-BeTrue
    }

    It 'include_unknown_language = false' {
        (Get-SourceLanguageFilter ([pscustomobject]@{ name = 'A'; source_languages = @('fr'); include_unknown_language = $false })).IncludeUnknown | Should-BeFalse
    }
}

Describe 'Select-ItemsByLanguage' {
    BeforeAll {
        function New-Set {
            $d = [ordered]@{}
            $d['Cat A'] = @((New-Item2 1 'fr'), (New-Item2 2 'de'), (New-Item2 3 ''))
            $d['Cat B'] = @((New-Item2 4 'ru' -Video), (New-Item2 5 'en' -Video), (New-Item2 6 '' -Video))
            $d
        }
        $script:Filter = [pscustomobject]@{ Active = $true; Languages = @('fr', 'ru'); IncludeUnknown = $true }
    }

    Context 'before scoring' {
        BeforeAll { $script:r = Select-ItemsByLanguage -ArticlesByCategory (New-Set) -Filter $script:Filter }

        It 'drops articles and videos of a known language the reader did not choose' {
            Get-Titles $script:r.Articles | Should-BeCollection @('Title 1', 'Title 3', 'Title 4', 'Title 6')
        }

        It 'keeps the unknown ones for the scoring pass' {
            $script:r.UnknownCount | Should-Be 2
        }

        It 'names what it dropped, with the language' {
            @($script:r.Dropped | ForEach-Object { "$($_.Item.Title)=$($_.Language)" }) | Should-BeCollection @('Title 2=de', 'Title 5=en')
        }

        It 'drops a whole category emptied by the filter' {
            $d = [ordered]@{ 'Only DE' = @((New-Item2 7 'de')) }
            (Select-ItemsByLanguage -ArticlesByCategory $d -Filter $script:Filter).Articles.Contains('Only DE') | Should-BeFalse
        }
    }

    Context 'after scoring (-Final)' {
        BeforeAll {
            $script:set = [ordered]@{}
            $script:set['Cat A'] = @((New-Item2 3 ''), (New-Item2 8 ''), (New-Item2 9 ''))
            $script:det = @{ 'https://test/3' = 'ru'; 'https://test/8' = 'en' }
        }

        It 'uses the language given by the model, and keeps the still unknown when the reader wants them' {
            $r = Select-ItemsByLanguage -ArticlesByCategory $script:set -Filter $script:Filter -Detected $script:det -Final
            Get-Titles $r.Articles | Should-BeCollection @('Title 3', 'Title 9')
            @($r.Dropped | ForEach-Object { "$($_.Item.Title)=$($_.Language)" }) | Should-BeCollection @('Title 8=en')
            $r.UnknownCount | Should-Be 1
        }

        It 'drops the still unknown when the reader unchecked them' {
            $f = [pscustomobject]@{ Active = $true; Languages = @('fr', 'ru'); IncludeUnknown = $false }
            $r = Select-ItemsByLanguage -ArticlesByCategory $script:set -Filter $f -Detected $script:det -Final
            Get-Titles $r.Articles | Should-BeCollection @('Title 3')
            @($r.Dropped | ForEach-Object { "$($_.Item.Title)=$($_.Language)" }) | Should-BeCollection @('Title 8=en', 'Title 9=?')
        }

        It 'does not apply the model''s answer to an item whose language was already known' {
            $d = [ordered]@{ 'Cat A' = @((New-Item2 10 'fr')) }
            $r = Select-ItemsByLanguage -ArticlesByCategory $d -Filter $script:Filter -Detected @{ 'https://test/10' = 'en' } -Final
            Get-Titles $r.Articles | Should-BeCollection @('Title 10')
        }
    }

    It 'an inactive filter changes nothing' {
        $r = Select-ItemsByLanguage -ArticlesByCategory (New-Set) -Filter ([pscustomobject]@{ Active = $false; Languages = @(); IncludeUnknown = $false }) -Final
        (Get-Titles $r.Articles).Count | Should-Be 6
    }
}

Describe 'Resolve-DetectedLanguages' {
    It 'maps the short keys to the items, normalises the codes and ignores the rest' {
        $km = [ordered]@{ C01 = 'https://test/1'; C02 = 'https://test/2'; C03 = 'https://test/3' }
        $answer = [pscustomobject]@{ C01 = 'ru'; C02 = 'EN-GB'; C03 = 'English'; C99 = 'fr' }
        $r = Resolve-DetectedLanguages -Answer $answer -KeyMap $km
        $r.Count | Should-Be 2
        $r['https://test/1'] | Should-BeString 'ru'
        $r['https://test/2'] | Should-BeString 'en'
    }

    It 'no answer: nothing' {
        (Resolve-DetectedLanguages -Answer $null -KeyMap ([ordered]@{})).Count | Should-Be 0
    }
}

Describe 'Scoring pass: language of the unknown items' {
    BeforeAll {
        $script:Calls = [System.Collections.Generic.List[string]]::new()
        function Invoke-LLMCall { param([string]$Provider, [string]$Model, [string]$Prompt, [double]$Temperature, [object]$Think, [int]$NumCtx) $script:Calls.Add($Prompt); $script:Answer }
        function New-Scoring {
            $d = [ordered]@{}
            $d['Cat A'] = @((New-Item2 1 'fr'), (New-Item2 2 ''))
            $d
        }
        $script:prof = [pscustomobject]@{ name = 'T'; language = 'en' }
        $script:Answer = '{"scores": {"C01": 8, "C02": 7}, "languages": {"C02": "ru"}}'
    }

    It 'marks only the unknown items and adds the language rule' {
        $script:Calls.Clear()
        $r = Invoke-OllamaScoring -ArticlesByCategory (New-Scoring) -Profile $script:prof -DetectLanguage
        $p = $script:Calls[0]
        $p | Should-MatchString '(?s)TITLE: Title 2\s+LANGUAGE: \?'
        $p | Should-NotMatchString '(?s)TITLE: Title 1\s+LANGUAGE:'
        $p | Should-MatchString '"languages"'
        $p | Should-NotMatchString '\{\{LANGUAGE_RULE\}\}'
        $r.Languages['https://test/2'] | Should-BeString 'ru'
    }

    It 'without detection: no mark, no rule, no answer read' {
        $script:Calls.Clear()
        $r = Invoke-OllamaScoring -ArticlesByCategory (New-Scoring) -Profile $script:prof
        $script:Calls[0] | Should-NotMatchString 'LANGUAGE: \?'
        $script:Calls[0] | Should-NotMatchString '"languages"'
        $r.Languages.Count | Should-Be 0
    }

    It 'a prompt edited before this version (no {{LANGUAGE_RULE}}) still gets the rule' {
        $tmp = Join-Path $TestDrive 'base'
        New-Item -ItemType Directory -Path "$tmp/prompts/en" -Force | Out-Null
        (Get-Content "$script:BaseDir/prompts/en/scoring.txt" -Raw).Replace('{{LANGUAGE_RULE}}', '') | Set-Content "$tmp/prompts/en/scoring.txt"
        $saved = $script:BaseDir; $script:BaseDir = $tmp
        try {
            $script:Calls.Clear()
            $null = Invoke-OllamaScoring -ArticlesByCategory (New-Scoring) -Profile $script:prof -DetectLanguage
        } finally { $script:BaseDir = $saved }
        $script:Calls[0] | Should-MatchString '"languages"'
    }

    It 'every language of the prompts has the placeholder' {
        foreach ($f in Get-ChildItem "$script:BaseDir/prompts/*/scoring.txt") { Get-Content $f -Raw | Should-MatchString '\{\{LANGUAGE_RULE\}\}' }
    }
}

Describe 'Scoring report: items dropped by language' {
    BeforeAll {
        $dir = Join-Path $TestDrive 'u'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $arts = [ordered]@{ 'Cat A' = @((New-Item2 1 'fr')) }
        $dropped = @(
            [pscustomobject]@{ Item = (New-Item2 2 'de'); Category = 'Cat A'; Language = 'de'; Stage = 'before' }
            [pscustomobject]@{ Item = (New-Item2 3 ''); Category = 'Cat A'; Language = '?'; Stage = 'after' })
        Save-ScoringReport -UserPath $dir -Profile ([pscustomobject]@{ name = 'T' }) -UserArticles $arts -Scores @{} -ResumesMap @{} -TopVideos $null `
            -Timestamp 'ts' -LanguageDropped $dropped -UnknownLanguageKept 4
        $script:report = Get-Content (Join-Path $dir 'reports/scoring-ts.md') -Raw
    }

    It 'counts the dropped items by language' {
        $script:report | Should-MatchString '\| \*\*Dropped \(source language\)\*\* \| 2: de 1, unknown 1 \|'
    }

    It 'counts the unknown items kept' {
        $script:report | Should-MatchString '\| \*\*Unknown language, kept\*\* \| 4 \|'
    }

    It 'lists each dropped item' {
        $script:report | Should-MatchString '## Dropped by source language'
        $script:report | Should-MatchString '\[Title 2\]\(https://test/2\) \| Feed 2 \| de \| before scoring'
        $script:report | Should-MatchString '\[Title 3\]\(https://test/3\) \| Feed 3 \| unknown \| after scoring'
    }
}
