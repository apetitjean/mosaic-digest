#Requires -Version 7.4
# Run history and administrator report (issue #29): statistics of the LLM calls, the record of one newsletter
# (counts, times, sizes, models; never a name), the time window of the report, its message (golden files in
# tests/fixtures/run-report/, rewritten with $env:MOSAIC_UPDATE_REFERENCE = '1') and its sending: only when
# chosen, on the chosen days at the chosen time, once.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot
    . "$script:repo/lib/Mosaic.Mail.ps1"
    . "$script:repo/lib/Mosaic.I18n.ps1"
    . "$script:repo/lib/Mosaic.Llm.ps1"
    . "$script:repo/lib/Mosaic.RunHistory.ps1"
    function Write-Log { param($Message, $Level = 'INFO', $UserName = '') $script:logLines.Add("[$Level] $Message") }
    $script:logLines = [System.Collections.Generic.List[string]]::new()
    $script:fixtures = "$script:repo/tests/fixtures/run-report"

    function New-TestStat([int]$Videos = 3) {
        [pscustomobject]@{ RssSources = 92; RssFailed = 2; YoutubeSources = 94; YoutubeFailed = 0
                           ArticlesAnalysed = 160; VideosAnalysed = $Videos; ArticlesKept = 18; VideosKept = [math]::Min($Videos, 2) }
    }
    function New-TestLlm([string]$Pass, [string]$Mode = 'fast') {
        [ordered]@{ pass = $Pass; provider = 'ollama'; server_version = '0.40.25'; model = 'gemma4-4b-48k'; base_model = 'gemma4:e4b'
                    family = 'gemma4'; parameter_size = '4.5B'; quantization = 'Q4_K_M'; num_ctx = 49152; num_thread = 8
                    temperature = 0.2; mode = $Mode; calls = 2; failed_calls = 0; tokens_in = 9000; tokens_out = 600
                    tokens_per_second = 12.5; seconds = 61.0 }
    }
    function New-TestRecord {
        param([string]$User = 'alice', [string]$Result = 'sent', [string]$Status = 'Complete', [int]$Videos = 3,
              [datetime]$Started = [datetime]'2026-12-22T06:30:00', [string]$Variant = 'default')
        New-RunRecord -User $User -Date $Started.ToString('yyyy-MM-dd') -Variant $Variant -Version '1.6.0' -Started $Started `
            -Finished $Started.AddMinutes(8) -SentAt $(if ($Result -in 'sent', 'archived') { $Started.AddMinutes(8) } else { $null }) `
            -DueTime '07:00' -Result $Result -SourceStat (New-TestStat $Videos) `
            -Times @{ collection = 40; scoring = 250; summaries = 180; highlights = 12; render = 2; sending = 3; total = 487 } `
            -ScoringStatus $Status -Scored $(if ($Status -eq 'Partial') { 150 } elseif ($Status -eq 'Missing') { 0 } else { 163 }) -Expected 163 `
            -Summaries 20 -Highlights 3 -HtmlBytes 81920 -TextChars 12000 -Llm @((New-TestLlm 'scoring'), (New-TestLlm 'summaries' 'default'))
    }
}

Describe 'Readable name of a model' {
    BeforeAll { Import-MosaicString (Get-RepoRoot) 'en' }

    It '<Model> in mode <Mode> is shown as <Label>' -ForEach @(
        @{ Model = 'gemma4-e4b-9.6gb'; Size = 9.6; Mode = 'fast'; Label = 'Gemma 4 E4B · 9.6 GB · without reasoning' }
        @{ Model = 'gemma4:e4b-it-qat'; Size = 6.1; Mode = 'reasoning'; Label = 'Gemma 4 E4B QAT · 6.1 GB · with reasoning' }
        @{ Model = 'qwen3.5-4b-48k'; Size = $null; Mode = 'default'; Label = 'Qwen 3.5 4B · reasoning not specified' }
        @{ Model = 'hf.co/unsloth/Qwen3-4B-GGUF:Q4_K_M'; Size = 2.5; Mode = 'fast'; Label = 'Qwen 3 4B · 2.5 GB · without reasoning' }
        @{ Model = 'anthropic/claude-haiku-4.5'; Size = $null; Mode = 'default'; Label = 'Claude Haiku 4.5 · reasoning not specified' }
        @{ Model = 'gpt-oss:20b'; Size = 14; Mode = ''; Label = 'GPT OSS 20B · 14 GB' }
    ) {
        Get-ModelDisplayName -Model $Model -SizeGb $Size -Mode $Mode | Should-BeString $Label
    }

    It 'writes the size and the mode in the language of the report' {
        Import-MosaicString (Get-RepoRoot) 'fr'
        try { Get-ModelDisplayName -Model 'gemma4-e4b-9.6gb' -SizeGb 9.6 -Mode 'fast' | Should-BeString 'Gemma 4 E4B · 9,6 Go · sans réflexion' }
        finally { Import-MosaicString (Get-RepoRoot) 'en' }
    }
}

Describe 'Statistics of the LLM calls' {
    BeforeEach { $script:LlmCallLog.Clear(); $script:OllamaUrl = 'http://ollama.invalid/api/generate'; $script:OllamaNumThread = 0 }

    It 'records each Ollama call with its pass, its tokens and its generation time' {
        function Invoke-RestMethod { [pscustomobject]@{ response = '{}'; prompt_eval_count = 1200; eval_count = 300; eval_duration = 10e9 } }
        $script:LlmPass = 'scoring'
        $null = Invoke-LLMCall -Provider ollama -Model 'm' -Prompt 'p' -Temperature 0.2
        $script:LlmCallLog.Count | Should-Be 1
        $c = $script:LlmCallLog[0]
        $c.Pass | Should-BeString 'scoring'
        $c.TokensIn | Should-Be 1200
        $c.TokensOut | Should-Be 300
        $c.GenSeconds | Should-Be 10
        $c.Ok | Should-BeTrue
    }

    It 'records a failed call, and the error still goes up' {
        function Invoke-RestMethod { throw 'timeout' }
        $script:LlmPass = 'summaries'
        { Invoke-LLMCall -Provider ollama -Model 'm' -Prompt 'p' } | Should-Throw
        $script:LlmCallLog[0].Ok | Should-BeFalse
        $script:LlmCallLog[0].Pass | Should-BeString 'summaries'
    }

    It 'reads the tokens of an OpenAI-compatible answer' {
        function Invoke-RestMethod { [pscustomobject]@{ choices = @([pscustomobject]@{ message = [pscustomobject]@{ content = 'x' } }); usage = [pscustomobject]@{ prompt_tokens = 50; completion_tokens = 7 } } }
        $script:OpenAIBaseUrl = 'http://llm.invalid/v1'; $script:OpenAITimeoutSec = 10
        $null = Invoke-LLMCall -Provider openai -Model 'm' -Prompt 'p'
        $script:LlmCallLog[0].TokensIn | Should-Be 50
        $script:LlmCallLog[0].TokensOut | Should-Be 7
    }
}

Describe 'Get-LlmPassSummary' {
    It 'sums the calls of one pass: calls, failures, tokens, speed from the generation time' {
        $calls = @(
            [pscustomobject]@{ Pass = 'scoring'; Provider = 'ollama'; Model = 'm'; Temperature = 0.2; Seconds = 30; Ok = $true; TokensIn = 1000; TokensOut = 200; GenSeconds = 10 }
            [pscustomobject]@{ Pass = 'scoring'; Provider = 'ollama'; Model = 'm'; Temperature = 0.1; Seconds = 20; Ok = $false; TokensIn = $null; TokensOut = $null; GenSeconds = 0 }
            [pscustomobject]@{ Pass = 'summaries'; Provider = 'ollama'; Model = 'm'; Temperature = 0.3; Seconds = 99; Ok = $true; TokensIn = 1; TokensOut = 1; GenSeconds = 1 }
        )
        $s = Get-LlmPassSummary -Calls $calls -Pass 'scoring' -PassModel ([pscustomobject]@{ Think = $false; NumCtx = 49152 }) `
            -Detail ([pscustomobject]@{ BaseModel = 'gemma4:e4b'; Family = 'gemma4'; ParameterSize = '4.5B'; Quantization = 'Q4_K_M'; NumCtx = 0 }) -ServerVersion '0.40.25' -NumThread 8
        $s.calls | Should-Be 2
        $s.failed_calls | Should-Be 1
        $s.tokens_out | Should-Be 200
        $s.tokens_per_second | Should-Be 20
        $s.seconds | Should-Be 50
        $s.mode | Should-BeString 'fast'
        $s.num_ctx | Should-Be 49152
        $s.base_model | Should-BeString 'gemma4:e4b'
        $s.server_version | Should-BeString '0.40.25'
    }

    It 'gives the mode <Mode> for think = <Think>' -ForEach @(
        @{ Think = $true; Mode = 'reasoning' }, @{ Think = $null; Mode = 'default' }
    ) {
        $c = @([pscustomobject]@{ Pass = 'scoring'; Provider = 'ollama'; Model = 'm'; Temperature = 0.2; Seconds = 1; Ok = $true; TokensIn = $null; TokensOut = $null; GenSeconds = 0 })
        $s = Get-LlmPassSummary -Calls $c -Pass 'scoring' -PassModel ([pscustomobject]@{ Think = $Think; NumCtx = 0 })
        $s.mode | Should-BeString $Mode
        $s.tokens_per_second | Should-BeNull
    }

    It 'gives nothing for a pass without a call' {
        Get-LlmPassSummary -Calls @() -Pass 'highlights' | Should-BeNull
    }
}

