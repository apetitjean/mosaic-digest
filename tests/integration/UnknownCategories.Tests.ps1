#Requires -Version 7.4
# Readers whose categories are not in feeds.json (issue #1): what the dashboard and the reader page
# show, and deleting a category on the Feeds page, against the real server (uvicorn).

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Categories missing from feeds.json' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $repo = Get-RepoRoot
        $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-unknown-cats-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        foreach ($u in 'carol', 'dave', 'erin', 'fred') { New-Item -ItemType Directory -Path "$script:data/users/$u" -Force | Out-Null }
        Copy-Item "$repo/prompts" $script:data -Recurse
        Copy-Item "$repo/feeds.example.json" "$script:data/feeds.json"
        Copy-Item "$repo/.env.example" "$script:data/.env"
        function Set-Profile([string]$Dir, [hashtable]$Profile) { $Profile | ConvertTo-Json -Depth 5 | Set-Content "$script:data/users/$Dir/profile.json" }
        function Get-Profile([string]$Dir) { Get-Content "$script:data/users/$Dir/profile.json" -Raw | ConvertFrom-Json }
        Set-Profile 'carol' @{ name = 'Carol'; email = 'carol@example.com'; enabled = $true; categories = @('Science', 'Ghost') }
        Set-Profile 'dave' @{ name = 'Dave'; email = 'dave@example.com'; enabled = $true; categories = @('Ghost', 'Old one') }
        Set-Profile 'erin' @{ name = 'Erin'; email = 'erin@example.com'; enabled = $true; categories = @('Science', 'Space')
            category_order = @('Space', 'Science'); feed_overrides = @{ Space = @('https://www.nasa.gov/news-release/feed/') } }
        Set-Profile 'fred' @{ name = 'Fred'; email = 'fred@example.com'; enabled = $true; categories = @('Tech') }

        $script:ui = Start-MosaicUi -DataDir $script:data -Port 18570 -Username 'cats' -Password 'cats-test'
        function Get-Page([string]$Path) { (Invoke-MosaicUi $script:ui -Path $Path -Lang 'en').Content }
        function Send-Form([string]$Path, $Form) { Invoke-MosaicUi $script:ui -Method POST -Path $Path -Form $Form -Lang 'en' }
        # Row of one reader on the dashboard
        function Get-DashboardRow([string]$Dir) {
            $page = Get-Page '/'
            [regex]::Matches($page, '(?s)<tr\b.*?</tr>').Value | Where-Object { $_ -match "href=`"/users/$Dir`"" } | Select-Object -First 1
        }
    }
    AfterAll {
        Stop-MosaicUi $script:ui
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context 'dashboard' {
        It 'strikes through an unknown category, with a badge' {
            $row = Get-DashboardRow 'carol'
            $row | Should-MatchString '<s>Ghost</s>'
            $row | Should-MatchString 'unknown category'
            $row | Should-MatchString 'Science'
            $row | Should-NotMatchString 'No known category'
        }

        It 'says when none of the categories exists: nothing to send' {
            $row = Get-DashboardRow 'dave'
            $row | Should-MatchString 'No known category: nothing to send'
            $row | Should-MatchString '<s>Old one</s>'
        }

        It 'shows nothing special when every category exists' {
            $row = Get-DashboardRow 'fred'
            $row | Should-NotMatchString 'unknown category'
            $row | Should-NotMatchString '<s>'
        }
    }

    Context 'reader page' {
        It 'names the categories that no longer exist, and says saving removes them' {
            $page = Get-Page '/users/carol'
            $page | Should-MatchString 'These categories no longer exist in the feed list: Ghost\.'
            $page | Should-MatchString 'saving this profile removes them'
        }

        It 'has no notice when every category exists' {
            Get-Page '/users/fred' | Should-NotMatchString 'no longer exist in the feed list'
        }

        It 'removes them when the page is saved' {
            $r = Send-Form '/users/carol' @(@('email', 'carol@example.com'), @('feeds_selected', 'Science||https://www.sciencedaily.com/rss/top/science.xml'))
            $r.StatusCode | Should-Be 303
            @((Get-Profile 'carol').categories) | Should-BeCollection @('Science')
            Get-Page '/users/carol' | Should-NotMatchString 'no longer exist in the feed list'
        }
    }

    Context 'deleting a category' {
        It 'says in the confirmation how many readers use it' {
            $page = Get-Page '/feeds'
            $page | Should-MatchString 'Delete the category “Space” and its 6 feeds\? It is used by 1 reader, it will be removed from their profile\.'
            $page | Should-MatchString 'Delete the category “Video Games” and its 6 feeds\?"'
        }

        Context 'a category in use' {
            BeforeAll {
                $script:r = Send-Form '/feeds/category/Space/delete' @()
                $script:erin = Get-Profile 'erin'
            }

            It 'removes it from feeds.json' {
                $script:r.StatusCode | Should-Be 303
                @((Get-Content "$script:data/feeds.json" -Raw | ConvertFrom-Json).categories.name) | Should-NotContainCollection 'Space'
            }

            It 'removes it from the categories of the readers' {
                @($script:erin.categories) | Should-BeCollection @('Science')
            }

            It 'removes it from their category order and feed choices' {
                @($script:erin.category_order) | Should-BeCollection @('Science')
                $script:erin.feed_overrides.PSObject.Properties.Name | Should-NotContainCollection 'Space'
            }

            It 'says how many readers were updated' {
                [uri]::UnescapeDataString($script:r.Location) | Should-MatchString 'removed from 1 reader profile'
            }

            It 'leaves the other readers untouched' {
                @((Get-Profile 'fred').categories) | Should-BeCollection @('Tech')
                @((Get-Profile 'dave').categories) | Should-BeCollection @('Ghost', 'Old one')
            }
        }

        It 'changes no profile for a category nobody uses' {
            $before = Get-Content "$script:data/users/fred/profile.json" -Raw
            $r = Send-Form '/feeds/category/Video%20Games/delete' @()
            $r.StatusCode | Should-Be 303
            [uri]::UnescapeDataString($r.Location) | Should-NotMatchString 'reader profile'
            Get-Content "$script:data/users/fred/profile.json" -Raw | Should-BeString $before -CaseSensitive
        }
    }
}
