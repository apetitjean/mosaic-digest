#Requires -Version 7
<#
.SYNOPSIS
    Tide tests (Get-TidesData and related functions), without network access.
.EXAMPLE
    pwsh ./tests/Test-Tides.ps1
#>
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$script:Pass = 0; $script:Fail = 0
function Assert([string]$Label, $Cond, [string]$Detail = '') {
    if ($Cond) { $script:Pass++; "  ok    $Label" } else { $script:Fail++; "  FAIL  $Label $Detail" }
}
function Section([string]$Title) { ''; "== $Title" }
$script:Logs = [System.Collections.Generic.List[string]]::new()
function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = ''); $script:Logs.Add("$Level $Message") }
function Escape-Html([string]$t) { [System.Net.WebUtility]::HtmlEncode($t) }

$errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile("$Repo/Invoke-NewsletterGeneration.ps1", [ref]$null, [ref]$errs)
Assert 'the main script is syntactically valid' (@($errs).Count -eq 0)
. (Join-Path $Repo 'Mosaic-I18n.ps1')
Import-MosaicStrings -BaseDir $Repo -Lang 'fr'
foreach ($name in 'Get-Haversine', 'Get-LocalExtrema', 'Import-TidesLocalPorts', 'Get-TidesLocalPort', 'Add-TideMinutes', 'ConvertFrom-TideExtrema', 'Get-TidesData', 'Get-TideCoeffLevel', 'Build-TideCurveHtml', 'Build-DailyInfoHtml') {
    $f = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
    Assert "function $name present" ($null -ne $f)
    Invoke-Expression $f.Extent.Text
}

Section 'Import-TidesLocalPorts'
# Fictional local port "Village-sur-Mer": reference port Arcachon-Eyrac, +10 min
$portsFile = Join-Path ([IO.Path]::GetTempPath()) "tides-local-ports-$PID.json"
@'
{
  "village":         { "label": "Village-sur-Mer", "ref": "arcachon-jetee-d-eyrac", "offset_min": 10 },
  "village-sur-mer": { "label": "Village-sur-Mer", "ref": "arcachon-jetee-d-eyrac", "offset_min": 10 }
}
'@ | Set-Content -Path $portsFile -Encoding UTF8
$script:TidesLocalPorts = Import-TidesLocalPorts -Path $portsFile
Remove-Item $portsFile -Force
Assert 'JSON file loaded (2 entries)' ($script:TidesLocalPorts.Count -eq 2)
Assert 'missing file -> empty table, no error' ((Import-TidesLocalPorts -Path '/nonexistent/tides.json').Count -eq 0)
$badFile = Join-Path ([IO.Path]::GetTempPath()) "tides-bad-$PID.json"
'{ not json' | Set-Content -Path $badFile
Assert 'unreadable file -> empty table + warning' ((Import-TidesLocalPorts -Path $badFile).Count -eq 0 -and ($script:Logs -match 'WARN Tides').Count -ge 1)
Remove-Item $badFile -Force

Section 'Add-TideMinutes'
Assert '01:07 + 10 = 01:17' ((Add-TideMinutes '01:07' 10) -eq '01:17')
Assert '07:55 + 10 = 08:05 (next hour)' ((Add-TideMinutes '07:55' 10) -eq '08:05')
Assert 'negative offset: 00:05 - 10 -> outside the day ($null)' ($null -eq (Add-TideMinutes '00:05' -10))
Assert '23:55 + 10 -> outside the day ($null)' ($null -eq (Add-TideMinutes '23:55' 10))
Assert 'invalid format -> $null' ($null -eq (Add-TideMinutes 'abc' 5))

Section 'Get-TidesLocalPort'
Assert 'Village-sur-Mer recognised (+10, ref. Eyrac)' ((Get-TidesLocalPort 'Village-sur-Mer').OffsetMin -eq 10 -and (Get-TidesLocalPort 'Village-sur-Mer').Ref -eq 'arcachon-jetee-d-eyrac')
Assert 'case, spaces and accents ignored' ($null -ne (Get-TidesLocalPort '  VILLAGE sur mer '))
Assert 'unknown town (Lyon) -> $null' ($null -eq (Get-TidesLocalPort 'Lyon'))
Assert 'empty town -> $null' ($null -eq (Get-TidesLocalPort ''))

Section 'ConvertFrom-TideExtrema'
$days = @([pscustomobject]@{ date = '2026-10-05'; extrema = @(
    [pscustomobject]@{ type = 'PM'; time = '01:07'; height = 3.422; coef = 41 },
    [pscustomobject]@{ type = 'BM'; time = '07:07'; height = 1.661 },
    [pscustomobject]@{ type = 'PM'; time = '13:37'; height = 3.704; coef = 43 },
    [pscustomobject]@{ type = 'BM'; time = '19:56'; height = 1.424 }) })