Describe 'New-RunRecord' {
    It 'a normal run: counts, times, sizes, delay against the delivery time' {
        $r = New-TestRecord
        $r.result | Should-BeString 'sent'
        $r.delay_minutes | Should-Be -22
        $r.sources.rss | Should-Be 92
        $r.sources.rss_failed | Should-Be 2
        $r.items.articles_analysed | Should-Be 160
        $r.items.videos_kept | Should-Be 2
        $r.times.total | Should-Be 487
        $r.size.html_kb | Should-Be 80
        @($r.llm).Count | Should-Be 2
        $r.started | Should-BeString '2026-12-22T06:30:00'
    }

    It 'a run without videos' {
        $r = New-TestRecord -Videos 0
        $r.items.videos_analysed | Should-Be 0
        $r.items.videos_kept | Should-Be 0
    }

    It 'a failed sending: no sending time, no delay' {
        $r = New-TestRecord -Result 'failed'
        $r.sent_at | Should-BeNull
        $r.delay_minutes | Should-BeNull
    }

    It 'a run without scores' {
        (New-TestRecord -Status 'Missing').quality.scoring_status | Should-BeString 'Missing'
    }

    It 'the size of the text leaves the tags, styles and spaces out' {
        Get-TextLength '<html><style>p { color: red }</style><body><p>Hello&nbsp;  <b>world</b></p></body></html>' | Should-Be 11
    }

    It 'keeps <Days> days of history when asked (RUN_HISTORY_DAYS)' -ForEach @(@{ Days = 30 }) {
        $root = Join-Path $TestDrive ([guid]::NewGuid())
        $old = New-TestRecord -Started (Get-Date).AddDays(-40)
        Save-RunRecord -Root $root -Record $old
        Save-RunRecord -Root $root -Record (New-TestRecord -Started (Get-Date).AddHours(-1)) -KeepDays $Days
        @(Invoke-TestStateDb -Root $root -Command 'runs-between' -Data @{ start = '2000-01-01'; end = '2100-01-01' } | ForEach-Object { $_ }).Count | Should-Be 1
    }
}

