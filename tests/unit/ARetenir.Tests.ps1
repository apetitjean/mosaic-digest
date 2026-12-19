#Requires -Version 7.4
# Highlights selection (Get-ARetenirArticles of Invoke-NewsletterGeneration.ps1), without network access.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    . (Get-ScriptFunction 'Invoke-NewsletterGeneration.ps1' 'Get-ARetenirArticles')

    # Seven articles scored 10 down to 4, one per category, and a video scored 10
    $script:arts = [ordered]@{}; $script:scores = @{}
    for ($i = 1; $i -le 7; $i++) {
        $link = "https://example.test/a$i"
        $script:arts["Cat$i"] = @([pscustomobject]@{ Link = $link; Title = "Article $i" })
        $script:scores[$link] = 10 - $i + 1
    }
    $video = 'https://www.youtube.com/watch?v=x'
    $script:arts['Videos'] = @([pscustomobject]@{ Link = $video; Title = 'Video' })
    $script:scores[$video] = 10
}

Describe 'Get-ARetenirArticles' {
    Context 'default' {
        BeforeAll {
            $script:r = @(Get-ARetenirArticles -FilteredArticles $script:arts -Scores $script:scores)
        }

        It 'keeps 3 articles' {
            $script:r.Count | Should-Be 3
        }

        It 'keeps the best 3, from highest to lowest score' {
            @($script:r.Score) | Should-BeCollection @(10, 9, 8)
        }

        It 'leaves out the YouTube videos' {
            @($script:r | Where-Object { $_.Key -match 'youtube' }).Count | Should-Be 0
        }
    }

    It '-Max <Max>: <Expected> article(s)' -ForEach @(
        @{ Max = 5; Expected = 4 }   # only 10, 9, 8 and 7 reach the threshold of 7
        @{ Max = 2; Expected = 2 }
        @{ Max = 0; Expected = 1 }   # at least one
    ) {
        @(Get-ARetenirArticles -FilteredArticles $script:arts -Scores $script:scores -Max $Max).Count | Should-Be $Expected
    }

    It 'returns an empty list when no article reaches 7' {
        $one = [ordered]@{ A = @([pscustomobject]@{ Link = 'l'; Title = 't' }) }
        @(Get-ARetenirArticles -FilteredArticles $one -Scores @{ l = 5 }).Count | Should-Be 0
    }
}