$c = ConvertFrom-TideExtrema -Days $days -DateStr '2026-10-05'
Assert '4 extrema, order and types HM/BM/HM/BM' (($c.Extremes | ForEach-Object Type) -join ',' -eq 'HM,BM,HM,BM')
Assert 'times unchanged without offset' (($c.Extremes | ForEach-Object Time) -join ',' -eq '01:07,07:07,13:37,19:56')
Assert 'official coefficient = highest of the day (43)' ($c.Coefficient -eq 43)
Assert 'formatted height' ($c.Extremes[0].Height -eq '3.42 m')
$c = ConvertFrom-TideExtrema -Days $days -DateStr '2026-10-05' -OffsetMin 10
Assert '+10 min offset applied to all' (($c.Extremes | ForEach-Object Time) -join ',' -eq '01:17,07:17,13:47,20:06')
$days2 = @([pscustomobject]@{ date = [datetime]'2026-10-05'; extrema = $days[0].extrema })
Assert 'date already converted to [datetime] by ConvertFrom-Json: recognised' ((ConvertFrom-TideExtrema -Days $days2 -DateStr '2026-10-05').Extremes.Count -eq 4)
Assert 'missing day -> no extremum, $null coefficient' ((ConvertFrom-TideExtrema -Days $days -DateStr '2026-10-09').Extremes.Count -eq 0 -and $null -eq (ConvertFrom-TideExtrema -Days $days -DateStr '2026-10-09').Coefficient)

Section 'Get-TidesData (simulated API)'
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
        $d = (Get-Date).ToString('yyyy-MM-dd')
        return [pscustomobject]@{ data = @([pscustomobject]@{ date = $d; extrema = $days[0].extrema }) }
    }
    if ($Uri -match '/water-levels') {
        # sine curve: high water at about 03:00 and 15:20, low water at about 09:10 and 21:30
        $pts = 0..143 | ForEach-Object { [pscustomobject]@{ height = 2 + 1.5 * [math]::Cos(($_ * 10 - 180) / 744.0 * 2 * [math]::PI) } }
        return [pscustomobject]@{ data = $pts }
    }
}
$r = Get-TidesData -Lat 44.75 -Lon -1.10 -City 'Village-sur-Mer'
Assert 'Village: displayed port = Village-sur-Mer, reference Eyrac' ($r.PortName -eq 'Village-sur-Mer' -and $r.PortSiteId -eq 'arcachon-jetee-d-eyrac')
Assert 'Village: times shifted by +10 min, official coefficient 43' ((($r.Extremes | ForEach-Object Time) -join ',') -eq '01:17,07:17,13:47,20:06' -and $r.Coefficient -eq 43)
Assert 'reference note "Arcachon +10 min"' ($r.RefNote -eq 'Arcachon +10 min')
Assert 'SHOM link Arcachon-Eyrac' ($r.ShomUrl -match 'ARCACHON_EYRAC')
Assert 'extrema and coefficient from /tide-extrema, curve heights from /water-levels (1 call each)' (@($script:Calls | Where-Object { $_ -match 'tide-extrema' }).Count -eq 1 -and @($script:Calls | Where-Object { $_ -match 'water-levels' }).Count -eq 1)
Assert 'heights (144 points) and offset returned for the curve' (@($r.Heights).Count -eq 144 -and $r.OffsetMin -eq 10)
$script:Calls.Clear()
$r = Get-TidesData -Lat 44.69 -Lon -1.05 -City ''
Assert 'no local town: nearest port, name set (no empty name), no offset' ($r.PortName -eq "Arcachon (Jetée d'Eyrac)" -and $r.RefNote -eq '' -and (($r.Extremes | ForEach-Object Time) -join ',') -eq '01:07,07:07,13:37,19:56')
$r = Get-TidesData -Lat 44.69 -Lon -1.05 -City 'Lanton' -OffsetMin 5
Assert 'custom profile offset (+5) on the nearest port' ((($r.Extremes | ForEach-Object Time) -join ',') -eq '01:12,07:12,13:42,20:01' -and $r.RefNote -eq 'Arcachon +5 min')
$r = Get-TidesData -Lat 44.75 -Lon -1.10 -City 'Village' -OffsetMin 0
Assert 'profile offset 0 overrides the built-in value' ($r.PortName -eq 'Village-sur-Mer' -and $r.RefNote -eq '' -and $r.Extremes[0].Time -eq '01:07')
$script:Mode = 'noextrema'; $script:Calls.Clear(); $script:Logs.Clear()
$r = Get-TidesData -Lat 44.75 -Lon -1.10 -City 'Village-sur-Mer'
Assert 'fallback to the curve when /tide-extrema fails: extrema found, offset applied, approximate coefficient' ($r -and $r.Extremes.Count -ge 3 -and $r.Coefficient -ge 20 -and @($script:Calls | Where-Object { $_ -match 'water-levels' }).Count -eq 1)
Assert 'the fallback is logged' (@($script:Logs | Where-Object { $_ -match 'tide-extrema unavailable' }).Count -eq 1)
$script:TidesApiKey = ''
Assert 'no API key: $null' ($null -eq (Get-TidesData -Lat 44 -Lon -1))