Describe 'Get-RunReportWindow' {
    # 2026-12-21 is a Monday
    It 'a daily report covers the last 24 hours' {
        $w = Get-RunReportWindow -Now ([datetime]'2026-12-22T07:30') -Days '' -Time '07:30'
        $w.From | Should-Be ([datetime]'2026-12-21T07:30')
        $w.To | Should-Be ([datetime]'2026-12-22T07:30')
    }

    It 'Monday to Friday: the Monday report covers the weekend from Friday' {
        $w = Get-RunReportWindow -Now ([datetime]'2026-12-21T07:30') -Days 'mon,tue,wed,thu,fri' -Time '07:30'
        $w.From | Should-Be ([datetime]'2026-12-18T07:30')
    }

    It 'Sunday only: a weekly report of 7 days' {
        $w = Get-RunReportWindow -Now ([datetime]'2026-12-27T18:00') -Days 'sun' -Time '18:00'
        $w.From | Should-Be ([datetime]'2026-12-20T18:00')
    }

    It 'nothing on another day, at another minute, or with an invalid time' {
        Get-RunReportWindow -Now ([datetime]'2026-12-26T07:30') -Days 'mon,tue,wed,thu,fri' -Time '07:30' | Should-BeNull
        Get-RunReportWindow -Now ([datetime]'2026-12-22T07:31') -Days '' -Time '07:30' | Should-BeNull
        Get-RunReportWindow -Now ([datetime]'2026-12-22T07:30') -Days '' -Time '7h30' | Should-BeNull
    }
}

