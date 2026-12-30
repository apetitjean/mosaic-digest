#Requires -Version 7.4
# Scheduler (tools/Invoke-MosaicScheduler.ps1): trigger files, schedule rules, queue.
# The clock is injected and no generation is started (launcher and job detection are replaced),
# except in the last two blocks, which need /proc (Linux) and start real processes.

BeforeDiscovery {
    $noProc = -not (Test-Path /proc/self/cmdline)
}

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"

    $script:root = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-sched-$PID-$(Get-Random)"
    New-Item -ItemType Directory -Path "$script:root/users" -Force | Out-Null
    $script:savedEnv = @{ MOSAIC_DIR = $env:MOSAIC_DIR; MOSAIC_LOG_FILE = $env:MOSAIC_LOG_FILE; MOSAIC_TIMEZONE = $env:MOSAIC_TIMEZONE }
    $env:MOSAIC_DIR = $script:root
    $env:MOSAIC_LOG_FILE = "$script:root/newsletter.log"
    . "$(Get-RepoRoot)/tools/Invoke-MosaicScheduler.ps1" -NoRun

    function New-Profile([string]$Dir, [hashtable]$P) {
        New-Item -ItemType Directory -Path "$script:root/users/$Dir" -Force | Out-Null
        $P | ConvertTo-Json | Set-Content "$script:root/users/$Dir/profile.json" -Encoding UTF8
    }
    # Queue state in the state database (issue #22)
    function Get-Queue { Invoke-StateDb -Root $script:root -Command 'queue-get' }
    function Get-SchedulerLog { Get-Content $env:MOSAIC_LOG_FILE -Raw }
    # 2026-12-14 is a Monday
    $script:mon = [datetime]'2026-12-14'; $script:sat = [datetime]'2026-12-19'; $script:sun = [datetime]'2026-12-20'
}

AfterAll {
    foreach ($k in $script:savedEnv.Keys) { Set-Item "env:$k" $script:savedEnv[$k] }
    Remove-Item $script:root -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Get-GenerationPlan (start times worked out from the durations)' {
    BeforeAll {
        function New-Delivery([string]$User, [string]$Due) { [pscustomobject]@{ user = $User; type = 'daily'; due = [datetime]$Due } }
        function Get-Start($Plan) { @($Plan | ForEach-Object { "$($_.user) $($_.start.ToString('yyyy-MM-dd HH:mm'))" }) }
    }

    It '<Minutes> min of generation, delivery <Due> -> start <Start>' -ForEach @(
        @{ Minutes = 8;  Due = '2026-12-14 07:00'; Start = '2026-12-14 06:47' }
        @{ Minutes = 70; Due = '2026-12-14 07:00'; Start = '2026-12-14 05:45' }
        @{ Minutes = 8;  Due = '2026-12-14 00:10'; Start = '2026-12-14 00:00' }   # never the day before: the archive takes the date of the run
    ) {
        Get-Start (Get-GenerationPlan -Deliveries @(New-Delivery 'a' $Due) -Durations @{ a = $Minutes }) | Should-BeCollection @("a $Start")
    }

    It 'without history: 25 minutes before, as before' {
        Get-Start (Get-GenerationPlan -Deliveries @(New-Delivery 'a' '2026-12-14 07:00') -Durations @{}) | Should-BeCollection @('a 2026-12-14 06:35')
    }

    It 'two deliveries at the same time follow each other, both on time' {
        $plan = Get-GenerationPlan -Deliveries @((New-Delivery 'b' '2026-12-14 06:30'), (New-Delivery 'a' '2026-12-14 06:30')) -Durations @{ a = 7; b = 6 }
        Get-Start $plan | Should-BeCollection @('a 2026-12-14 06:12', 'b 2026-12-14 06:19')
    }

    It 'a long generation moves the ones before it, not the ones after' {
        $plan = Get-GenerationPlan -Deliveries @((New-Delivery 'a' '2026-12-14 06:00'), (New-Delivery 'b' '2026-12-14 06:30'), (New-Delivery 'c' '2026-12-14 09:00')) -Durations @{ a = 10; b = 60; c = 10 }
        Get-Start $plan | Should-BeCollection @('a 2026-12-14 05:15', 'b 2026-12-14 05:25', 'c 2026-12-14 08:45')
    }

    It 'returns nothing without a delivery' {
        @(Get-GenerationPlan -Deliveries @() -Durations @{}).Count | Should-Be 0
    }
}

