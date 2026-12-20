#Requires -Version 7.4
# Tides (Get-TidesData and related functions of Invoke-NewsletterGeneration.ps1), without network access.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $repo = Get-RepoRoot
    $script:BaseDir = $repo

    $script:Logs = [System.Collections.Generic.List[string]]::new()
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = ''); $script:Logs.Add("$Level $Message") }
    function ConvertTo-HtmlEncoded([string]$t) { [System.Net.WebUtility]::HtmlEncode($t) }

    . (Join-Path $repo 'Mosaic-I18n.ps1')
    Import-MosaicStrings -BaseDir $repo -Lang 'fr'
    . (Get-ScriptFunction 'Invoke-NewsletterGeneration.ps1' 'Get-Haversine', 'Get-LocalExtrema', 'Import-TidesLocalPorts', 'Get-TidesLocalPort', 'Add-TideMinutes', 'ConvertFrom-TideExtrema', 'Get-TidesData', 'Get-TideCoeffLevel', 'Build-TideCurveHtml', 'Build-DailyInfoHtml', 'Format-WeatherValue')

    # Fictional local port "Village-sur-Mer": reference port Arcachon-Eyrac, +10 min
    $script:portsFile = Join-Path $TestDrive 'tides-local-ports.json'
    @'
{
  "village":         { "label": "Village-sur-Mer", "ref": "arcachon-jetee-d-eyrac", "offset_min": 10 },
  "village-sur-mer": { "label": "Village-sur-Mer", "ref": "arcachon-jetee-d-eyrac", "offset_min": 10 }
}
'@ | Set-Content -Path $script:portsFile -Encoding UTF8
    $script:TidesLocalPorts = Import-TidesLocalPorts -Path $script:portsFile

    # One day of extrema as /tide-extrema returns it
    $script:days = @([pscustomobject]@{ date = '2026-10-05'; extrema = @(
        [pscustomobject]@{ type = 'PM'; time = '01:07'; height = 3.422; coef = 41 },
        [pscustomobject]@{ type = 'BM'; time = '07:07'; height = 1.661 },
        [pscustomobject]@{ type = 'PM'; time = '13:37'; height = 3.704; coef = 43 },
        [pscustomobject]@{ type = 'BM'; time = '19:56'; height = 1.424 }) })
    # Sine curve, one point every 10 min: high water at about 03:00 and 15:20, low water at about 09:10 and 21:30
    $script:heights = 0..143 | ForEach-Object { 2 + 1.5 * [math]::Cos(($_ * 10 - 180) / 744.0 * 2 * [math]::PI) }
    function Get-TestTime($Extremes) { @($Extremes | ForEach-Object Time) }
}

Describe 'Import-TidesLocalPorts' {
    It 'loads the JSON file (2 entries)' {
        $script:TidesLocalPorts.Count | Should-Be 2
    }

    It 'returns an empty table, without error, for a missing file' {
        (Import-TidesLocalPorts -Path '/nonexistent/tides.json').Count | Should-Be 0
    }

    It 'returns an empty table and warns for an unreadable file' {
        $bad = Join-Path $TestDrive 'tides-bad.json'
        '{ not json' | Set-Content -Path $bad
        (Import-TidesLocalPorts -Path $bad).Count | Should-Be 0
        @($script:Logs -match 'WARN Tides').Count | Should-BeGreaterThanOrEqual 1
    }
}

Describe 'Add-TideMinutes' {
    It '<Time> + <Minutes> = <Expected>' -ForEach @(
        @{ Time = '01:07'; Minutes = 10; Expected = '01:17' }
        @{ Time = '07:55'; Minutes = 10; Expected = '08:05' }   # next hour
    ) {
        Add-TideMinutes $Time $Minutes | Should-BeString $Expected
    }

    It '<Time> + <Minutes>: <Why> -> $null' -ForEach @(
        @{ Time = '00:05'; Minutes = -10; Why = 'outside the day' }
        @{ Time = '23:55'; Minutes = 10; Why = 'outside the day' }
        @{ Time = 'abc'; Minutes = 5; Why = 'invalid format' }
    ) {
        Add-TideMinutes $Time $Minutes | Should-BeNull
    }
}

