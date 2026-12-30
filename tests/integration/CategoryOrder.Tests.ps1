#Requires -Version 7.4
# Page of a subscriber: the order of the categories in their newsletter, shown and saved.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Order of the categories of a subscriber' -Tag 'Integration' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-order-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        New-Item -ItemType Directory -Path "$script:data/users/ann" -Force | Out-Null
        @('SETUP_COMPLETED=true', 'UI_LANGUAGE=en') | Set-Content "$script:data/.env"
        @{ categories = @('AI', 'Zoo & <b>', 'Tech', 'Music') | ForEach-Object { @{ name = $_; emoji = '📁'; feeds = @(@{ name = "Feed $_"; url = "https://$($_.Substring(0, 2).ToLower()).example/rss" }) } } } |
            ConvertTo-Json -Depth 5 | Set-Content "$script:data/feeds.json"
        $script:ui = Start-MosaicUi -DataDir $script:data -Port 18745

        function Set-Ann([string[]]$Categories, $Order) {
            $p = @{ name = 'Ann'; email = 'ann@example.com'; enabled = $true; categories = $Categories }
            if ($null -ne $Order) { $p.category_order = @($Order) }
            $p | ConvertTo-Json -Depth 5 | Set-Content "$script:data/users/ann/profile.json"
        }
        function Get-Ann { Get-Content "$script:data/users/ann/profile.json" -Raw | ConvertFrom-Json }
        # The order shown is the one the form sends
        function Get-Shown {
            $page = (Invoke-MosaicUi $script:ui -Path '/users/ann' -Lang 'en').Content
            ([regex]::Matches($page, 'name="category_order" value="([^"]*)"') | ForEach-Object { [System.Net.WebUtility]::HtmlDecode($_.Groups[1].Value) }) -join ', '
        }
        function Save-Ann([string[]]$Ticked, [string[]]$Order) {
            $form = @(, @('email', 'ann@example.com')) + @($Ticked | ForEach-Object { , @('feeds_selected', "$_||https://$($_.Substring(0, 2).ToLower()).example/rss") }) +
                @($Order | ForEach-Object { , @('category_order', $_) })
            (Invoke-MosaicUi $script:ui -Method POST -Path '/users/ann' -Form $form -Lang 'en').StatusCode | Should-Be 303
        }
    }
    AfterAll {
        Stop-MosaicUi $script:ui
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'shows the order of feeds.json, that of the newsletter, when none was chosen' {
        Set-Ann 'AI', 'Tech'
        Get-Shown | Should-BeString 'AI, Zoo & <b>, Tech, Music'
    }

    It 'shows the order chosen, then the categories followed without a place, then the others' {
        Set-Ann 'AI', 'Tech', 'Music' @('Music', 'Ghost', 'Tech')
        Get-Shown | Should-BeString 'Music, Tech, AI, Zoo & <b>'
    }

    It 'saves the order of the categories followed' {
        Set-Ann 'AI', 'Tech'
        Save-Ann 'AI', 'Tech', 'Zoo & <b>' -Order 'Tech', 'Music', 'Zoo & <b>', 'AI'
        (Get-Ann).category_order | Should-BeCollection @('Tech', 'Zoo & <b>', 'AI')
        Get-Shown | Should-BeString 'Tech, Zoo & <b>, AI, Music'
    }

    It 'ignores an unknown category and a name sent twice' {
        Set-Ann 'AI', 'Tech'
        Save-Ann 'AI', 'Tech' -Order 'Tech', 'Ghost', 'Tech', 'AI'
        (Get-Ann).category_order | Should-BeCollection @('Tech', 'AI')
    }

    It 'saves no order when it is the one of feeds.json' {
        Set-Ann 'AI', 'Tech' @('Tech', 'AI')
        Save-Ann 'AI', 'Tech' -Order 'AI', 'Zoo & <b>', 'Tech', 'Music'
        (Get-Ann).category_order | Should-BeNull
    }

    It 'keeps the order chosen when the form does not send one' {
        Set-Ann 'AI', 'Tech' @('Tech', 'AI')
        Save-Ann 'AI', 'Tech' -Order @()
        (Get-Ann).category_order | Should-BeCollection @('Tech', 'AI')
    }
}