Describe 'New-RunReportMessage (golden files)' {
    BeforeAll {
        $script:records = @(
            (New-TestRecord -User 'alice'),
            (New-TestRecord -User 'bob' -Result 'failed' -Status 'Partial' -Videos 0 -Started ([datetime]'2026-12-22T06:40:00')),
            (New-TestRecord -User 'carol' -Status 'Missing' -Variant 'openrouter' -Started ([datetime]'2026-12-22T06:50:00'))
        ) | ForEach-Object { $_ | ConvertTo-Json -Depth 10 | ConvertFrom-Json }   # as read back from the database
        $script:updating = $env:MOSAIC_UPDATE_REFERENCE -eq '1'
    }

    It 'writes the report <Lang> as recorded' -ForEach @(@{ Lang = 'en' }, @{ Lang = 'fr' }) {
        Import-MosaicString -BaseDir $script:repo -Lang $Lang
        $msg = New-RunReportMessage -Records $script:records -From ([datetime]'2026-12-21T07:30') -To ([datetime]'2026-12-22T07:30') `
            -Version '1.6.0' -StillRunning 1 -UiUrl 'http://mosaic.example:8080/'
        $text = "Subject: $($msg.Subject)`n`n$($msg.Html)"
        $file = "$script:fixtures/expected.$Lang.html"
        if ($script:updating) { New-Item -ItemType Directory $script:fixtures -Force | Out-Null; Set-Content $file $text -NoNewline -Encoding utf8NoBOM }
        $text | Should-BeString (Get-Content $file -Raw)
    }

    It 'says when nothing was generated, and gives no Problems block' {
        Import-MosaicString -BaseDir $script:repo -Lang 'en'
        $msg = New-RunReportMessage -Records @() -From ([datetime]'2026-12-21T07:30') -To ([datetime]'2026-12-22T07:30') -Version '1.6.0'
        $msg.Html | Should-MatchString 'No newsletter was generated'
        $msg.Html | Should-NotMatchString 'Problems'
        $msg.Html | Should-NotMatchString '/stats'
    }
}

Describe 'Invoke-RunReportTick (sending)' {
    BeforeEach {
        $script:root = Join-Path $TestDrive ([guid]::NewGuid())
        New-Item -ItemType Directory $script:root | Out-Null
        $script:sent = [System.Collections.Generic.List[object]]::new()
        $script:sender = { param($To, $Subject, $Html, $Cfg) $script:sent.Add([pscustomobject]@{ To = $To; Subject = $Subject; Html = $Html }) }
        $script:logLines.Clear()
        function Set-TestEnv([string[]]$Lines) { $Lines | Set-Content "$script:root/.env" }
        Save-RunRecord -Root $script:root -Record (New-TestRecord -User 'alice' -Started ([datetime]'2026-12-22T06:30'))
        Save-RunRecord -Root $script:root -Record (New-TestRecord -User 'old' -Started ([datetime]'2026-12-20T06:30'))
    }

    It 'sends nothing unless RUN_REPORT is on' {
        Set-TestEnv @('ADMIN_EMAIL=admin@example.invalid', 'RUN_REPORT_TIME=07:30')
        Invoke-RunReportTick -Root $script:root -Now ([datetime]'2026-12-22T07:30') -Sender $script:sender | Should-BeFalse
        $script:sent.Count | Should-Be 0
    }

    It 'sends one report to ADMIN_EMAIL at the chosen time, with the newsletters of the period only, once' {
        Set-TestEnv @('ADMIN_EMAIL=admin@example.invalid', 'RUN_REPORT=true', 'RUN_REPORT_TIME=07:30')
        Invoke-RunReportTick -Root $script:root -Now ([datetime]'2026-12-22T07:29') -Sender $script:sender | Should-BeFalse
        Invoke-RunReportTick -Root $script:root -Now ([datetime]'2026-12-22T07:30') -Sender $script:sender -PendingCount { 2 } | Should-BeTrue
        Invoke-RunReportTick -Root $script:root -Now ([datetime]'2026-12-22T07:30') -Sender $script:sender | Should-BeFalse
        $script:sent.Count | Should-Be 1
        $script:sent[0].To | Should-BeString 'admin@example.invalid'
        $script:sent[0].Html | Should-MatchString '>alice<'
        $script:sent[0].Html | Should-NotMatchString '>old<'
        $script:sent[0].Html | Should-MatchString '2 newsletter\(s\) still being generated'
    }

    It 'only on the chosen days' {
        Set-TestEnv @('ADMIN_EMAIL=admin@example.invalid', 'RUN_REPORT=true', 'RUN_REPORT_TIME=07:30', 'RUN_REPORT_DAYS=mon')
        Invoke-RunReportTick -Root $script:root -Now ([datetime]'2026-12-22T07:30') -Sender $script:sender | Should-BeFalse   # a Tuesday
        Invoke-RunReportTick -Root $script:root -Now ([datetime]'2026-12-28T07:30') -Sender $script:sender | Should-BeTrue    # a Monday
    }

    It 'in the language of the interface' {
        Set-TestEnv @('ADMIN_EMAIL=admin@example.invalid', 'RUN_REPORT=true', 'RUN_REPORT_TIME=07:30', 'UI_LANGUAGE=fr')
        $null = Invoke-RunReportTick -Root $script:root -Now ([datetime]'2026-12-22T07:30') -Sender $script:sender
        $script:sent[0].Subject | Should-MatchString '^Rapport Mosaic'
    }

    It 'without ADMIN_EMAIL: nothing, and a warning' {
        Set-TestEnv @('RUN_REPORT=true', 'RUN_REPORT_TIME=07:30')
        Invoke-RunReportTick -Root $script:root -Now ([datetime]'2026-12-22T07:30') -Sender $script:sender | Should-BeFalse
        ($script:logLines -join "`n") | Should-MatchString '\[WARN\].*ADMIN_EMAIL'
    }

    It 'a failed sending is a warning, tried again 3 and 6 minutes later, not every minute' {
        Set-TestEnv @('ADMIN_EMAIL=admin@example.invalid', 'RUN_REPORT=true', 'RUN_REPORT_TIME=07:30')
        $failing = { param($To, $Subject, $Html, $Cfg) $script:sent.Add('try'); throw 'smtp down' }
        foreach ($minute in 30..45) {
            Invoke-RunReportTick -Root $script:root -Now ([datetime]"2026-12-22T07:$minute") -Sender $failing | Should-BeFalse
        }
        $script:sent.Count | Should-Be 3
        ($script:logLines -join "`n") | Should-MatchString '\[WARN\].*Run report not sent: smtp down'
    }

    It 'a minute missed by the scheduler does not lose the report, nor changes its period' {
        Set-TestEnv @('ADMIN_EMAIL=admin@example.invalid', 'RUN_REPORT=true', 'RUN_REPORT_TIME=07:30')
        Invoke-RunReportTick -Root $script:root -Now ([datetime]'2026-12-22T07:33') -Sender $script:sender | Should-BeTrue
        Invoke-RunReportTick -Root $script:root -Now ([datetime]'2026-12-22T07:36') -Sender $script:sender | Should-BeFalse
        $script:sent.Count | Should-Be 1
        $script:sent[0].Html | Should-NotMatchString '07:33'
    }
}

