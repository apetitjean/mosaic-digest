#Requires -Version 7
<#
.SYNOPSIS
    Mosaic scheduler: one pass, run every minute by the worker loop (tools/Start-MosaicWorker.ps1).
.DESCRIPTION
    1. Trigger files of the "Generate now" button: <MOSAIC_DIR>/generate-<dirname> -> "daily" job.
    2. Scheduled generations, from each profile.json (delivery_time, frequency, weekly_day), in the
       MOSAIC_TIMEZONE time zone (.env, re-read at each pass; default Europe/Paris, daylight saving time handled). Generation starts
       25 minutes before delivery_time. `frequency` is compared case-insensitively:
       - "weekly": only on weekly_day (0 = Monday ... 6 = Sunday) -> regular newsletter, never a digest;
       - anything else ("daily"): Monday to Saturday -> regular newsletter; Sunday -> weekly digest
         (Invoke-DigestGeneration.ps1, which falls back to the regular newsletter when it cannot send).
    3. Global queue (state database, issue #22): one generation at a time, to avoid Ollama contention.
       Entries: { "user": "<dirname>", "type": "daily" | "digest" }.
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
$script:GenerationBufferMinutes = 25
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
    if ($Entry -is [string]) { return [ordered]@{ user = $Entry; type = 'daily' } }
    $type = if ($Entry.type) { [string]$Entry.type } else { 'daily' }
    [ordered]@{ user = [string]$Entry.user; type = $type }
}

# Queue state: key "scheduler.queue" of the state database (issue #22), read by the interface at any time.
# An old queue.json is imported the first time (a damaged one is set aside and logged).
function Get-QueueState {
    $default = [ordered]@{ queue = @(); running = $null; running_since = $null }
    try {
        $data = Invoke-StateDb -Root $script:SchedRoot -Command 'queue-get' -Data @{ legacy = (Join-Path $script:SchedRoot 'queue.json') }
        foreach ($k in 'queue', 'running', 'running_since') {
            if (-not $data.PSObject.Properties[$k]) { return $default }
        }
        [ordered]@{
            queue         = @($data.queue | Where-Object { $null -ne $_ } | ForEach-Object { ConvertTo-Job $_ })
            running       = if ($null -ne $data.running) { ConvertTo-Job $data.running } else { $null }
            # ConvertFrom-Json turns ISO strings into dates: keep the original text format
            running_since = if ($data.running_since -is [datetime]) { $data.running_since.ToString('yyyy-MM-ddTHH:mm:ss', [cultureinfo]::InvariantCulture) } else { $data.running_since }
        }
    } catch {
        Write-SchedLog "[QUEUE] Warning: queue state unreadable, resetting it. $_"
        $default
    }
}

function Save-QueueState($State) {
    $data = @{ queue = @($State.queue); running = $State.running; running_since = $State.running_since }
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

function Add-QueueJob([string]$User, [string]$Type = 'daily') {
    $job = [ordered]@{ user = $User; type = $Type }
    $key = Get-JobKey $job
    $state = Get-QueueState
    $runningKey = if ($state.running) { Get-JobKey $state.running } else { $null }
    if ($key -eq $runningKey -or ($state.queue | ForEach-Object { Get-JobKey $_ }) -contains $key) {
        Write-SchedLog "[QUEUE] $key already queued or running, skipped."
        return
    }
    $state.queue = @($state.queue) + @($job)
    Save-QueueState $state
    Write-SchedLog "[QUEUE] $key queued. Depth: $(@($state.queue).Count)"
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

function Get-StartTime([string]$DeliveryTime) {
    # HH:MM at which the generation starts (delivery time minus the buffer); $null when invalid
    if ($DeliveryTime -notmatch '^\s*(\d{1,2}):(\d{2})\s*$') { return $null }
    $h = [int]$Matches[1]; $m = [int]$Matches[2]
    if ($h -gt 23 -or $m -gt 59) { return $null }
    $minutes = (($h * 60 + $m - $script:GenerationBufferMinutes) % 1440 + 1440) % 1440
    '{0:D2}:{1:D2}' -f [int][math]::Floor($minutes / 60), ($minutes % 60)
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
        Add-QueueJob $dirname 'daily'
    }

    # 2. Scheduled generations
    $local = if ($Now) { [datetime]$Now } else { Get-LocalNow }
    $nowHm = $local.ToString('HH:mm', [cultureinfo]::InvariantCulture)
    $weekday = ([int]$local.DayOfWeek + 6) % 7   # Monday = 0 ... Sunday = 6
    $usersDir = Join-Path $script:SchedRoot 'users'
    foreach ($userDir in Get-ChildItem $usersDir -Directory -ErrorAction SilentlyContinue | Sort-Object Name) {
        $profileFile = Join-Path $userDir.FullName 'profile.json'
        if (-not (Test-Path $profileFile)) { continue }
        # An unreadable profile is skipped silently (checked every minute: no log flood)
        try { $p = Get-Content $profileFile -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        try {
            if (-not $p.delivery_time) { continue }
            $start = Get-StartTime ([string]$p.delivery_time)
            if (-not $start -or $start -ne $nowHm) { continue }
            $frequency = if ($p.frequency) { ([string]$p.frequency).Trim().ToLowerInvariant() } else { 'daily' }
            $weeklyDay = if ($null -ne $p.weekly_day -and "$($p.weekly_day)" -ne '') { [int]$p.weekly_day } else { 5 }
            if ($frequency -eq 'weekly') {
                if ($weekday -eq $weeklyDay) { Add-QueueJob $userDir.Name 'daily' }
            } elseif ($weekday -eq 6) {
                Add-QueueJob $userDir.Name 'digest'
            } else {
                Add-QueueJob $userDir.Name 'daily'
            }
        } catch {
            Write-SchedLog "[SCHEDULER] Profile skipped ($($userDir.Name)): $($_.Exception.Message)"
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