Section 'Get-TideCoeffLevel'
foreach ($case in @(@(32,'low','Morte-eau'), @(44,'low','Morte-eau'), @(45,'mid','Marée moyenne'), @(69,'mid','Marée moyenne'), @(70,'high','Vive-eau'), @(94,'high','Vive-eau'), @(95,'xhigh','Grande marée'), @(118,'xhigh','Grande marée'))) {
    $lv = Get-TideCoeffLevel -Coeff $case[0]
    Assert "coefficient $($case[0]) -> $($case[1]) ($($case[2]))" ($lv.Key -eq $case[1] -and $lv.Label -eq $case[2])
}

Section 'Badge rendering in the header (French)'
$wx = [pscustomobject]@{ WeatherCode = 2; WeatherEmoji = '⛅'; WeatherLabel = 'Nuageux'; TempMax = 19; TempMin = 11; WindMax = 22; PrecipSum = 0.4; UvIndex = 3; Sunrise = '2026-10-05T08:11'; Sunset = '2026-10-05T19:34' }
function New-Tides($coef) {
    [pscustomobject]@{ Extremes = @(
        [pscustomobject]@{ Time = '01:17'; Height = '3.42 m'; Type = 'HM'; Icon = '🌊'; Label = 'High water' },
        [pscustomobject]@{ Time = '07:17'; Height = '1.66 m'; Type = 'BM'; Icon = '🏖️'; Label = 'Low water' },
        [pscustomobject]@{ Time = '13:47'; Height = '3.70 m'; Type = 'HM'; Icon = '🌊'; Label = 'High water' },
        [pscustomobject]@{ Time = '20:06'; Height = '1.42 m'; Type = 'BM'; Icon = '🏖️'; Label = 'Low water' });
        PortName = 'Village-sur-Mer'; RefNote = 'Arcachon +10 min'; Coefficient = $coef; ShomUrl = 'https://maree.shom.fr/harbor/ARCACHON_EYRAC/hlt/0' }
}
function Render($coef) { (Build-DailyInfoHtml -CityDisplay 'Lanton' -Weather $wx -MoonPhase $null -NameDay '' -TidesData (New-Tides $coef) -Risks @() -ShowEphemeris $false -ShowNameday $false -EmbedInHeader $true).BodyHtml }
$h = Render 32
Assert 'low coefficient: blue circle, value 32, label Morte-eau' ($h -match 'background:#1565c0[^>]*><span[^>]*>32</span>' -and $h -match 'Morte-eau')
$h = Render 68
Assert 'mean coefficient: cyan circle, 68' ($h -match 'background:#00838f[^>]*><span[^>]*>68</span>' -and $h -match 'Marée moyenne')
$h = Render 108
Assert 'high coefficient: red circle, 108, smaller font (17 px), label Grande marée' ($h -match 'background:#c62828[^>]*font-size:17px[^>]*><span[^>]*>108</span>' -and $h -match 'Grande marée')
Assert 'digits never wrapped: fixed 50 px cell, nowrap, word-break:keep-all, text auto-sizing disabled' ($h -match "width='50' height='50'" -and $h -match 'white-space:nowrap' -and $h -match 'word-break:keep-all' -and $h -match 'text-size-adjust:none')
Assert 'no fixed 60 px line height any more (cause of stacked digits)' ($h -notmatch 'line-height:60px')
$h98 = Render 98
Assert 'coefficient 98: a single non-breaking block, 20 px font' ($h98 -match "font-size:20px[^>]*><span style='white-space:nowrap;'>98</span>")
Assert 'the 4 extremum cells and the SHOM link are present' (([regex]::Matches($h, "width:25%")).Count -eq 4 -and $h -match 'Courbe SHOM')
Assert 'the port name and the reference note are present' ($h -match 'Village-sur-Mer' -and $h -match 'Arcachon \+10 min')
$tdOpen = [regex]::Matches($h, '<td').Count; $tdClose = [regex]::Matches($h, '</td>').Count
Assert 'balanced td tags' ($tdOpen -eq $tdClose) "($tdOpen/$tdClose)"
Assert 'coefficient cell: no own background (same as the header)' ($h -notmatch 'rgba\(0,0,0,0\.18\)')
$h = Render $null
Assert 'no coefficient: no badge, extrema still shown' ($h -notmatch 'COEFF' -and $h -match '01:17')

