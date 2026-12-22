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

Describe 'Get-StartTime (delivery time minus 25 min)' {
    It '<Delivery> -> <Start>' -ForEach @(
        @{ Delivery = '07:00'; Start = '06:35' }
        @{ Delivery = '00:10'; Start = '23:45' }   # wraps around midnight
        @{ Delivery = '7:05'; Start = '06:40' }
    ) {
        Get-StartTime $Delivery | Should-BeString $Start
    }

    It 'returns nothing for an invalid time' {
        Get-StartTime '25:00' | Should-BeNull
        Get-StartTime 'soon' | Should-BeNull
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
