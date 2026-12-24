# Mosaic.RunHistory.ps1 — run history and administrator report (issue #29).
# Dot-sourced by Invoke-NewsletterGeneration.ps1 (records) and tools/Invoke-MosaicScheduler.ps1 (report).
# Needs Mosaic.State.ps1 (state database); the report also needs Mosaic.Mail.ps1 and Mosaic.I18n.ps1.
#
# Privacy: a record holds counts, times, sizes and the names of the models used — never an article, video,
# feed or channel name, title or link. It is for the administrator only: nothing of it reaches a subscriber.

$script:ModelDetailCache = @{}
$script:OllamaVersionCache = $null

# ─── Details of a model and of its server (Ollama only) ──────────────────────

function Get-OllamaVersion {
    if ($null -ne $script:OllamaVersionCache) { return $script:OllamaVersionCache }
    $script:OllamaVersionCache = ''
    try {
        $r = Invoke-RestMethod -Uri "$($script:OllamaUrlBase)/api/version" -TimeoutSec 5
        if ($r.version) { $script:OllamaVersionCache = [string]$r.version }
    } catch { }
    return $script:OllamaVersionCache
}

function Get-LlmModelDetail {
    <# Base model, family, parameter size, quantisation, context window and threads of an Ollama model (/api/show),
       its size on disk, fingerprint and date (/api/tags), cached for the run. Other providers: nothing known, an
       empty object. Never throws. #>
    param([string]$Provider, [string]$Model)
    $empty = [pscustomobject]@{ BaseModel = ''; Family = ''; ParameterSize = ''; Quantization = ''; NumCtx = 0
                                NumThread = 0; SizeGB = $null; Digest = ''; ModifiedAt = '' }
    if ($Provider -ne 'ollama' -or -not $Model) { return $empty }
    if ($script:ModelDetailCache.ContainsKey($Model)) { return $script:ModelDetailCache[$Model] }
    $detail = $empty
    try {
        $body = @{ model = $Model } | ConvertTo-Json
        $r = Invoke-RestMethod -Uri "$($script:OllamaUrlBase)/api/show" -Method POST -TimeoutSec 10 `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -ContentType 'application/json; charset=utf-8'
        $ctx = 0; $threads = 0
        if ("$($r.parameters)" -match '(?m)^\s*num_ctx\s+(\d+)') { $ctx = [int]$Matches[1] }
        if ("$($r.parameters)" -match '(?m)^\s*num_thread\s+(\d+)') { $threads = [int]$Matches[1] }
        $detail = [pscustomobject]@{
            BaseModel = [string]$r.details.parent_model; Family = [string]$r.details.family
            ParameterSize = [string]$r.details.parameter_size; Quantization = [string]$r.details.quantization_level
            NumCtx = $ctx; NumThread = $threads; SizeGB = $null; Digest = ''; ModifiedAt = ''
        }
        $names = @($Model, "${Model}:latest")
        $tag = @((Invoke-RestMethod -Uri "$($script:OllamaUrlBase)/api/tags" -TimeoutSec 10).models | Where-Object { $_ -and $_.name -in $names }) | Select-Object -First 1
        if ($tag) {
            $detail.SizeGB = [math]::Round([double]$tag.size / 1e9, 1)
            $detail.Digest = ([string]$tag.digest) -replace '^(.{12}).*$', '$1'
            $detail.ModifiedAt = if ($tag.modified_at -is [datetime]) { $tag.modified_at.ToString('yyyy-MM-ddTHH:mm:ss', [cultureinfo]::InvariantCulture) } else { [string]$tag.modified_at }
        }
    } catch { }
    $script:ModelDetailCache[$Model] = $detail
    return $detail
}

# ─── Machine of the worker ───────────────────────────────────────────────────

function Get-RunEnvironment {
    <# The machine the worker runs on: processor, cores it may use, memory, load, system kernel and last boot. The
       server of the models may be another machine: nothing here is asked from it. A value the system does not give
       is $null. Never a host name nor an address. Never throws. $ProcRoot: another root for the tests. #>
    param([string]$ProcRoot = '/proc')
    $read = { param($f) try { [System.IO.File]::ReadAllText("$ProcRoot/$f") } catch { '' } }
    $cpu = & $read 'cpuinfo'; $mem = & $read 'meminfo'
    $gb = { param($key) if ($mem -match "(?m)^${key}:\s+(\d+) kB") { [math]::Round([double]$Matches[1] / 1MB, 1) } else { $null } }
    $mhz = @([regex]::Matches($cpu, '(?m)^cpu MHz\s*:\s*([\d.]+)') | ForEach-Object { [double]::Parse($_.Groups[1].Value, [cultureinfo]::InvariantCulture) })
    $load = @((& $read 'loadavg') -split '\s+')
    $boot = $null
    if ((& $read 'stat') -match '(?m)^btime\s+(\d+)') { $boot = [DateTimeOffset]::FromUnixTimeSeconds([long]$Matches[1]).LocalDateTime.ToString('yyyy-MM-ddTHH:mm:ss', [cultureinfo]::InvariantCulture) }
    [ordered]@{
        cpu = $(if ($cpu -match '(?m)^model name\s*:\s*(.+)$') { $Matches[1].Trim() } else { $null })
        cores = [Environment]::ProcessorCount
        cores_allowed = $(if ((& $read 'self/status') -match '(?m)^Cpus_allowed_list:\s*(\S+)') { $Matches[1] } else { $null })
        cpu_mhz = $(if ($mhz.Count) { [int]($mhz | Measure-Object -Average).Average } else { $null })
        memory_gb = (& $gb 'MemTotal'); memory_available_gb = (& $gb 'MemAvailable'); swap_free_gb = (& $gb 'SwapFree')
        load_1 = $(if ($load.Count -ge 3) { [double]::Parse($load[0], [cultureinfo]::InvariantCulture) } else { $null })
        load_15 = $(if ($load.Count -ge 3) { [double]::Parse($load[2], [cultureinfo]::InvariantCulture) } else { $null })
        kernel = $(if ($k = (& $read 'sys/kernel/osrelease').Trim()) { $k } else { $null }); boot = $boot
        powershell = [string]$PSVersionTable.PSVersion
    }
}

# ─── One record ──────────────────────────────────────────────────────────────

function Get-LlmPassSummary {
    <# The calls of one pass, summed: one entry per pass that made at least one call. #>
    param([object[]]$Calls, [string]$Pass, $PassModel, $Detail, [string]$ServerVersion = '', [int]$NumThread = 0)
    $mine = @(@($Calls) | Where-Object { $_.Pass -eq $Pass })
    if ($mine.Count -eq 0) { return $null }
    $tokIn = 0; $tokOut = 0; $gen = 0.0; $hasTokens = $false
    foreach ($c in $mine) {
        if ($null -ne $c.TokensIn)  { $tokIn += $c.TokensIn; $hasTokens = $true }
        if ($null -ne $c.TokensOut) { $tokOut += $c.TokensOut; $hasTokens = $true }
        $gen += [double]$c.GenSeconds
    }
    $seconds = ($mine | Measure-Object -Property Seconds -Sum).Sum
    # Fields added after issue #29: absent from the calls of a test or of another provider
    $values = { param($name) foreach ($c in $mine) { if ($c.PSObject.Properties[$name] -and $null -ne $c.$name) { $c.$name } } }
    $sum = { param($name) [double](@(& $values $name) | Measure-Object -Sum).Sum }
    $max = { param($name) $v = @(& $values $name); if ($v.Count) { ($v | Measure-Object -Maximum).Maximum } else { $null } }
    $promptTime = & $sum 'PromptSeconds'
    $thinking = & $max 'ThinkingChars'
    $loaded = @(& $values 'Loaded') | Select-Object -Last 1
    $throttled = @(& $values 'ThrottledMs')
    $okWithTokens = @($mine | Where-Object { $null -ne $_.TokensOut })
    $of = { param($name) if ($Detail -and $Detail.PSObject.Properties[$name]) { $Detail.$name } else { $null } }
    # Threads in force: the setting, else the one written in the model, else 0 (chosen by the server)
    $threadSource = if ($NumThread -gt 0) { 'setting' } elseif ([int](& $of 'NumThread') -gt 0) { 'model' } else { 'server' }
    $threads = if ($NumThread -gt 0) { $NumThread } else { [int](& $of 'NumThread') }
    # Generation speed: the time the provider gives for writing (Ollama eval_duration), else the whole call time
    $speedTime = if ($gen -gt 0) { $gen } else { $seconds }
    $mode = if ($PassModel -and $PassModel.Think -is [bool]) { if ($PassModel.Think) { 'reasoning' } else { 'fast' } } else { 'default' }
    $numCtx = if ($PassModel -and [int]$PassModel.NumCtx -gt 0) { [int]$PassModel.NumCtx } elseif ($Detail) { [int]$Detail.NumCtx } else { 0 }
    [ordered]@{
        pass = $Pass; provider = [string]$mine[0].Provider; server_version = $ServerVersion
        model = [string]$mine[0].Model
        base_model = $(if ($Detail) { $Detail.BaseModel } else { '' }); family = $(if ($Detail) { $Detail.Family } else { '' })
        parameter_size = $(if ($Detail) { $Detail.ParameterSize } else { '' }); quantization = $(if ($Detail) { $Detail.Quantization } else { '' })
        size_gb = (& $of 'SizeGB'); digest = [string](& $of 'Digest'); modified = [string](& $of 'ModifiedAt')
        num_ctx = $numCtx; num_thread = $threads; num_thread_source = $threadSource; temperature = [double]$mine[0].Temperature; mode = $mode
        calls = $mine.Count; failed_calls = @($mine | Where-Object { -not $_.Ok }).Count
        tokens_in = $(if ($hasTokens) { $tokIn } else { $null }); tokens_out = $(if ($hasTokens) { $tokOut } else { $null })
        tokens_per_second = $(if ($hasTokens -and $speedTime -gt 0) { [math]::Round($tokOut / $speedTime, 1) } else { $null })
        seconds = [math]::Round($seconds, 1)
        reasoning_seen = $(if ($null -ne $thinking) { $thinking -gt 0 } else { $null })
        tokens_out_avg = $(if ($okWithTokens.Count) { [int][math]::Round($tokOut / $okWithTokens.Count) } else { $null })
        load_seconds = [math]::Round((& $sum 'LoadSeconds'), 1); prompt_seconds = [math]::Round($promptTime, 1); generation_seconds = [math]::Round($gen, 1)
        prompt_tokens_per_second = $(if ($promptTime -gt 0 -and $tokIn -gt 0) { [math]::Round($tokIn / $promptTime, 1) } else { $null })
        memory_gb = $(if ($loaded) { $loaded.MemoryGB } else { $null }); gpu_percent = $(if ($loaded) { $loaded.GpuPercent } else { $null })
        context_loaded = $(if ($loaded) { $loaded.ContextLength } else { $null })
        cpu_temp_max = (& $max 'CpuTemp'); throttled_seconds = $(if ($throttled.Count) { [math]::Round(($throttled | Measure-Object -Sum).Sum / 1000, 1) } else { $null })
        calls_detail = @(foreach ($c in $mine) {
            $row = [ordered]@{ ok = [bool]$c.Ok; seconds = [math]::Round([double]$c.Seconds, 1); tokens_in = $c.TokensIn; tokens_out = $c.TokensOut
                               generation_seconds = [math]::Round([double]$c.GenSeconds, 1) }
            foreach ($p in @(@('prompt_seconds', 'PromptSeconds'), @('load_seconds', 'LoadSeconds'), @('cpu_temp', 'CpuTemp'), @('throttled_ms', 'ThrottledMs'))) {
                if ($c.PSObject.Properties[$p[1]] -and $null -ne $c.($p[1])) { $row[$p[0]] = [math]::Round([double]$c.($p[1]), 1) }
            }
            $row
        })
    }
}

function New-RunRecord {
    <# The record of one newsletter (one variant): counts, times, sizes, models. Pure: everything comes in. #>
    param(
        [string]$User, [string]$Date, [string]$Variant = 'default', [string]$Version,
        [datetime]$Started, [datetime]$Finished, $SentAt = $null, [string]$DueTime = '',
        [ValidateSet('sent', 'archived', 'failed', 'dry-run', 'skipped')][string]$Result,
        $SourceStat = $null, [hashtable]$Times = @{},
        [string]$ScoringStatus = '', [int]$Scored = 0, [int]$Expected = 0,
        [int]$Summaries = 0, [int]$Highlights = 0, [int]$HtmlBytes = 0, [int]$TextChars = 0,
        [object[]]$Llm = @(), $Environment = $null
    )
    $fmt = { param($d) if ($d) { ([datetime]$d).ToString('yyyy-MM-ddTHH:mm:ss', [cultureinfo]::InvariantCulture) } else { $null } }
    $delay = $null
    if ($SentAt -and $DueTime -match '^\s*(\d{1,2}):(\d{2})\s*$') {
        $due = ([datetime]$SentAt).Date.AddHours([int]$Matches[1]).AddMinutes([int]$Matches[2])
        $delay = [int][math]::Round((([datetime]$SentAt) - $due).TotalMinutes)
    }
    $t = [ordered]@{}
    foreach ($k in 'collection', 'scoring', 'summaries', 'highlights', 'render', 'sending', 'total') {
        $t[$k] = if ($Times.ContainsKey($k)) { [math]::Round([double]$Times[$k], 1) } else { 0 }
    }
    $s = $SourceStat
    [ordered]@{
        user = $User; date = $Date; variant = $(if ($Variant) { $Variant } else { 'default' }); version = $Version
        started = (& $fmt $Started); finished = (& $fmt $Finished); sent_at = (& $fmt $SentAt)
        due = $DueTime; delay_minutes = $delay; result = $Result
        sources = [ordered]@{
            rss = $(if ($s) { [int]$s.RssSources } else { 0 }); rss_failed = $(if ($s) { [int]$s.RssFailed } else { 0 })
            youtube = $(if ($s) { [int]$s.YoutubeSources } else { 0 }); youtube_failed = $(if ($s) { [int]$s.YoutubeFailed } else { 0 })
        }
        items = [ordered]@{
            articles_analysed = $(if ($s) { [int]$s.ArticlesAnalysed } else { 0 }); videos_analysed = $(if ($s) { [int]$s.VideosAnalysed } else { 0 })
            articles_kept = $(if ($s) { [int]$s.ArticlesKept } else { 0 }); videos_kept = $(if ($s) { [int]$s.VideosKept } else { 0 })
            summaries = $Summaries; highlights = $Highlights
        }
        quality = [ordered]@{ scoring_status = $ScoringStatus; scored = $Scored; expected = $Expected }
        size = [ordered]@{ html_kb = [math]::Round($HtmlBytes / 1024, 1); text_chars = $TextChars }
        times = $t
        llm = @($Llm | Where-Object { $_ })
        environment = $Environment
    }
}

function Save-RunRecord {
    <# Writes a record in the state database (table newsletter_runs). Never throws: a WARN line instead. #>
    param([string]$Root, $Record, [int]$KeepDays = 0)
    try {
        [void](Invoke-StateDb -Root $Root -Command 'run-add' -Data @{ record = $Record; keep_days = $KeepDays })
    } catch {
        if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log "Run history not recorded: $_" -Level "WARN" }
        else { Write-Warning "Run history not recorded: $_" }
    }
}

function Get-TextLength([string]$Html) {
    # Characters of text of a newsletter: tags, styles and scripts removed, spaces collapsed
    $t = [regex]::Replace($Html, '(?si)<(style|script)[^>]*>.*?</\1>', ' ')
    $t = [regex]::Replace($t, '(?s)<[^>]+>', ' ')
    $t = [System.Net.WebUtility]::HtmlDecode($t)
    ([regex]::Replace($t, '\s+', ' ')).Trim().Length
}

# ─── Administrator report ────────────────────────────────────────────────────

$script:ReportDayNames = @('mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun')

function ConvertTo-ReportDay([string]$Days) {
    <# "mon,wed,fri" -> @(0, 2, 4) (Monday = 0); empty or unreadable -> every day #>
    $list = @(([string]$Days).ToLowerInvariant() -split '[,;\s]+' | Where-Object { $_ } |
              ForEach-Object { [array]::IndexOf($script:ReportDayNames, $_.Substring(0, [math]::Min(3, $_.Length))) } |
              Where-Object { $_ -ge 0 } | Sort-Object -Unique)
    if ($list.Count -eq 0) { return @(0..6) }
    return $list
}

function Get-RunReportWindow {
    <# When a report is due at local time $Now: the slot (this report) and the period it covers, from the previous
       slot (the previous chosen day at the same time) to this one. $null when no report is due at this minute. #>
    param([datetime]$Now, [string]$Days, [string]$Time)
    if ($Time -notmatch '^\s*(\d{1,2}):(\d{2})\s*$') { return $null }
    $h = [int]$Matches[1]; $m = [int]$Matches[2]
    if ($h -gt 23 -or $m -gt 59) { return $null }
    if ($Now.Hour -ne $h -or $Now.Minute -ne $m) { return $null }
    $chosen = ConvertTo-ReportDay $Days
    $weekday = ([int]$Now.DayOfWeek + 6) % 7
    if ($chosen -notcontains $weekday) { return $null }
    $slot = $Now.Date.AddHours($h).AddMinutes($m)
    $back = 1
    while ($back -le 7 -and $chosen -notcontains ((([int]$slot.AddDays(-$back).DayOfWeek) + 6) % 7)) { $back++ }
    [pscustomobject]@{ Slot = $slot; From = $slot.AddDays(-$back); To = $slot }
}

function Format-ReportDuration([double]$Seconds) {
    $s = [int][math]::Round($Seconds)
    if ($s -lt 60) { return "${s}s" }
    '{0}m{1:D2}s' -f [int][math]::Floor($s / 60), ($s % 60)
}

$script:SlowdownMinPercent = 25     # below, the speed moves that much from one day to the next
$script:SlowdownHistoryDays = 7
$script:SlowdownMinDays = 3         # days with a measure needed to compare
$script:SlowdownMinTokens = 500     # fewer tokens say nothing of the speed
$script:HeatMinPercent = 5          # part of the time slowed down by heat worth a word
$script:HeatMinTemperature = 90     # °C worth a word when that time is unknown (Docker hides it from the containers)

function Get-ModelSlowdown {
    <# Models clearly slower in some records than in the records before them ($History). Compared by model, pass and
       mode, as each has its own speed; one result per model, for the pass that lost the most. Changes: what differs
       between the last record before and the latest one. Fields older records lack are left out. Pure. #>
    param([object[]]$Records, [object[]]$History)
    $collect = {
        param($List)
        $byKey = @{}
        foreach ($r in @($List | Where-Object { $_ -and $_.finished } | Sort-Object { [datetime]$_.finished })) {
            foreach ($l in @($r.llm)) {
                if (-not $l -or -not ([double]$l.tokens_per_second -gt 0) -or -not ([double]$l.tokens_out -gt 0)) { continue }
                $key = "$($l.model)|$($l.pass)|$($l.mode)"
                if (-not $byKey.ContainsKey($key)) { $byKey[$key] = @{ Tokens = 0.0; Seconds = 0.0; Busy = 0.0; Slowed = 0.0; SlowedKnown = $false; Heat = 0; Days = @{} } }
                $e = $byKey[$key]
                $e.Tokens += [double]$l.tokens_out; $e.Seconds += [double]$l.tokens_out / [double]$l.tokens_per_second
                $e.Busy += [double]$l.generation_seconds + [double]$l.prompt_seconds; $e.Slowed += [double]$l.throttled_seconds
                if ($null -ne $l.throttled_seconds) { $e.SlowedKnown = $true }
                $e.Heat = [math]::Max($e.Heat, [double]$l.cpu_temp_max)
                $e.Days[([datetime]$r.finished).ToString('yyyyMMdd')] = $true
                $e.Last = $l; $e.Machine = $r.environment
            }
        }
        $byKey
    }
    $now = & $collect $Records; $before = & $collect $History
    $found = foreach ($key in $now.Keys) {
        $n = $now[$key]; $b = $before[$key]
        if (-not $b -or $b.Days.Count -lt $script:SlowdownMinDays -or $n.Tokens -lt $script:SlowdownMinTokens) { continue }
        $speed = $n.Tokens / $n.Seconds; $usual = $b.Tokens / $b.Seconds
        $percent = 100 * (1 - $speed / $usual)
        if ($percent -lt $script:SlowdownMinPercent) { continue }
        $changes = [System.Collections.Generic.List[object]]::new()
        $compare = { param($Name, $Old, $New) if ($Old -and $New -and "$Old" -ne "$New") { $changes.Add([pscustomobject]@{ Name = $Name; Old = "$Old"; New = "$New" }) } }
        & $compare 'server' $b.Last.server_version $n.Last.server_version
        & $compare 'digest' $b.Last.digest $n.Last.digest
        & $compare 'threads' $b.Last.num_thread $n.Last.num_thread
        & $compare 'kernel' $b.Machine.kernel $n.Machine.kernel
        # The time of the last boot is computed by the system and may move by a few seconds
        if ($b.Machine.boot -and $n.Machine.boot -and [math]::Abs(([datetime]$n.Machine.boot - [datetime]$b.Machine.boot).TotalMinutes) -gt 5) { & $compare 'boot' $b.Machine.boot $n.Machine.boot }
        $heat = if ($n.Busy -gt 0) { [math]::Min(100, 100 * $n.Slowed / $n.Busy) } else { 0 }
        [pscustomobject]@{
            Model = $n.Last.model; SizeGb = $n.Last.size_gb; Mode = $n.Last.mode; Pass = $n.Last.pass; Speed = $speed; Usual = $usual; Percent = [math]::Round($percent)
            Changes = @($changes); HeatPercent = $(if ($heat -ge $script:HeatMinPercent) { [math]::Round($heat) } else { 0 }); Temperature = $n.Heat
            VeryHot = (-not $n.SlowedKnown -and $n.Heat -ge $script:HeatMinTemperature)
        }
    }
    @($found | Group-Object Model | ForEach-Object { $_.Group | Sort-Object Percent -Descending | Select-Object -First 1 } | Sort-Object Model)
}

function Get-ModelDisplayName {
    <# Readable name of a model, "Gemma 4 E4B · 9.6 GB · without reasoning": the name without its size, context and
       quantization, then the size on disk and the reasoning setting really sent. Same rules as model_name in
       ui/routers/stats.py. #>
    param([string]$Model, $SizeGb, [string]$Mode)
    $name = ($Model -split '/')[-1] -replace '[-_:.](q\d\w*|fp16|bf16)$', ''
    $words = foreach ($w in ($name -split '[-_:\s]+')) {
        if (-not $w -or $w -match '^(\d+(\.\d+)?gb|\d+k|no-?think|think|it|latest|gguf)$') { continue }
        if ($w -in 'gpt', 'oss', 'qat', 'glm', 'vl' -or $w -match '^(e?\d+(\.\d+)?[bm]|[a-z]\d+)$') { $w.ToUpperInvariant(); continue }
        $w = $w -replace '^([a-z]{3,})(\d+(\.\d+)?)$', '$1 $2'
        $w.Substring(0, 1).ToUpperInvariant() + $w.Substring(1)
    }
    $parts = @($(if ($words) { $words -join ' ' } else { $Model }))
    if ($SizeGb) { $parts += Tr 'report.size_gb' ([double]$SizeGb).ToString('0.#', $script:Culture) }
    if ($Mode) { $parts += Tr "report.mode.$Mode" }
    return $parts -join ' · '
}

function New-RunReportMessage {
    <# Subject and HTML of the administrator report for some records, in the language of the strings loaded.
       Pure: the records, those of the days before ($History, to see a slowdown), the period, the jobs still running and the address of the interface come in. #>
    param([object[]]$Records, [object[]]$History = @(), [datetime]$From, [datetime]$To, [string]$Version, [int]$StillRunning = 0,
          [string]$UiUrl = '', [int]$DelayWarnMinutes = 30)
    $enc = { param($t) [System.Net.WebUtility]::HtmlEncode([string]$t) }
    $recs = @(@($Records) | Where-Object { $_ })
    $sent = @($recs | Where-Object { $_.result -in 'sent', 'archived' }).Count
    $failed = @($recs | Where-Object { $_.result -eq 'failed' }).Count
    $totalTime = ($recs | ForEach-Object { [double]$_.times.total } | Measure-Object -Sum).Sum
    $dm = Tr 'report.date_format'
    $period = Tr 'report.period' $From.ToString($dm, $script:Culture) $To.ToString($dm, $script:Culture)
    $subject = Tr 'report.subject' $sent $failed $To.ToString('yyyy-MM-dd')
    $td = 'style="padding:4px 6px;border-bottom:1px solid #eee;vertical-align:top"'
    $th = 'style="padding:4px 6px;border-bottom:2px solid #ccc;text-align:left;font-weight:bold"'
    $rows = foreach ($r in $recs) {
        $who = & $enc $r.user
        if ($r.variant -and $r.variant -ne 'default') { $who += " <span style=`"color:#888`">[$(& $enc $r.variant)]</span>" }
        $sentAt = if ($r.sent_at) { ([datetime]$r.sent_at).ToString('HH:mm') } else { '—' }
        $delay = if ($null -ne $r.delay_minutes) { " ($(if ($r.delay_minutes -ge 0) { '+' })$($r.delay_minutes) min)" } else { '' }
        $when = "$(& $enc $r.due) → $sentAt$delay"
        $items = Tr 'report.items' $r.items.articles_analysed $r.items.articles_kept $r.items.videos_analysed $r.items.videos_kept
        $times = @(
            (Tr 'report.time.scoring' (Format-ReportDuration $r.times.scoring)),
            (Tr 'report.time.summaries' (Format-ReportDuration $r.times.summaries)),
            (Tr 'report.time.total' (Format-ReportDuration $r.times.total))
        ) -join ' · '
        $models = @(foreach ($l in @($r.llm)) {
            $parts = @(Get-ModelDisplayName -Model $l.model -SizeGb $l.size_gb -Mode $l.mode) + @(@($l.parameter_size, $l.quantization) | Where-Object { $_ })
            $speed = if ($null -ne $l.tokens_per_second) { " · $($l.tokens_per_second) tok/s" } else { '' }
            "$(Tr "report.pass.$($l.pass)") : $(& $enc ($parts -join ' · '))$speed"
        }) -join '<br>'
        $result = Tr "report.result.$($r.result)"
        "<tr><td $td>$who<br><span style=`"color:#666`">$(& $enc $result)</span></td><td $td>$when<br>$(& $enc $items)</td>" +
        "<td $td>$(& $enc $times)<br><span style=`"color:#666;font-size:12px`">$models</span></td><td $td>$($r.size.html_kb) KB</td></tr>"
    }
    $problems = [System.Collections.Generic.List[string]]::new()
    foreach ($r in $recs) {
        $who = if ($r.variant -and $r.variant -ne 'default') { "$($r.user) [$($r.variant)]" } else { $r.user }
        if ($r.result -eq 'failed') { $problems.Add((Tr 'report.problem.failed' $who)) }
        if ($r.quality.scoring_status -eq 'Missing') { $problems.Add((Tr 'report.problem.missing' $who)) }
        elseif ($r.quality.scoring_status -eq 'Partial') { $problems.Add((Tr 'report.problem.partial' $who $r.quality.scored $r.quality.expected)) }
        if ($null -ne $r.delay_minutes -and $r.delay_minutes -gt $DelayWarnMinutes) { $problems.Add((Tr 'report.problem.late' $who $r.delay_minutes)) }
    }
    # Feeds in error: the feeds are shared, so the newsletters with the same counts make one line
    $bySources = [ordered]@{}
    foreach ($r in $recs) {
        if (([int]$r.sources.rss_failed + [int]$r.sources.youtube_failed) -le 0) { continue }
        $key = "$([int]$r.sources.rss_failed)|$([int]$r.sources.youtube_failed)"
        if (-not $bySources.Contains($key)) { $bySources[$key] = [System.Collections.Generic.List[string]]::new() }
        $who = if ($r.variant -and $r.variant -ne 'default') { "$($r.user) [$($r.variant)]" } else { $r.user }
        if (-not $bySources[$key].Contains($who)) { $bySources[$key].Add($who) }
    }
    foreach ($key in $bySources.Keys) {
        $n = $key -split '\|'
        $problems.Add((Tr 'report.problem.sources' ($bySources[$key] -join ', ') $n[0] $n[1]))
    }
    foreach ($s in Get-ModelSlowdown -Records $recs -History $History) {
        $number = { param($x) $x.ToString('0.0', $script:Culture) }
        $changes = @(foreach ($c in $s.Changes) { Tr "report.change.$($c.Name)" $c.Old $c.New })
        $text = "$(Tr 'report.problem.slow' (Get-ModelDisplayName -Model $s.Model -SizeGb $s.SizeGb -Mode $s.Mode) (& $number $s.Speed) (& $number $s.Usual) $script:SlowdownHistoryDays $s.Percent (Tr "report.pass.$($s.Pass)")) " +
                $(if ($changes.Count) { Tr 'report.slow.changes' ($changes -join ', ') } else { Tr 'report.slow.unchanged' })
        if ($s.HeatPercent) { $text += " $(Tr 'report.slow.heat' $s.HeatPercent ([math]::Round($s.Temperature)))" }
        elseif ($s.VeryHot) { $text += " $(Tr 'report.slow.hot' ([math]::Round($s.Temperature)))" }
        $problems.Add($text)
    }
    $summary = Tr 'report.summary' $sent $failed (Format-ReportDuration $totalTime) $Version
    $running = if ($StillRunning -gt 0) { "<p><strong>$(& $enc (Tr 'report.running' $StillRunning))</strong></p>" } else { '' }
    $table = if ($recs.Count -gt 0) {
        "<table style=`"border-collapse:collapse;width:100%;font-size:13px`"><tr><th $th>$(& $enc (Tr 'report.col.who'))</th>" +
        "<th $th>$(& $enc (Tr 'report.col.items'))</th><th $th>$(& $enc (Tr 'report.col.times'))</th><th $th>$(& $enc (Tr 'report.col.size'))</th></tr>" +
        ($rows -join '') + '</table>'
    } else { "<p>$(& $enc (Tr 'report.none'))</p>" }
    $problemBlock = if ($problems.Count -gt 0) {
        "<h3 style=`"color:#b00020;font-size:15px`">$(& $enc (Tr 'report.problems'))</h3><ul>" +
        (($problems | ForEach-Object { "<li>$(& $enc $_)</li>" }) -join '') + '</ul>'
    } else { '' }
    $link = if ($UiUrl) { "<p><a href=`"$(& $enc ($UiUrl.TrimEnd('/') + '/stats'))`">$(& $enc (Tr 'report.link'))</a></p>" } else { '' }
    $html = @"
<!DOCTYPE html>
<html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width"></head>
<body style="font-family:Arial,Helvetica,sans-serif;font-size:14px;color:#222;max-width:720px">
<h2 style="font-size:17px;margin-bottom:4px">$(& $enc (Tr 'report.title'))</h2>
<p style="color:#666;margin-top:0">$(& $enc $period)</p>
<p><strong>$(& $enc $summary)</strong></p>
$running$problemBlock$table$link
<p style="color:#888;font-size:12px">$(& $enc (Tr 'report.footer'))</p>
</body></html>
"@
    [pscustomobject]@{ Subject = $subject; Html = $html }
}

function Read-MosaicEnv([string]$Root) {
    $cfg = @{}
    $file = Join-Path $Root '.env'
    if (Test-Path $file) {
        foreach ($line in Get-Content $file) {
            if ($line -match '^\s*([A-Z][A-Z0-9_]*)\s*=(.*)$') { $cfg[$Matches[1]] = $Matches[2].Trim() }
        }
    }
    return $cfg
}

# Minutes after the chosen time at which the report is sent, or tried again after a failure
$script:ReportAttemptMinutes = @(0, 3, 6)

function Test-RunReportEnabled($Config) {
    ([string]$Config['RUN_REPORT']) -match '^\s*(true|1|yes|on)\s*$'
}

function Invoke-RunReportTick {
    <# Called by the scheduler every minute with the local time: sends the administrator report when it is due,
       once per slot, only when RUN_REPORT is on and ADMIN_EMAIL set. A failed sending is tried again by the
       passes made 3 and 6 minutes later (never by waiting here: the scheduler would miss the start time of a
       newsletter). Returns $true when a report was sent. #>
    param([string]$Root, [datetime]$Now, [scriptblock]$Sender = $null, [scriptblock]$PendingCount = $null)
    $cfg = Read-MosaicEnv $Root
    if (-not (Test-RunReportEnabled $cfg)) { return $false }
    $time = if ($cfg['RUN_REPORT_TIME']) { $cfg['RUN_REPORT_TIME'] } else { '07:30' }
    $window = $null
    foreach ($late in $script:ReportAttemptMinutes) {
        $window = Get-RunReportWindow -Now $Now.AddMinutes(-$late) -Days $cfg['RUN_REPORT_DAYS'] -Time $time
        if ($window) { break }
    }
    if (-not $window) { return $false }
    $to = ([string]$cfg['ADMIN_EMAIL']).Trim()
    if (-not $to) { Write-StorageLog 'Run report not sent: ADMIN_EMAIL is not set (Settings › E-mails)' 'WARN'; return $false }
    $slotKey = $window.Slot.ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture)
    $lastSlot = Invoke-StateDb -Root $Root -Command 'kv-get' -Data @{ key = 'run_report.last_slot' }
    if ($lastSlot -eq $slotKey) { return $false }
    $iso = { param($d) $d.ToString('yyyy-MM-ddTHH:mm:ss', [cultureinfo]::InvariantCulture) }
    $records = @(Invoke-StateDb -Root $Root -Command 'runs-between' -Data @{ start = (& $iso $window.From); end = (& $iso $window.To) } | ForEach-Object { $_ })
    $history = @(Invoke-StateDb -Root $Root -Command 'runs-between' -Data @{ start = (& $iso $window.From.AddDays(-$script:SlowdownHistoryDays)); end = (& $iso $window.From) } | ForEach-Object { $_ })
    $lang = ([string]$cfg['UI_LANGUAGE']).Trim().ToLower()
    if (-not $lang) { $lang = 'en' }
    Import-MosaicString -BaseDir (Split-Path $PSScriptRoot -Parent) -Lang $lang   # strings of the code folder
    $delayWarn = 30
    if ($cfg['RUN_REPORT_DELAY_MINUTES'] -match '^\d+$') { $delayWarn = [int]$cfg['RUN_REPORT_DELAY_MINUTES'] }
    $version = Get-MosaicVersion
    $stillRunning = if ($PendingCount) { [int](& $PendingCount) } else { 0 }   # read only when a report is due
    $msg = New-RunReportMessage -Records $records -History $history -From $window.From -To $window.To -Version $version `
        -StillRunning $stillRunning -UiUrl ([string]$cfg['UI_URL']) -DelayWarnMinutes $delayWarn
    # Recorded first: a crash while sending never sends the report twice. Put back after a failure, so that the
    # next attempt finds the report still due
    [void](Invoke-StateDb -Root $Root -Command 'kv-set' -Data @{ key = 'run_report.last_slot'; value = $slotKey })
    try {
        if ($Sender) { & $Sender $to $msg.Subject $msg.Html $cfg }
        else { Send-HtmlMail -To $to -Subject $msg.Subject -Html $msg.Html -Config $cfg -MaxAttempts 1 -TimeoutSec 20 }
        return $true
    } catch {
        $again = $late -ne $script:ReportAttemptMinutes[-1]
        if ($again) { [void](Invoke-StateDb -Root $Root -Command 'kv-set' -Data @{ key = 'run_report.last_slot'; value = [string]$lastSlot }) }
        Write-StorageLog "Run report not sent: $_$(if ($again) { ' — tried again in 3 minutes' })" 'WARN'
        return $false
    }
}

function Get-MosaicVersion {
    $f = Join-Path (Split-Path $PSScriptRoot -Parent) 'ui/config.py'
    if ((Test-Path $f) -and ((Get-Content $f -Raw) -match 'APP_VERSION\s*=\s*"([^"]+)"')) { return $Matches[1] }
    return ''
}