Section 'Build-TideCurveHtml'
$hs = 0..143 | ForEach-Object { 2 + 1.5 * [math]::Cos(($_ * 10 - 180) / 744.0 * 2 * [math]::PI) }
$ex4 = @([pscustomobject]@{ Time = '03:00'; Type = 'HM' }, [pscustomobject]@{ Time = '09:12'; Type = 'BM' })
$cv = Build-TideCurveHtml -Heights $hs -OffsetMin 0 -Extremes $ex4
Assert '72 columns (one every 20 min)' (([regex]::Matches($cv, "<td valign='bottom'")).Count -eq 72)
Assert 'one high water (white top) and one low water (orange top) marked' (([regex]::Matches($cv, "bgcolor='#ffffff'")).Count -eq 1 -and ([regex]::Matches($cv, "bgcolor='#ffcc80'")).Count -eq 1)
Assert '00h/06h/12h/18h axis' ($cv -match '>00h<' -and $cv -match '>18h<')
Assert 'no img/svg/script tag (mail-client safe)' ($cv -notmatch '<img|<svg|<script')
$cv10 = Build-TideCurveHtml -Heights $hs -OffsetMin 10 -Extremes $ex4
Assert 'the offset changes the curve' ($cv10 -ne $cv)
Assert 'fewer than 48 points: no curve' ((Build-TideCurveHtml -Heights @(1, 2, 3)) -eq '')

Section 'Curve in the header'
function New-Tides2($url, $heights) {
    $o = New-Tides 70
    $o | Add-Member -NotePropertyName ShomUrl -NotePropertyValue $url -Force
    $o | Add-Member -NotePropertyName Heights -NotePropertyValue $heights -Force
    $o | Add-Member -NotePropertyName OffsetMin -NotePropertyValue 10 -Force
    $o
}
function Render2($tides) { (Build-DailyInfoHtml -CityDisplay 'Lanton' -Weather $wx -MoonPhase $null -NameDay '' -TidesData $tides -Risks @() -ShowEphemeris $false -ShowNameday $false -EmbedInHeader $true).BodyHtml }
$h = Render2 (New-Tides2 'https://maree.shom.fr/harbor/ARCACHON_EYRAC/hlt/0' $hs)
Assert 'curve present, between the strip (Marées) and the times (01:17)' ($h.IndexOf('Marées') -ge 0 -and $h.IndexOf("<td valign='bottom'") -gt $h.IndexOf('Marées') -and $h.IndexOf("<td valign='bottom'") -lt $h.IndexOf('01:17'))
$h = Render2 (New-Tides2 '' $null)
Assert 'no heights: no curve, times still there' ($h -notmatch "<td valign='bottom'" -and $h -match '01:17')
Assert 'no SHOM link: no link shown (no demo page any more)' ($h -notmatch '<a href' -and $h -notmatch 'api-maree')
$script:Mode = 'ok'
$script:TidesApiKey = 'k'
function Invoke-RestMethod {
    param($Uri, $TimeoutSec)
    if ($Uri -match '/sites\?') { return [pscustomobject]@{ sites = @([pscustomobject]@{ site_id = 'port-inconnu'; site_name = 'Port inconnu'; latitude = 44.7; longitude = -1.1 }) } }
    if ($Uri -match '/tide-extrema') { $d = (Get-Date).ToString('yyyy-MM-dd'); return [pscustomobject]@{ data = @([pscustomobject]@{ date = $d; extrema = $days[0].extrema }) } }
    if ($Uri -match '/water-levels') { throw '500 Server Error' }
}
$r = Get-TidesData -Lat 44.7 -Lon -1.1
Assert 'port without a known SHOM link: empty ShomUrl' ($r.ShomUrl -eq '')
Assert '/water-levels failing: extrema and coefficient kept, no heights' ($r.Extremes.Count -eq 4 -and $r.Coefficient -eq 43 -and -not $r.Heights)

Section 'English rendering'
Import-MosaicStrings -BaseDir $Repo -Lang 'en'
$lv = Get-TideCoeffLevel -Coeff 32
Assert 'English level labels (Neap tide / Very high tide)' ($lv.Label -eq 'Neap tide' -and (Get-TideCoeffLevel -Coeff 110).Label -eq 'Very high tide')
$h = Render 32
Assert 'English strip, badge and extremum types (Tides, Neap tide, HW/LW, SHOM curve)' ($h -match 'Tides' -and $h -match 'Neap tide' -and $h -match 'HW 3.42 m' -and $h -match 'LW 1.66 m' -and $h -match 'SHOM curve' -and $h -notmatch 'Marées')
Import-MosaicStrings -BaseDir $Repo -Lang 'fr'

''
"RESULT: $script:Pass checks passed, $script:Fail failure(s)"
exit $(if ($script:Fail -gt 0) { 1 } else { 0 })