Describe 'Constants shared with the interface' {
    It 'are the same in ui/cron_utils.py' {
        $py = Get-Content "$(Get-RepoRoot)/ui/cron_utils.py" -Raw
        $py | Should-MatchString "(?m)^DELIVERY_MARGIN_MINUTES = $script:DeliveryMarginMinutes\b"
        $py | Should-MatchString "(?m)^DEFAULT_RUN_MINUTES = $script:DefaultRunMinutes\b"
    }
}

Describe 'Get-DeliveryTime' {
    It '<Text> -> <Expected>' -ForEach @(
        @{ Text = '07:00'; Expected = '07:00' }
        @{ Text = ' 7:05 '; Expected = '07:05' }
    ) {
        (Get-DeliveryTime $Text).ToString('hh\:mm') | Should-BeString $Expected
    }

    It 'returns nothing for an invalid time' {
        Get-DeliveryTime '25:00' | Should-BeNull
        Get-DeliveryTime 'soon' | Should-BeNull
    }
}

# The contexts below run in order: each one starts from the state the previous ones left.
Describe 'Invoke-SchedulerTick (fake launcher)' {
    BeforeAll {
        # Launched jobs are recorded; "running" jobs are those listed in $script:Alive
        $script:Launched = [System.Collections.Generic.List[string]]::new()
        $script:Alive = @()
        $script:JobLauncher = { param($Job) $script:Launched.Add("$($Job.user):$($Job.type)") }
        function Test-JobRunning($Job) { $script:Alive -contains "$($Job.user):$($Job.type)" }
        function Reset-State {
            Remove-Item "$script:root/queue.json", "$script:root/queue.json.*", "$script:root/generate-*" -Force -ErrorAction SilentlyContinue
            Remove-Item "$script:root/state" -Recurse -Force -ErrorAction SilentlyContinue
            $script:Launched.Clear(); $script:Alive = @()
        }
        # A trigger only queues an existing subscriber (users/<name>/profile.json); no delivery time: never scheduled
        foreach ($u in 'alice', 'bob', 'carol') { New-Profile $u @{ name = $u } }
    }

    Context 'trigger file ("Generate now")' {
        BeforeAll {
            Reset-State
            Set-Content "$script:root/generate-alice" 'alice' -NoNewline
            Invoke-SchedulerTick -Now $script:mon.AddHours(12)
            $script:q = Get-Queue
        }

        It 'consumes the trigger file' {
            Test-Path "$script:root/generate-alice" | Should-BeFalse
        }

        It 'starts the job at once (free slot)' {
            @($script:Launched) | Should-BeCollection @('alice:daily')
        }

        It 'records the queue: alice running, empty queue' {
            $script:q.running.user | Should-BeString 'alice'
            $script:q.running.type | Should-BeString 'daily'
            @($script:q.queue).Count | Should-Be 0
        }

        It 'writes running_since as "yyyy-MM-ddTHH:mm:ss" (UTC)' {
            (Get-QueueState).running_since | Should-MatchString '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$'
        }

        It 'keeps running_since as text when read back' {
            (Get-QueueState).running_since | Should-HaveType ([string])
        }
    }

    Context 'queue' {
        BeforeAll {
            $script:Alive = @('alice:daily')
            Set-Content "$script:root/generate-bob" 'bob'
            Set-Content "$script:root/generate-alice2" 'alice'
            Invoke-SchedulerTick -Now $script:mon.AddHours(12).AddMinutes(1)
            $script:q = Get-Queue
        }

        It 'makes bob wait while the slot is busy' {
            @($script:q.queue).Count | Should-Be 1
            $script:q.queue[0].user | Should-BeString 'bob'
            $script:Launched.Count | Should-Be 1
        }

        It 'does not queue a running job twice' {
            @($script:q.queue | Where-Object user -eq 'alice').Count | Should-Be 0
        }

        It 'logs it' {
            Get-SchedulerLog | Should-MatchString 'alice:daily already queued or running, skipped'
        }

        It 'leaves running_since unchanged in the waiting pass' {
            (Get-QueueState).running_since | Should-MatchString '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$'
        }

        It 'frees the slot and starts bob once alice has finished' {
            $script:Alive = @()
            Invoke-SchedulerTick -Now $script:mon.AddHours(12).AddMinutes(2)
            $q = Get-Queue
            $q.running.user | Should-BeString 'bob'
            @($q.queue).Count | Should-Be 0
            @($script:Launched) | Should-BeCollection @('alice:daily', 'bob:daily')
        }
    }

    Context 'schedule rules' {
        BeforeAll {
            New-Profile 'daily1' @{ delivery_time = '07:00' }
            New-Profile 'weekly1' @{ delivery_time = '07:00'; frequency = ' Weekly '; weekly_day = 5 }
            New-Profile 'nodelivery' @{ name = 'x' }
            New-Item -ItemType Directory -Path "$script:root/users/broken" -Force | Out-Null
            Set-Content "$script:root/users/broken/profile.json" '{ not json'
        }

        It 'starts nothing before the start time' {
            Reset-State
            Invoke-SchedulerTick -Now $script:mon.AddHours(6).AddMinutes(34)
            $script:Launched.Count | Should-Be 0
            @((Get-Queue).queue).Count | Should-Be 0
            (Get-Queue).running | Should-BeNull
        }

        It 'Monday 06:35: starts the daily newsletter only' {
            Reset-State
            Invoke-SchedulerTick -Now $script:mon.AddHours(6).AddMinutes(35)
            @($script:Launched) | Should-BeCollection @('daily1:daily')
        }

        It 'skips an unreadable profile silently' {
            Get-SchedulerLog | Should-NotMatchString 'broken'
        }

        It 'Saturday: runs the daily reader and queues the weekly one (day 5) behind it' {
            Reset-State; $script:Alive = @('daily1:daily')
            Invoke-SchedulerTick -Now $script:sat.AddHours(6).AddMinutes(35)
            $q = Get-Queue
            $q.running.user | Should-BeString 'daily1'
            $q.queue[0].user | Should-BeString 'weekly1'
            $q.queue[0].type | Should-BeString 'daily'
        }

        It 'Sunday: digest for the daily reader, nothing for the weekly one' {
            Reset-State
            Invoke-SchedulerTick -Now $script:sun.AddHours(6).AddMinutes(35)
            @($script:Launched) | Should-BeCollection @('daily1:digest')
        }
    }

    # Each case uses its own subscribers, in a clean users folder
    Context 'start adapted to the past durations' {
        BeforeEach {
            Reset-State
            Get-ChildItem "$script:root/users" -Directory | Remove-Item -Recurse -Force
            Invoke-SchedulerTick -Now $script:mon.AddHours(1)   # a scheduler already in service
        }
        BeforeAll {
            function Add-Run([string]$User, [int]$Minutes, [string]$Result = 'sent') {
                $start = [datetime]'2026-12-12T06:00:00'
                [void](Invoke-StateDb -Root $script:root -Command 'run-add' -Data @{ record = @{ user = $User; date = '2026-12-12'; variant = 'default'
                    started = $start.ToString('yyyy-MM-ddTHH:mm:ss'); finished = $start.AddMinutes($Minutes).ToString('yyyy-MM-ddTHH:mm:ss'); result = $Result } })
            }
            function Invoke-TickAt([string]$Time, [datetime]$Day = $script:mon) { Invoke-SchedulerTick -Now ($Day + [timespan]$Time) }
        }

        It 'a fast generation starts later' {
            New-Profile 'fast' @{ delivery_time = '07:00' }; Add-Run 'fast' 8
            Invoke-TickAt '06:46'; $script:Launched.Count | Should-Be 0
            Invoke-TickAt '06:47'; @($script:Launched) | Should-BeCollection @('fast:daily')
        }

        It 'a slow generation starts earlier' {
            New-Profile 'slow' @{ delivery_time = '07:00' }; Add-Run 'slow' 70
            Invoke-TickAt '05:44'; $script:Launched.Count | Should-Be 0
            Invoke-TickAt '05:45'; @($script:Launched) | Should-BeCollection @('slow:daily')
        }

        It 'sends one scheduled newsletter a day, even when the delivery time changes after it' {
            New-Profile 'fast' @{ delivery_time = '07:00' }; Add-Run 'fast' 8
            Invoke-TickAt '06:47'; Invoke-TickAt '06:48'; Invoke-TickAt '06:55'
            New-Profile 'fast' @{ delivery_time = '07:30' }
            Invoke-TickAt '07:20'
            $script:Launched.Count | Should-Be 1
            Invoke-TickAt '07:20' $script:mon.AddDays(1)
            $script:Launched.Count | Should-Be 2
        }

        It 'a start missed is caught up until the delivery time, not after' {
            New-Profile 'fast' @{ delivery_time = '07:00' }; New-Profile 'late' @{ delivery_time = '06:50' }
            Invoke-TickAt '06:55'
            @($script:Launched) | Should-BeCollection @('fast:daily')
            @((Get-Queue).queue).Count | Should-Be 0
        }

        It 'the delivery at midnight starts at midnight, for the day that begins' {
            New-Profile 'night' @{ delivery_time = '00:00' }
            Invoke-TickAt '23:59' $script:sat; $script:Launched.Count | Should-Be 0
            Invoke-TickAt '00:00' $script:sun
            @($script:Launched) | Should-BeCollection @('night:digest')
        }

        It 'leaves out a disabled subscriber' {
            New-Profile 'off' @{ delivery_time = '07:00'; enabled = $false }
            Invoke-TickAt '06:40'
            $script:Launched.Count | Should-Be 0
        }

        It 'keeps going with unreadable durations: 25 minutes, one warning' {
            New-Profile 'fast' @{ delivery_time = '07:00' }
            $real = ${function:Invoke-StateDb}
            function Invoke-StateDb($Root, $Command, $Data = @{}) {
                if ($Command -eq 'run-durations') { throw 'broken' }
                & $real -Root $Root -Command $Command -Data $Data
            }
            Invoke-TickAt '06:34'; $script:Launched.Count | Should-Be 0
            Invoke-TickAt '06:35'; $script:Launched.Count | Should-Be 1
            [regex]::Matches((Get-SchedulerLog), 'durations unreadable').Count | Should-Be 1
        }
    }

    Context 'first pass after the update (queue state without "scheduled")' {
        BeforeEach {
            Reset-State
            Get-ChildItem "$script:root/users" -Directory | Remove-Item -Recurse -Force
            [void](Invoke-StateDb -Root $script:root -Command 'queue-set' -Data @{ state = @{ queue = @(); running = $null; running_since = $null } })
        }

        It 'does not send again a newsletter the old scheduler has started' {
            New-Profile 'done' @{ delivery_time = '07:00' }
            Invoke-SchedulerTick -Now $script:mon.AddHours(6).AddMinutes(50)
            Invoke-SchedulerTick -Now $script:mon.AddHours(6).AddMinutes(51)
            $script:Launched.Count | Should-Be 0
        }

        It 'starts the next ones normally' {
            New-Profile 'next' @{ delivery_time = '08:00' }
            Invoke-SchedulerTick -Now $script:mon.AddHours(6).AddMinutes(50)
            Invoke-SchedulerTick -Now $script:mon.AddHours(7).AddMinutes(35)
            @($script:Launched) | Should-BeCollection @('next:daily')
        }
    }

    Context 'order of the queue' {
        BeforeEach {
            Reset-State
            Get-ChildItem "$script:root/users" -Directory | Remove-Item -Recurse -Force
            foreach ($u in 'busy', 'me', 'other') { New-Profile $u @{ name = $u } }
            Invoke-SchedulerTick -Now $script:mon.AddHours(1)
            Set-Content "$script:root/generate-busy" 'busy'
            Invoke-SchedulerTick -Now $script:mon.AddHours(6)
            $script:Alive = @('busy:daily')
            function Get-Order { @((Get-Queue).queue | ForEach-Object { $_.user }) }
        }

        It 'puts the earliest delivery first, whatever the order of arrival' {
            Add-QueueJob -User 'late' -Due '2026-12-14 07:00'
            Add-QueueJob -User 'early' -Due '2026-12-14 06:30'
            Get-Order | Should-BeCollection @('early', 'late')
        }

        It 'puts a request before the scheduled ones, without stopping the running one' {
            Add-QueueJob -User 'early' -Due '2026-12-14 06:30'
            Set-Content "$script:root/generate-me" 'me'
            Invoke-SchedulerTick -Now $script:mon.AddHours(6).AddMinutes(1)
            Get-Order | Should-BeCollection @('me', 'early')
            (Get-Queue).running.user | Should-BeString 'busy'
            $script:Alive = @()
            Invoke-SchedulerTick -Now $script:mon.AddHours(6).AddMinutes(2)
            (Get-Queue).running.user | Should-BeString 'me'
        }

        It 'keeps the requests in the order they were made' {
            Add-QueueJob -User 'me' -Manual
            Add-QueueJob -User 'other' -Manual
            Add-QueueJob -User 'me' -Manual
            Get-Order | Should-BeCollection @('me', 'other')
        }

        It 'moves a newsletter already waiting to the front, without a second one' {
            Add-QueueJob -User 'early' -Due '2026-12-14 06:30'
            Add-QueueJob -User 'me' -Due '2026-12-14 07:00'
            Add-QueueJob -User 'me' -Manual
            Get-Order | Should-BeCollection @('me', 'early')
        }

        It 'keeps the due time as text when read back' {
            Add-QueueJob -User 'early' -Due '2026-12-14 06:30'
            (Get-QueueState).queue[0].due | Should-BeString '2026-12-14 06:30'
        }
    }

    Context 'queue robustness' {
        It 'imports an old queue.json once, with old string entries (issue #22)' {
            Reset-State
            Set-Content "$script:root/queue.json" '{ "queue": ["olduser"], "running": null, "running_since": null }'
            Invoke-SchedulerTick -Now $script:mon.AddHours(12)
            @($script:Launched) | Should-BeCollection @('olduser:daily')
            Test-Path "$script:root/queue.json" | Should-BeFalse
            Test-Path "$script:root/queue.json.migrated" | Should-BeTrue
        }

        Context 'damaged old queue.json' {
            BeforeAll {
                Reset-State
                Set-Content "$script:root/queue.json" 'garbage'
                New-Profile 'carol' @{ name = 'carol' }
                Set-Content "$script:root/generate-carol" 'carol'
                Invoke-SchedulerTick -Now $script:mon.AddHours(12)
            }

            It 'sets it aside and starts an empty queue' {
                (Get-Queue).running.user | Should-BeString 'carol'
                @(Get-ChildItem $script:root -Filter 'queue.json.corrupt-*').Count | Should-Be 1
                Test-Path "$script:root/queue.json" | Should-BeFalse
            }
        }
    }
}

