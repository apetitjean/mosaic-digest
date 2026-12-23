#Requires -Version 7.4
# Old logs read into the run history: Mosaic (English, French), Ollama (tokens, threads, version), time zones,
# simulated newsletters left out, and the import run twice.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot
    . "$script:repo/lib/Mosaic.RunImport.ps1"
    $script:french = @'
2026-12-16 06:24:55 [INFO] ════════ Démarrage v1.25.1 ════════
2026-12-16 06:25:59 [INFO] Collecte terminée : 265 articles en 57s — [RSS] 148 art. (65 flux) · [YouTube] 117 vidéos (52 flux)
2026-12-16 06:25:59 [INFO] [Alice] Scoring LLM (ollama/big-48k, 130 articles)...
2026-12-16 06:42:00 [INFO] [Alice] Appel LLM résumés (ollama/small-20k, 15 articles, tentative 1/3)...
2026-12-16 06:48:00 [INFO] [Alice] Faits marquants (ollama/small-20k, 3 articles, tentative 1/2)...
2026-12-16 06:50:00 [INFO] [Alice] Email envoyé → alice@example.invalid
2026-12-16 06:50:01 [INFO] [alice] Terminé [default] — Scoring : 16min 1s · Résumés : 6min 0s · Envoi : 1s · retenus : 34/130
2026-12-16 06:50:01 [INFO] ════════ Fin v1.25.1 — durée totale : 25min 6s ════════
2026-12-16 09:00:00 [INFO] ════════ Démarrage v1.25.1 ════════
2026-12-16 09:00:01 [INFO] [Alice] MockAI — scoring simulé (48 articles, scores 5-9)
2026-12-16 09:00:02 [INFO] [alice] Terminé [default] — Scoring : 0s · Résumés : 0s · Envoi : 0s · retenus : 9/48
'@
    $script:english = @'
2026-12-23 05:05:00 [INFO] ════════ Start v1.7.0 ════════
2026-12-23 05:06:03 [INFO] Collection done: 114 articles in 1min 2s — [RSS] 80 art. (65 feeds) · [YouTube] 34 videos (52 feeds)
2026-12-23 05:06:03 [INFO] [Bob] Scoring LLM (ollama/big-48k, 114 articles, JSON schema)...
2026-12-23 05:37:46 [INFO] [Bob] LLM summaries call (ollama/small-20k, 15 articles, attempt 1/3)...
2026-12-23 05:50:37 [INFO] [Bob] Highlights (ollama/small-20k, 3 articles, attempt 1/2)...
2026-12-23 05:53:43 [INFO] [Bob] E-mail sent → bob@example.invalid
2026-12-23 05:53:44 [INFO] [bob] Done [default] — Scoring: 31min 43s · Summaries: 12min 50s · Sending: 1s · kept: 29/114
2026-12-23 05:53:44 [INFO] ════════ End v1.7.0 — total duration: 48min 43s ════════
'@
}

