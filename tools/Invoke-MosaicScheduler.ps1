#Requires -Version 7
<#
.SYNOPSIS
    Mosaic scheduler: one pass, run every minute by the worker loop (tools/Start-MosaicWorker.ps1).
.DESCRIPTION
    1. Trigger files of the "Generate now" button: <MOSAIC_DIR>/generate-<dirname> -> "daily" job.
    2. Scheduled generations, from each profile.json (delivery_time, frequency, weekly_day), in the
       MOSAIC_TIMEZONE time zone (.env, re-read at each pass; default Europe/Paris, daylight saving time handled).
       The start is worked out from the past durations of each subscriber (Get-GenerationPlan), so that the
       newsletter is ready 5 minutes before delivery_time. One scheduled newsletter per subscriber and delivery
       day. `frequency` is compared case-insensitively:
       - "weekly": only on weekly_day (0 = Monday ... 6 = Sunday) -> regular newsletter, never a digest;
       - anything else ("daily"): Monday to Saturday -> regular newsletter; Sunday -> weekly digest
         (Invoke-DigestGeneration.ps1, which falls back to the regular newsletter when it cannot send).
    3. Global queue (state database, issue #22): one generation at a time, to avoid Ollama contention, never
       interrupted. The requests of "Generate now" come first, then the earliest delivery.
       Entries: { "user": "<dirname>", "type": "daily" | "digest", "due": "yyyy-MM-dd HH:mm" | "", "manual": bool }.
    4. Report of the newsletters for the administrator, on the days and at the time chosen (issue #29).

    Environment: MOSAIC_DIR (default: parent folder of tools/), MOSAIC_TIMEZONE (when .env sets none), MOSAIC_LOG_FILE
    (default /var/log/newsletter.log), PWSH (default: the running pwsh).
    Dot-sourced by tools/Start-MosaicWorker.ps1, which calls Invoke-SchedulerTick every minute.
.EXAMPLE
    pwsh -NoProfile -File tools/Invoke-MosaicScheduler.ps1
#>
param([switch]$NoRun)

. (Join-Path $PSScriptRoot '../lib/Mosaic.Storage.ps1')
. (Join-Path $PSScriptRoot '../lib/Mosaic.State.ps1')     # queue state (issue #22)
. (Join-Path $PSScriptRoot '../lib/Mosaic.Mail.ps1')      # administrator report (issue #29)
. (Join-Path $PSScriptRoot '../lib/Mosaic.I18n.ps1')
. (Join-Path $PSScriptRoot '../lib/Mosaic.RunHistory.ps1')

$script:SchedRoot     = if ($env:MOSAIC_DIR) { $env:MOSAIC_DIR.TrimEnd('/') } else { Split-Path $PSScriptRoot -Parent }
$script:SchedLogFile  = if ($env:MOSAIC_LOG_FILE) { $env:MOSAIC_LOG_FILE } else { '/var/log/newsletter.log' }
# Fixed time zone (tests); empty = read MOSAIC_TIMEZONE in .env at each pass (changed from the UI without a restart)
$script:SchedTimeZone = ''
$script:SchedPwsh     = if ($env:PWSH) { $env:PWSH } else { (Get-Process -Id $PID).Path }
# Same values as ui/cron_utils.py (a test checks it)
$script:DeliveryMarginMinutes = 5      # the newsletter is ready this long before its delivery time
$script:DefaultRunMinutes     = 20     # generation time of a subscriber without history
$script:DurationsWarned       = $false
# Replaceable in the tests: starts the generation of a job
$script:JobLauncher   = { param($Job) Start-GenerationJob -Job $Job }
# Replaceable in the tests: sends the administrator report ($null = Send-HtmlMail)
$script:ReportSender  = $null

function Write-SchedLog([string]$Message) {
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $Message"
    try { Add-Content -Path $script:SchedLogFile -Value $line -Encoding UTF8 } catch { Write-Host $line }
}

function Get-JobKey($Job) { "$($Job.user):$($Job.type)" }

function ConvertTo-Job($Entry) {
    # Backward compatibility: old entries were plain user names (daily jobs)
    if ($Entry -is [string]) { return [ordered]@{ user = $Entry; type = 'daily'; due = ''; manual = $false } }
    $type = if ($Entry.type) { [string]$Entry.type } else { 'daily' }
    [ordered]@{ user = [string]$Entry.user; type = $type; due = [string]$Entry.due; manual = [bool]$Entry.manual }
}

# Queue state: key "scheduler.queue" of the state database (issue #22), read by the interface at any time.
# An old queue.json is imported the first time (a damaged one is set aside and logged).
function Get-QueueState {
    $default = [ordered]@{ queue = @(); running = $null; running_since = $null; scheduled = $null }
    try {
        $data = Invoke-StateDb -Root $script:SchedRoot -Command 'queue-get' -Data @{ legacy = (Join-Path $script:SchedRoot 'queue.json') }
        foreach ($k in 'queue', 'running', 'running_since') {
            if (-not $data.PSObject.Properties[$k]) { return $default }
        }
        $scheduled = $null   # { subscriber: last delivery day queued }; $null = never written (before the adapted start)
        if ($data.PSObject.Properties['scheduled'] -and $null -ne $data.scheduled) {
            $scheduled = @{}
            foreach ($x in $data.scheduled.PSObject.Properties) { $scheduled[$x.Name] = [string]$x.Value }
        }
        [ordered]@{
            queue         = @($data.queue | Where-Object { $null -ne $_ } | ForEach-Object { ConvertTo-Job $_ })
            running       = if ($null -ne $data.running) { ConvertTo-Job $data.running } else { $null }
            # ConvertFrom-Json turns ISO strings into dates: keep the original text format
            running_since = if ($data.running_since -is [datetime]) { $data.running_since.ToString('yyyy-MM-ddTHH:mm:ss', [cultureinfo]::InvariantCulture) } else { $data.running_since }
            scheduled     = $scheduled
        }
    } catch {
        Write-SchedLog "[QUEUE] Warning: queue state unreadable, resetting it. $_"
        $default
    }
}

function Save-QueueState($State) {
    $data = @{ queue = @($State.queue); running = $State.running; running_since = $State.running_since; scheduled = $State.scheduled }
    [void](Invoke-StateDb -Root $script:SchedRoot -Command 'queue-set' -Data @{ state = $data; legacy = (Join-Path $script:SchedRoot 'queue.json') })
}

function Test-JobRunning($Job) {
    # Looks for a generation process of this exact user in /proc (Linux).
    $script = if ($Job.type -eq 'digest') { 'Invoke-DigestGeneration.ps1' } else { 'Invoke-NewsletterGeneration.ps1' }
    $pattern = "$([regex]::Escape($script)) -User $([regex]::Escape($Job.user))(\s|$)"
    foreach ($dir in Get-ChildItem /proc -Directory -ErrorAction SilentlyContinue | Where-Object Name -match '^\d+$') {
        if ([int]$dir.Name -eq $PID) { continue }
        try { $cmd = [System.IO.File]::ReadAllText("$($dir.FullName)/cmdline") } catch { continue }
        if ($cmd -and ($cmd.Replace([char]0, ' ').Trim() -match $pattern)) { return $true }
    }
    $false
}

function Start-GenerationJob($Job) {
    if (Test-JobRunning $Job) { return }
    $script = if ($Job.type -eq 'digest') { 'Invoke-DigestGeneration.ps1' } else { 'Invoke-NewsletterGeneration.ps1' }
    $q = { param($s) "'" + ($s -replace "'", "'\''") + "'" }
    # Detached, output appended to the log (the generator also writes its own log lines)
    $cmd = "exec $(& $q $script:SchedPwsh) -NoProfile -File $(& $q (Join-Path $script:SchedRoot $script)) -User $(& $q $Job.user) >> $(& $q $script:SchedLogFile) 2>&1"
    # ProcessStartInfo.ArgumentList passes each argument as is (Start-Process would split the command on spaces)
    $psi = [System.Diagnostics.ProcessStartInfo]::new('/bin/sh')
    $psi.ArgumentList.Add('-c'); $psi.ArgumentList.Add($cmd)
    $psi.UseShellExecute = $false
    $psi.WorkingDirectory = $script:SchedRoot
    $null = [System.Diagnostics.Process]::Start($psi)
}

function Add-QueueJob {
    <# -Manual: request of "Generate now", before the scheduled ones. -Due: delivery time of a scheduled newsletter
       ("yyyy-MM-dd HH:mm"), whose day is recorded as queued in the same write. #>
    param([string]$User, [string]$Type = 'daily', [string]$Due = '', [switch]$Manual)
    $job = [ordered]@{ user = $User; type = $Type; due = $Due; manual = $Manual.IsPresent }
    $key = Get-JobKey $job
    $state = Get-QueueState
    if ($Due) {
        if ($null -eq $state.scheduled) { $state.scheduled = @{} }
        $state.scheduled[$User] = $Due.Substring(0, 10)
    }
    $waiting = @($state.queue) | Where-Object { (Get-JobKey $_) -eq $key } | Select-Object -First 1
    if ($state.running -and (Get-JobKey $state.running) -eq $key) {
        $message = "$key already queued or running, skipped."
    } elseif ($waiting -and (-not $Manual -or $waiting.manual)) {
        $message = "$key already queued or running, skipped."
    } elseif ($waiting) {
        $waiting.manual = $true
        # Behind the requests already made
        $state.queue = @(@($state.queue) | Where-Object { (Get-JobKey $_) -ne $key }) + @($waiting)
        $message = "$key already queued, moved to the front on request."
    } else {
        $state.queue = @($state.queue) + @($job)
        $message = "$key queued. Depth: $(@($state.queue).Count)"
    }
    # Requests first, in the order they were made; then the earliest delivery (an old entry without one: first)
    $state.queue = @($state.queue | Where-Object { $_.manual }) +
                   @($state.queue | Where-Object { -not $_.manual } | Sort-Object -Stable -Property { [string]$_.due })
    Save-QueueState $state
    Write-SchedLog "[QUEUE] $message"
}

function Invoke-QueueNext {
    $state = Get-QueueState
    # Reconcile: free the slot when the recorded job has ended
    if ($state.running -and -not (Test-JobRunning $state.running)) {
        Write-SchedLog "[QUEUE] $(Get-JobKey $state.running) finished. Slot freed."
        $state.running = $null
        $state.running_since = $null
        Save-QueueState $state
    }
    if ($state.running) {
        Write-SchedLog "[QUEUE] $(Get-JobKey $state.running) running since $($state.running_since). Waiting."
        return
    }
    if (@($state.queue).Count -eq 0) { return }
    $job = @($state.queue)[0]
    $state.queue = @(@($state.queue) | Select-Object -Skip 1)
    $state.running = $job
    $state.running_since = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss', [cultureinfo]::InvariantCulture)
    Save-QueueState $state
    Write-SchedLog "[QUEUE] Starting $(Get-JobKey $job). Remaining queue: $(@($state.queue).Count)"
    & $script:JobLauncher $job
}

function Get-DeliveryTime([string]$Text) {
    # "HH:MM" as a time of day; $null when invalid
    if ($Text -notmatch '^\s*(\d{1,2}):(\d{2})\s*$') { return $null }
    $h = [int]$Matches[1]; $m = [int]$Matches[2]
    if ($h -gt 23 -or $m -gt 59) { return $null }
    [timespan]::new($h, $m, 0)
}

function Get-RunDuration {
    # Minutes of generation expected for each subscriber (state database); empty when unreadable: default for all
    $durations = @{}
    try {
        $data = Invoke-StateDb -Root $script:SchedRoot -Command 'run-durations'
        foreach ($x in $data.PSObject.Properties) { $durations[$x.Name] = [int]$x.Value }
        $script:DurationsWarned = $false
    } catch {
        if (-not $script:DurationsWarned) {   # once, not every minute
            Write-SchedLog "[SCHEDULER] Warning: past durations unreadable, $script:DefaultRunMinutes minutes used for everyone. $_"
            $script:DurationsWarned = $true
        }
    }
    $durations
}

function Get-DueDelivery {
    <# Scheduled deliveries of today and tomorrow, from the profiles: user, type, due (local times). The day that
       counts for `weekly_day` and the Sunday digest is the day of the delivery. #>
    param([datetime]$Now)
    foreach ($userDir in Get-ChildItem (Join-Path $script:SchedRoot 'users') -Directory -ErrorAction SilentlyContinue | Sort-Object Name) {
        $profileFile = Join-Path $userDir.FullName 'profile.json'
        if (-not (Test-Path $profileFile)) { continue }
        # An unreadable profile is skipped silently (checked every minute: no log flood)
        try { $p = Get-Content $profileFile -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        try {
            if (-not $p.delivery_time -or $p.enabled -eq $false) { continue }
            $time = Get-DeliveryTime ([string]$p.delivery_time)
            if ($null -eq $time) { continue }
            $frequency = if ($p.frequency) { ([string]$p.frequency).Trim().ToLowerInvariant() } else { 'daily' }
            $weeklyDay = if ($null -ne $p.weekly_day -and "$($p.weekly_day)" -ne '') { [int]$p.weekly_day } else { 5 }
            foreach ($day in $Now.Date, $Now.Date.AddDays(1)) {
                $weekday = ([int]$day.DayOfWeek + 6) % 7   # Monday = 0 ... Sunday = 6
                if ($frequency -eq 'weekly' -and $weekday -ne $weeklyDay) { continue }
                $type = if ($frequency -ne 'weekly' -and $weekday -eq 6) { 'digest' } else { 'daily' }
                [pscustomobject]@{ user = $userDir.Name; type = $type; due = $day + $time }
            }
        } catch {
            Write-SchedLog "[SCHEDULER] Profile skipped ($($userDir.Name)): $($_.Exception.Message)"
        }
    }
}

function Get-GenerationPlan {
    <# Start time of each delivery (user, type, due), earliest delivery first. Generations run one at a time: from
       the last delivery back to the first, each one ends before the next one starts and at the latest
       DeliveryMarginMinutes before its delivery. Never before midnight of the delivery day: the archive, the
       article memory and the week of the digest take the date of the run. Pure: everything comes in. #>
    param([object[]]$Deliveries, [hashtable]$Durations)
    $sorted = @($Deliveries | Where-Object { $_ } | Sort-Object -Property due, user)
    $next = [datetime]::MaxValue
    $plan = for ($i = $sorted.Count - 1; $i -ge 0; $i--) {
        $d = $sorted[$i]
        $minutes = if ($Durations.ContainsKey($d.user)) { $Durations[$d.user] } else { $script:DefaultRunMinutes }
        $end = $d.due.AddMinutes(-$script:DeliveryMarginMinutes)
        if ($next -lt $end) { $end = $next }
        $start = $end.AddMinutes(-$minutes)
        if ($start -lt $d.due.Date) { $start = $d.due.Date }
        $next = $start
        [pscustomobject]@{ user = $d.user; type = $d.type; due = $d.due; minutes = $minutes; start = $start }
    }
    @($plan | Sort-Object -Property due, user)
}

function Get-SchedTimeZone {
    if ($script:SchedTimeZone) { return $script:SchedTimeZone }
    $envFile = Join-Path $script:SchedRoot '.env'
    if (Test-Path $envFile) {
        $line = Get-Content $envFile | Where-Object { $_ -match '^\s*MOSAIC_TIMEZONE\s*=\s*\S' } | Select-Object -Last 1
        if ($line) { return ($line -split '=', 2)[1].Trim() }
    }
    if ($env:MOSAIC_TIMEZONE) { return $env:MOSAIC_TIMEZONE }
    'Europe/Paris'
}

function Get-LocalNow {
    $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById((Get-SchedTimeZone))
    [System.TimeZoneInfo]::ConvertTimeFromUtc([DateTime]::UtcNow, $tz)
}

function Invoke-SchedulerTick {
    param([Nullable[datetime]]$Now)   # local time in MOSAIC_TIMEZONE; current time when omitted (tests set it)

    # 1. Trigger files ("Generate now" button)
    foreach ($trigger in Get-ChildItem $script:SchedRoot -Filter 'generate-*' -File -ErrorAction SilentlyContinue) {
        $dirname = "$(Get-Content $trigger.FullName -Raw -ErrorAction SilentlyContinue)".Trim()
        Remove-Item $trigger.FullName -Force -ErrorAction SilentlyContinue
        if (-not $dirname) { continue }
        # Only an existing subscriber folder, with the name rule of the interface (no ".." or path)
        if ($dirname -cnotmatch '^[A-Za-z0-9_-]{1,64}$' -or
            -not (Test-Path -LiteralPath (Join-Path (Join-Path $script:SchedRoot 'users') $dirname | Join-Path -ChildPath 'profile.json') -PathType Leaf)) {
            Write-SchedLog "[SCHEDULER] Trigger $($trigger.Name) ignored: no subscriber folder with that name."
            continue
        }
        Add-QueueJob -User $dirname -Manual
    }

    # 2. Scheduled generations
    $local = if ($Now) { [datetime]$Now } else { Get-LocalNow }
    $minute = $local.Date.AddMinutes([math]::Floor($local.TimeOfDay.TotalMinutes))
    $deliveries = @(Get-DueDelivery -Now $minute)
    $state = Get-QueueState
    if ($null -eq $state.scheduled) {
        # First pass of this version: what the fixed 25 minutes have already started is not started again
        $state.scheduled = @{}
        foreach ($d in $deliveries) { if ($d.due.AddMinutes(-25) -lt $minute) { $state.scheduled[$d.user] = $d.due.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture) } }
        Save-QueueState $state
    }
    # Still to come, or due in the first minutes of the day (they start at midnight)
    $deliveries = @($deliveries | Where-Object {
        $_.due.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture) -gt [string]$state.scheduled[$_.user] -and
        ($_.due -ge $minute -or $_.due.Date.AddMinutes(10) -ge $minute) })
    if ($deliveries.Count) {
        foreach ($d in Get-GenerationPlan -Deliveries $deliveries -Durations (Get-RunDuration)) {
            if ($d.start -gt $minute) { continue }
            Write-SchedLog "[SCHEDULER] $($d.user): delivery at $($d.due.ToString('HH:mm', [cultureinfo]::InvariantCulture)), about $($d.minutes) min of generation."
            Add-QueueJob -User $d.user -Type $d.type -Due $d.due.ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture)
        }
    }

    # 3. Start the next job when the slot is free
    Invoke-QueueNext

    # 4. Report of the newsletters for the administrator, when chosen (issue #29)
    try {
        $pending = { $q = Get-QueueState; @($q.queue).Count + $(if ($q.running) { 1 } else { 0 }) }
        if (Invoke-RunReportTick -Root $script:SchedRoot -Now $local -PendingCount $pending -Sender $script:ReportSender) {
            Write-SchedLog '[REPORT] Report of the newsletters sent to the administrator.'
        }
    } catch {
        Write-SchedLog "[REPORT] Warning: report not sent: $_"
    }
}

if (-not $NoRun -and $MyInvocation.InvocationName -ne '.') {
    Invoke-SchedulerTick
}