Describe 'Get-TidesLocalPort' {
    It 'recognises Village-sur-Mer (+10, ref. Eyrac)' {
        $p = Get-TidesLocalPort 'Village-sur-Mer'
        $p.OffsetMin | Should-Be 10
        $p.Ref | Should-BeString 'arcachon-jetee-d-eyrac'
    }

    It 'ignores case, spaces and accents' {
        Get-TidesLocalPort '  VILLAGE sur mer ' | Should-NotBeNull
    }

    It 'returns $null for <Why>' -ForEach @(
        @{ City = 'Lyon'; Why = 'an unknown town (Lyon)' }
        @{ City = ''; Why = 'an empty town' }
    ) {
        Get-TidesLocalPort $City | Should-BeNull
    }
}

Describe 'ConvertFrom-TideExtrema' {
    Context 'without offset' {
        BeforeAll {
            $script:c = ConvertFrom-TideExtrema -Days $script:days -DateStr '2026-10-05'
        }

        It 'returns 4 extrema in order: HM/BM/HM/BM' {
            @($script:c.Extremes | ForEach-Object Type) | Should-BeCollection @('HM', 'BM', 'HM', 'BM')
        }

        It 'keeps the times' {
            Get-TestTime $script:c.Extremes | Should-BeCollection @('01:07', '07:07', '13:37', '19:56')
        }

        It 'takes the official coefficient as the highest of the day (43)' {
            $script:c.Coefficient | Should-Be 43
        }

        It 'formats the height' {
            $script:c.Extremes[0].Height | Should-BeString '3.42 m'
        }
    }

    It 'applies a +10 min offset to all' {
        $c = ConvertFrom-TideExtrema -Days $script:days -DateStr '2026-10-05' -OffsetMin 10
        Get-TestTime $c.Extremes | Should-BeCollection @('01:17', '07:17', '13:47', '20:06')
    }

    It 'recognises a date already converted to [datetime] by ConvertFrom-Json' {
        $days2 = @([pscustomobject]@{ date = [datetime]'2026-10-05'; extrema = $script:days[0].extrema })
        (ConvertFrom-TideExtrema -Days $days2 -DateStr '2026-10-05').Extremes.Count | Should-Be 4
    }

    It 'returns no extremum and a $null coefficient for a missing day' {
        $c = ConvertFrom-TideExtrema -Days $script:days -DateStr '2026-10-09'
        $c.Extremes.Count | Should-Be 0
        $c.Coefficient | Should-BeNull
    }
}

