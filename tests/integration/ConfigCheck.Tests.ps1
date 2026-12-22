#Requires -Version 7.4
# Issue #21: configuration check. At startup the interface checks feeds.json and every profile.json, writes a
# summary and one line per problem in the shared log, shows the problems on the dashboard and on the
# subscriber page, and the Logs page can show only warnings and errors.
# Real server (uvicorn) on two disposable Mosaic folders: a valid one and one with broken profiles.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Configuration check (issue #21)' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $script:repo = Get-RepoRoot
        $script:tmp  = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-check-$PID-$(Get-Random)"

        function New-DataDir([string]$Name) {
            $d = Join-Path $script:tmp $Name
            New-Item -ItemType Directory -Path "$d/users" -Force | Out-Null
            Copy-Item "$script:repo/prompts" $d -Recurse
            Copy-Item "$script:repo/.env.example" $d
            Copy-Item "$script:repo/feeds.example.json" "$d/feeds.json"
            Set-Content "$d/.env" "SETUP_COMPLETED=true`n" -NoNewline
            $d
        }
        $script:firstCat = @((Get-Content "$script:repo/feeds.example.json" -Raw | ConvertFrom-Json).categories)[0].name
        function New-Profile([string]$Data, [string]$Dir, [hashtable]$Changes = @{}, [string]$Raw = '') {
            New-Item -ItemType Directory "$Data/users/$Dir" -Force | Out-Null
            if ($Raw) { Set-Content "$Data/users/$Dir/profile.json" $Raw -NoNewline; return }
            $p = [ordered]@{ name = $Dir; email = "$Dir@example.invalid"; enabled = $true; language = 'en'
                             categories = @($script:firstCat); delivery_time = '07:00'; frequency = 'daily'; description = 'Reader' }
            foreach ($k in $Changes.Keys) { $p[$k] = $Changes[$k] }
            $p | ConvertTo-Json -Depth 5 | Set-Content "$Data/users/$Dir/profile.json"
        }
        # The problem banner of the dashboard only (the list of subscribers links them too)
        function Get-Banner([string]$Html) {
            $m = [regex]::Match($Html, '(?s)<div[^>]*id="configProblems".*?</ul>')
            if ($m.Success) { $m.Value } else { '' }
        }
        function Get-Log([string]$File) { if (Test-Path $File) { Get-Content $File -Raw } else { '' } }

        # A valid install
        $script:good = New-DataDir 'good'
        New-Profile $script:good 'alice'
        $script:goodLog = Join-Path $script:tmp 'good.log'
        $script:uiGood = Start-MosaicUi -DataDir $script:good -Port 18680 -LogFile $script:goodLog

        # An install with broken profiles
        $script:bad = New-DataDir 'bad'
        New-Profile $script:bad 'fine'
        New-Profile $script:bad 'bad_time' @{ delivery_time = '99:99' }
        New-Profile $script:bad 'lost_cats' @{ categories = @('Nope', 'Gone') }
        New-Profile $script:bad 'no_email' @{ email = '' }
        New-Profile $script:bad 'damaged' -Raw '{"name": "damaged", "ema'
        New-Profile $script:bad 'paused' @{ enabled = $false; delivery_time = '99:99' }
        $script:badLog = Join-Path $script:tmp 'bad.log'
        $script:uiBad = Start-MosaicUi -DataDir $script:bad -Port 18681 -LogFile $script:badLog

        function Invoke-Good([string]$Path, [string]$Lang = '') { Invoke-MosaicUi -Ui $script:uiGood -Path $Path -Lang $Lang }
        function Invoke-Bad([string]$Path, [string]$Lang = '') { Invoke-MosaicUi -Ui $script:uiBad -Path $Path -Lang $Lang }
    }

    AfterAll {
        if ($script:uiGood) { Stop-MosaicUi $script:uiGood }
        if ($script:uiBad) { Stop-MosaicUi $script:uiBad }
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context 'a valid install' {
        It 'logs a summary with no problem at startup' {
            Get-Log $script:goodLog | Should-MatchString '\[INFO\] \[CHECK\] Configuration check: 1 subscriber\(s\), 0 problem\(s\)'
        }

        It 'shows no problem banner' {
            (Invoke-Good '/').Content | Should-NotMatchString 'id="configProblems"'
            (Invoke-Good '/users/alice').Content | Should-NotMatchString 'id="userConfigProblems"'
        }
    }

    Context 'broken profiles: startup log' {
        BeforeAll { $script:log = Get-Log $script:badLog }

        It 'logs the summary' {
            $script:log | Should-MatchString '\[INFO\] \[CHECK\] Configuration check: 6 subscriber\(s\), [1-9]\d* problem\(s\)'
        }

        It 'logs an invalid delivery time as an ERROR' {
            $script:log | Should-MatchString '\[ERROR\] \[CHECK\] bad_time: .*99:99'
        }

        It 'logs categories missing from feeds.json as an ERROR when none is left' {
            $script:log | Should-MatchString '\[ERROR\] \[CHECK\] lost_cats: .*Nope'
        }

        It 'logs a missing e-mail address as an ERROR' {
            $script:log | Should-MatchString '\[ERROR\] \[CHECK\] no_email: '
        }

        It 'logs a damaged profile.json as an ERROR' {
            $script:log | Should-MatchString '\[ERROR\] \[CHECK\] damaged: .*profile\.json'
        }

        It 'does not report a paused subscriber or a valid one' {
            $script:log | Should-NotMatchString '\[CHECK\] (paused|fine):'
        }
    }

    Context 'broken profiles: interface' {
        BeforeAll { $script:dash = Get-Banner (Invoke-Bad '/').Content }

        It 'shows a banner on the dashboard with a link to each subscriber' {
            $script:dash | Should-MatchString 'configProblems'
            foreach ($d in 'bad_time', 'lost_cats', 'no_email', 'damaged') { $script:dash | Should-MatchString "href=`"/users/$d`"" }
            $script:dash | Should-NotMatchString 'href="/users/(paused|fine)"'
        }

        It 'shows the banner in French' {
            Get-Banner (Invoke-Bad '/' 'fr').Content | Should-MatchString 'Heure d(&#39;|.)envoi « 99:99 »'
        }

        It 'shows the problems of a subscriber on its page' {
            $page = (Invoke-Bad '/users/bad_time').Content
            $page | Should-MatchString 'id="userConfigProblems"'
            $page | Should-MatchString '99:99'
            (Invoke-Bad '/users/fine').Content | Should-NotMatchString 'id="userConfigProblems"'
        }

        It 'checks again at each display (a fixed profile leaves the banner)' {
            New-Profile $script:bad 'no_email' @{ email = 'fixed@example.invalid' }
            $banner = Get-Banner (Invoke-Bad '/').Content
            $banner | Should-MatchString 'href="/users/bad_time"'
            $banner | Should-NotMatchString 'href="/users/no_email"'
        }
    }

    Context 'Scoring problems of the latest newsletters (issue #28)' {
        BeforeAll {
            function Set-Outcome([string]$Dir, [string]$Date, [string]$Status, [int]$Scored = 0) {
                [ordered]@{ date = $Date; results = @([ordered]@{ variant = 'default'; status = $Status; scored = $Scored; expected = 160; reason = 'Scoring JSON parsing error <b>x</b>' }) } |
                    ConvertTo-Json -Depth 5 | Set-Content "$script:good/users/$Dir/last_scoring.json"
            }
            function Get-ScoringBanner([string]$Html) {
                $m = [regex]::Match($Html, '(?s)<div[^>]*id="scoringProblems".*?</div>')
                if ($m.Success) { $m.Value } else { '' }
            }
        }
        AfterAll { Remove-Item "$script:good/users/alice/last_scoring.json" -ErrorAction SilentlyContinue }

        It 'shows a newsletter of today built without scores, with the reason' {
            Set-Outcome 'alice' (Get-Date -Format 'yyyy-MM-dd') 'Missing'
            $b = Get-ScoringBanner (Invoke-Good '/').Content
            $b | Should-MatchString 'href="/users/alice"'
            $b | Should-MatchString 'without scores'
            $b | Should-MatchString 'Scoring JSON parsing error &lt;b&gt;x&lt;/b&gt;'
        }

        It 'shows a partial scoring of yesterday with its counts, in French too' {
            Set-Outcome 'alice' (Get-Date).AddDays(-1).ToString('yyyy-MM-dd') 'Partial' 150
            (Get-ScoringBanner (Invoke-Good '/').Content) | Should-MatchString '150/160'
            (Get-ScoringBanner (Invoke-Good '/' 'fr').Content) | Should-MatchString 'notes partielles'
        }

        It 'forgets a problem older than yesterday, and a complete scoring' {
            Set-Outcome 'alice' (Get-Date).AddDays(-2).ToString('yyyy-MM-dd') 'Missing'
            Get-ScoringBanner (Invoke-Good '/').Content | Should-BeString ''
            Set-Outcome 'alice' (Get-Date -Format 'yyyy-MM-dd') 'Complete after retry' 160
            Get-ScoringBanner (Invoke-Good '/').Content | Should-BeString ''
        }

        It 'ignores a damaged outcome file' {
            Set-Content "$script:good/users/alice/last_scoring.json" '{"date": "20' -NoNewline
            (Invoke-Good '/').StatusCode | Should-Be 200
        }
    }

    Context 'Logs page' {
        It 'offers the level filter' {
            $page = (Invoke-Bad '/logs').Content
            $page | Should-MatchString 'id="logFilterAll"'
            $page | Should-MatchString 'id="logFilterProblems"'
        }

        It 'gives only the WARN and ERROR lines, with their line numbers' {
            $d = (Invoke-Bad '/api/logs?level=problems').Content | ConvertFrom-Json
            @($d.lines).Count | Should-BeGreaterThanOrEqual 4
            foreach ($l in $d.lines) { $l | Should-MatchString '\[(WARN|ERROR)\]' }
            @($d.indexes).Count | Should-Be @($d.lines).Count
            $all = (Invoke-Bad '/api/logs?n=100000').Content | ConvertFrom-Json
            $all.lines[$d.indexes[0] - $all.cursor] | Should-BeString $d.lines[0]
        }

        It 'counts the WARN and ERROR lines of the log' {
            $r = Invoke-Bad '/api/logs/levels'
            $r.StatusCode | Should-Be 200
            $d = $r.Content | ConvertFrom-Json
            $d.error | Should-BeGreaterThanOrEqual 4
            $null -ne $d.warn | Should-BeTrue
        }
    }
}
