#Requires -Version 7.4
# Item selection after scoring (videos, duplicates, categories), without network access.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    . (Get-ScriptFunction 'Invoke-NewsletterGeneration.ps1' 'Select-TopVideos', 'ConvertTo-NormalizedUrl', 'Merge-DuplicateItems', 'Set-ChosenCategories', 'Resolve-ChosenCategories')

    function New-Video([string]$Id, [int]$DaysAgo) {
        [pscustomobject]@{ Link = "https://www.youtube.com/watch?v=$Id"; Title = "Video $Id"; Date = (Get-Date).AddDays(-$DaysAgo); IsVideo = $true }
    }
    function Get-VideoId($Videos) { @($Videos | ForEach-Object { $_.Link -replace '.*v=' }) }
    function New-TestItem([string]$Link, [string]$Title = 'T') { [pscustomobject]@{ Link = $Link; Title = $Title; Date = Get-Date } }
}

Describe 'Select-TopVideos (issue #5)' {
    BeforeAll {
        $script:vids = [ordered]@{ Tech = @((New-Video 'a' 1), (New-Video 'b' 2), (New-Video 'c' 3)); Science = @((New-Video 'd' 1)) }
        $script:scores = @{ 'https://www.youtube.com/watch?v=a' = 4; 'https://www.youtube.com/watch?v=b' = 8; 'https://www.youtube.com/watch?v=c' = 7; 'https://www.youtube.com/watch?v=d' = 3 }
    }

    Context 'threshold 7' {
        BeforeAll {
            $script:r = Select-TopVideos -VideosByCategory $script:vids -Scores $script:scores -MaxPerCat 3 -Threshold 7
        }

        It 'leaves out a video below the threshold' {
            Get-VideoId $script:r.Tech | Should-NotContainCollection 'a'
        }

        It 'keeps the videos at or above the threshold, best score first' {
            Get-VideoId $script:r.Tech | Should-BeCollection @('b', 'c')
        }

        It 'drops a category with no video above the threshold' {
            $script:r.Contains('Science') | Should-BeFalse
        }
    }

    It 'still applies MaxPerCat' {
        $r = Select-TopVideos -VideosByCategory $script:vids -Scores $script:scores -MaxPerCat 1 -Threshold 7
        @($r.Tech).Count | Should-Be 1
    }

    It 'leaves out a video the model did not score' {
        $r = Select-TopVideos -VideosByCategory $script:vids -Scores @{ 'https://www.youtube.com/watch?v=x' = 9 } -MaxPerCat 3 -Threshold 7
        $r.Count | Should-Be 0
    }

    Context 'scoring failed' {
        BeforeAll {
            $script:r = Select-TopVideos -VideosByCategory $script:vids -Scores $null -MaxPerCat 2 -Threshold 7
        }

        It 'keeps the most recent videos' {
            Get-VideoId $script:r.Tech | Should-BeCollection @('a', 'b')
        }

        It 'keeps the videos of every category' {
            $script:r.Contains('Science') | Should-BeTrue
        }
    }

    It 'honours a lower threshold (profile setting)' {
        $r = Select-TopVideos -VideosByCategory $script:vids -Scores $script:scores -MaxPerCat 3 -Threshold 3
        @($r.Science).Count | Should-Be 1
    }
}

Describe 'ConvertTo-NormalizedUrl (issue #6)' {
    It 'ignores the scheme, www, the trailing slash and the fragment' {
        ConvertTo-NormalizedUrl 'https://www.Example.com/a/b/#x' | Should-BeString (ConvertTo-NormalizedUrl 'http://example.com/a/b')
    }

    It 'removes the tracking parameters and keeps the others' {
        ConvertTo-NormalizedUrl 'https://ex.com/p?id=3&utm_source=rss&fbclid=z' | Should-BeString 'ex.com/p?id=3'
    }

    It 'keeps the case of the path' {
        ConvertTo-NormalizedUrl 'https://ex.com/A' | Should-NotBeString (ConvertTo-NormalizedUrl 'https://ex.com/a') -CaseSensitive
    }

    It 'gives the same id for a YouTube watch link, short link and Short' {
        $ids = 'https://www.youtube.com/watch?v=abcdefghijk&t=3', 'https://youtu.be/abcdefghijk', 'https://www.youtube.com/shorts/abcdefghijk' |
            ForEach-Object { ConvertTo-NormalizedUrl $_ } | Select-Object -Unique
        @($ids).Count | Should-Be 1
    }

    It 'returns an empty string for an empty URL' {
        ConvertTo-NormalizedUrl '' | Should-BeEmptyString
    }
}