Describe 'ConvertFrom-MosaicLog' {
    It 'reads a French newsletter and leaves the simulated one out' {
        $f = Join-Path $TestDrive 'fr.log'; $script:french | Set-Content $f
        $r = @(ConvertFrom-MosaicLog -Path $f)
        $r.Count | Should-Be 1
        $r[0].user | Should-BeString 'alice'
        $r[0].version | Should-BeString '1.25.1'
        $r[0].source | Should-BeString 'log'
        $r[0].result | Should-BeString 'sent'
        $r[0].started | Should-BeString '2026-12-16T06:24:55'
        $r[0].times.collection | Should-Be 57
        $r[0].times.scoring | Should-Be 961
        $r[0].times.summaries | Should-Be 360
        $r[0].times.highlights | Should-Be 120
        $r[0].times.total | Should-Be 1506
        $r[0].items.articles_analysed | Should-Be 130
        $r[0].items.articles_kept | Should-Be 34
        @($r[0].llm | ForEach-Object { "$($_.pass)=$($_.model)" }) -join ',' | Should-BeString 'scoring=big-48k,summaries=small-20k,highlights=small-20k'
        $r[0].llm[0].Contains('tokens_per_second') | Should-BeFalse
    }

    It 'reads an English newsletter, and holds no address' {
        $f = Join-Path $TestDrive 'en.log'; $script:english | Set-Content $f
        $r = @(ConvertFrom-MosaicLog -Path $f)
        $r[0].times.scoring | Should-Be 1903
        $r[0].times.collection | Should-Be 62
        ($r | ConvertTo-Json -Depth 8) | Should-NotMatchString 'example\.invalid'
    }

    It 'gives each pass the calls of the Ollama log made in its time' {
        $f = Join-Path $TestDrive 'utc.log'; $script:english | Set-Content $f
        $o = Join-Path $TestDrive 'ollama.log'
        @'
2026-12-21T23:29:15+0000 ai ollama[1]: msg="Listening on [::]:11434 (version 0.40.25)"
2026-12-23T04:00:00+0000 ai ollama[1]: slot print_timing: id  0 | task 0 | prompt eval time =   1000.00 ms /  100 tokens (   10.00 ms per token,   100.00 tokens per second)
2026-12-23T04:00:00+0000 ai ollama[1]: slot print_timing: id  0 | task 0 |        eval time =   1000.00 ms /   50 tokens (   20.00 ms per token,    50.00 tokens per second)
2026-12-23T05:06:04+0000 ai ollama[1]: cmn  common_param: system_info: n_threads = 8 (n_threads_batch = 8) / 8 | CPU : SSE3 = 1
2026-12-23T05:37:46+0000 ai ollama[1]: slot print_timing: id  0 | task 0 | prompt eval time =  100000.00 ms /  5000 tokens (   20.00 ms per token,    50.00 tokens per second)
2026-12-23T05:37:46+0000 ai ollama[1]: slot print_timing: id  0 | task 0 |        eval time = 1500000.00 ms /  4500 tokens (  333.33 ms per token,     3.00 tokens per second)
2026-12-23T05:43:50+0000 ai ollama[1]: slot print_timing: id  0 | task 0 |        eval time =  300000.00 ms /  1200 tokens (  250.00 ms per token,     4.00 tokens per second)
2026-12-23T05:50:37+0000 ai ollama[1]: slot print_timing: id  0 | task 0 |        eval time =  300000.00 ms /  1800 tokens (  166.66 ms per token,     6.00 tokens per second)
2026-12-23T05:53:42+0000 ai ollama[1]: slot print_timing: id  0 | task 0 |        eval time =  100000.00 ms /   400 tokens (  250.00 ms per token,     4.00 tokens per second)
'@ | Set-Content $o
        $calls = @(ConvertFrom-OllamaLog -Path $o)
        $calls.Count | Should-Be 5
        $r = @(ConvertFrom-MosaicLog -Path $f -Utc -OllamaCall $calls)[0]
        $r.llm[0].tokens_per_second | Should-Be 3
        $r.llm[0].num_thread | Should-Be 8
        $r.llm[0].server_version | Should-BeString '0.40.25'
        $r.llm[0].tokens_in | Should-Be 5000
        $r.llm[0].calls | Should-Be 1
        $r.llm[1].calls | Should-Be 2
        $r.llm[1].tokens_per_second | Should-Be 5
        $r.llm[1].tokens_out_avg | Should-Be 1500
        $r.llm[2].tokens_out | Should-Be 400
    }
}

Describe 'tools/Import-RunHistory.ps1' {
    It 'imports the known subscribers, changes nothing with -WhatIf, and can be run again' {
        $root = Join-Path $TestDrive 'root'
        New-Item -ItemType Directory "$root/users/alice" -Force | Out-Null
        '{}' | Set-Content "$root/users/alice/profile.json"
        $f = Join-Path $TestDrive 'both.log'; "$($script:french)`n$($script:english)" | Set-Content $f
        $tool = "$script:repo/tools/Import-RunHistory.ps1"
        (& $tool -LogFile $f -Root $root -WhatIf) -join "`n" | Should-MatchString '1 newsletter\(s\).*1 of unknown'
        Test-Path "$root/state/mosaic.db" | Should-BeFalse
        (& $tool -LogFile $f -Root $root) -join "`n" | Should-MatchString 'added: 1, replaced: 0, already recorded by Mosaic: 0'
        (& $tool -LogFile $f -Root $root) -join "`n" | Should-MatchString 'added: 0, replaced: 1, already recorded by Mosaic: 0'
    }

    It 'never touches a newsletter Mosaic recorded itself' {
        $root = Join-Path $TestDrive 'own'
        $own = @{ user = 'alice'; variant = 'default'; started = '2026-12-16T06:25:00'; finished = '2026-12-16T06:50:30'; result = 'sent'; version = 'own' }
        $null = Invoke-TestStateDb -Root $root -Command 'run-add' -Data @{ record = $own }
        $f = Join-Path $TestDrive 'own.log'; $script:french | Set-Content $f
        $r = Invoke-TestStateDb -Root $root -Command 'run-import' -Data @{ records = @(ConvertFrom-MosaicLog -Path $f) }
        $r.kept | Should-Be 1
        $r.added | Should-Be 0
        @(Invoke-TestStateDb -Root $root -Command 'runs-between' -Data @{ start = '2000'; end = '2100' } | ForEach-Object { $_ })[0].version | Should-BeString 'own'
    }
}
