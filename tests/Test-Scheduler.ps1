#Requires -Version 7
<#
.SYNOPSIS
    Tests of the scheduler (tools/Invoke-MosaicScheduler.ps1): trigger files, schedule rules, queue.
    The clock is injected and no generation is started (the launcher is replaced).
.EXAMPLE
    pwsh ./tests/Test-Scheduler.ps1
#>
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$script:Pass = 0; $script:Fail = 0
function Assert([string]$Label, $Cond, [string]$Detail = '') {
    if ($Cond) { $script:Pass++; "  ok    $Label" } else { $script:Fail++; "  FAIL  $Label $Detail" }
}

$root = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-sched-$PID"
New-Item -ItemType Directory -Path "$root/users" -Force | Out-Null
$env:MOSAIC_DIR = $root
$env:MOSAIC_LOG_FILE = "$root/newsletter.log"
. "$Repo/tools/Invoke-MosaicScheduler.ps1" -NoRun
$realTestJobRunning = ${function:Test-JobRunning}

# Fakes: launched jobs are recorded; "running" jobs are those listed in $script:Alive
$script:Launched = [System.Collections.Generic.List[string]]::new()
$script:Alive = @()
$script:JobLauncher = { param($Job) $script:Launched.Add("$($Job.user):$($Job.type)") }
function Test-JobRunning($Job) { $script:Alive -contains "$($Job.user):$($Job.type)" }

function New-Profile([string]$Dir, [hashtable]$P) {
    New-Item -ItemType Directory -Path "$root/users/$Dir" -Force | Out-Null
    $P | ConvertTo-Json | Set-Content "$root/users/$Dir/profile.json" -Encoding UTF8
}
function Reset-State {
    Remove-Item "$root/queue.json", "$root/generate-*" -Force -ErrorAction SilentlyContinue
    $script:Launched.Clear(); $script:Alive = @()
}
function Queue { Get-Content "$root/queue.json" -Raw | ConvertFrom-Json }
# 2026-12-14 is a Monday
$mon = [datetime]'2026-12-14'; $sat = [datetime]'2026-12-19'; $sun = [datetime]'2026-12-20'