Describe 'Slowdown of the models in the report' {
    BeforeAll {
        # One newsletter: day of December, tokens per second of the scoring, then what may have changed
        function New-SpeedRecord([int]$Day, [double]$Speed, [int]$Tokens = 3000, [hashtable]$Pass = @{}, [hashtable]$Machine = @{}) {
            $llm = @{ pass = 'scoring'; model = 'big-48k'; mode = 'fast'; tokens_out = $Tokens; tokens_per_second = $Speed; server_version = '0.35.0'; num_thread = 8; digest = 'aaa' }
            foreach ($k in $Pass.Keys) { $llm[$k] = $Pass[$k] }
            $environment = @{ kernel = '7.0-32'; boot = '2026-12-01T06:00:00'; cores_allowed = '1,3-9' }
            foreach ($k in $Machine.Keys) { $environment[$k] = $Machine[$k] }
            @{ user = 'alice'; variant = 'default'; result = 'sent'; finished = ('2026-12-{0:D2}T06:00:00' -f $Day); times = @{ total = 60 }; items = @{}; sources = @{}
               quality = @{ scoring_status = 'Complete' }; size = @{ html_kb = 1 }; llm = @($llm); environment = $environment } | ConvertTo-Json -Depth 6 | ConvertFrom-Json
        }
        $script:before = @(1..5 | ForEach-Object { New-SpeedRecord $_ 6.5 })
        $script:from = [datetime]'2026-12-06T07:30'; $script:until = [datetime]'2026-12-07T07:30'
    }

    It 'names the model, both speeds, what changed and the heat' {
        Import-MosaicString -BaseDir (Get-RepoRoot) -Lang 'en'
        $now = New-SpeedRecord 7 3.1 -Pass @{ server_version = '0.40.25'; num_thread = 6; generation_seconds = 1000; prompt_seconds = 0; throttled_seconds = 150; cpu_temp_max = 92 } `
            -Machine @{ kernel = '7.0-33'; boot = '2026-12-06T10:00:00' }
        $html = (New-RunReportMessage -Records @($now) -History $script:before -From $script:from -To $script:until -Version '1').Html
        $html | Should-MatchString 'Big &#183; without reasoning: 3\.1 tokens/s, against 6\.5 on average over the 7 days before \(-52 %\)'
        $html | Should-MatchString 'Ollama 0\.35\.0 → 0\.40\.25'
        $html | Should-MatchString 'CPU threads 8 → 6'
        $html | Should-MatchString 'kernel 7\.0-32 → 7\.0-33'
        $html | Should-MatchString 'machine restarted'
        $html | Should-NotMatchString 'another version of the model'
        $html | Should-MatchString 'slowed down by heat 15 % of the time, 92 '
    }

    It 'says when nothing recorded changed, and nothing about heat below 5 %' {
        Import-MosaicString -BaseDir (Get-RepoRoot) -Lang 'fr'
        $now = New-SpeedRecord 7 4 -Pass @{ generation_seconds = 1000; throttled_seconds = 20; cpu_temp_max = 92 }
        $html = (New-RunReportMessage -Records @($now) -History $script:before -From $script:from -To $script:until -Version '1').Html
        $html | Should-MatchString '4,0 jetons/s, contre 6,5'
        $html | Should-MatchString 'Aucun changement relev'
        $html | Should-NotMatchString 'chaleur'
    }

    It 'goes by the temperature when the system hides the time slowed down by heat (Docker)' {
        Import-MosaicString -BaseDir (Get-RepoRoot) -Lang 'en'
        $text = { param($Heat, $Throttled) $now = New-SpeedRecord 7 3 -Pass @{ generation_seconds = 1000; throttled_seconds = $Throttled; cpu_temp_max = $Heat }
                  (New-RunReportMessage -Records @($now) -History $script:before -From $script:from -To $script:until -Version '1').Html }
        & $text 92 $null | Should-MatchString 'Processor very hot: up to 92 '
        & $text 89 $null | Should-NotMatchString 'very hot'
        & $text 92 0 | Should-NotMatchString 'very hot|slowed down by heat'   # known: it was not slowed down
    }

    It 'does not name the cores of the worker, which are not those of Ollama' {
        $slow = @(Get-ModelSlowdown -Records @(New-SpeedRecord 7 3 -Machine @{ cores_allowed = '4,6-7,9' }) -History $script:before)
        $slow.Count | Should-Be 1
        @($slow[0].Changes).Count | Should-Be 0
    }

    It 'stays silent: <Name>' -ForEach @(
        @{ Name = 'less than 25 % slower'; Speed = 5.0; Days = 5; Tokens = 3000; Pass = @{} }
        @{ Name = 'fewer than 3 days to compare with'; Speed = 2.0; Days = 2; Tokens = 3000; Pass = @{} }
        @{ Name = 'too few tokens to measure'; Speed = 2.0; Days = 5; Tokens = 100; Pass = @{} }
        @{ Name = 'another mode (fast, then reasoning)'; Speed = 2.0; Days = 5; Tokens = 3000; Pass = @{ mode = 'reasoning' } }
        @{ Name = 'speed unknown'; Speed = 0; Days = 5; Tokens = 3000; Pass = @{ tokens_per_second = $null } }
    ) {
        $now = New-SpeedRecord 7 $Speed -Tokens $Tokens -Pass $Pass
        @(Get-ModelSlowdown -Records @($now) -History @($script:before | Select-Object -First $Days)).Count | Should-Be 0
    }

    It 'gives one line per model, for its slowest pass, and accepts records without the newer fields' {
        $mk = { param($Day, $Scoring, $Summaries) $r = New-SpeedRecord $Day $Scoring; $r.PSObject.Properties.Remove('environment')
                $r.llm = @($r.llm) + @([pscustomobject]@{ pass = 'summaries'; model = 'big-48k'; mode = 'fast'; tokens_out = 3000; tokens_per_second = $Summaries }); $r }
        $slow = @(Get-ModelSlowdown -Records @(& $mk 7 4 2) -History @(1..4 | ForEach-Object { & $mk $_ 6 8 }))
        $slow.Count | Should-Be 1
        $slow[0].Pass | Should-BeString 'summaries'
        $slow[0].Percent | Should-Be 75
    }

    It 'the scheduler compares with the 7 days before the period' {
        $root = Join-Path $TestDrive 'slow'; New-Item -ItemType Directory $root -Force | Out-Null
        "RUN_REPORT=true`nRUN_REPORT_TIME=07:30`nADMIN_EMAIL=admin@example.invalid`nUI_LANGUAGE=en" | Set-Content "$root/.env"
        foreach ($r in $script:before + @(New-SpeedRecord 7 3)) {
            $r | Add-Member -NotePropertyName started -NotePropertyValue $(if ($r.finished -is [datetime]) { $r.finished.ToString('yyyy-MM-ddTHH:mm:ss') } else { $r.finished }) -Force
            $r.finished = $r.started
            $null = Invoke-TestStateDb -Root $root -Command 'run-add' -Data @{ record = $r }
        }
        $script:got = ''
        Invoke-RunReportTick -Root $root -Now ([datetime]'2026-12-07T07:30') -Sender { param($to, $subject, $html) $script:got = $html } | Should-BeTrue
        $script:got | Should-MatchString 'Big &#183; without reasoning: 3\.0 tokens/s, against 6\.5'
    }
}