Describe 'Get-TidesData (simulated API)' {
    BeforeAll {
        $script:TidesApiKey = 'k'
        $script:Mode = 'ok'; $script:Calls = [System.Collections.Generic.List[string]]::new()
        function Invoke-RestMethod {
            param($Uri, $TimeoutSec)
            $script:Calls.Add($Uri)
            if ($Uri -match '/sites\?') {
                return [pscustomobject]@{ sites = @(
                    [pscustomobject]@{ site_id = 'arcachon-jetee-d-eyrac'; site_name = "Arcachon (Jetée d'Eyrac)"; latitude = 44.66; longitude = -1.16 },
                    [pscustomobject]@{ site_id = 'cap-ferret'; site_name = 'Cap Ferret'; latitude = 44.62; longitude = -1.25 },
                    [pscustomobject]@{ site_id = 'bordeaux'; site_name = 'Bordeaux'; latitude = 44.86; longitude = -0.55 }) }
            }
            if ($Uri -match '/tide-extrema') {
                if ($script:Mode -eq 'noextrema') { throw '500 Server Error' }
                return [pscustomobject]@{ data = @([pscustomobject]@{ date = (Get-Date).ToString('yyyy-MM-dd'); extrema = $script:days[0].extrema }) }
            }
            if ($Uri -match '/water-levels') {
                return [pscustomobject]@{ data = @($script:heights | ForEach-Object { [pscustomobject]@{ height = $_ } }) }
            }
        }
    }

    Context 'Village-sur-Mer (local port)' {
        BeforeAll {
            $script:Calls.Clear()
            $script:r = Get-TidesData -Lat 44.75 -Lon -1.10 -City 'Village-sur-Mer'
        }

        It 'shows the port Village-sur-Mer, reference Eyrac' {
            $script:r.PortName | Should-BeString 'Village-sur-Mer'
            $script:r.PortSiteId | Should-BeString 'arcachon-jetee-d-eyrac'
        }

        It 'shifts the times by +10 min, official coefficient 43' {
            Get-TestTime $script:r.Extremes | Should-BeCollection @('01:17', '07:17', '13:47', '20:06')
            $script:r.Coefficient | Should-Be 43
        }

        It 'adds the reference note "Arcachon +10 min"' {
            $script:r.RefNote | Should-BeString 'Arcachon +10 min'
        }

        It 'links the SHOM page of Arcachon-Eyrac' {
            $script:r.ShomUrl | Should-MatchString 'ARCACHON_EYRAC'
        }

        It 'takes extrema and coefficient from /tide-extrema and the curve from /water-levels (1 call each)' {
            @($script:Calls | Where-Object { $_ -match 'tide-extrema' }).Count | Should-Be 1
            @($script:Calls | Where-Object { $_ -match 'water-levels' }).Count | Should-Be 1
        }

        It 'returns the heights (144 points) and the offset for the curve' {
            @($script:r.Heights).Count | Should-Be 144
            $script:r.OffsetMin | Should-Be 10
        }
    }

    It 'without local town: nearest port, name set (never empty), no offset' {
        $r = Get-TidesData -Lat 44.69 -Lon -1.05 -City ''
        $r.PortName | Should-BeString "Arcachon (Jetée d'Eyrac)"
        $r.RefNote | Should-BeEmptyString
        Get-TestTime $r.Extremes | Should-BeCollection @('01:07', '07:07', '13:37', '19:56')
    }

    It 'applies a custom profile offset (+5) on the nearest port' {
        $r = Get-TidesData -Lat 44.69 -Lon -1.05 -City 'Lanton' -OffsetMin 5
        Get-TestTime $r.Extremes | Should-BeCollection @('01:12', '07:12', '13:42', '20:01')
        $r.RefNote | Should-BeString 'Arcachon +5 min'
    }

    It 'lets a profile offset 0 override the built-in value' {
        $r = Get-TidesData -Lat 44.75 -Lon -1.10 -City 'Village' -OffsetMin 0
        $r.PortName | Should-BeString 'Village-sur-Mer'
        $r.RefNote | Should-BeEmptyString
        $r.Extremes[0].Time | Should-BeString '01:07'
    }

    Context '/tide-extrema failing' {
        BeforeAll {
            $script:Mode = 'noextrema'; $script:Calls.Clear(); $script:Logs.Clear()
            $script:r = Get-TidesData -Lat 44.75 -Lon -1.10 -City 'Village-sur-Mer'
        }
        AfterAll {
            $script:Mode = 'ok'
        }

        It 'falls back to the curve: extrema found, offset applied, approximate coefficient' {
            $script:r | Should-NotBeNull
            $script:r.Extremes.Count | Should-BeGreaterThanOrEqual 3
            $script:r.Coefficient | Should-BeGreaterThanOrEqual 20
            @($script:Calls | Where-Object { $_ -match 'water-levels' }).Count | Should-Be 1
        }

        It 'logs the fallback' {
            @($script:Logs | Where-Object { $_ -match 'tide-extrema unavailable' }).Count | Should-Be 1
        }
    }

    It 'returns $null without API key' {
        $script:TidesApiKey = ''
        Get-TidesData -Lat 44 -Lon -1 | Should-BeNull
        $script:TidesApiKey = 'k'
    }
}