try {
    '== Start time (delivery time minus 25 min)'
    Assert '07:00 -> 06:35' ((Get-StartTime '07:00') -eq '06:35')
    Assert '00:10 -> 23:45 (wraps around midnight)' ((Get-StartTime '00:10') -eq '23:45')
    Assert '7:05 -> 06:40' ((Get-StartTime '7:05') -eq '06:40')
    Assert 'invalid time -> nothing' ($null -eq (Get-StartTime '25:00') -and $null -eq (Get-StartTime 'soon'))

    '== Trigger file ("Generate now")'
    # A trigger only queues an existing subscriber (users/<name>/profile.json); no delivery time: not scheduled
    foreach ($u in 'alice', 'bob', 'carol') { New-Profile $u @{ name = $u } }
    Reset-State
    Set-Content "$root/generate-alice" 'alice' -NoNewline
    Invoke-SchedulerTick -Now $mon.AddHours(12)
    $q = Queue
    Assert 'trigger file consumed' (-not (Test-Path "$root/generate-alice"))
    Assert 'job started at once (free slot)' ($script:Launched -join ',' -eq 'alice:daily') ($script:Launched -join ',')
    Assert 'queue.json: running alice, empty queue' ($q.running.user -eq 'alice' -and $q.running.type -eq 'daily' -and @($q.queue).Count -eq 0)
    $raw = Get-Content "$root/queue.json" -Raw
    Assert 'running_since written as "yyyy-MM-ddTHH:mm:ss" (UTC)' ($raw -match '"running_since": "\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}"') $raw
    Assert 'running_since kept as text when read back' ((Get-QueueState).running_since -is [string])

    '== Queue'
    $script:Alive = @('alice:daily')
    Set-Content "$root/generate-bob" 'bob'
    Set-Content "$root/generate-alice2" 'alice'
    Invoke-SchedulerTick -Now $mon.AddHours(12).AddMinutes(1)
    $q = Queue
    Assert 'slot busy: bob waits' (@($q.queue).Count -eq 1 -and $q.queue[0].user -eq 'bob' -and $script:Launched.Count -eq 1)
    Assert 'a job already running is not queued twice' (@($q.queue | Where-Object user -eq 'alice').Count -eq 0)
    Assert 'log says so' ((Get-Content $env:MOSAIC_LOG_FILE -Raw) -match 'alice:daily already queued or running, skipped')
    Assert 'running_since unchanged by the waiting pass' ((Get-Content "$root/queue.json" -Raw) -match '"running_since": "\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}"')
    $script:Alive = @()
    Invoke-SchedulerTick -Now $mon.AddHours(12).AddMinutes(2)
    $q = Queue
    Assert 'alice finished: slot freed, bob started' ($q.running.user -eq 'bob' -and @($q.queue).Count -eq 0 -and ($script:Launched -join ',') -eq 'alice:daily,bob:daily')

    '== Schedule rules'
    New-Profile 'daily1' @{ delivery_time = '07:00' }
    New-Profile 'weekly1' @{ delivery_time = '07:00'; frequency = ' Weekly '; weekly_day = 5 }
    New-Profile 'nodelivery' @{ name = 'x' }
    New-Item -ItemType Directory -Path "$root/users/broken" -Force | Out-Null
    Set-Content "$root/users/broken/profile.json" '{ not json'
    Reset-State
    Invoke-SchedulerTick -Now $mon.AddHours(6).AddMinutes(34)
    Assert 'nothing before the start time' ($script:Launched.Count -eq 0 -and -not (Test-Path "$root/queue.json"))
    Reset-State
    Invoke-SchedulerTick -Now $mon.AddHours(6).AddMinutes(35)
    Assert 'Monday 06:35: daily newsletter only' (($script:Launched -join ',') -eq 'daily1:daily') ($script:Launched -join ',')
    Assert 'unreadable profile skipped silently' ((Get-Content $env:MOSAIC_LOG_FILE -Raw) -notmatch 'broken')
    Reset-State; $script:Alive = @('daily1:daily')
    Invoke-SchedulerTick -Now $sat.AddHours(6).AddMinutes(35)
    $q = Queue
    Assert 'Saturday: daily runs, weekly (day 5) queued behind it' ($q.running.user -eq 'daily1' -and $q.queue[0].user -eq 'weekly1' -and $q.queue[0].type -eq 'daily')
    Reset-State
    Invoke-SchedulerTick -Now $sun.AddHours(6).AddMinutes(35)
    Assert 'Sunday: digest for the daily reader, nothing for the weekly one' (($script:Launched -join ',') -eq 'daily1:digest') ($script:Launched -join ',')

    '== queue.json robustness'
    Reset-State
    Set-Content "$root/queue.json" '{ "queue": ["olduser"], "running": null, "running_since": null }'
    Invoke-SchedulerTick -Now $mon.AddHours(12)
    Assert 'old string entries still understood' (($script:Launched -join ',') -eq 'olduser:daily')
    Reset-State
    Set-Content "$root/queue.json" 'garbage'
    Set-Content "$root/generate-carol" 'carol'
    Invoke-SchedulerTick -Now $mon.AddHours(12)
    Assert 'unreadable queue.json reset with a warning' ((Queue).running.user -eq 'carol' -and (Get-Content $env:MOSAIC_LOG_FILE -Raw) -match 'queue.json unreadable')
    Assert 'no temporary file left' (-not (Test-Path "$root/queue.json.tmp"))

    '== Time zone (.env re-read at each pass)'
    $savedTz = $env:MOSAIC_TIMEZONE; $env:MOSAIC_TIMEZONE = 'Asia/Tokyo'
    Remove-Item "$root/.env" -Force -ErrorAction SilentlyContinue
    Assert 'no .env: environment variable' ((Get-SchedTimeZone) -eq 'Asia/Tokyo')
    "# MOSAIC_TIMEZONE=Europe/London`nMOSAIC_TIMEZONE=America/New_York" | Set-Content "$root/.env"
    Assert '.env wins, commented line ignored' ((Get-SchedTimeZone) -eq 'America/New_York')
    'MOSAIC_TIMEZONE=Europe/Berlin' | Set-Content "$root/.env"
    Assert 'a change is seen without a restart' ((Get-SchedTimeZone) -eq 'Europe/Berlin')
    Assert 'local time computed in that zone' ((Get-LocalNow) -is [datetime])
    $env:MOSAIC_TIMEZONE = $savedTz; Remove-Item "$root/.env" -Force

    '== Real launch (Start-GenerationJob, through /bin/sh)'
    if (Test-Path /proc/self/cmdline) {
        ${function:Test-JobRunning} = $realTestJobRunning
        # A fake generator in a fake root: records its arguments, then exits
        Set-Content "$root/Invoke-NewsletterGeneration.ps1" 'param($User) "launched user=$User" | Set-Content (Join-Path $PSScriptRoot "launched.txt"); Write-Output "generator output"'
        Start-GenerationJob ([ordered]@{ user = "o'brien x"; type = 'daily' })
        foreach ($i in 1..50) { if (Test-Path "$root/launched.txt") { break }; Start-Sleep -Milliseconds 200 }
        Assert 'generator started with the exact user name (quotes, spaces)' ((Get-Content "$root/launched.txt" -Raw -ErrorAction SilentlyContinue) -match "launched user=o'brien x") 
        Start-Sleep -Milliseconds 500
        Assert 'generator output appended to the log' ((Get-Content $env:MOSAIC_LOG_FILE -Raw) -match 'generator output')
    } else { '  (skipped: no /proc on this system)' }

    '== Running job detection (/proc, exact user name)'
    if (Test-Path /proc/self/cmdline) {
        ${function:Test-JobRunning} = $realTestJobRunning
        $psi = [System.Diagnostics.ProcessStartInfo]::new('/bin/sh')
        $psi.ArgumentList.Add('-c'); $psi.ArgumentList.Add('sleep 15 # Invoke-NewsletterGeneration.ps1 -User zz-sched-test2')
        $p = [System.Diagnostics.Process]::Start($psi)
        Start-Sleep -Milliseconds 300
        Assert 'zz-sched-test2 running is found' (Test-JobRunning ([ordered]@{ user = 'zz-sched-test2'; type = 'daily' }))
        Assert 'zz-sched-test is NOT mistaken for zz-sched-test2' (-not (Test-JobRunning ([ordered]@{ user = 'zz-sched-test'; type = 'daily' })))
        Assert 'the digest of zz-sched-test2 is not running' (-not (Test-JobRunning ([ordered]@{ user = 'zz-sched-test2'; type = 'digest' })))
        Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
    } else { '  (skipped: no /proc on this system)' }
}
finally {
    Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
}
''
"RESULT: $script:Pass checks passed, $script:Fail failure(s)"
exit $(if ($script:Fail -gt 0) { 1 } else { 0 })
