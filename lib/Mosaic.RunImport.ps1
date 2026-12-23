# Mosaic.RunImport.ps1 — newsletters found in old log files, as records of the run history.
# Dot-sourced by tools/Import-RunHistory.ps1. Reads the log of Mosaic (English, and French before 1.0.0) and, when
# given, a log of Ollama that says the tokens, the time and the threads of each call.
#
# An imported record has source = 'log' and holds only what the logs say: an unknown value is absent, never guessed.

function ConvertFrom-LogDuration([string]$Text) {
    # "1h 2min 3s", "31min 43s", "47s" -> seconds
    $total = 0
    foreach ($m in [regex]::Matches($Text, '(\d+)\s*(h|min|s)')) { $total += [int]$m.Groups[1].Value * @{ h = 3600; min = 60; s = 1 }[$m.Groups[2].Value] }
    return $total
}

function Read-LogLine {
    <# Lines of a log that match a pattern, one at a time: an old log can be hundreds of MB #>
    param([string]$Path, [regex]$Pattern)
    foreach ($line in [System.IO.File]::ReadLines($Path)) { if ($Pattern.IsMatch($line)) { $line } }
}

function ConvertFrom-OllamaLog {
    <# Calls found in "journalctl -u ollama -o short-iso": local time of the end, tokens, seconds, threads, version #>
    param([string]$Path)
    $inv = [cultureinfo]::InvariantCulture
    $version = ''; $threads = 0; $prompt = $null
    foreach ($line in Read-LogLine $Path ' eval time =|system_info: n_threads|Listening on .*version') {
        if ($line -match 'Listening on .*\(version ([\w.\-]+)\)') { $version = $Matches[1]; continue }
        if ($line -match 'system_info: n_threads = (\d+)') { $threads = [int]$Matches[1]; continue }
        if ($line -notmatch '^(\S+)\s.*?(prompt )?eval time =\s*([\d.]+) ms /\s*(\d+) (?:tokens|runs)') { continue }
        $seconds = [double]::Parse($Matches[3], $inv) / 1000; $tokens = [int]$Matches[4]; $stamp = $Matches[1]
        if ($Matches[2]) { $prompt = @{ Seconds = $seconds; Tokens = $tokens }; continue }
        $time = [DateTimeOffset]::MinValue
        if (-not [DateTimeOffset]::TryParse(($stamp -replace '([+-]\d{2})(\d{2})$', '$1:$2'), $inv, 'None', [ref]$time)) { continue }
        [pscustomobject]@{
            Time = $time.LocalDateTime; Version = $version; Threads = $threads
            TokensIn = $(if ($prompt) { $prompt.Tokens } else { $null }); PromptSeconds = $(if ($prompt) { $prompt.Seconds } else { 0 })
            TokensOut = $tokens; GenSeconds = $seconds
        }
        $prompt = $null
    }
}

function New-ImportedPass {
    <# One pass of an imported record: the model of the Mosaic log, and the calls of the Ollama log in its time #>
    param([string]$Pass, $Call, [double]$Seconds, [object[]]$Events)
    if (-not $Call) { return $null }
    $row = [ordered]@{ pass = $Pass; provider = $Call.Provider; model = $Call.Model; mode = 'unknown'; seconds = $Seconds }
    $mine = @($Events | Where-Object { $_ })
    if ($Call.Provider -ne 'ollama' -or $mine.Count -eq 0) { return $row }
    $gen = ($mine | Measure-Object GenSeconds -Sum).Sum; $out = ($mine | Measure-Object TokensOut -Sum).Sum
    $promptTime = ($mine | Measure-Object PromptSeconds -Sum).Sum; $in = ($mine | Measure-Object TokensIn -Sum).Sum
    $row['server_version'] = $mine[-1].Version
    if ($mine[-1].Threads -gt 0) { $row['num_thread'] = $mine[-1].Threads; $row['num_thread_source'] = 'log' }
    $row['calls'] = $mine.Count
    $row['tokens_in'] = [int]$in; $row['tokens_out'] = [int]$out; $row['tokens_out_avg'] = [int][math]::Round($out / $mine.Count)
    $row['prompt_seconds'] = [math]::Round($promptTime, 1); $row['generation_seconds'] = [math]::Round($gen, 1)
    if ($gen -gt 0) { $row['tokens_per_second'] = [math]::Round($out / $gen, 1) }
    if ($promptTime -gt 0) { $row['prompt_tokens_per_second'] = [math]::Round($in / $promptTime, 1) }
    return $row
}

