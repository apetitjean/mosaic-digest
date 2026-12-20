#Requires -Version 7.4
# Weather units on the reader page (issue #4), against the real server (uvicorn).

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Weather units of a reader' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $repo = Get-RepoRoot
        $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-weather-units-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        New-Item -ItemType Directory -Path "$script:data/users/gina" -Force | Out-Null
        Copy-Item "$repo/prompts" $script:data -Recurse
        Copy-Item "$repo/feeds.example.json" "$script:data/feeds.json"
        Copy-Item "$repo/.env.example" "$script:data/.env"
        @{ name = 'Gina'; email = 'gina@example.com'; enabled = $true; categories = @('Science'); weather_enabled = $true; weather_city = 'Boston'; weather_country_code = 'US' } |
            ConvertTo-Json | Set-Content "$script:data/users/gina/profile.json"
        $script:ui = Start-MosaicUi -DataDir $script:data -Port 18580 -Username 'units' -Password 'units-test'
        function Get-Profile { Get-Content "$script:data/users/gina/profile.json" -Raw | ConvertFrom-Json }
        function Save-TestUnitSetting([string]$Units) {
            Invoke-MosaicUi $script:ui -Method POST -Path '/users/gina' -Lang 'en' -Form @(@('email', 'gina@example.com'),
                @('feeds_selected', 'Science||https://www.sciencedaily.com/rss/top/science.xml'), @('weather_enabled', 'on'),
                @('weather_city', 'Boston'), @('weather_country_code', 'US'), @('weather_units', $Units))
        }
    }
    AfterAll {
        Stop-MosaicUi $script:ui
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'offers automatic, metric and imperial next to the town, automatic by default' {
        $page = (Invoke-MosaicUi $script:ui -Path '/users/gina' -Lang 'en').Content
        $page | Should-MatchString '(?s)name="weather_country_code".*<select name="weather_units"'
        $page | Should-MatchString '<option value="auto" selected>Automatic \(from the country\)</option>'
        $page | Should-MatchString '<option value="metric"\s*>Metric \(°C, km/h, mm\)</option>'
        $page | Should-MatchString '<option value="imperial"\s*>Imperial \(°F, mph, in\)</option>'
    }

    It 'is translated in French' {
        (Invoke-MosaicUi $script:ui -Path '/users/gina' -Lang 'fr').Content | Should-MatchString 'Impériales \(°F, mph, in\)'
    }

    It 'saves the chosen units' {
        (Save-TestUnitSetting 'imperial').StatusCode | Should-Be 303
        (Get-Profile).weather_units | Should-BeString 'imperial'
        (Invoke-MosaicUi $script:ui -Path '/users/gina' -Lang 'en').Content | Should-MatchString '<option value="imperial" selected>'
    }

    It 'stores automatic for an unknown value' {
        $null = Save-TestUnitSetting 'kelvin'
        (Get-Profile).weather_units | Should-BeString 'auto'
    }
}
