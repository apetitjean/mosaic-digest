# Daily information block of the newsletter (dot-sourced by Invoke-NewsletterGeneration.ps1): weather
# (Open-Meteo), moon phase, name day, tides (api-maree.fr; times computed from the index: invariant 6). Optional:
# a failure leaves the block out, never the newsletter. Functions only: the settings they use come from the
# script that loads this file and are read when a function runs.

function Get-GeoCoordinate {
    param(
        [string]$City,
        [string]$CountryCode = 'FR'
    )
    try {
        $encoded = [System.Uri]::EscapeDataString($City)
        $url = "https://geocoding-api.open-meteo.com/v1/search?name=$encoded&count=1&language=$($script:StringsLang)&format=json&country_code=$CountryCode"
        $resp = Invoke-RestMethod -Uri $url -TimeoutSec 10 -Method GET
        if ($resp.results -and $resp.results.Count -gt 0) {
            $r = $resp.results[0]
            return [PSCustomObject]@{
                Lat      = [double]$r.latitude
                Lon      = [double]$r.longitude
                CityName = $r.name
                Region   = if ($r.admin1) { $r.admin1 } else { '' }
            }
        }
        Write-Log "Geocoding: no result for '$City' ($CountryCode)" -Level 'WARN'
        return $null
    } catch {
        Write-Log "Geocoding error for '$City': $_" -Level 'WARN'
        return $null
    }
}

function Get-OpenMeteoWeather {
    param(
        [double]$Lat,
        [double]$Lon
    )
    try {
        $fields = 'temperature_2m_max,temperature_2m_min,weathercode,windspeed_10m_max,precipitation_sum,uv_index_max,sunrise,sunset'
        $url = "https://api.open-meteo.com/v1/forecast?latitude=$Lat&longitude=$Lon&daily=$fields&timezone=auto&forecast_days=1"
        $resp = Invoke-RestMethod -Uri $url -TimeoutSec 10 -Method GET
        $d    = $resp.daily
        $code = [int]$d.weathercode[0]
        $wmo  = if ($script:WmoEmoji.ContainsKey($code)) { @{ Emoji = $script:WmoEmoji[$code]; Label = (Tr "wmo.$code") } }
                else { @{ Emoji = '🌡️'; Label = (Tr 'weather.code' $code) } }
        return [PSCustomObject]@{
            TempMin      = [math]::Round([double]$d.temperature_2m_min[0], 1)
            TempMax      = [math]::Round([double]$d.temperature_2m_max[0], 1)
            WeatherCode  = $code
            WeatherEmoji = $wmo.Emoji
            WeatherLabel = $wmo.Label
            WindMax      = [math]::Round([double]$d.windspeed_10m_max[0], 1)
            PrecipSum    = [math]::Round([double]$d.precipitation_sum[0], 1)
            UvIndex      = [math]::Round([double]$d.uv_index_max[0], 1)
            Sunrise      = $d.sunrise[0]
            Sunset       = $d.sunset[0]
        }
    } catch {
        Write-Log "Open-Meteo weather error: $_" -Level 'WARN'
        return $null
    }
}

function Get-MoonPhase {
    $knownNewMoon   = [datetime]::new(2000, 1, 6, 18, 14, 0, [System.DateTimeKind]::Utc)
    $synodicMonth   = 29.53058867
    $daysSince      = ([datetime]::UtcNow - $knownNewMoon).TotalDays
    $cyclePos       = $daysSince % $synodicMonth
    if ($cyclePos -lt 0) { $cyclePos += $synodicMonth }
    $phaseIdx = [int][math]::Floor($cyclePos / ($synodicMonth / 8)) % 8
    $emojis = @('🌑', '🌒', '🌓', '🌔', '🌕', '🌖', '🌗', '🌘')
    return [PSCustomObject]@{
        Emoji   = $emojis[$phaseIdx]
        Label   = Tr "moon.$phaseIdx"
        AgeDays = [math]::Round($cyclePos, 1)
    }
}