function ConvertFrom-MosaicLog {
    <# One record per newsletter ended in the log. -Utc: the times of this log are in UTC (local time otherwise).
       -OllamaCall: result of ConvertFrom-OllamaLog. Simulated newsletters (MockAI) are left out. #>
    param([string]$Path, [switch]$Utc, [object[]]$OllamaCall = @())
    $inv = [cultureinfo]::InvariantCulture
    $iso = { param($d) $d.ToString('yyyy-MM-ddTHH:mm:ss', $inv) }
    $keep = '════ (Start|Démarrage|End|Fin) v|(Collection done|Collecte terminée) ?:|Scoring LLM \(|(LLM summaries call|Appel LLM résumés|Highlights|Faits marquants) \(|MockAI|(Test mode|Mode test) |\[INFO\] \[[^\]]+\] (E-?mail sent|Email envoyé)|\] (Done|Terminé) (\[|—)'
    $calls = @($OllamaCall | Where-Object { $_ } | Sort-Object Time)
    $next = 0   # first Ollama call not older than the newsletter being read (both logs go forward in time)
    $start = $null; $version = ''; $collection = $null
    $new = { @{ Scoring = $null; Summaries = $null; Highlights = $null; Mock = $false; Test = $false; SentAt = $null } }
    $run = & $new
    foreach ($line in Read-LogLine $Path $keep) {
        if ($line -notmatch '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) \[\w+\] (.*)$') { continue }
        $text = $Matches[2]
        $at = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', $inv)
        if ($Utc) { $at = [datetime]::SpecifyKind($at, 'Utc').ToLocalTime() }
        if ($text -match '^════+ (?:Start|Démarrage) v(\S+)') { $start = $at; $version = $Matches[1]; $collection = $null; $run = & $new; continue }
        if ($text -match '^════+ (?:End|Fin) v') { $start = $null; continue }
        if ($text -match '(?:Collection done|Collecte terminée) ?: .*? (?:in|en) ((?:\d+\s*(?:h|min|s)\s*)+)') { $collection = ConvertFrom-LogDuration $Matches[1]; continue }
        if ($text -match 'MockAI') { $run.Mock = $true; continue }
        if ($text -match '(Test mode|Mode test) ') { $run.Test = $true; continue }
        if ($text -match '(E-?mail sent|Email envoyé)') { $run.SentAt = $at; continue }
        if ($text -match '(Scoring LLM|LLM summaries call|Appel LLM résumés|Highlights|Faits marquants) \(([\w]+)/([^,]+), ') {
            $provider = $Matches[2]; $model = $Matches[3].Trim()   # before the switch, which sets $Matches again
            $pass = switch -Regex ($Matches[1]) { 'Scoring' { 'Scoring' } 'summaries|résumés' { 'Summaries' } default { 'Highlights' } }
            if (-not $run[$pass]) { $run[$pass] = @{ At = $at; Provider = $provider; Model = $model } }
            continue
        }
        if ($text -notmatch '^\[([^\]]+)\] (?:Done|Terminé)(?: \[([^\]]+)\])? — (.*)$') { continue }
        $user = $Matches[1]; $variant = if ($Matches[2]) { $Matches[2] } else { 'default' }; $rest = $Matches[3]
        $this = $run; $run = & $new
        if ($this.Mock -or -not ($this.Scoring -or $this.Summaries)) { continue }
        $time = { param($names) if ($rest -match "(?:$names) ?: ((?:\d+\s*(?:h|min|s)\s*)+)") { ConvertFrom-LogDuration $Matches[1] } else { 0 } }
        $scoring = & $time 'Scoring'; $summaries = & $time 'Summaries|Résumés'; $sending = & $time 'Sending|Envoi'
        $kept = $null; $total = $null
        if ($rest -match '(?:kept|retenus) ?: (\d+)/(\d+)') { $kept = [int]$Matches[1]; $total = [int]$Matches[2] }
        # The time between the first highlights call and the end is not in the Done line of the old versions
        $highlights = if ($this.Highlights) { [math]::Max(0, [math]::Round(($(if ($this.SentAt) { $this.SentAt } else { $at }) - $this.Highlights.At).TotalSeconds)) } else { 0 }
        $first = @($this.Scoring, $this.Summaries | Where-Object { $_ })[0].At
        $begin = if ($start -and $variant -eq 'default') { $start } else { $first.AddSeconds(-[double]$collection) }
        while ($next -lt $calls.Count -and $calls[$next].Time -le $first) { $next++ }
        $mine = @(for ($i = $next; $i -lt $calls.Count -and $calls[$i].Time -le $at; $i++) { $calls[$i] })
        $sumAt = if ($this.Summaries) { $this.Summaries.At } else { $at }
        $highAt = if ($this.Highlights) { $this.Highlights.At } else { $at }
        $result = if ($this.Test) { 'dry-run' } elseif ($this.SentAt) { 'sent' } else { 'archived' }
        $items = [ordered]@{}
        if ($null -ne $total) { $items['articles_analysed'] = $total; $items['articles_kept'] = $kept }   # videos counted with the articles
        [ordered]@{
            source = 'log'; user = $user.ToLowerInvariant(); date = $at.ToString('yyyy-MM-dd', $inv); variant = $variant; version = $version
            started = (& $iso $begin); finished = (& $iso $at); sent_at = $(if ($this.SentAt) { & $iso $this.SentAt } else { $null })
            due = ''; delay_minutes = $null; result = $result
            sources = [ordered]@{}; items = $items; quality = [ordered]@{ scoring_status = '' }; size = [ordered]@{}
            times = [ordered]@{ collection = [double]$collection; scoring = $scoring; summaries = $summaries; highlights = $highlights
                                render = 0; sending = $sending; total = [math]::Round(($at - $begin).TotalSeconds) }
            llm = @(
                (New-ImportedPass 'scoring' $this.Scoring $scoring @($mine | Where-Object { $this.Scoring -and $_.Time -le $sumAt })),
                (New-ImportedPass 'summaries' $this.Summaries $summaries @($mine | Where-Object { $_.Time -gt $sumAt -and $_.Time -le $highAt })),
                (New-ImportedPass 'highlights' $this.Highlights $highlights @($mine | Where-Object { $_.Time -gt $highAt })) | Where-Object { $_ }
            )
        }
    }
}
