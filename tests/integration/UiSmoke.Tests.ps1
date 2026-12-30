#Requires -Version 7.4
# Smoke test of the web interface: the real server (uvicorn) on a temporary data folder, every page
# in English and in French, the language switch, the history of a run, the prompt editor, the models,
# the connection test and the subscribers.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
    $pageCases = foreach ($lang in 'en', 'fr') {
        foreach ($p in '/', '/feeds', '/settings', '/settings?plang=fr', '/logs', '/tracking', '/stats', '/users/new', '/users/alice', '/users/bob', '/feeds/import-youtube') {
            @{ Lang = $lang; Page = $p }
        }
    }
}

Describe 'Web interface smoke test' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $repo = Get-RepoRoot
        $port = 18550
        $script:mock = Start-MockLlmServer -Port ($port + 1)

        $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-ui-smoke-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        New-Item -ItemType Directory -Path "$script:data/users/alice", "$script:data/users/bob" -Force | Out-Null
        Copy-Item "$repo/prompts" $script:data -Recurse
        Copy-Item "$repo/feeds.example.json" $script:data
        Copy-Item "$repo/.env.example" "$script:data/.env"
        (Get-Content "$script:data/.env") -replace '^OPENAI_BASE_URL=.*', "OPENAI_BASE_URL=$($script:mock.Url)/v1" -replace '^OLLAMA_URL=.*', "OLLAMA_URL=$($script:mock.Url)" |
            Set-Content "$script:data/.env"
        @{ name = 'Alice'; email = 'alice@example.com'; enabled = $true; language = 'fr' } | ConvertTo-Json | Set-Content "$script:data/users/alice/profile.json"
        @{ name = 'Bob'; email = 'bob@example.com'; enabled = $true } | ConvertTo-Json | Set-Content "$script:data/users/bob/profile.json"
        # One real-looking run of Alice: scoring report named with the seconds (as the generator does), archive, log lines
        New-Item -ItemType Directory -Path "$script:data/users/alice/reports", "$script:data/archives/alice" -Force | Out-Null
        Set-Content "$script:data/users/alice/reports/scoring-2026-12-17-144700.md" '# Scoring report Alice'
        Set-Content "$script:data/archives/alice/2026-12-17.html" '<html><body>Newsletter of Alice</body></html>'
        $script:log = "$script:data/newsletter.log"
        @(
            '2026-12-17 13:01:00 [INFO] ════════ Start v1.0.0 ════════', '2026-12-17 13:20:00 [INFO] [Bob] other run',
            '2026-12-17 13:20:01 [INFO] ════════ End v1.0.0 — total duration: 19min 1s ════════',
            '2026-12-17 14:01:01 [INFO] ════════ Start v1.0.0 ════════', '2026-12-17 14:01:20 [INFO] [Alice] Scoring LLM (ollama/mock, 50 articles)...',
            '2026-12-17 14:05:00 [QUEUE] alice:daily running since 2026-12-17T14:01:00. Waiting.',
            '2026-12-17 14:47:00 [INFO] [Alice] Scoring report → /opt/mosaic/users/alice/reports/scoring-2026-12-17-144700.md',
            '2026-12-17 14:47:00 [INFO] ════════ End v1.0.0 — total duration: 45min 59s ════════', '2026-12-17 14:48:00 [INFO] after the run'
        ) | Set-Content $script:log

        # Credentials from the container environment (plain UI_PASSWORD); no UI_LANGUAGE: the built-in default is tested
        $script:ui = Start-MosaicUi -DataDir $script:data -Port $port -Username 'smoke' -Password 'smoke-test' -LogFile $script:log
        function Get-Page([string]$Path, [string]$Lang = '', [hashtable]$Headers = @{}) { Invoke-MosaicUi $script:ui -Path $Path -Lang $Lang -Headers $Headers }
        function Send-Form([string]$Path, $Form, [string]$Lang = 'en') { Invoke-MosaicUi $script:ui -Method POST -Path $Path -Form $Form -Lang $Lang }
        function Get-FrenchWordCount([string]$Html) { [regex]::Matches($Html, '\b(Annuler|Sauvegarder|Réglages|Abonnés|Catégories)\b').Count }
        function Get-Profile([string]$Dir) { Get-Content "$script:data/users/$Dir/profile.json" -Raw | ConvertFrom-Json }
    }
    AfterAll {
        Stop-MosaicUi $script:ui
        Stop-MockLlmServer $script:mock
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'starts the server' {
        $script:ui.Process.HasExited | Should-BeFalse
    }

    Context 'authentication' {
        It 'answers 401 without credentials' {
            (Invoke-MosaicUi $script:ui -Path '/' -Auth '').StatusCode | Should-Be 401
        }
    }

    # The contexts below run in order: the language default is checked before UI_LANGUAGE is set.
    Context 'default language (new user: no cookie, no UI_LANGUAGE)' {
        It 'is English by default' {
            $html = (Get-Page '/').Content
            $html | Should-MatchString '<html lang="en">'
            $html | Should-NotMatchString '\b(Annuler|Sauvegarder|Réglages|Abonnés)\b'
        }

        It 'gives French to a French browser while UI_LANGUAGE is empty' {
            (Get-Page '/' -Headers @{ 'Accept-Language' = 'fr-FR,fr;q=0.9' }).Content | Should-MatchString '<html lang="fr">'
        }

        It 'follows the browser preferences by weight (en 0.7 before fr 0.5)' {
            (Get-Page '/' -Headers @{ 'Accept-Language' = 'de-DE,de;q=0.9,fr;q=0.5,en;q=0.7' }).Content | Should-MatchString '<html lang="en">'
        }

        It 'prefers a chosen UI_LANGUAGE to the browser' {
            (Get-Content "$script:data/.env") -replace '^UI_LANGUAGE=.*', 'UI_LANGUAGE=en' | Set-Content "$script:data/.env"
            (Get-Page '/' -Headers @{ 'Accept-Language' = 'fr-FR,fr;q=0.9' }).Content | Should-MatchString '<html lang="en">'
        }

        It 'switches the language without sign-in (first-run page)' {
            $r = Invoke-MosaicUi $script:ui -Path '/lang/fr' -Auth '' -Headers @{ Referer = "$($script:ui.BaseUrl)/feeds" }
            $r.StatusCode | Should-Be 303
            $r.Location | Should-BeString '/feeds'
        }

        It 'never sends to another site after a switch' {
            $r = Invoke-MosaicUi $script:ui -Path '/lang/fr' -Auth '' -Headers @{ Referer = 'https://evil.example/phish?x=1' }
            $r.StatusCode | Should-Be 303
            $r.Location | Should-BeString '/phish?x=1'
        }
    }

    Context 'history of a subscriber: the downloads of a run' {
        It 'lists the run: report, logs, Read (no HTML download, Read shows it)' {
            $page = (Get-Page '/users/alice' 'en').Content
            $page | Should-MatchString '/users/alice/execution/2026-12-17-144700/report'
            $page | Should-MatchString '/users/alice/execution/2026-12-17-144700/logs'
            $page | Should-MatchString '/users/alice/archives/2026-12-17.html'
            $page | Should-NotMatchString '/execution/[^"]*/html'
        }

        It 'downloads the scoring report (time with seconds)' {
            $r = Get-Page '/users/alice/execution/2026-12-17-144700/report'
            $r.StatusCode | Should-Be 200
            $r.Content | Should-MatchString 'Scoring report Alice'
            $r.Headers['content-disposition'] | Should-MatchString '2026-12-17-144700-ScoringReport-alice\.md'
        }

        It 'gives the logs of that run only, from Start to End, without queue lines' {
            $r = Get-Page '/users/alice/execution/2026-12-17-144700/logs'
            $r.StatusCode | Should-Be 200
            $r.Content | Should-MatchString '14:01:01.*Start'
            $r.Content | Should-MatchString 'Scoring LLM'
            $r.Content | Should-MatchString '45min 59s'
            $r.Content | Should-NotMatchString 'other run'
            $r.Content | Should-NotMatchString 'QUEUE'
            $r.Content | Should-NotMatchString 'after the run'
        }

        It 'opens the newsletter with Read' {
            $r = Get-Page '/users/alice/archives/2026-12-17.html'
            $r.StatusCode | Should-Be 200
            $r.Content | Should-MatchString 'Newsletter of Alice'
            $r.Headers['content-security-policy'] | Should-BeString "sandbox; default-src 'none'; img-src https: http: data:; style-src 'unsafe-inline'; font-src https: http: data:; base-uri 'none'; form-action 'none'"
            $r.Headers['x-content-type-options'] | Should-BeString 'nosniff'
            $r.Headers['referrer-policy'] | Should-BeString 'no-referrer'
        }

        It 'still accepts old names (HHMM) and refuses bad ones' {
            (Get-Page '/users/alice/execution/2026-12-17-1447/logs').StatusCode | Should-NotBe 400
            (Get-Page '/users/alice/execution/2026-12-17-14470/report').StatusCode | Should-Be 400
        }
    }

    Context 'pages in English and French' {
        It '<Lang> <Page>' -ForEach $pageCases {
            $r = Get-Page $Page $Lang
            $r.StatusCode | Should-Be 200
            $frHits = Get-FrenchWordCount $r.Content
            if ($Lang -eq 'en') { $frHits | Should-Be 0 -Because 'an English page has no French word' }
            else { $frHits | Should-BeGreaterThan 0 -Because 'a French page has French words' }
        }

        It 'takes the file picker text from Mosaic, not from the browser' {
            (Get-Page '/feeds/import-youtube' 'en').Content | Should-MatchString 'Choose a file'
            (Get-Page '/feeds/import-youtube' 'fr').Content | Should-MatchString 'Aucun fichier choisi'
        }

        It 'declares lang="fr" on a French page' {
            (Get-Page '/' 'fr').Content | Should-MatchString '<html lang="fr">'
        }
    }

    Context 'language switch' {
        BeforeAll {
            $script:r = Get-Page '/lang/fr' -Headers @{ Referer = "$($script:ui.BaseUrl)/settings?plang=en" }
        }

        It 'redirects back to the page' {
            $script:r.StatusCode | Should-Be 303
            $script:r.Location | Should-BeString '/settings?plang=en'
        }

        It 'sets the cookie' {
            $script:r.SetCookie | Should-MatchString 'mosaic_lang=fr'
        }
    }

    Context 'prompt editor' {
        It 'saves a prompt: 303 with a French toast' {
            $r = Send-Form '/settings/prompt/highlights' @{ plang = 'fr'; content = "SMOKE`r`nline" } 'fr'
            $r.StatusCode | Should-Be 303
            [uri]::UnescapeDataString($r.Location) | Should-MatchString 'Prompt sauvegardé'
        }

        It 'writes the prompt with \n line ends' {
            Get-Content "$script:data/prompts/fr/highlights.txt" -Raw | Should-BeString "SMOKE`nline" -CaseSensitive
        }

        It 'refuses an unknown prompt kind' {
            (Send-Form '/settings/prompt/evil' @{ plang = 'fr'; content = 'x' }).StatusCode | Should-Be 400
        }

        It 'refuses an unknown prompt language' {
            (Send-Form '/settings/prompt/scoring' @{ plang = '../x'; content = 'x' }).StatusCode | Should-Be 400
        }
    }

    Context 'models and connection test' {
        BeforeAll {
            $script:page = (Get-Page '/settings').Content
            function Test-Llm([string]$Provider, [string]$Model, [string]$Lang = 'en') {
                (Send-Form '/settings/test-llm' @{ provider = $Provider; model = $Model } $Lang).Content | ConvertFrom-Json
            }
        }

        It 'lists the Ollama models' {
            $script:page | Should-MatchString '<option value="mock-model"'
        }

        It 'offers the OpenAI-compatible models' {
            $script:page | Should-MatchString '<option value="mock-large">'
        }

        It 'Ollama, installed model: ok' {
            $r = Test-Llm 'ollama' 'mock-model'
            $r.ok | Should-BeTrue
            $r.message | Should-MatchString 'installed'
        }

        It 'Ollama, missing model: pull hint' {
            $r = Test-Llm 'ollama' 'absent:1b'
            $r.ok | Should-BeFalse
            $r.message | Should-MatchString 'ollama pull absent:1b'
        }

        It 'OpenAI-compatible: answer' {
            $r = Test-Llm 'openai' 'mock-model'
            $r.ok | Should-BeTrue
            $r.message | Should-MatchString 'answered'
        }

        It 'OpenAI-compatible, unknown model: server error shown' {
            $r = Test-Llm 'openai' 'missing-model'
            $r.ok | Should-BeFalse
            $r.message | Should-MatchString 'not found'
        }

        It 'OpenRouter without key: says so' {
            $r = Test-Llm 'openrouter' 'x/y'
            $r.ok | Should-BeFalse
            $r.message | Should-MatchString 'OpenRouter key'
        }

        It 'refuses an unknown provider' {
            (Test-Llm 'evil' 'x').ok | Should-BeFalse
        }

        It 'answers in French' {
            $r = Test-Llm 'openai' 'mock-model' 'fr'
            $r.ok | Should-BeTrue
            $r.message | Should-MatchString 'a répondu'
        }

        It 'saves the models with the OpenAI-compatible provider' {
            $r = Send-Form '/settings/models' @{ scoring_provider = 'openai'; model_scoring = 'mock-model'; summaries_provider = 'ollama'; model_summaries = 'mock-model' }
            $r.StatusCode | Should-Be 303
            $envText = Get-Content "$script:data/.env" -Raw
            $envText | Should-MatchString '(?m)^DEFAULT_SCORING_PROVIDER=openai$'
            $envText | Should-MatchString '(?m)^OLLAMA_MODEL_SCORING=mock-model$'
        }

        It 'does not save an unknown provider' {
            (Send-Form '/settings/models' @{ scoring_provider = 'evil'; model_scoring = 'x'; summaries_provider = 'ollama'; model_summaries = 'y' }).StatusCode | Should-Be 400
        }
    }

    Context 'per-subscriber models' {
        BeforeAll {
            $script:r = Send-Form '/users/bob' @{ email = 'bob@example.com'; enabled = 'on'; or_provider = 'openai'; or_scoring_model = 'mock-model'; or_enabled = 'on'; or_mode = 'compare' }
            $script:bob = Get-Profile 'bob'
        }

        It 'saves the override (provider, mode, enabled)' {
            $script:r.StatusCode | Should-Be 303
            $script:bob.or_provider | Should-BeString 'openai'
            $script:bob.or_mode | Should-BeString 'compare'
            $script:bob.or_enabled | Should-BeTrue
        }

        It 'falls back to DEFAULT_LANGUAGE for the language' {
            $script:bob.language | Should-BeString 'en'
        }

        It 'shows the saved choice on the subscriber page' {
            $page = (Get-Page '/users/bob').Content
            $page | Should-MatchString '<option value="openai" selected'
            $page | Should-MatchString 'id="orModeCompare" value="compare" checked'
        }

        It 'replaces invalid values with the defaults' {
            $null = Send-Form '/users/bob' @{ email = 'bob@example.com'; or_provider = 'evil'; or_mode = 'evil' }
            $bob = Get-Profile 'bob'
            $bob.or_provider | Should-BeString 'openrouter'
            $bob.or_mode | Should-BeString 'replace'
        }
    }

    Context 'time announced for a generation' {
        BeforeAll {
            $db = { param($Command, $Data) [void](Invoke-StateDb -Root $script:data -Command $Command -Data $Data) }
            . "$(Get-RepoRoot)/lib/Mosaic.State.ps1"
            foreach ($x in @(@('alice', 8), @('bob', 12))) {
                & $db 'run-add' @{ record = @{ user = $x[0]; date = '2026-12-12'; result = 'sent'; started = '2026-12-12T06:00:00'
                                               finished = "2026-12-12T06:$('{0:D2}' -f $x[1]):00" } }
            }
            function Set-TestQueue($Running, $Queue = @()) {
                & $db 'queue-set' @{ state = @{ queue = @($Queue); running = $Running; running_since = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss'); scheduled = @{} } }
            }
            function Get-Announced { [uri]::UnescapeDataString((Send-Form '/users/alice/generate' @{ from_page = 'dashboard' }).Location) }
        }
        AfterAll {
            Set-TestQueue $null
            Remove-Item "$script:data/generate-alice" -Force -ErrorAction SilentlyContinue
        }

        It 'is the one of the past generations when nothing is running' {
            Set-TestQueue $null
            Get-Announced | Should-MatchString 'ready in ~8 min'
        }

        It 'adds the generation in progress and the requests made before, not the scheduled ones' {
            Set-TestQueue @{ user = 'bob'; type = 'daily' } @(@{ user = 'carl'; type = 'daily'; manual = $true }, @{ user = 'dora'; type = 'daily'; due = '2026-12-13 07:00' })
            Get-Announced | Should-MatchString 'ready in ~40 min'   # 12 + 20 (no history) + 8
        }

        It 'is what is left when the newsletter is already being made' {
            Set-TestQueue @{ user = 'alice'; type = 'daily' }
            Get-Announced | Should-MatchString 'ready in ~8 min'
        }
    }

    Context 'subscribers' {
        BeforeAll {
            $script:r = Send-Form '/users' @{ name = 'Carol'; email = 'carol@example.com' }
        }

        It 'creates a new subscriber with DEFAULT_LANGUAGE' {
            $script:r.StatusCode | Should-Be 303
            (Get-Profile 'carol').language | Should-BeString 'en'
        }

        It 'writes no per-subscriber prompt.txt' {
            Test-Path "$script:data/users/carol/prompt.txt" | Should-BeFalse
        }
    }
}