function Get-NameDay {
    $cal = @{
        '01-01'='Marie';       '01-02'='Basile';      '01-03'='Geneviève';   '01-04'='Odilon'
        '01-05'='Édouard';     '01-06'='Melchior';    '01-07'='Raymond';     '01-08'='Lucien'
        '01-09'='Alix';        '01-10'='Guillaume';   '01-11'='Paulin';      '01-12'='Tatiana'
        '01-13'='Yvette';      '01-14'='Nina';        '01-15'='Rémi';        '01-16'='Marcel'
        '01-17'='Roseline';    '01-18'='Prisca';      '01-19'='Marius';      '01-20'='Sébastien'
        '01-21'='Agnès';       '01-22'='Vincent';     '01-23'='Barnard';     '01-24'='François'
        '01-25'='Paul';        '01-26'='Timothée';    '01-27'='Angèle';      '01-28'='Thomas'
        '01-29'='Gildas';      '01-30'='Martine';     '01-31'='Marcelle'
        '02-01'='Ella';        '02-02'='Présentation';'02-03'='Blaise';      '02-04'='Véronique'
        '02-05'='Agathe';      '02-06'='Gaston';      '02-07'='Eugénie';     '02-08'='Jacqueline'
        '02-09'='Apolline';    '02-10'='Arnaud';      '02-11'='Lourdes';     '02-12'='Félix'
        '02-13'='Béatrice';    '02-14'='Valentin';    '02-15'='Claude';      '02-16'='Julienne'
        '02-17'='Alexis';      '02-18'='Bernadette';  '02-19'='Gabin';       '02-20'='Aimée'
        '02-21'='Damien';      '02-22'='Isabelle';    '02-23'='Lazare';      '02-24'='Modeste'
        '02-25'='Roméo';       '02-26'='Nestor';      '02-27'='Honorine';    '02-28'='Romain'
        '02-29'='Auguste'
        '03-01'='Aubin';       '03-02'='Charles';     '03-03'='Guénolé';     '03-04'='Casimir'
        '03-05'='Olive';       '03-06'='Colette';     '03-07'='Félicité';    '03-08'='Jean de Dieu'
        '03-09'='Françoise';   '03-10'='Vivien';      '03-11'='Rosine';      '03-12'='Justine'
        '03-13'='Rodrigue';    '03-14'='Mathilde';    '03-15'='Louise';      '03-16'='Bénédicte'
        '03-17'='Patrick';     '03-18'='Cyrille';     '03-19'='Joseph';      '03-20'='Herbert'
        '03-21'='Clémence';    '03-22'='Léa';         '03-23'='Victorien';   '03-24'='Clémentine'
        '03-25'='Annonciation';'03-26'='Larissa';     '03-27'='Habib';       '03-28'='Gontran'
        '03-29'='Gwladys';     '03-30'='Amédée';      '03-31'='Benjamin'
        '04-01'='Hugues';      '04-02'='Sandrine';    '04-03'='Richard';     '04-04'='Isidore'
        '04-05'='Irène';       '04-06'='Marcellin';   '04-07'='Jean-Baptiste';'04-08'='Julie'
        '04-09'='Gautier';     '04-10'='Fulbert';     '04-11'='Stanislas';   '04-12'='Jules'
        '04-13'='Ida';         '04-14'='Maxime';      '04-15'='Paterne';     '04-16'='Benoît'
        '04-17'='Anicet';      '04-18'='Parfait';     '04-19'='Emma';        '04-20'='Odette'
        '04-21'='Anselme';     '04-22'='Alexandre';   '04-23'='Georges';     '04-24'='Fidèle'
        '04-25'='Marc';        '04-26'='Alida';       '04-27'='Zita';        '04-28'='Valérie'
        '04-29'='Catherine';   '04-30'='Robert'
        '05-01'='Sigismond';   '05-02'='Boris';       '05-03'='Philippe';    '05-04'='Sylvain'
        '05-05'='Judith';      '05-06'='Prudence';    '05-07'='Gisèle';      '05-08'='Victoire'
        '05-09'='Pacôme';      '05-10'='Solange';     '05-11'='Estelle';     '05-12'='Achille'
        '05-13'='Rolande';     '05-14'='Matthias';    '05-15'='Denise';      '05-16'='Honoré'
        '05-17'='Pascal';      '05-18'='Éric';        '05-19'='Yves';        '05-20'='Bernardin'
        '05-21'='Constantin';  '05-22'='Émile';       '05-23'='Didier';      '05-24'='Donatien'
        '05-25'='Sophie';      '05-26'='Bérenger';    '05-27'='Augustin';    '05-28'='Germain'
        '05-29'='Aymar';       '05-30'='Ferdinand';   '05-31'='Pétronille'
        '06-01'='Justin';      '06-02'='Blandine';    '06-03'='Kévin';       '06-04'='Clotilde'
        '06-05'='Igor';        '06-06'='Norbert';     '06-07'='Gilbert';     '06-08'='Médard'
        '06-09'='Diane';       '06-10'='Landry';      '06-11'='Barnabé';     '06-12'='Guy'
        '06-13'='Antoine';     '06-14'='Élisée';      '06-15'='Germaine';    '06-16'='Régis'
        '06-17'='Hervé';       '06-18'='Léonce';      '06-19'='Romuald';     '06-20'='Silvère'
        '06-21'='Rodolphe';    '06-22'='Alban';       '06-23'='Audrey';      '06-24'='Jean-Baptiste'
        '06-25'='Prosper';     '06-26'='Anthelme';    '06-27'='Fernand';     '06-28'='Irénée'
        '06-29'='Pierre';      '06-30'='Martial'
        '07-01'='Thierry';     '07-02'='Martinien';   '07-03'='Thomas';      '07-04'='Florent'
        '07-05'='Antoine';     '07-06'='Mariette';    '07-07'='Raoul';       '07-08'='Thibaut'
        '07-09'='Amandine';    '07-10'='Ulrich';      '07-11'='Benoît';      '07-12'='Olivier'
        '07-13'='Henri';       '07-14'='Camille';     '07-15'='Donald';      '07-16'='Carmen'
        '07-17'='Charlotte';   '07-18'='Frédéric';    '07-19'='Arsène';      '07-20'='Marina'
        '07-21'='Victor';      '07-22'='Marie-Madeleine';'07-23'='Brigitte'; '07-24'='Christine'
        '07-25'='Jacques';     '07-26'='Anne';        '07-27'='Nathalie';    '07-28'='Samson'
        '07-29'='Marthe';      '07-30'='Juliette';    '07-31'='Ignace'
        '08-01'='Alphonse';    '08-02'='Julien';      '08-03'='Lydie';       '08-04'='Jean-Marie'
        '08-05'='Abel';        '08-06'='Gaétan';      '08-07'='Gaétan';      '08-08'='Dominique'
        '08-09'='Amour';       '08-10'='Laurent';     '08-11'='Claire';      '08-12'='Clarisse'
        '08-13'='Hippolyte';   '08-14'='Eusèbe';      '08-15'='Marie';       '08-16'='Armel'
        '08-17'='Hyacinthe';   '08-18'='Hélène';      '08-19'='Jean-Eudes';  '08-20'='Bernard'
        '08-21'='Christophe';  '08-22'='Fabrice';     '08-23'='Rose';        '08-24'='Barthélemy'
        '08-25'='Louis';       '08-26'='Natacha';     '08-27'='Monique';     '08-28'='Augustin'
        '08-29'='Sabine';      '08-30'='Fiacre';      '08-31'='Aristide'
        '09-01'='Gilles';      '09-02'='Ingrid';      '09-03'='Grégoire';    '09-04'='Rosalie'
        '09-05'='Raïssa';      '09-06'='Bertrand';    '09-07'='Reine';       '09-08'='Adrien'
        '09-09'='Alain';       '09-10'='Inès';        '09-11'='Adelphe';     '09-12'='Apollinaire'
        '09-13'='Aimé';        '09-14'='Croix';       '09-15'='Roland';      '09-16'='Édith'
        '09-17'='Renaud';      '09-18'='Nadège';      '09-19'='Émilie';      '09-20'='Davy'
        '09-21'='Matthieu';    '09-22'='Maurice';     '09-23'='Constance';   '09-24'='Thècle'
        '09-25'='Hermann';     '09-26'='Côme';        '09-27'='Vincent';     '09-28'='Venceslas'
        '09-29'='Michel';      '09-30'='Jérôme'
        '10-01'='Thérèse';     '10-02'='Léger';       '10-03'='Gérard';      '10-04'='François'
        '10-05'='Fleur';       '10-06'='Bruno';       '10-07'='Serge';       '10-08'='Pélagie'
        '10-09'='Denis';       '10-10'='Ghislain';    '10-11'='Firmin';      '10-12'='Wilfrid'
        '10-13'='Géraud';      '10-14'='Juste';       '10-15'='Thérèse';     '10-16'='Edwige'
        '10-17'='Baudouin';    '10-18'='Luc';         '10-19'='René';        '10-20'='Adeline'
        '10-21'='Céline';      '10-22'='Élodie';      '10-23'='Jean';        '10-24'='Florentin'
        '10-25'='Crépin';      '10-26'='Dimitri';     '10-27'='Émeline';     '10-28'='Simon'
        '10-29'='Narcisse';    '10-30'='Théophile';   '10-31'='Quentin'
        '11-01'='Toussaint';   '11-02'='Défunts';     '11-03'='Hubert';      '11-04'='Charles'
        '11-05'='Sylvie';      '11-06'='Bertille';    '11-07'='Carine';      '11-08'='Geoffrey'
        '11-09'='Théodore';    '11-10'='Léon';        '11-11'='Martin';      '11-12'='Christian'
        '11-13'='Brice';       '11-14'='Sidoine';     '11-15'='Albert';      '11-16'='Marguerite'
        '11-17'='Élisabeth';   '11-18'='Aude';        '11-19'='Tanguy';      '11-20'='Edmond'
        '11-21'='Présentation';'11-22'='Cécile';      '11-23'='Clément';     '11-24'='Flora'
        '11-25'='Catherine';   '11-26'='Delphine';    '11-27'='Sévrin';      '11-28'='Jacques'
        '11-29'='Saturnin';    '11-30'='André'
        '12-01'='Florence';    '12-02'='Viviane';     '12-03'='François-Xavier';'12-04'='Barbara'
        '12-05'='Gérald';      '12-06'='Nicolas';     '12-07'='Ambroise';    '12-08'='Marie'
        '12-09'='Pierre';      '12-10'='Romaric';     '12-11'='Daniel';      '12-12'='Jeanne'
        '12-13'='Lucie';       '12-14'='Odile';       '12-15'='Ninon';       '12-16'='Alice'
        '12-17'='Gaël';        '12-18'='Gatien';      '12-19'='Urbain';      '12-20'='Abraham'
        '12-21'='Thomas';      '12-22'='Françoise';   '12-23'='Armand';      '12-24'='Adèle'
        '12-25'='Noël';        '12-26'='Étienne';     '12-27'='Jean';        '12-28'='Innocents'
        '12-29'='David';       '12-30'='Roger';       '12-31'='Sylvestre'
    }
    $key = (Get-Date).ToString('MM-dd')
    if ($cal.ContainsKey($key)) { return $cal[$key] } else { return '' }
}

