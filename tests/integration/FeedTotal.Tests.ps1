#Requires -Version 7.4
# Page of a subscriber: what the browser needs to show the total of the feeds and the time a newsletter takes.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Time of a generation, from the feeds selected' -Tag 'Integration' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        . "$(Get-RepoRoot)/lib/Mosaic.State.ps1"
        $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-total-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        @('SETUP_COMPLETED=true', 'UI_LANGUAGE=en') | Set-Content (New-Item "$script:data/.env" -Force)
        @{ categories = @(@{ name = 'AI'; emoji = '📁'; feeds = @(@{ name = 'One'; url = 'https://one.example/rss' }, @{ name = 'Two'; url = 'https://two.example/rss' }) }) } |
            ConvertTo-Json -Depth 5 | Set-Content "$script:data/feeds.json"
        foreach ($name in 'ann', 'bob', 'zoe') {
            @{ name = $name; email = "$name@example.com"; enabled = $true; categories = @('AI'); delivery_time = '07:00' } |
                ConvertTo-Json | Set-Content (New-Item "$script:data/users/$name/profile.json" -Force)
        }
        $script:ui = Start-MosaicUi -DataDir $script:data -Port 18747

        # A generation: 60 s whatever the feeds, then the scoring and the summaries
        function Add-Run([string]$User, [int]$Day, [int]$Feeds, [int]$Scoring, [int]$Summaries, [string]$Model = 'small', [string]$Result = 'sent', [string]$Variant = 'default', [int]$Minute = 0) {
            $start = [datetime]::new(2026, 12, $Day, 6, $Minute, 0)
            $format = { param($d) $d.ToString('yyyy-MM-ddTHH:mm:ss', [cultureinfo]::InvariantCulture) }
            [void](Invoke-StateDb -Root $script:data -Command 'run-add' -Data @{ record = @{
                user = $User; date = (& $format $start).Substring(0, 10); variant = $Variant; result = $Result
                started = (& $format $start); finished = (& $format $start.AddSeconds(60 + $Scoring + $Summaries))
                sources = @{ rss = $Feeds - 1; youtube = 1 }; times = @{ collection = 50; scoring = $Scoring; summaries = $Summaries; total = 60 + $Scoring + $Summaries }
                llm = @(@{ pass = 'scoring'; provider = 'ollama'; model = $Model; mode = 'fast' }, @{ pass = 'summaries'; provider = 'ollama'; model = 'tiny'; mode = 'fast' }) } })
        }
        function Clear-Run { Remove-Item "$script:data/state" -Recurse -Force -ErrorAction SilentlyContinue }
        function Get-Page([string]$User) { (Invoke-MosaicUi $script:ui -Path "/users/$User" -Lang 'en').Content }
        # "fixed seconds+seconds per feed" of each past generation sent to the page
        function Get-Estimate([string]$User) {
            if ((Get-Page $User) -notmatch 'const PAST_RUNS = (\[.*?\]);') { throw 'PAST_RUNS not in the page' }
            (@(ConvertFrom-Json $Matches[1] -NoEnumerate) | ForEach-Object { $_ | ForEach-Object { "$($_[0])+$($_[1])" } }) -join ' '
        }
    }
    BeforeEach { Clear-Run }
    AfterAll {
        Stop-MosaicUi $script:ui
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'sends nothing without enough history, and the page still works' {
        Get-Estimate 'ann' | Should-BeString ''
        Add-Run 'ann' 1 10 200 100
        Add-Run 'ann' 2 10 200 100
        Get-Estimate 'ann' | Should-BeString ''
    }

    It 'splits each generation into a fixed part and a part for each feed, latest first' {
        Add-Run 'ann' 1 10 200 100
        Add-Run 'ann' 2 20 200 100
        Add-Run 'ann' 3 10 300 100
        Add-Run 'bob' 4 10 900 100
        Get-Estimate 'ann' | Should-BeString '60+40 60+15 60+30'
    }

    It 'keeps the last 7 generations' {
        1..9 | ForEach-Object { Add-Run 'ann' $_ 10 ($_ * 100) 0 }
        Get-Estimate 'ann' | Should-BeString '60+90 60+80 60+70 60+60 60+50 60+40 60+30'
    }

    It 'uses only the generations made with the models of the last one' {
        1..3 | ForEach-Object { Add-Run 'ann' $_ 10 900 100 'big' }
        4..6 | ForEach-Object { Add-Run 'ann' $_ 10 200 100 }
        Get-Estimate 'ann' | Should-BeString '60+30 60+30 60+30'
    }

    It 'completes a short history with the other subscribers, its own generations first' {
        Add-Run 'ann' 1 10 200 100
        Add-Run 'bob' 2 10 300 100
        Add-Run 'bob' 3 10 400 100
        Add-Run 'bob' 4 10 900 100 'big'
        Get-Estimate 'ann' | Should-BeString '60+30 60+50 60+40'
    }

    It 'uses the other subscribers for a new one' {
        1..3 | ForEach-Object { Add-Run 'bob' $_ 10 200 100 }
        Get-Estimate 'zoe' | Should-BeString '60+30 60+30 60+30'
    }

    It 'leaves out the tests and the newsletters without content' {
        1..3 | ForEach-Object { Add-Run 'ann' $_ 10 200 100 }
        Add-Run 'ann' 4 10 900 100 -Result 'dry-run'
        Add-Run 'ann' 5 10 900 100 -Result 'skipped'
        Get-Estimate 'ann' | Should-BeString '60+30 60+30 60+30'
    }

    It 'counts the two newsletters of a comparison as one generation' {
        1..3 | ForEach-Object {
            Add-Run 'ann' $_ 10 200 100 -Variant 'local'                # 06:00:00 to 06:06:00
            Add-Run 'ann' $_ 10 200 100 -Variant 'other' -Minute 5      # 06:05:00 to 06:11:00
        }
        Get-Estimate 'ann' | Should-BeString '60+60 60+60 60+60'
    }

    It 'says that the time planned for a first newsletter is not measured' {
        1..3 | ForEach-Object { Add-Run 'bob' $_ 10 200 100 }
        Get-Page 'zoe' | Should-MatchString '20 min planned until the first newsletter'
        Get-Page 'bob' | Should-MatchString 'about 6 min of generation'
    }
}
