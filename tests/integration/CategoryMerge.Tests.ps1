#Requires -Version 7.4
# Feeds page: two categories merged into one, the profiles of the readers, and the summary shown before.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Merging two categories' -Tag 'Integration' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-merge-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        New-Item -ItemType Directory -Path "$script:data/users" -Force | Out-Null
        @('SETUP_COMPLETED=true', 'UI_LANGUAGE=en') | Set-Content "$script:data/.env"
        $script:ui = Start-MosaicUi -DataDir $script:data -Port 18744

        function Get-Url([string]$Name) { "https://$($Name.ToLowerInvariant()).example/rss" }
        function Set-Reader([string]$Name, [string[]]$Categories, [hashtable]$Overrides = @{}, [string[]]$Order = @()) {
            New-Item -ItemType Directory -Path "$script:data/users/$Name" -Force | Out-Null
            @{ name = $Name; email = "$Name@example.com"; enabled = $true; categories = $Categories; feed_overrides = $Overrides; category_order = $Order } |
                ConvertTo-Json -Depth 5 | Set-Content "$script:data/users/$Name/profile.json"
        }
        # "categories | category_order | choice in AI"
        function Get-ReaderText([string]$Name) {
            $p = Get-Content "$script:data/users/$Name/profile.json" -Raw | ConvertFrom-Json
            "$($p.categories -join ',') | $($p.category_order -join ',') | $($p.feed_overrides.AI -join ',')"
        }
        function Get-Category { (Get-Content "$script:data/feeds.json" -Raw | ConvertFrom-Json).categories }
        function Send-Merge([string]$Source, [string]$Target) {
            $script:answer = Invoke-MosaicUi $script:ui -Method POST -Path '/feeds/merge' -Lang 'en' -Form @(@('source', $Source), @('target', $Target))
            $script:toast = [uri]::UnescapeDataString("$($script:answer.Headers.Location)")
        }
        function Get-Summary([string]$Source, [string]$Target) {
            $r = Invoke-MosaicUi $script:ui -Path "/feeds/merge/summary?source=$([uri]::EscapeDataString($Source))&target=$([uri]::EscapeDataString($Target))" -Lang 'en'
            ($r.Content | ConvertFrom-Json).lines -join "`n"
        }
    }
    BeforeEach {
        Remove-Item "$script:data/users/*" -Recurse -Force
        @{ categories = @(
                @{ name = 'AI'; emoji = '🤖'; labels = @{ fr = 'IA' }; feeds = @(@{ name = 'A'; url = (Get-Url 'A') }, @{ name = 'Both'; url = (Get-Url 'Both') }) }
                @{ name = 'AI/Agents'; emoji = '🦾'; feeds = @(@{ name = 'B'; url = (Get-Url 'B'); language = 'fr' }, @{ name = 'Both again'; url = 'http://www.both.example/rss/' }, @{ name = 'C'; url = (Get-Url 'C') }) }
                @{ name = 'Zoo'; emoji = '🦓'; feeds = @() }
            ) } | ConvertTo-Json -Depth 6 | Set-Content "$script:data/feeds.json"
    }
    AfterAll {
        Stop-MosaicUi $script:ui
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'gathers the feeds in the category kept, without the duplicate, and removes the other' {
        Send-Merge 'AI/Agents' 'AI'
        $script:answer.StatusCode | Should-Be 303
        ((Get-Category).name -join ', ') | Should-BeString 'AI, Zoo'
        $ai = (Get-Category)[0]
        ($ai.feeds.name -join ', ') | Should-BeString 'A, Both, B, C'
        "$($ai.emoji) $($ai.labels.fr) $($ai.feeds[2].language)" | Should-BeString '🤖 IA fr'
        $script:toast | Should-MatchString '“AI/Agents” merged into “AI”'
    }

    It 'refuses the same category twice, and one that does not exist' {
        Send-Merge 'AI' 'AI'
        $script:answer.StatusCode | Should-Be 400
        Send-Merge 'Unknown' 'AI'
        $script:answer.StatusCode | Should-Be 400
        (Invoke-MosaicUi $script:ui -Path '/feeds/merge/summary?source=AI&target=Unknown').StatusCode | Should-Be 400
        (Get-Category).Count | Should-Be 3
    }

    It '<Case>' -ForEach @(
        @{ Case = 'follows both: once in the profile'; Categories = 'AI/Agents', 'Zoo', 'AI'; Choice = @{}; Expected = 'AI,Zoo | AI,Zoo | ' }
        @{ Case = 'follows the one kept: receives everything'; Categories = 'Zoo', 'AI'; Choice = @{}; Expected = 'Zoo,AI | Zoo,AI | ' }
        @{ Case = 'follows the one removed: receives everything'; Categories = 'Zoo', 'AI/Agents'; Choice = @{}; Expected = 'Zoo,AI | Zoo,AI | ' }
        @{ Case = 'follows neither: nothing changes'; Categories = , 'Zoo'; Choice = @{}; Expected = 'Zoo | Zoo | ' }
        @{ Case = 'chose feeds in the one removed: keeps this choice, with the address kept'; Categories = , 'AI/Agents'; Choice = @{ 'AI/Agents' = @('http://www.both.example/rss/', 'https://c.example/rss') }
            Expected = 'AI | AI | https://both.example/rss,https://c.example/rss' }
        @{ Case = 'chose feeds in the one kept: keeps this choice'; Categories = , 'AI'; Choice = @{ AI = @('https://a.example/rss') }; Expected = 'AI | AI | https://a.example/rss' }
        @{ Case = 'chose feeds in one, follows the other: receives what they received'; Categories = 'AI', 'AI/Agents'; Choice = @{ 'AI/Agents' = @('https://b.example/rss') }
            Expected = 'AI | AI | https://a.example/rss,https://both.example/rss,https://b.example/rss' }
        @{ Case = 'chose feeds that make the whole: no choice left to keep'; Categories = 'AI', 'AI/Agents'; Choice = @{ 'AI/Agents' = @('https://b.example/rss', 'https://c.example/rss') }; Expected = 'AI | AI | ' }
        @{ Case = 'chose a feed that is gone: does not receive everything'; Categories = 'AI', 'Zoo'; Choice = @{ AI = @('https://gone.example/rss') }; Expected = 'Zoo | Zoo | ' }
    ) {
        Set-Reader 'reader' $Categories $Choice $Categories
        Send-Merge 'AI/Agents' 'AI'
        Get-ReaderText 'reader' | Should-BeString $Expected
    }

    Context 'the summary' {
        It 'counts the feeds and names the readers, without changing anything' {
            Set-Reader 'Ann' 'AI'
            Set-Reader 'Bob' 'AI/Agents'
            Set-Reader 'Cid' 'AI', 'AI/Agents'
            Set-Reader 'Dan' 'AI' @{ AI = @((Get-Url 'A')) }
            Set-Reader 'Eve' 'Zoo'
            $before = Get-Content "$script:data/feeds.json" -Raw
            $text = Get-Summary 'AI/Agents' 'AI'
            $text | Should-MatchString '“AI” will have 4 feeds \(1 duplicate removed\)'
            $text | Should-MatchString 'also receive the feeds of “AI/Agents”: Ann'
            $text | Should-MatchString 'also receive the feeds of “AI”: Bob'
            $text | Should-MatchString 'keep exactly their choice: Dan'
            $text | Should-MatchString 'keep the same feeds: Cid'
            $text | Should-MatchString 'maximum number of articles per category applies once'
            $text | Should-NotMatchString 'Eve'
            Get-Content "$script:data/feeds.json" -Raw | Should-BeString $before
        }

        It 'says when no subscriber follows them' {
            Get-Summary 'Zoo' 'AI' | Should-MatchString 'No subscriber follows these categories'
        }
    }
}