Describe 'Get-SchedTimeZone (.env re-read at each pass)' {
    BeforeAll {
        $env:MOSAIC_TIMEZONE = 'Asia/Tokyo'
        Remove-Item "$script:root/.env" -Force -ErrorAction SilentlyContinue
    }
    AfterAll {
        Remove-Item "$script:root/.env" -Force -ErrorAction SilentlyContinue
    }

    It 'uses the environment variable without .env' {
        Get-SchedTimeZone | Should-BeString 'Asia/Tokyo'
    }

    It 'prefers .env and ignores a commented line' {
        "# MOSAIC_TIMEZONE=Europe/London`nMOSAIC_TIMEZONE=America/New_York" | Set-Content "$script:root/.env"
        Get-SchedTimeZone | Should-BeString 'America/New_York'
    }

    It 'sees a change without a restart' {
        'MOSAIC_TIMEZONE=Europe/Berlin' | Set-Content "$script:root/.env"
        Get-SchedTimeZone | Should-BeString 'Europe/Berlin'
    }

    It 'computes the local time in that zone' {
        Get-LocalNow | Should-HaveType ([datetime])
    }
}

Describe 'Start-GenerationJob (real launch through /bin/sh)' -Skip:$noProc -Because 'no /proc on this system (Linux only)' {
    BeforeAll {
        # A fake generator in the fake root: records its arguments, then exits
        Set-Content "$script:root/Invoke-NewsletterGeneration.ps1" 'param($User) "launched user=$User" | Set-Content (Join-Path $PSScriptRoot "launched.txt"); Write-Output "generator output"'
        Start-GenerationJob ([ordered]@{ user = "o'brien x"; type = 'daily' })
        foreach ($i in 1..50) { if (Test-Path "$script:root/launched.txt") { break }; Start-Sleep -Milliseconds 200 }
    }

    It 'starts the generator with the exact user name (quotes, spaces)' {
        Get-Content "$script:root/launched.txt" -Raw -ErrorAction SilentlyContinue | Should-MatchString "launched user=o'brien x"
    }

    It 'appends the generator output to the log' {
        Start-Sleep -Milliseconds 500
        Get-SchedulerLog | Should-MatchString 'generator output'
    }
}

Describe 'Test-JobRunning (/proc, exact user name)' -Skip:$noProc -Because 'no /proc on this system (Linux only)' {
    BeforeAll {
        $psi = [System.Diagnostics.ProcessStartInfo]::new('/bin/sh')
        $psi.ArgumentList.Add('-c'); $psi.ArgumentList.Add('sleep 15 # Invoke-NewsletterGeneration.ps1 -User zz-sched-test2')
        $script:p = [System.Diagnostics.Process]::Start($psi)
        Start-Sleep -Milliseconds 300
    }
    AfterAll {
        if ($script:p) { Stop-Process -Id $script:p.Id -Force -ErrorAction SilentlyContinue }
    }

    It 'finds zz-sched-test2 running' {
        Test-JobRunning ([ordered]@{ user = 'zz-sched-test2'; type = 'daily' }) | Should-BeTrue
    }

    It 'does not mistake zz-sched-test for zz-sched-test2' {
        Test-JobRunning ([ordered]@{ user = 'zz-sched-test'; type = 'daily' }) | Should-BeFalse
    }

    It 'does not see the digest of zz-sched-test2 running' {
        Test-JobRunning ([ordered]@{ user = 'zz-sched-test2'; type = 'digest' }) | Should-BeFalse
    }
}