function Get-Haversine([double]$Lat1,[double]$Lon1,[double]$Lat2,[double]$Lon2) {
    $R    = 6371
    $dLat = ($Lat2 - $Lat1) * [Math]::PI / 180
    $dLon = ($Lon2 - $Lon1) * [Math]::PI / 180
    $a    = [Math]::Sin($dLat/2)*[Math]::Sin($dLat/2) +
            [Math]::Cos($Lat1*[Math]::PI/180)*[Math]::Cos($Lat2*[Math]::PI/180)*
            [Math]::Sin($dLon/2)*[Math]::Sin($dLon/2)
    return $R * 2 * [Math]::Atan2([Math]::Sqrt($a), [Math]::Sqrt(1-$a))
}

function Get-LocalExtremum([array]$Data) {
    # ConvertFrom-Json turns ISO timestamps into UTC [DateTime] (time zone lost).
    # The Paris time is computed from the index instead: data[i] = Paris midnight + i×10 min
    # (the API is called with from=T00:00&step=10&tz=Europe/Paris).
    $list = [System.Collections.Generic.List[PSCustomObject]]::new()
    for ($i = 1; $i -lt ($Data.Count - 1); $i++) {
        $prev = [double]$Data[$i-1].height
        $curr = [double]$Data[$i].height
        $next = [double]$Data[$i+1].height
        $minutes = $i * 10
        $time = '{0:D2}:{1:D2}' -f [int][math]::Floor($minutes / 60), ($minutes % 60)
        if ($curr -ge $prev -and $curr -gt $next) {
            $list.Add([PSCustomObject]@{
                Time   = $time
                Height = "$([math]::Round($curr, 2)) m"
                Type   = 'HM'; Icon = '🌊'; Label = 'High water'
            })
        } elseif ($curr -le $prev -and $curr -lt $next) {
            $list.Add([PSCustomObject]@{
                Time   = $time
                Height = "$([math]::Round($curr, 2)) m"
                Type   = 'BM'; Icon = '🏖️'; Label = 'Low water'
            })
        }
    }
    return $list.ToArray()
}

# Local ports missing from the API are computed from a reference port and a time offset
# in minutes. Optional list in <root>/tides-local-ports.json (not versioned, template:
# tides-local-ports.example.json):
#   { "town-name": { "label": "Displayed name", "ref": "<api-maree.fr site_id>", "offset_min": 10 } }
# Keys are normalised (lower case, no accents, dashes) as in Get-TideLocalPort.
function Import-TideLocalPort([string]$Path) {
    $table = @{}
    if (-not $Path -or -not (Test-Path $Path)) { return $table }
    try {
        $json = Get-Content $Path -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($p in $json.PSObject.Properties) {
            if ($p.Name.StartsWith('_')) { continue }   # comment keys ("_comment")
            $table[$p.Name.ToLowerInvariant()] = @{ Label = [string]$p.Value.label; Ref = [string]$p.Value.ref; OffsetMin = [int]$p.Value.offset_min }
        }
    } catch { Write-Log "Tides: cannot read $Path ($_), local ports ignored" -Level 'WARN' }
    return $table
}

