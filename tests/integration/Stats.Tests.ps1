#Requires -Version 7.4
# Statistics page, CSV export and settings of the administrator report (issue #29), through the real interface.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Statistics and report settings (issue #29)' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $repo = Get-RepoRoot
        $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-stats-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        foreach ($u in 'alice', 'bob') {
            New-Item -ItemType Directory -Path "$script:data/users/$u" -Force | Out-Null
            @{ name = $u; email = "$u@example.invalid"; enabled = $true; categories = @('Science') } | ConvertTo-Json | Set-Content "$script:data/users/$u/profile.json"
        }
        Copy-Item "$repo/prompts" $script:data -Recurse
        Copy-Item "$repo/feeds.example.json" "$script:data/feeds.json"
        Copy-Item "$repo/.env.example" "$script:data/.env"
        $script:ui = Start-MosaicUi -DataDir $script:data -Port 18720 -Username 'st' -Password 'st-test'

        function Get-Page([string]$Path, [string]$Lang = 'en') { Invoke-MosaicUi $script:ui -Path $Path -Lang $Lang }
        function Get-EnvValue([string]$Key) {
            $line = Get-Content "$script:data/.env" | Where-Object { $_ -match "^$Key=" } | Select-Object -Last 1
            if ($line) { ($line -split '=', 2)[1] } else { $null }
        }
        function Add-TestRun([string]$User, [string]$Result, [int]$HoursAgo, [string]$Model = 'gemma4-4b-48k') {
            $started = (Get-Date).AddHours(-$HoursAgo)
            $record = [ordered]@{
                user = $User; date = $started.ToString('yyyy-MM-dd'); variant = 'default'; version = '1.6.0'
                started = $started.ToString('yyyy-MM-ddTHH:mm:ss'); finished = $started.AddMinutes(8).ToString('yyyy-MM-ddTHH:mm:ss')
                sent_at = $(if ($Result -eq 'sent') { $started.AddMinutes(8).ToString('yyyy-MM-ddTHH:mm:ss') } else { $null })
                due = '07:00'; delay_minutes = $(if ($Result -eq 'sent') { -5 } else { $null }); result = $Result
                sources = @{ rss = 92; rss_failed = 1; youtube = 94; youtube_failed = 0 }
                items = @{ articles_analysed = 100; articles_kept = 20; videos_analysed = 50; videos_kept = 5; summaries = 25; highlights = 3 }
                quality = @{ scoring_status = 'Complete'; scored = 150; expected = 150 }
                size = @{ html_kb = 80; text_chars = 12000 }
                times = @{ collection = 30; scoring = 300; summaries = 150; highlights = 10; render = 2; sending = 3; total = 495 }
                llm = @(@{ pass = 'scoring'; provider = 'ollama'; model = $Model; parameter_size = '4.5B'; quantization = 'Q4_K_M'; mode = 'fast'
                           calls = 1; failed_calls = 0; tokens_in = 9000; tokens_out = 600; tokens_per_second = 12.5; seconds = 300 })
            }
            [void](Invoke-TestStateDb -Root $script:data -Command 'run-add' -Data @{ record = $record })
        }
    }
    AfterAll {
        Stop-MosaicUi $script:ui
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context 'Statistics page' {
        It 'says when nothing is recorded yet' {
            $r = Get-Page '/stats'
            $r.StatusCode | Should-Be 200
            $r.Content | Should-MatchString 'id="statsEmpty"'
        }

        It 'is in the menu of every page' {
            (Get-Page '/').Content | Should-MatchString 'href="/stats"'
        }

        It 'shows the newsletters, the totals and the averages per model' {
            Add-TestRun 'alice' 'sent' 2
            Add-TestRun 'bob' 'failed' 3
            Add-TestRun 'alice' 'sent' 30 'old-model'
            $page = (Get-Page '/stats?days=7').Content
            $page | Should-MatchString '(?s)id="statsTotals".*Newsletters</div><div class="fs-5">3<'
            $page | Should-MatchString '(?s)id="statsModels".*gemma4-4b-48k.*4\.5B · Q4_K_M.*2\.0 s.*12\.5'
            $page | Should-MatchString '(?s)id="statsRuns".*alice.*bob'
            $page | Should-MatchString 'badge bg-danger'
        }

        It 'filters by subscriber and in French' {
            $page = (Get-Page '/stats?days=7&user=bob' 'fr').Content
            $runs = [regex]::Match($page, '(?s)id="statsRuns".*</table>').Value
            $runs | Should-MatchString '>bob'
            $runs | Should-NotMatchString '>alice'
            $page | Should-MatchString 'Statistiques des newsletters'
        }

        It 'ignores an unknown subscriber or period' {
            (Get-Page '/stats?days=12&user=..%2Fetc').StatusCode | Should-Be 200
        }
    }

    Context 'CSV export' {
        It 'one row per newsletter of the period, with the columns of the history' {
            $r = Get-Page '/stats.csv?days=7'
            $r.StatusCode | Should-Be 200
            $r.Headers['content-type'] | Should-MatchString 'text/csv'
            $rows = @($r.Content | ConvertFrom-Csv)
            $rows.Count | Should-Be 3
            $first = $rows | Where-Object user -eq 'bob'
            $first.result | Should-BeString 'failed'
            $first.items_articles_analysed | Should-BeString '100'
            $first.scoring_model | Should-BeString 'gemma4-4b-48k'
            $first.scoring_tokens_per_second | Should-BeString '12.5'
        }
    }

    Context 'Report settings (Settings › E-mails)' {
        BeforeAll {
            function Send-MailForm([object[]]$Extra) {
                Invoke-MosaicUi $script:ui -Method POST -Path '/settings/mail' -Lang 'en' -Form (@(
                    @('smtp_host', ''), @('smtp_port', '587'), @('mail_from', 'news@example.invalid'), @('mail_from_name', 'News'),
                    @('admin_email_field', '1'), @('admin_email', 'admin@example.invalid'), @('run_report_field', '1')) + $Extra)
            }
        }

        It 'shows the block in Settings, not in the setup wizard' {
            (Get-Page '/settings').Content | Should-MatchString 'id="runReport"'
            (Get-Page '/setup/3').Content | Should-NotMatchString 'id="runReport"'
        }

        It 'saves the report, its days, its time and the address of the interface' {
            $r = Send-MailForm @(@('run_report', 'true'), @('run_report_days', 'mon'), @('run_report_days', 'fri'),
                                 @('run_report_time', '07:45'), @('ui_url', 'http://mosaic.local:8080'))
            $r.Location | Should-NotMatchString 'toast_type=danger'
            Get-EnvValue 'RUN_REPORT' | Should-BeString 'true'
            Get-EnvValue 'RUN_REPORT_DAYS' | Should-BeString 'mon,fri'
            Get-EnvValue 'RUN_REPORT_TIME' | Should-BeString '07:45'
            Get-EnvValue 'UI_URL' | Should-BeString 'http://mosaic.local:8080'
            $page = (Get-Page '/settings').Content
            $page | Should-MatchString 'id="run_report"[^>]*checked'
            $page | Should-MatchString 'id="run_report_fri"[^>]*checked'
            $page | Should-NotMatchString 'id="run_report_tue"[^>]*checked'
        }

        It 'every day checked is saved as every day' {
            $null = Send-MailForm (@(@('run_report', 'true'), @('run_report_time', '07:30')) + @('mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun' | ForEach-Object { , @('run_report_days', $_) }))
            Get-EnvValue 'RUN_REPORT_DAYS' | Should-BeString ''
        }

        It 'can be turned off' {
            $null = Send-MailForm @(@('run_report_days', 'mon'), @('run_report_time', '07:30'))
            Get-EnvValue 'RUN_REPORT' | Should-BeString 'false'
        }

        It 'refuses <Case>' -ForEach @(
            @{ Case = 'an invalid time'; Extra = @(@('run_report', 'true'), @('run_report_days', 'mon'), @('run_report_time', '25:00')) }
            @{ Case = 'no day'; Extra = @(@('run_report', 'true'), @('run_report_time', '07:30')) }
            @{ Case = 'an invalid address of the interface'; Extra = @(@('run_report', 'true'), @('run_report_days', 'mon'), @('run_report_time', '07:30'), @('ui_url', 'javascript:alert(1)')) }
        ) {
            (Send-MailForm $Extra).Location | Should-MatchString 'toast_type=danger'
        }

        It 'refuses the report without an administrator address' {
            $r = Invoke-MosaicUi $script:ui -Method POST -Path '/settings/mail' -Lang 'en' -Form @(
                @('smtp_host', ''), @('smtp_port', '587'), @('admin_email_field', '1'), @('admin_email', ''),
                @('run_report_field', '1'), @('run_report', 'true'), @('run_report_days', 'mon'), @('run_report_time', '07:30'))
            $r.Location | Should-MatchString 'toast_type=danger'
        }
    }

    Context 'Speed of the models and old logs' {
        It 'shows the speed day by day with the threads, and a newsletter read from an old log' {
            $at = (Get-Date).AddHours(-20)
            $record = [ordered]@{
                source = 'log'; user = 'alice'; variant = 'default'; version = '1.25.1'; result = 'sent'
                started = $at.ToString('yyyy-MM-ddTHH:mm:ss'); finished = $at.AddMinutes(30).ToString('yyyy-MM-ddTHH:mm:ss')
                sources = @{}; items = @{ articles_analysed = 100; articles_kept = 9 }; quality = @{ scoring_status = '' }; size = @{}
                times = @{ collection = 10; scoring = 900; summaries = 60; highlights = 5; render = 0; sending = 1; total = 976 }
                llm = @([ordered]@{ pass = 'scoring'; provider = 'ollama'; model = 'logged-model'; mode = 'unknown'; seconds = 900; num_thread = 8
                                    server_version = '0.35.0'; calls = 1; tokens_out = 2600; tokens_out_avg = 2600; generation_seconds = 800; tokens_per_second = 3.3 })
            }
            (Invoke-TestStateDb -Root $script:data -Command 'run-import' -Data @{ records = @($record) }).added | Should-Be 1
            $page = (Get-Page '/stats?days=7').Content
            $page | Should-MatchString '(?s)id="statsSpeed".*logged-model.*>3\.\d<.*>2600<.*9\.0 s.*>8<.*0\.35\.0'
            $page | Should-MatchString 'Read from an old log'
            (Get-Page '/stats?days=7' 'fr').Content | Should-MatchString 'Vitesse des modèles, jour par jour'
        }
    }
}