Describe 'Get-TideCoeffLevel' {
    It 'coefficient <Coeff> -> <Key> (<Label>)' -ForEach @(
        @{ Coeff = 32; Key = 'low'; Label = 'Morte-eau' }
        @{ Coeff = 44; Key = 'low'; Label = 'Morte-eau' }
        @{ Coeff = 45; Key = 'mid'; Label = 'Marée moyenne' }
        @{ Coeff = 69; Key = 'mid'; Label = 'Marée moyenne' }
        @{ Coeff = 70; Key = 'high'; Label = 'Vive-eau' }
        @{ Coeff = 94; Key = 'high'; Label = 'Vive-eau' }
        @{ Coeff = 95; Key = 'xhigh'; Label = 'Grande marée' }
        @{ Coeff = 118; Key = 'xhigh'; Label = 'Grande marée' }
    ) {
        $lv = Get-TideCoeffLevel -Coeff $Coeff
        $lv.Key | Should-BeString $Key
        $lv.Label | Should-BeString $Label
    }
}

Describe 'Tide rendering in the header' {
    BeforeAll {
        $script:wx = [pscustomobject]@{ WeatherCode = 2; WeatherEmoji = '⛅'; WeatherLabel = 'Nuageux'; TempMax = 19; TempMin = 11; WindMax = 22; PrecipSum = 0.4; UvIndex = 3; Sunrise = '2026-10-05T08:11'; Sunset = '2026-10-05T19:34' }
        function New-TestTide($coef) {
            [pscustomobject]@{ Extremes = @(
                [pscustomobject]@{ Time = '01:17'; Height = '3.42 m'; Type = 'HM'; Icon = '🌊'; Label = 'High water' },
                [pscustomobject]@{ Time = '07:17'; Height = '1.66 m'; Type = 'BM'; Icon = '🏖️'; Label = 'Low water' },
                [pscustomobject]@{ Time = '13:47'; Height = '3.70 m'; Type = 'HM'; Icon = '🌊'; Label = 'High water' },
                [pscustomobject]@{ Time = '20:06'; Height = '1.42 m'; Type = 'BM'; Icon = '🏖️'; Label = 'Low water' })
                PortName = 'Village-sur-Mer'; RefNote = 'Arcachon +10 min'; Coefficient = $coef; ShomUrl = 'https://maree.shom.fr/harbor/ARCACHON_EYRAC/hlt/0' }
        }
        function Get-HeaderHtml($Tides) {
            (Build-DailyInfoHtml -CityDisplay 'Lanton' -Weather $script:wx -MoonPhase $null -NameDay '' -TidesData $Tides -Risks @() -ShowEphemeris $false -ShowNameday $false -EmbedInHeader $true).BodyHtml
        }
        function Get-BadgeHtml($coef) { Get-HeaderHtml (New-TestTide $coef) }
    }

    Context 'coefficient badge (French)' {
        It 'low coefficient: blue circle, value 32, label Morte-eau' {
            $h = Get-BadgeHtml 32
            $h | Should-MatchString 'background:#1565c0[^>]*><span[^>]*>32</span>'
            $h | Should-MatchString 'Morte-eau'
        }

        It 'mean coefficient: cyan circle, 68' {
            $h = Get-BadgeHtml 68
            $h | Should-MatchString 'background:#00838f[^>]*><span[^>]*>68</span>'
            $h | Should-MatchString 'Marée moyenne'
        }

        Context 'coefficient 108' {
            BeforeAll {
                $script:h = Get-BadgeHtml 108
            }

            It 'high coefficient: red circle, 108, smaller font (17 px), label Grande marée' {
                $script:h | Should-MatchString 'background:#c62828[^>]*font-size:17px[^>]*><span[^>]*>108</span>'
                $script:h | Should-MatchString 'Grande marée'
            }

            It 'never wraps the digits: fixed 50 px cell, nowrap, word-break:keep-all, text auto-sizing disabled' {
                $script:h | Should-MatchString "width='50' height='50'"
                $script:h | Should-MatchString 'white-space:nowrap'
                $script:h | Should-MatchString 'word-break:keep-all'
                $script:h | Should-MatchString 'text-size-adjust:none'
            }

            It 'has no fixed 60 px line height any more (cause of stacked digits)' {
                $script:h | Should-NotMatchString 'line-height:60px'
            }

            It 'shows the 4 extremum cells and the SHOM link' {
                [regex]::Matches($script:h, 'width:25%').Count | Should-Be 4
                $script:h | Should-MatchString 'Courbe SHOM'
            }

            It 'shows the port name and the reference note' {
                $script:h | Should-MatchString 'Village-sur-Mer'
                $script:h | Should-MatchString 'Arcachon \+10 min'
            }

            It 'balances the td tags' {
                [regex]::Matches($script:h, '<td').Count | Should-Be ([regex]::Matches($script:h, '</td>').Count)
            }

            It 'gives the coefficient cell no own background (same as the header)' {
                $script:h | Should-NotMatchString 'rgba\(0,0,0,0\.18\)'
            }
        }

        It 'coefficient 98: a single non-breaking block, 20 px font' {
            Get-BadgeHtml 98 | Should-MatchString "font-size:20px[^>]*><span style='white-space:nowrap;'>98</span>"
        }

        It 'no coefficient: no badge, extrema still shown' {
            $h = Get-BadgeHtml $null
            $h | Should-NotMatchString 'COEFF'
            $h | Should-MatchString '01:17'
        }
    }

    Context 'Build-TideCurveHtml' {
        BeforeAll {
            $script:ex4 = @([pscustomobject]@{ Time = '03:00'; Type = 'HM' }, [pscustomobject]@{ Time = '09:12'; Type = 'BM' })
            $script:cv = Build-TideCurveHtml -Heights $script:heights -OffsetMin 0 -Extremes $script:ex4
        }

        It 'draws 72 columns (one every 20 min)' {
            [regex]::Matches($script:cv, "<td valign='bottom'").Count | Should-Be 72
        }

        It 'marks one high water (white top) and one low water (orange top)' {
            [regex]::Matches($script:cv, "bgcolor='#ffffff'").Count | Should-Be 1
            [regex]::Matches($script:cv, "bgcolor='#ffcc80'").Count | Should-Be 1
        }

        It 'draws the 00h/06h/12h/18h axis' {
            $script:cv | Should-MatchString '>00h<'
            $script:cv | Should-MatchString '>18h<'
        }

        It 'has no img/svg/script tag (mail-client safe)' {
            $script:cv | Should-NotMatchString '<img|<svg|<script'
        }

        It 'changes with the offset' {
            Build-TideCurveHtml -Heights $script:heights -OffsetMin 10 -Extremes $script:ex4 | Should-NotBeString $script:cv -CaseSensitive
        }

        It 'draws no curve with fewer than 48 points' {
            Build-TideCurveHtml -Heights @(1, 2, 3) | Should-BeEmptyString
        }
    }

    Context 'curve in the header' {
        BeforeAll {
            function New-Tides2($url, $heights) {
                $o = New-TestTide 70
                $o | Add-Member -NotePropertyName ShomUrl -NotePropertyValue $url -Force
                $o | Add-Member -NotePropertyName Heights -NotePropertyValue $heights -Force
                $o | Add-Member -NotePropertyName OffsetMin -NotePropertyValue 10 -Force
                $o
            }
        }

        It 'places the curve between the strip (Marées) and the times (01:17)' {
            $h = Get-HeaderHtml (New-Tides2 'https://maree.shom.fr/harbor/ARCACHON_EYRAC/hlt/0' $script:heights)
            $curve = $h.IndexOf("<td valign='bottom'")
            $h.IndexOf('Marées') | Should-BeGreaterThanOrEqual 0
            $curve | Should-BeGreaterThan $h.IndexOf('Marées')
            $curve | Should-BeLessThan $h.IndexOf('01:17')
        }

        Context 'no heights, no SHOM link' {
            BeforeAll {
                $script:h = Get-HeaderHtml (New-Tides2 '' $null)
            }

            It 'draws no curve but keeps the times' {
                $script:h | Should-NotMatchString "<td valign='bottom'"
                $script:h | Should-MatchString '01:17'
            }

            It 'shows no link (no demo page any more)' {
                $script:h | Should-NotMatchString '<a href'
                $script:h | Should-NotMatchString 'api-maree'
            }
        }
    }
}