function Get-TideLocalPort([string]$City) {
    if (-not $City) { return $null }
    $n = $City.Normalize([System.Text.NormalizationForm]::FormD) -replace '\p{Mn}', ''
    $n = ($n.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
    return $script:TidesLocalPorts[$n]
}

# Shifts an "HH:mm" time by N minutes; $null when the result falls outside the day.
function Add-TideMinute([string]$Time, [int]$Minutes) {
    if ($Time -notmatch '^(\d{1,2})[:h](\d{2})$') { return $null }
    $m = [int]$Matches[1] * 60 + [int]$Matches[2] + $Minutes
    if ($m -lt 0 -or $m -ge 1440) { return $null }
    return '{0:D2}:{1:D2}' -f [int][math]::Floor($m / 60), ($m % 60)
}

# Converts the /tide-extrema answer (requested day): extrema + coefficient (highest of the day).
function ConvertFrom-TideExtremum {
    param($Days, [string]$DateStr, [int]$OffsetMin = 0)
    $list = [System.Collections.Generic.List[PSCustomObject]]::new()
    $coef = 0
    $day = @($Days) | Where-Object {
        $d = if ($_.date -is [datetime]) { $_.date.ToString('yyyy-MM-dd') } else { "$($_.date)" }
        $d -eq $DateStr
    } | Select-Object -First 1
    if ($day) {
        foreach ($e in @($day.extrema)) {
            $t = Add-TideMinute -Time ([string]$e.time) -Minutes $OffsetMin
            if (-not $t) { continue }
            $h = "$([math]::Round([double]$e.height, 2)) m"
            if ($e.type -eq 'PM') {
                $list.Add([PSCustomObject]@{ Time = $t; Height = $h; Type = 'HM'; Icon = '🌊'; Label = 'High water' })
                if ($e.coef -and [int]$e.coef -gt $coef) { $coef = [int]$e.coef }
            } else {
                $list.Add([PSCustomObject]@{ Time = $t; Height = $h; Type = 'BM'; Icon = '🏖️'; Label = 'Low water' })
            }
        }
    }
    return [PSCustomObject]@{ Extremes = $list.ToArray(); Coefficient = $(if ($coef -gt 0) { $coef } else { $null }) }
}

# Takes GPS coordinates (geocoded upstream in Build-DailyInfoBlock) and, when the town
# is a known local port, uses its reference port.
function Get-TideData {
    param([double]$Lat, [double]$Lon, [string]$City = '', $OffsetMin = $null)
    if (-not $script:TidesApiKey) { return $null }
    try {
        $dateStr = (Get-Date).ToString('yyyy-MM-dd')
        $base    = 'https://api-maree.fr'
        $key     = $script:TidesApiKey

        # 1. Ports known by the API
        $sitesResp = Invoke-RestMethod -Uri "$base/sites?key=$key" -TimeoutSec 15
        $sites = $sitesResp.sites
        if (-not $sites -or $sites.Count -eq 0) {
            Write-Log 'Tides: /sites list empty or unreachable' -Level 'WARN'
            return $null
        }
        $withDist = @($sites | ForEach-Object {
            [PSCustomObject]@{
                SiteId = $_.site_id
                Name   = $_.site_name
                Dist   = Get-Haversine -Lat1 $Lat -Lon1 $Lon -Lat2 ([double]$_.latitude) -Lon2 ([double]$_.longitude)
            }
        })

        # 2. Reference port: declared local port (tides-local-ports.json), otherwise the nearest one
        $local = Get-TideLocalPort -City $City
        $port1 = $null
        if ($local) { $port1 = $withDist | Where-Object { $_.SiteId -eq $local.Ref } | Select-Object -First 1 }
        if (-not $port1) { $local = $null; $port1 = $withDist | Sort-Object Dist | Select-Object -First 1 }
        $offset      = if ($local) { [int]$local.OffsetMin } else { 0 }
        if ($null -ne $OffsetMin -and "$OffsetMin" -ne '') { $offset = [int]$OffsetMin }
        $displayName = if ($local) { $local.Label } else { $port1.Name }
        $refNote     = if ($offset -ne 0) { '{0} {1}{2} min' -f (($port1.Name -split ' \(')[0]), $(if ($offset -gt 0) { '+' } else { '-' }), [math]::Abs($offset) } else { '' }

        Write-Log "Tides: $displayName (reference port $($port1.Name), $([math]::Round($port1.Dist)) km, offset $offset min)" -Level 'INFO'

        # 3. High/low waters + official coefficient (/tide-extrema)
        $extremes = $null; $coeff = $null; $curveHeights = $null
        try {
            $ex = Invoke-RestMethod -Uri "$base/tide-extrema?site=$($port1.SiteId)&from=$dateStr&to=$dateStr&tz=Europe/Paris&key=$key" -TimeoutSec 15
            $conv = ConvertFrom-TideExtremum -Days $ex.data -DateStr $dateStr -OffsetMin $offset
            if ($conv.Extremes.Count -gt 0) { $extremes = $conv.Extremes; $coeff = $conv.Coefficient }
        } catch {
            Write-Log "Tides: /tide-extrema unavailable ($_), falling back to the height curve" -Level 'WARN'
        }

        # 3a. Heights for the curve (optional: no heights, no curve)
        if ($extremes -and -not $curveHeights) {
            try {
                $wl = Invoke-RestMethod -Uri "$base/water-levels?site=$($port1.SiteId)&from=${dateStr}T00:00&to=${dateStr}T23:59&step=10&tz=Europe/Paris&key=$key" -TimeoutSec 15
                if ($wl -and $wl.data -and @($wl.data).Count -ge 48) { $curveHeights = @($wl.data | ForEach-Object { [double]$_.height }) }
            } catch { Write-Log "Tides: height curve unavailable ($_)" -Level 'WARN' }
        }

        # 3b. Fallback: extrema detected on the height curve; approximate coefficient
        if (-not $extremes) {
            $resp = Invoke-RestMethod -Uri "$base/water-levels?site=$($port1.SiteId)&from=${dateStr}T00:00&to=${dateStr}T23:59&step=10&tz=Europe/Paris&key=$key" -TimeoutSec 15
            if (-not $resp -or -not $resp.data -or $resp.data.Count -lt 3) { return $null }
            # The API already filters on the Paris date (tz=Europe/Paris): do not filter again with [datetime].
            $dayData = @($resp.data)
            $found = Get-LocalExtremum -Data $dayData
            $shifted = [System.Collections.Generic.List[PSCustomObject]]::new()
            foreach ($e in $found) {
                $t = Add-TideMinute -Time $e.Time -Minutes $offset
                if ($t) { $e.Time = $t; $shifted.Add($e) }
            }
            $extremes = $shifted.ToArray()
            $heights = @($dayData | ForEach-Object { [double]$_.height })
            $curveHeights = $heights
            $range   = ($heights | Measure-Object -Maximum).Maximum - ($heights | Measure-Object -Minimum).Minimum
            $coeff   = [math]::Min(120, [math]::Max(20, [int][math]::Round($range / 4.0 * 95)))
        }

        # Mapping to maree.shom.fr for a direct link per port
        $shomMap = @{
            'aber-wrac-h'='ABER_WRAC_H';'anse-de-primel'='PRIMEL';'arcachon'='ARCACHON_EYRAC';'arcachon-jetee-d-eyrac'='ARCACHON_EYRAC'
            'arradon'='ARRADON';'arromanches-les-bains'='ARROMANCHES-LES-BAINS';'audierne'='SAINTE_EVETTE'
            'auray-st-goustan'='FORT-ESPAGNOL';'baie-de-morlaix-carantec'='MORLAIX_PEN_AL_LANN'
            'baie-de-saint-brieuc-le-legue'='LE_LEGUE_BOUEE';'barfleur'='BARFLEUR'
            'belle-ile-le-palais'='LE_PALAIS';'benodet'='BENODET'
            'berck-plage-fort-mahon'='BOUEE_FORT-MAHON';'binic'='BINIC';'biscarrosse'='BISCARROSSE'
            'bordeaux'='LE_MARQUIS';'boucau-bayonne-biarritz'='BOUCAU-BAYONNE'
            'boulogne-sur-mer'='BOULOGNE-SUR-MER';'brest'='BREST';'brignogan-plage'='BRIGNOGAN'
            'calais'='CALAIS';'camaret-sur-mer'='CAMARET-SUR-MER';'cancale'='CANCALE'
            'cap-ferret'='CAP_FERRET';'carteret'='CARTERET';'cayeux-sur-mer'='CAYEUX-SUR-MER'
            'cherbourg'='CHERBOURG';'concarneau'='CONCARNEAU';'cordouan'='CORDOUAN'
            'courseulles-sur-mer'='COURSEULLES_LARGE';'dahouet'='DAHOUET';'dielette'='DIELETTE'
            'dieppe'='DIEPPE';'dives-sur-mer'='DIVES-SUR-MER';'douarnenez'='DOUARNENEZ'
            'dunkerque'='DUNKERQUE';'erquy'='ERQUY_PORT';'etel'='ENTREE_RIVIERE_ETEL'
            'etretat'='ETRETAT';'fecamp'='FECAMP';'fromentine'='BOUEE_FROMENTINE'
            'goury'='GOURY';'grandcamp'='GRANDCAMP';'granville'='ILES_CHAUSEY'
            'graveline'='GRAVELINES';'hoedic'='HOEDIC';'honfleur'='HONFLEUR';'houat'='HOUAT'
            'ile-d-oleron-la-cotiniere'='LA_COTINIERE';'ile-d-yeu'='PORT-JOINVILLE'
            'ile-de-groix-port-tudy'='PORT-TUDY';'ile-de-re-saint-martin'='SAINT-MARTIN_DE_RE'
            'ile-des-hebihens'='SAINT_BRIAC_SUR_MER';'iles-saint-marcouf'='ILES_SAINT-MARCOUF'
            'l-aber-benoit'='ABER_BENOIT_MEAN_RENEAT';'la-rochelle-pallice'='LA_ROCHELLE-PALLICE'
            'la-trinite-sur-mer'='LA_TRINITE-SUR-MER';'laber-ildut-lanildut'='LANILDUT'
            'lacanau-large'='LACANAU_LARGE';'le-conquet'='LE_CONQUET';'le-croisic'='LE_CROISIC'
            'le-guilvinec'='LE_GUILVINEC';'le-havre'='LE_HAVRE';'le-havre-antifer'='ANTIFER'
            'le-logeo'='LE_LOGEO';'le-pouldu'='LE_POULDU';'le-pouliguen'='LE_POULIGUEN'
            'le-treport'='DIEPPE';'les-heaux-de-brehat'='LES_HEAUX-DE-BREHAT'
            'les-sables-d-olonne'='LES_SABLES-D_OLONNE';'lesconil'='LESCONIL'
            'locmariaquer'='LOCMARIAQUER';'locquemeau'='LOCQUEMEAU';'locquirec'='LOCQUIREC'
            'loctudy'='LOCTUDY';'lorient'='PORT-LOUIS_LOCMALO';'mimizan'='MIMIZAN'
            'morgat'='MORGAT';'noirmoutier-l-herbaudiere'='L_HERBAUDIERE'
            'omonville-la-rogue'='OMONVILLE-LA-ROGUE';'ouistreham'='OUISTREHAM'
            'paimpol'='BREHAT_MEN_JOLIGUET';'pauillac'='PAUILLAC';'penerf'='PENERF'
            'penfret-iles-de-glenan'='GLENAN_PENFRET';'penmarch-saint-guenole'='SAINT-GUENOLE'
            'perros-guirec'='PERROS-GUIREC_TRESTRAOU';'ploumanach'='PLOUMANACH'
            'pointe-d-agon'='LES_ARDENTES';'pointe-de-gatseau'='POINTE_DE_GATSEAU'
            'pointe-de-grave-port-bloc'='PORT-BLOC';'pointe-de-saint-gildas'='POINTE_DE_SAINT-GILDAS'
            'pornic'='PORNIC';'pornichet'='PORNICHET';'port-beni'='TREGUIER'
            'port-du-crouesty'='LE_CROUESTY';'port-en-bessin'='PORT-EN-BESSIN'
            'port-louis-locmalo'='PORT-LOUIS_LOCMALO';'port-manech'='PORT_MANECH'
            'port-navalo'='PORT-NAVALO';'portbail'='PORTBAIL';'portsall'='PORTSALL'
            'quiberon-port-haliguen'='PORT-HALIGUEN';'quiberon-port-maria'='PORT-MARIA'
            'richards'='RICHARD';'roscoff'='ILE_DE_BATZ';'royan'='ROYAN';'saint-cast'='SAINT-CAST'
            'saint-germain-sur-ay'='SAINT-GERMAIN-SUR-AY'
            'saint-gilles-croix-de-vie'='ST-GILLES-CROIX-DE-VIE';'saint-jean-de-luz'='SOCOA'
            'saint-malo'='SAINT-MALO';'saint-nazaire'='SAINT-NAZAIRE'
            'saint-quay-portrieux'='SAINT-QUAY-PORTRIEUX';'saint-vaast-la-hougue'='SAINT-VAAST-LA-HOUGUE'
            'saint-valery-en-caux'='SAINT-VALERY-EN-CAUX';'trebeurden'='TREBEURDEN'
            'treguier'='TREGUIER';'trehiguier'='TREHIGUIER';'trez-hir'='TREZ-HIR'
            'trouville-deauville'='DEAUVILLE';'vannes'='PASSAGE_SAINT-ARMEL'
            'vierville'='PORT-EN-BESSIN';'vieux-boucau'='VIEUX-BOUCAU';'wissant'='WISSANT'
        }
        $shomCode = $shomMap[$port1.SiteId]
        $shomUrl  = if ($shomCode) { "https://maree.shom.fr/harbor/${shomCode}/hlt/0" } else { '' }

        return [PSCustomObject]@{
            Extremes    = @($extremes)
            PortName    = $displayName
            RefNote     = $refNote
            Heights     = $curveHeights
            OffsetMin   = $offset
            PortSiteId  = $port1.SiteId
            PortDist    = [int][math]::Round($port1.Dist)
            Coefficient = $coeff
            ShomUrl     = $shomUrl
        }
    } catch {
        Write-Log "Tides API error: $_" -Level 'WARN'
        return $null
    }
}

# Heights: one height every 10 min from midnight (144 points). The curve is shifted
# by OffsetMin (local port). One column every 20 min; white top = high
# mer, orange = basse mer.
function Build-TideCurveHtml {
    param([double[]]$Heights, [int]$OffsetMin = 0, $Extremes = @(), [int]$MaxPx = 54, [int]$MinPx = 6)
    $n = @($Heights).Count
    if ($n -lt 48) { return '' }
    $cols = 72
    $vals = for ($j = 0; $j -lt $cols; $j++) {
        $idx = [math]::Min($n - 1, [math]::Max(0, ($j * 20 - $OffsetMin) / 10.0))
        $i0 = [int][math]::Floor($idx); $i1 = [math]::Min($n - 1, $i0 + 1); $f = $idx - $i0
        $Heights[$i0] * (1 - $f) + $Heights[$i1] * $f
    }
    $min = ($vals | Measure-Object -Minimum).Minimum; $max = ($vals | Measure-Object -Maximum).Maximum
    $span = [math]::Max(0.1, $max - $min)
    $mark = @{}
    foreach ($e in @($Extremes)) {
        if ($e.Time -match '^(\d+):(\d+)$') { $mark[[int][math]::Min($cols - 1, [math]::Round(([int]$Matches[1] * 60 + [int]$Matches[2]) / 20.0))] = $e.Type }
    }
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("<table width='100%' cellpadding='0' cellspacing='0' border='0' style='border-collapse:collapse;'><tr>")
    for ($j = 0; $j -lt $cols; $j++) {
        $h   = [int][math]::Round($MinPx + ($vals[$j] - $min) / $span * ($MaxPx - $MinPx))
        $cap = if ($mark.ContainsKey($j)) { if ($mark[$j] -eq 'HM') { '#ffffff' } else { '#ffcc80' } } else { '#4dd0e1' }
        $top = $MaxPx + 2 - $h
        [void]$sb.Append("<td valign='bottom' style='padding:0 0.5px;font-size:0;line-height:0;'><table width='100%' cellpadding='0' cellspacing='0' border='0'><tr><td height='$top' style='height:${top}px;font-size:0;line-height:0;'>&nbsp;</td></tr><tr><td height='2' bgcolor='$cap' style='height:2px;background:$cap;font-size:0;line-height:0;'>&nbsp;</td></tr><tr><td height='$($h - 2)' bgcolor='#0097a7' style='height:$($h - 2)px;background:#0097a7;font-size:0;line-height:0;'>&nbsp;</td></tr></table></td>")
    }
    [void]$sb.Append('</tr></table>')
    [void]$sb.Append("<table width='100%' cellpadding='0' cellspacing='0' border='0' style='border-collapse:collapse;'><tr><td width='25%' style='font-size:9px;color:#80cbc4;'>00h</td><td width='25%' style='font-size:9px;color:#80cbc4;'>06h</td><td width='25%' style='font-size:9px;color:#80cbc4;'>12h</td><td width='25%' style='font-size:9px;color:#80cbc4;'>18h</td></tr></table>")
    return $sb.ToString()
}

function Get-TideCoeffLevel([int]$Coeff) {
    if ($Coeff -lt 45) { return [PSCustomObject]@{ Key = 'low';   Label = (Tr 'tide.level.low');   Bg = '#1565c0'; Border = '#90caf9' } }
    if ($Coeff -lt 70) { return [PSCustomObject]@{ Key = 'mid';   Label = (Tr 'tide.level.mid');   Bg = '#00838f'; Border = '#b2ebf2' } }
    if ($Coeff -lt 95) { return [PSCustomObject]@{ Key = 'high';  Label = (Tr 'tide.level.high');  Bg = '#ef6c00'; Border = '#ffcc80' } }
    return [PSCustomObject]@{ Key = 'xhigh'; Label = (Tr 'tide.level.xhigh'); Bg = '#c62828'; Border = '#ff8a80' }
}

# Open-Meteo is always read in metric and the alert thresholds stay in °C, km/h and mm: only the
# display is converted. weather_units: metric | imperial | auto (default: from the country).
function Get-WeatherUnit {
    param([PSCustomObject]$Profile)
    $set = if ($Profile.PSObject.Properties['weather_units'] -and $Profile.weather_units) { "$($Profile.weather_units)".ToLowerInvariant() } else { '' }
    if ($set -in 'metric', 'imperial') { return $set }
    $cc = if ($Profile.PSObject.Properties['weather_country_code'] -and $Profile.weather_country_code) { "$($Profile.weather_country_code)".ToUpperInvariant() } else { '' }
    if ($cc -in 'US', 'LR', 'MM') { return 'imperial' }
    'metric'
}

# A metric value as shown to the reader: "18.1°C" / "65°F", "25.2 km/h" / "16 mph", "3.1 mm" / "0.12 in".
# -NoUnit: temperature with "°" only (low end of a range).
function Format-WeatherValue {
    param([ValidateSet('temp', 'wind', 'precip')][string]$Kind, [double]$Value, [string]$Units = 'metric', [switch]$NoUnit)
    $away = [MidpointRounding]::AwayFromZero
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    if ($Units -eq 'imperial') {
        switch ($Kind) {
            'temp'   { $v = [math]::Round($Value * 9 / 5 + 32, $away); $u = '°F' }
            'wind'   { $v = [math]::Round($Value * 0.621371, $away); $u = ' mph' }
            'precip' { $v = [math]::Round($Value / 25.4, 2, $away); $u = ' in' }
        }
    } else {
        $v = $Value
        $u = switch ($Kind) { 'temp' { '°C' } 'wind' { ' km/h' } 'precip' { ' mm' } }
    }
    $text = ([double]$v).ToString($inv)
    if ($NoUnit -and $Kind -eq 'temp') { return "$text°" }
    "$text$u"
}

function Get-WeatherRisk {
    param([PSCustomObject]$Weather, [string]$Units = 'metric')
    $risks = [System.Collections.Generic.List[string]]::new()
    if ($Weather.WeatherCode -in @(95, 96, 99)) { [void]$risks.Add((Tr 'risk.storm')) }
    if ($Weather.TempMax -ge 35)                { [void]$risks.Add((Tr 'risk.heat' (Format-WeatherValue temp $Weather.TempMax $Units))) }
    elseif ($Weather.TempMin -le -5)            { [void]$risks.Add((Tr 'risk.cold' (Format-WeatherValue temp $Weather.TempMin $Units))) }
    if ($Weather.WindMax -ge 80)                { [void]$risks.Add((Tr 'risk.wind_violent' (Format-WeatherValue wind $Weather.WindMax $Units))) }
    elseif ($Weather.WindMax -ge 50)            { [void]$risks.Add((Tr 'risk.wind_strong' (Format-WeatherValue wind $Weather.WindMax $Units))) }
    if ($Weather.PrecipSum -ge 30)              { [void]$risks.Add((Tr 'risk.rain' (Format-WeatherValue precip $Weather.PrecipSum $Units))) }
    if ($Weather.UvIndex -ge 8)                 { [void]$risks.Add((Tr 'risk.uv_very_high' $Weather.UvIndex)) }
    elseif ($Weather.UvIndex -ge 6)             { [void]$risks.Add((Tr 'risk.uv_high' $Weather.UvIndex)) }
    return $risks.ToArray()
}

function Build-DailyInfoHtml {
    param(
        [string]$CityDisplay,
        [PSCustomObject]$Weather,
        [PSCustomObject]$MoonPhase,
        [string]$NameDay,
        [PSCustomObject]$TidesData,
        [string[]]$Risks,
        [bool]$ShowEphemeris,
        [bool]$ShowNameday,
        [bool]$EmbedInHeader = $false,
        [string]$Units = 'metric'
    )
    if (-not $Weather) { return [PSCustomObject]@{ IconCellHtml = ''; BodyHtml = '' } }

    $cd = ConvertTo-HtmlEncoded $CityDisplay
    $sunriseDisp = try { ([datetime]::Parse($Weather.Sunrise)).ToString('HH:mm') } catch { '' }
    $sunsetDisp  = try { ([datetime]::Parse($Weather.Sunset)).ToString('HH:mm')  } catch { '' }

    # ── Icon cell (right-hand column of the title) ───────────────────────────
    $iconCell = [System.Text.StringBuilder]::new()
    [void]$iconCell.AppendLine("        <div style=`"font-size:80px;line-height:1;`">$($Weather.WeatherEmoji)</div>")
    [void]$iconCell.AppendLine("        <div style=`"font-size:11px;color:#b2ebf2;font-weight:bold;margin-top:4px;`">$(ConvertTo-HtmlEncoded $Weather.WeatherLabel)</div>")

    # ── Data strip (4 columns) ───────────────────────────────────────────────
    $body = [System.Text.StringBuilder]::new()
    [void]$body.AppendLine('    <table width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;border-top:1px solid rgba(255,255,255,0.15);">')
    [void]$body.AppendLine('      <tr>')
    [void]$body.AppendLine('        <td class="d6-data" style="padding:10px 12px;text-align:center;vertical-align:middle;border-right:1px solid rgba(255,255,255,0.1);">')
    [void]$body.AppendLine('          <div style="font-size:20px;">🌡️</div>')
    [void]$body.AppendLine("          <div style=`"font-size:13px;font-weight:bold;color:#e0f7fa;margin-top:3px;`">$(Format-WeatherValue temp $Weather.TempMin $Units -NoUnit) / $(Format-WeatherValue temp $Weather.TempMax $Units)</div>")
    [void]$body.AppendLine("          <div style=`"font-size:10px;color:#80cbc4;`">$(Tr 'weather.temps')</div>")
    [void]$body.AppendLine('        </td>')
    [void]$body.AppendLine('        <td class="d6-data" style="padding:10px 12px;text-align:center;vertical-align:middle;border-right:1px solid rgba(255,255,255,0.1);">')
    [void]$body.AppendLine('          <div style="font-size:20px;">💨</div>')
    [void]$body.AppendLine("          <div style=`"font-size:13px;font-weight:bold;color:#e0f7fa;margin-top:3px;`">$(Format-WeatherValue wind $Weather.WindMax $Units)</div>")
    [void]$body.AppendLine("          <div style=`"font-size:10px;color:#80cbc4;`">$(Tr 'weather.wind')</div>")
    [void]$body.AppendLine('        </td>')
    [void]$body.AppendLine('        <td class="d6-data" style="padding:10px 12px;text-align:center;vertical-align:middle;border-right:1px solid rgba(255,255,255,0.1);">')
    [void]$body.AppendLine('          <div style="font-size:20px;">🌧️</div>')
    [void]$body.AppendLine("          <div style=`"font-size:13px;font-weight:bold;color:#e0f7fa;margin-top:3px;`">$(Format-WeatherValue precip $Weather.PrecipSum $Units)</div>")
    [void]$body.AppendLine("          <div style=`"font-size:10px;color:#80cbc4;`">$(Tr 'weather.precip')</div>")
    [void]$body.AppendLine('        </td>')
    [void]$body.AppendLine('        <td class="d6-data" style="padding:10px 12px;text-align:center;vertical-align:middle;">')
    [void]$body.AppendLine('          <div style="font-size:20px;">☀️</div>')
    [void]$body.AppendLine("          <div style=`"font-size:13px;font-weight:bold;color:#ffb74d;margin-top:3px;`">$($Weather.UvIndex)</div>")
    [void]$body.AppendLine("          <div style=`"font-size:10px;color:#80cbc4;`">$(Tr 'weather.uv')</div>")
    [void]$body.AppendLine('        </td>')
    [void]$body.AppendLine('      </tr>')
    [void]$body.AppendLine('    </table>')

    # ── Risks ────────────────────────────────────────────────────────────────
    if ($Risks -and $Risks.Count -gt 0) {
        $risksStr = ConvertTo-HtmlEncoded ($Risks -join ' · ')
        [void]$body.AppendLine('    <div style="background:rgba(100,30,0,0.7);padding:4px 20px;border-top:1px solid rgba(255,150,0,0.3);">')
        [void]$body.AppendLine("      <span style=`"font-size:11px;color:#ffcc80;font-weight:bold;`">⚠️ $risksStr</span>")
        [void]$body.AppendLine('    </div>')
    }

    # ── Ephemeris + name day ─────────────────────────────────────────────────
    $ephemCells = [System.Collections.Generic.List[string]]::new()
    if ($ShowEphemeris -and $sunriseDisp) {
        [void]$ephemCells.Add("          <td class=`"ephem-cell`" style=`"text-align:center;padding:5px 8px;font-size:11px;color:#80cbc4;border-right:1px solid rgba(255,255,255,0.1);`">$(Tr 'ephem.sunrise')<br><strong style=`"color:#b2ebf2;`">$sunriseDisp</strong></td>")
        [void]$ephemCells.Add("          <td class=`"ephem-cell`" style=`"text-align:center;padding:5px 8px;font-size:11px;color:#80cbc4;border-right:1px solid rgba(255,255,255,0.1);`">$(Tr 'ephem.sunset')<br><strong style=`"color:#b2ebf2;`">$sunsetDisp</strong></td>")
    }
    if ($ShowEphemeris -and $MoonPhase) {
        $moonEsc = ConvertTo-HtmlEncoded $MoonPhase.Label
        [void]$ephemCells.Add("          <td class=`"ephem-cell`" style=`"text-align:center;padding:5px 8px;font-size:11px;color:#80cbc4;border-right:1px solid rgba(255,255,255,0.1);`">$($MoonPhase.Emoji) $(Tr 'ephem.moon')<br><strong style=`"color:#b2ebf2;`">$moonEsc</strong> ($(Tr 'ephem.moon_age' $MoonPhase.AgeDays))</td>")
    }
    if ($ShowNameday -and $NameDay) {
        $ndEsc = ConvertTo-HtmlEncoded $NameDay
        [void]$ephemCells.Add("          <td class=`"fete-cell`" style=`"text-align:center;padding:5px 8px;font-size:11px;color:#80cbc4;`">$(Tr 'ephem.nameday')<br><strong style=`"color:#b2ebf2;`">$ndEsc</strong></td>")
    }
    if ($ephemCells.Count -gt 0) {
        [void]$body.AppendLine('    <table width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;border-top:1px solid rgba(255,255,255,0.1);">')
        [void]$body.AppendLine('      <tr>')
        foreach ($cell in $ephemCells) { [void]$body.AppendLine($cell) }
        [void]$body.AppendLine('      </tr>')
        [void]$body.AppendLine('    </table>')
    }

    # ── Tides (cells + source strip + curve link) ────────────────────────────
    if ($TidesData -and $TidesData.Extremes -and $TidesData.Extremes.Count -gt 0) {
        $portDisp   = ConvertTo-HtmlEncoded $TidesData.PortName
        if ($TidesData.PSObject.Properties['RefNote'] -and $TidesData.RefNote) { $portDisp += " <span style='font-weight:normal;color:#80cbc4;'>($(ConvertTo-HtmlEncoded $TidesData.RefNote))</span>" }
        $curveLink  = if ($TidesData.ShomUrl) { "<a href='$($TidesData.ShomUrl)' style='color:#4dd0e1;font-size:10px;text-decoration:none;float:right;padding-right:8px;' target='_blank'>$(Tr 'tide.shom_link')</a>" } else { '' }
        $hasCoeff   = [bool]$TidesData.Coefficient
        [void]$body.AppendLine('    <table width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;border-top:1px solid rgba(255,255,255,0.1);">')
        [void]$body.AppendLine('      <tr>')
        [void]$body.AppendLine("        <td style='background:rgba(0,131,143,0.25);padding:6px 20px;font-size:10px;color:#80cbc4;'>$(Tr 'tide.title') &middot; <strong style='color:#b2ebf2;'>$portDisp</strong>$curveLink</td>")
        if ($hasCoeff) {
            $lv   = Get-TideCoeffLevel -Coeff ([int]$TidesData.Coefficient)
            $size = if ([int]$TidesData.Coefficient -ge 100) { 17 } else { 20 }
            [void]$body.AppendLine("        <td rowspan='2' width='84' align='center' valign='middle' style='padding:6px 8px;'><div style='font-size:9px;color:#80cbc4;letter-spacing:1px;'>$(Tr 'tide.coeff')</div><table cellpadding='0' cellspacing='0' border='0' align='center' style='margin:2px auto;'><tr><td width='50' height='50' align='center' valign='middle' style='width:50px;height:50px;border-radius:25px;background:$($lv.Bg);border:2px solid $($lv.Border);color:#ffffff;font-size:${size}px;line-height:1;font-weight:800;white-space:nowrap;word-break:keep-all;-webkit-text-size-adjust:none;text-size-adjust:none;'><span style='white-space:nowrap;'>$($TidesData.Coefficient)</span></td></tr></table><div style='font-size:10px;font-weight:700;color:$($lv.Border);margin-top:3px;'>$($lv.Label)</div></td>")
        }
        [void]$body.AppendLine('      </tr>')
        [void]$body.AppendLine('      <tr><td>')
        if ($TidesData.PSObject.Properties['Heights'] -and $TidesData.Heights) {
            $curveOffset = if ($TidesData.PSObject.Properties['OffsetMin']) { [int]$TidesData.OffsetMin } else { 0 }
            $curveHtml = Build-TideCurveHtml -Heights ([double[]]$TidesData.Heights) -OffsetMin $curveOffset -Extremes $TidesData.Extremes
            if ($curveHtml) { [void]$body.AppendLine("        <div style='padding:8px 20px 2px;'>$curveHtml</div>") }
        }
        [void]$body.AppendLine('        <table width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;"><tr>')
        $exArr = $TidesData.Extremes
        for ($idx = 0; $idx -lt 4; $idx++) {
            $br = if ($idx -lt 3) { 'border-right:1px solid rgba(255,255,255,0.1);' } else { '' }
            if ($idx -lt $exArr.Count) {
                $e = $exArr[$idx]
                [void]$body.AppendLine("          <td style='text-align:center;padding:6px 8px;${br}width:25%;'><div style='font-size:14px;'>$($e.Icon)</div><div style='font-size:12px;font-weight:700;color:#e0f7fa;'>$($e.Time)</div><div style='font-size:9px;color:#80cbc4;'>$(Tr "tide.$($e.Type)") $($e.Height)</div></td>")
            } else {
                [void]$body.AppendLine("          <td style='width:25%;${br}'></td>")
            }
        }
        [void]$body.AppendLine('        </tr></table>')
        [void]$body.AppendLine('      </td></tr></table>')
    }

    return [PSCustomObject]@{
        IconCellHtml = $iconCell.ToString()
        BodyHtml     = $body.ToString()
    }
}

function Build-DailyInfoBlock {
    param([PSCustomObject]$Profile)

    # Gate
    $enabled = $Profile.PSObject.Properties['weather_enabled'] -and $Profile.weather_enabled
    if (-not $enabled) { return '' }
    $city = if ($Profile.PSObject.Properties['weather_city'] -and $Profile.weather_city) {
        $Profile.weather_city.Trim() } else { '' }
    if (-not $city) { return '' }
    $cc = if ($Profile.PSObject.Properties['weather_country_code'] -and $Profile.weather_country_code) {
        $Profile.weather_country_code } else { 'FR' }

    # Geocoding
    $geo = Get-GeoCoordinate -City $city -CountryCode $cc
    if (-not $geo) { return '' }

    # Weather
    $weather = Get-OpenMeteoWeather -Lat $geo.Lat -Lon $geo.Lon
    if (-not $weather) { return '' }

    # Options
    $showEphemeris = -not ($Profile.PSObject.Properties['weather_ephemeris']) -or $Profile.weather_ephemeris
    $showNameday   = -not ($Profile.PSObject.Properties['weather_nameday'])   -or $Profile.weather_nameday
    $showTides     = $Profile.PSObject.Properties['weather_tides'] -and $Profile.weather_tides

    $moonPhase = if ($showEphemeris) { Get-MoonPhase } else { $null }
    $nameDay   = if ($showNameday -and $script:StringsLang -eq 'fr') { Get-NameDay } else { '' }

    $tidesData = $null
    if ($showTides) {
        $tidesCity = if ($Profile.PSObject.Properties['weather_tides_city'] -and $Profile.weather_tides_city) {
            $Profile.weather_tides_city.Trim() } else { '' }
        if ($tidesCity) {
            # Port set explicitly — geocode it separately
            $tidesGeo = Get-GeoCoordinate -City $tidesCity -CountryCode 'FR'
            $tidesLat = if ($tidesGeo) { $tidesGeo.Lat } else { $geo.Lat }
            $tidesLon = if ($tidesGeo) { $tidesGeo.Lon } else { $geo.Lon }
        } else {
            # Empty → automatic detection from the weather town (already geocoded)
            $tidesLat = $geo.Lat
            $tidesLon = $geo.Lon
        }
        $tidesOffset = if ($Profile.PSObject.Properties['weather_tides_offset_min']) { $Profile.weather_tides_offset_min } else { $null }
        $tidesData = Get-TideData -Lat $tidesLat -Lon $tidesLon -City $tidesCity -OffsetMin $tidesOffset
    }

    $units = Get-WeatherUnit $Profile
    $risks = Get-WeatherRisk -Weather $weather -Units $units
    $cityDisplay = if ($geo.Region) { "$($geo.CityName), $($geo.Region)" } else { $geo.CityName }

    return Build-DailyInfoHtml -CityDisplay $cityDisplay -Weather $weather `
                               -MoonPhase $moonPhase -NameDay $nameDay `
                               -TidesData $tidesData -Risks $risks `
                               -ShowEphemeris $showEphemeris -ShowNameday $showNameday `
                               -EmbedInHeader $true -Units $units
}
