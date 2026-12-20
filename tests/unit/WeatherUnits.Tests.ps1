#Requires -Version 7.4
# Units of the weather block (issue #4): metric or imperial, from the profile or the country;
# Open-Meteo values and alert thresholds stay metric, only the display is converted. No network.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot
    . "$script:repo/Mosaic-I18n.ps1"
    . "$(Get-RepoRoot)/lib/Mosaic.Render.ps1"
    . (Get-ScriptFunction 'Invoke-NewsletterGeneration.ps1' 'Get-WeatherUnits', 'Format-WeatherValue', 'Get-WeatherRisks', 'Build-DailyInfoHtml')
    Import-MosaicStrings -BaseDir $script:repo -Lang 'en'
    function New-Weather([double]$Min = 12.3, [double]$Max = 18.1, [double]$Wind = 25.2, [double]$Precip = 3.1, [int]$Code = 1, [double]$Uv = 3) {
        [pscustomobject]@{ TempMin = $Min; TempMax = $Max; WindMax = $Wind; PrecipSum = $Precip; WeatherCode = $Code; UvIndex = $Uv
            WeatherEmoji = '🌤️'; WeatherLabel = 'Mainly clear'; Sunrise = '2026-12-19T08:40'; Sunset = '2026-12-19T16:58' }
    }
}

Describe 'Get-WeatherUnits (issue #4)' {
    It '<Case>' -ForEach @(
        @{ Case = 'imperial by default in the United States'; Profile = @{ weather_country_code = 'US' }; Expected = 'imperial' }
        @{ Case = 'imperial by default in Liberia and Myanmar (LR)'; Profile = @{ weather_country_code = 'lr' }; Expected = 'imperial' }
        @{ Case = 'imperial by default in Liberia and Myanmar (MM)'; Profile = @{ weather_country_code = 'MM' }; Expected = 'imperial' }
        @{ Case = 'metric by default elsewhere (GB)'; Profile = @{ weather_country_code = 'GB' }; Expected = 'metric' }
        @{ Case = 'metric without a country'; Profile = @{}; Expected = 'metric' }
        @{ Case = 'the setting wins over the country (metric in the US)'; Profile = @{ weather_country_code = 'US'; weather_units = 'metric' }; Expected = 'metric' }
        @{ Case = 'the setting wins over the country (imperial in France)'; Profile = @{ weather_country_code = 'FR'; weather_units = 'imperial' }; Expected = 'imperial' }
        @{ Case = 'auto follows the country'; Profile = @{ weather_country_code = 'US'; weather_units = 'auto' }; Expected = 'imperial' }
        @{ Case = 'an unknown value follows the country'; Profile = @{ weather_country_code = 'FR'; weather_units = 'kelvin' }; Expected = 'metric' }
    ) {
        Get-WeatherUnits ([pscustomobject]$Profile) | Should-BeString $Expected -CaseSensitive
    }
}

Describe 'Format-WeatherValue (issue #4)' {
    It '<Kind> <Value> in <Units>: <Expected>' -ForEach @(
        @{ Kind = 'temp'; Value = 18.1; Units = 'metric'; Expected = '18.1°C' }
        @{ Kind = 'temp'; Value = 18.1; Units = 'imperial'; Expected = '65°F' }
        @{ Kind = 'temp'; Value = -5; Units = 'imperial'; Expected = '23°F' }
        @{ Kind = 'temp'; Value = 0; Units = 'imperial'; Expected = '32°F' }
        @{ Kind = 'wind'; Value = 25.2; Units = 'metric'; Expected = '25.2 km/h' }
        @{ Kind = 'wind'; Value = 80; Units = 'imperial'; Expected = '50 mph' }
        @{ Kind = 'precip'; Value = 3.1; Units = 'metric'; Expected = '3.1 mm' }
        @{ Kind = 'precip'; Value = 30; Units = 'imperial'; Expected = '1.18 in' }
    ) {
        Format-WeatherValue -Kind $Kind -Value $Value -Units $Units | Should-BeString $Expected -CaseSensitive
    }

    It 'gives the temperature without unit for the low end of a range' {
        Format-WeatherValue -Kind 'temp' -Value 12.3 -Units 'imperial' -NoUnit | Should-BeString '54°' -CaseSensitive
    }
}

Describe 'Get-WeatherRisks with units (issue #4)' {
    It 'keeps the metric thresholds and shows the reader units' {
        $risks = Get-WeatherRisks -Weather (New-Weather -Max 37.8 -Wind 85 -Precip 30) -Units 'imperial'
        $risks | Should-ContainCollection '🌡️ Heatwave (max 100°F)'
        $risks | Should-ContainCollection '💨 Violent wind (53 mph)'
        $risks | Should-ContainCollection '🌧️ Heavy precipitation (1.18 in)'
    }

    It 'is unchanged in metric' {
        $risks = Get-WeatherRisks -Weather (New-Weather -Min -6 -Wind 55) -Units 'metric'
        $risks | Should-BeCollection @('🥶 Severe cold (min -6°C)', '💨 Strong wind (55 km/h)')
    }

    It 'gives no alert below the thresholds, whatever the units' {
        Get-WeatherRisks -Weather (New-Weather) -Units 'imperial' | Should-BeCollection @()
    }
}

Describe 'Build-DailyInfoHtml with units (issue #4)' {
    It 'shows °F, mph and inches for an imperial reader' {
        $html = (Build-DailyInfoHtml -CityDisplay 'Boston' -Weather (New-Weather) -Risks @() -ShowEphemeris $false -ShowNameday $false -Units 'imperial').BodyHtml
        $html | Should-MatchString '54° / 65°F'
        $html | Should-MatchString '16 mph'
        $html | Should-MatchString '0.12 in'
        $html | Should-NotMatchString 'km/h|°C|\bmm\b'
    }

    It 'stays metric by default' {
        $html = (Build-DailyInfoHtml -CityDisplay 'Paris' -Weather (New-Weather) -Risks @() -ShowEphemeris $false -ShowNameday $false).BodyHtml
        $html | Should-MatchString '12\.3° / 18\.1°C'
        $html | Should-MatchString '25\.2 km/h'
        $html | Should-MatchString '3\.1 mm'
    }
}