Describe 'Get-TidesData: unknown port and /water-levels failing' {
    BeforeAll {
        $script:TidesApiKey = 'k'
        function Invoke-RestMethod {
            param($Uri, $TimeoutSec)
            if ($Uri -match '/sites\?') { return [pscustomobject]@{ sites = @([pscustomobject]@{ site_id = 'port-inconnu'; site_name = 'Port inconnu'; latitude = 44.7; longitude = -1.1 }) } }
            if ($Uri -match '/tide-extrema') { return [pscustomobject]@{ data = @([pscustomobject]@{ date = (Get-Date).ToString('yyyy-MM-dd'); extrema = $script:days[0].extrema }) } }
            if ($Uri -match '/water-levels') { throw '500 Server Error' }
        }
        $script:r = Get-TidesData -Lat 44.7 -Lon -1.1
    }

    It 'leaves ShomUrl empty for a port without known SHOM link' {
        $script:r.ShomUrl | Should-BeEmptyString
    }

    It 'keeps extrema and coefficient, without heights' {
        $script:r.Extremes.Count | Should-Be 4
        $script:r.Coefficient | Should-Be 43
        $script:r.Heights | Should-BeFalsy
    }
}

Describe 'English rendering' {
    BeforeAll {
        Import-MosaicStrings -BaseDir $script:BaseDir -Lang 'en'
        $script:wx = [pscustomobject]@{ WeatherCode = 2; WeatherEmoji = '⛅'; WeatherLabel = 'Cloudy'; TempMax = 19; TempMin = 11; WindMax = 22; PrecipSum = 0.4; UvIndex = 3; Sunrise = '2026-10-05T08:11'; Sunset = '2026-10-05T19:34' }
        $tides = [pscustomobject]@{ Extremes = @(
            [pscustomobject]@{ Time = '01:17'; Height = '3.42 m'; Type = 'HM'; Icon = '🌊'; Label = 'High water' },
            [pscustomobject]@{ Time = '07:17'; Height = '1.66 m'; Type = 'BM'; Icon = '🏖️'; Label = 'Low water' })
            PortName = 'Village-sur-Mer'; RefNote = 'Arcachon +10 min'; Coefficient = 32; ShomUrl = 'https://maree.shom.fr/harbor/ARCACHON_EYRAC/hlt/0' }
        $script:h = (Build-DailyInfoHtml -CityDisplay 'Lanton' -Weather $script:wx -MoonPhase $null -NameDay '' -TidesData $tides -Risks @() -ShowEphemeris $false -ShowNameday $false -EmbedInHeader $true).BodyHtml
    }
    AfterAll {
        Import-MosaicStrings -BaseDir $script:BaseDir -Lang 'fr'
    }

    It 'uses English level labels (Neap tide / Very high tide)' {
        (Get-TideCoeffLevel -Coeff 32).Label | Should-BeString 'Neap tide'
        (Get-TideCoeffLevel -Coeff 110).Label | Should-BeString 'Very high tide'
    }

    It 'uses English for the strip, the badge and the extremum types (Tides, Neap tide, HW/LW, SHOM curve)' {
        $script:h | Should-MatchString 'Tides'
        $script:h | Should-MatchString 'Neap tide'
        $script:h | Should-MatchString 'HW 3.42 m'
        $script:h | Should-MatchString 'LW 1.66 m'
        $script:h | Should-MatchString 'SHOM curve'
        $script:h | Should-NotMatchString 'Marées'
    }
}
