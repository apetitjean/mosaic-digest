#Requires -Version 7.4
# Issue #14: a subscriber's delivery time and description are checked the same way on creation and on update,
# before anything is written; an invalid profile.json left by an older version never breaks a page.
# Real server (uvicorn) on a disposable Mosaic folder.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Subscriber validation (issue #14)' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $script:repo = Get-RepoRoot
        $script:port = 18660
        $script:tmp  = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-profval-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        New-Item -ItemType Directory -Path "$script:data/users" -Force | Out-Null
        Copy-Item "$script:repo/prompts" $script:data -Recurse
        Copy-Item "$script:repo/.env.example" $script:data
        Copy-Item "$script:repo/feeds.example.json" "$script:data/feeds.json"
        Set-Content "$script:data/.env" "SETUP_COMPLETED=true`n" -NoNewline
        $script:ui = Start-MosaicUi -DataDir $script:data -Port $script:port

        function Invoke-Ui([string]$Method, [string]$Path, $Form) {
            if ($null -eq $Form) { Invoke-MosaicUi -Ui $script:ui -Method $Method -Path $Path }
            else { Invoke-MosaicUi -Ui $script:ui -Method $Method -Path $Path -Form $Form }
        }
        function New-Subscriber([string]$Name, [string]$Time = '07:00', [string]$Description = '') {
            Invoke-Ui POST '/users' @{ name = $Name; email = 'reader@example.invalid'; delivery_time = $Time; description = $Description }
        }
        function Get-Profile([string]$Dir) { Get-Content "$script:data/users/$Dir/profile.json" -Raw | ConvertFrom-Json }
        function Save-Subscriber([string]$Dir, [hashtable]$Extra) {
            $form = @{ email = 'reader@example.invalid'; delivery_time = '07:00' }
            foreach ($k in $Extra.Keys) { $form[$k] = $Extra[$k] }
            Invoke-Ui POST "/users/$Dir" $form
        }
    }

    AfterAll {
        if ($script:ui) { Stop-MosaicUi $script:ui }
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context 'delivery time on creation' {
        It 'accepts <time>' -ForEach @(
            @{ time = '00:00'; stored = '00:00'; dir = 'time_a' }
            @{ time = '23:59'; stored = '23:59'; dir = 'time_b' }
            @{ time = '7:05';  stored = '07:05'; dir = 'time_c' }
            @{ time = '';      stored = '';      dir = 'time_d' }
        ) {
            $r = New-Subscriber $dir $time
            $r.StatusCode | Should-Be 303
            $r.Location | Should-BeString "/users/$dir"
            (Get-Profile $dir).delivery_time | Should-BeString $stored
        }

        It 'refuses <time> and creates nothing' -ForEach @(
            @{ time = '99:99'; dir = 'bad_a' }
            @{ time = '24:00'; dir = 'bad_b' }
            @{ time = '12:60'; dir = 'bad_c' }
            @{ time = '7h';    dir = 'bad_d' }
        ) {
            $r = New-Subscriber $dir $time
            $r.StatusCode | Should-Be 303
            $r.Location | Should-BeLikeString '/users/new?*toast_type=danger*'
            Test-Path "$script:data/users/$dir" | Should-BeFalse
        }

        It 'sends the setup wizard back to its own step' {
            $r = Invoke-Ui POST '/users' @{ name = 'wizard_bad'; email = 'reader@example.invalid'; delivery_time = '25:00'; next = '/setup/6' }
            $r.Location | Should-BeLikeString '/setup/5?*toast_type=danger*'
            Test-Path "$script:data/users/wizard_bad" | Should-BeFalse
        }
    }

    Context 'description on creation' {
        It 'accepts 4,000 characters' {
            (New-Subscriber 'desc_ok' '07:00' ('a' * 4000)).Location | Should-BeString '/users/desc_ok'
            (Get-Profile 'desc_ok').description.Length | Should-Be 4000
        }

        It 'refuses 4,001 characters instead of cutting them, and creates nothing' {
            $r = New-Subscriber 'desc_long' '07:00' ('a' * 4001)
            $r.Location | Should-BeLikeString '/users/new?*toast_type=danger*'
            Test-Path "$script:data/users/desc_long" | Should-BeFalse
        }
    }

    Context 'update' {
        BeforeAll { New-Subscriber 'upd' '06:30' 'first' | Out-Null }

        It 'refuses <time> and leaves profile.json untouched' -ForEach @(
            @{ time = '99:99' }, @{ time = '24:00' }, @{ time = '12:60' }, @{ time = '7h' }
        ) {
            $before = Get-Content "$script:data/users/upd/profile.json" -Raw
            $r = Save-Subscriber 'upd' @{ delivery_time = $time }
            $r.StatusCode | Should-Be 303
            $r.Location | Should-BeLikeString '/users/upd?*toast_type=danger*'
            Get-Content "$script:data/users/upd/profile.json" -Raw | Should-BeString $before
        }

        It 'accepts 23:59 and an empty time' {
            (Save-Subscriber 'upd' @{ delivery_time = '23:59' }).Location | Should-BeLikeString '/users/upd*'
            (Get-Profile 'upd').delivery_time | Should-BeString '23:59'
            Save-Subscriber 'upd' @{ delivery_time = '' } | Out-Null
            (Get-Profile 'upd').delivery_time | Should-BeString ''
        }

        It 'accepts 4,000 characters of description and refuses 4,001' {
            Save-Subscriber 'upd' @{ profile_description = ('b' * 4000) } | Out-Null
            (Get-Profile 'upd').description.Length | Should-Be 4000
            $r = Save-Subscriber 'upd' @{ profile_description = ('b' * 4001) }
            $r.Location | Should-BeLikeString '/users/upd?*toast_type=danger*'
            (Get-Profile 'upd').description.Length | Should-Be 4000
        }
    }

    Context 'an invalid profile.json written by an older version or by hand' {
        BeforeAll {
            New-Subscriber 'legacy' '08:00' | Out-Null
            $p = Get-Profile 'legacy'
            $p.delivery_time = '99:99'
            $p | ConvertTo-Json -Depth 10 | Set-Content "$script:data/users/legacy/profile.json"
        }

        It 'still opens the subscriber page' {
            (Invoke-Ui GET '/users/legacy' $null).StatusCode | Should-Be 200
        }

        It 'still opens the dashboard' {
            (Invoke-Ui GET '/' $null).StatusCode | Should-Be 200
        }

        It 'still creates another subscriber (schedule reference rebuilt)' {
            (New-Subscriber 'after_legacy' '09:00').Location | Should-BeString '/users/after_legacy'
        }
    }
}