Describe 'Merge-DuplicateItems' {
    BeforeAll {
        $script:in = [ordered]@{
            Tech    = @((New-TestItem 'https://ex.com/co2?utm_source=x' 'CO2'), (New-TestItem 'https://ex.com/only-tech'))
            Science = @((New-TestItem 'https://www.ex.com/co2/' 'CO2'), (New-TestItem 'https://ex.com/only-science'))
            Empty   = @()
        }
        $script:m = Merge-DuplicateItems -ArticlesByCategory $script:in
        $script:co2 = @($script:m.Articles.Tech)[0]
    }

    It 'merges one duplicate' {
        $script:m.Merged | Should-Be 1
    }

    It 'keeps it in its first category' {
        @($script:m.Articles.Tech | Where-Object Title -eq 'CO2').Count | Should-Be 1
    }

    It 'removes it from the second' {
        @($script:m.Articles.Science | Where-Object Title -eq 'CO2').Count | Should-Be 0
    }

    It 'lists the candidates in the reader''s order' {
        @($script:co2.Candidates) | Should-BeCollection @('Tech', 'Science')
    }

    It 'gives a single-category item one candidate' {
        @(@($script:m.Articles.Science)[0].Candidates).Count | Should-Be 1
    }

    It 'keeps the first URL as the identity key' {
        $script:co2.Link | Should-BeString 'https://ex.com/co2?utm_source=x'
    }

    It 'does not modify the source objects' {
        $script:in.Tech[0].PSObject.Properties['Candidates'] | Should-BeNull
    }

    It 'keeps every category, even empty' {
        @($script:m.Articles.Keys) | Should-BeCollection @('Tech', 'Science', 'Empty')
    }

    It 'is harmless for a duplicate feed within one category' {
        $same = Merge-DuplicateItems -ArticlesByCategory ([ordered]@{ A = @((New-TestItem 'https://ex.com/x'), (New-TestItem 'https://ex.com/x')) })
        @($same.Articles.A).Count | Should-Be 1
        @(@($same.Articles.A)[0].Candidates) | Should-BeCollection @('A')
    }
}

Describe 'Resolve-ChosenCategories / Set-ChosenCategories' {
    BeforeAll {
        $in = [ordered]@{
            Tech    = @((New-TestItem 'https://ex.com/co2?utm_source=x' 'CO2'), (New-TestItem 'https://ex.com/only-tech'))
            Science = @((New-TestItem 'https://www.ex.com/co2/' 'CO2'), (New-TestItem 'https://ex.com/only-science'))
            Empty   = @()
        }
        $script:articles = (Merge-DuplicateItems -ArticlesByCategory $in).Articles
        $script:keyMap = [ordered]@{ C01 = 'https://ex.com/co2?utm_source=x'; C02 = 'https://ex.com/only-tech'; C03 = 'https://ex.com/only-science' }
        $script:labels = @{ Tech = 'Tech'; Science = 'Sciences'; Empty = 'Vide' }
        $ans = '{ "C01": "sciences", "C02": "Science", "C99": "Tech" }' | ConvertFrom-Json
        $script:chosen = Resolve-ChosenCategories -Answer $ans -KeyMap $script:keyMap -ArticlesByCategory $script:articles -Labels $script:labels
    }

    It 'maps a label answer to the category name, case ignored' {
        $script:chosen['https://ex.com/co2?utm_source=x'] | Should-BeString 'Science'
    }

    It 'does not move single-category items' {
        $script:chosen.ContainsKey('https://ex.com/only-tech') | Should-BeFalse
    }

    It 'ignores unknown keys' {
        $script:chosen.Count | Should-Be 1
    }

    It 'refuses a category outside the candidates' {
        $bad = Resolve-ChosenCategories -Answer ('{ "C01": "Robotics" }' | ConvertFrom-Json) -KeyMap $script:keyMap -ArticlesByCategory $script:articles -Labels $script:labels
        $bad.Count | Should-Be 0
    }

    It 'chooses nothing without an answer' {
        (Resolve-ChosenCategories -Answer $null -KeyMap $script:keyMap -ArticlesByCategory $script:articles).Count | Should-Be 0
    }

    Context 'Set-ChosenCategories' {
        BeforeAll {
            $script:moved = Set-ChosenCategories -ArticlesByCategory $script:articles -Chosen $script:chosen
        }

        It 'moves the item to the chosen category' {
            @($script:moved.Science | Where-Object Title -eq 'CO2').Count | Should-Be 1
            @($script:moved.Tech | Where-Object Title -eq 'CO2').Count | Should-Be 0
        }

        It 'keeps the category order and drops the empty categories' {
            @($script:moved.Keys) | Should-BeCollection @('Tech', 'Science')
        }

        It 'leaves the item in its first candidate on an invalid choice' {
            $stay = Set-ChosenCategories -ArticlesByCategory $script:articles -Chosen @{ 'https://ex.com/co2?utm_source=x' = 'Robotics' }
            @($stay.Tech | Where-Object Title -eq 'CO2').Count | Should-Be 1
        }
    }
}
