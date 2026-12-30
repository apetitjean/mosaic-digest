#Requires -Version 7.4
# First run and instance settings, against the real server (uvicorn) on an empty Mosaic folder (no .env,
# no subscriber): account created on the first page (or from the environment), setup wizard, settings saved
# in .env, subscriber renaming, category translations, connection and e-mail tests with the typed values,
# model install, newsletters archived without e-mail settings.
# The contexts run in order, as one first-run story: each one starts from the state the previous ones left.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'First run and settings' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $script:repo = Get-RepoRoot
        $script:port = 18560
        $script:mock = Start-MockLlmServer -Port ($script:port + 1)

        # Empty Mosaic folder: what a fresh clone looks like
        $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-setup-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        New-Item -ItemType Directory -Path "$script:data/users" -Force | Out-Null
        Copy-Item "$script:repo/prompts" $script:data -Recurse
        Copy-Item "$script:repo/feeds.example.json", "$script:repo/.env.example" $script:data
        # Model sizes asked before an install come from the fake server; no Ollama address from the session
        $script:baseEnv = @{ OLLAMA_REGISTRY_URL = $script:mock.Url; OLLAMA_URL = $null }

        function Start-Ui([string]$Username = '', [string]$Password = '', [hashtable]$Environment = @{}) {
            $vars = $script:baseEnv.Clone()
            foreach ($k in $Environment.Keys) { $vars[$k] = $Environment[$k] }
            $script:ui = Start-MosaicUi -DataDir $script:data -Port $script:port -Username $Username -Password $Password -Environment $vars
        }
        function Restart-Ui([string]$Username = '', [string]$Password = '', [hashtable]$Environment = @{}) {
            Stop-MosaicUi $script:ui
            Start-Ui $Username $Password $Environment
        }
        $script:Auth = ''
        function Set-TestCredential([string]$User, [string]$Password) { $script:Auth = Get-BasicAuth $User $Password }
        function Invoke-Ui([string]$Method, [string]$Path, $Form, [hashtable]$Headers = @{}) {
            $p = @{ Ui = $script:ui; Method = $Method; Path = $Path; Headers = $Headers; Auth = $script:Auth; Lang = 'en' }
            if ($PSBoundParameters.ContainsKey('Form')) { $p.Form = $Form }
            Invoke-MosaicUi @p
        }
        function Get-EnvValue([string]$Key) {
            $line = Get-Content "$script:data/.env" -ErrorAction SilentlyContinue | Where-Object { $_ -match "^$Key=" } | Select-Object -Last 1
            if ($line) { ($line -split '=', 2)[1] } else { $null }
        }
        function Get-Json([string]$Method, [string]$Path, $Form) {
            $p = @{ Method = $Method; Path = $Path }
            if ($PSBoundParameters.ContainsKey('Form')) { $p.Form = $Form }
            (Invoke-Ui @p).Content | ConvertFrom-Json
        }
        function Get-Profile([string]$Dir) { Get-Content "$script:data/users/$Dir/profile.json" -Raw | ConvertFrom-Json }
        # Waits for the end of a model install started with POST /settings/ollama-pull
        function Wait-Pull([string]$Model) {
            $st = $null
            foreach ($i in 1..20) {
                $st = Get-Json GET "/settings/ollama-pull/status?url=$([uri]::EscapeDataString($script:mock.Url))&model=$Model"
                if (-not $st.running) { break }
                Start-Sleep -Milliseconds 200
            }
            $st
        }
        # ui/manage.py, run on the data folder of the test
        function Invoke-Manage([string]$InputText, [string[]]$Arguments) {
            $saved = $env:MOSAIC_DATA_DIR
            $env:MOSAIC_DATA_DIR = $script:data
            try { $InputText | & (Get-PythonCommand) "$script:repo/ui/manage.py" @Arguments 2>&1 }
            finally { $env:MOSAIC_DATA_DIR = $saved }
        }

        Start-Ui
    }
    AfterAll {
        Stop-MosaicUi $script:ui
        Stop-MockLlmServer $script:mock
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context 'first run: no account, the first page creates it' {
        It 'says in the log how to create the account' {
            Start-Sleep -Milliseconds 300
            $out = Get-Content (Join-Path $script:ui.LogDir 'uvicorn.out') -Raw
            $out | Should-MatchString 'no administrator account yet'
            $out | Should-NotMatchString 'password:'
        }

        It 'redirects the pages to the account creation' {
            $r = Invoke-Ui GET '/'
            $r.StatusCode | Should-Be 303
            $r.Location | Should-BeString '/welcome'
        }

        It 'redirects the wizard too' {
            (Invoke-Ui GET '/setup/1').Location | Should-BeString '/welcome'
        }

        It 'saves no setting before' {
            (Invoke-Ui POST '/settings/general' @(@('ui_language', 'fr'), @('next', ''))).StatusCode | Should-Be 403
        }

        It 'shows the account page, with its time limit' {
            $r = Invoke-Ui GET '/welcome'
            $r.StatusCode | Should-Be 200
            $r.Content | Should-MatchString 'Create the account'
            $r.Content | Should-MatchString 'open 30 minutes'
        }

        It 'switches EN/FR before any account (no sign-in)' {
            $r = Invoke-Ui GET '/lang/fr'
            $r.StatusCode | Should-Be 303
            $r.Location | Should-BeString '/'
            $r.SetCookie | Should-MatchString 'mosaic_lang=fr'
        }

        It 'refuses a short password' {
            (Invoke-Ui POST '/welcome' @(@('username', 'boss'), @('password', 'short'), @('password2', 'short'))).Content | Should-MatchString '10 characters at least'
            Get-EnvValue 'UI_PASSWORD_HASH' | Should-BeFalsy
        }

        It 'refuses different passwords' {
            (Invoke-Ui POST '/welcome' @(@('username', 'boss'), @('password', 'correct horse 42'), @('password2', 'correct horse 43'))).Content | Should-MatchString 'two passwords differ'
            Get-EnvValue 'UI_PASSWORD_HASH' | Should-BeFalsy
        }

        It 'refuses an invalid user name' {
            (Invoke-Ui POST '/welcome' @(@('username', 'bad name'), @('password', 'correct horse 42'), @('password2', 'correct horse 42'))).Content | Should-MatchString 'letters, digits'
            Get-EnvValue 'UI_PASSWORD_HASH' | Should-BeFalsy
        }

        Context 'account created' {
            BeforeAll {
                $script:r = Invoke-Ui POST '/welcome' @(@('username', 'boss'), @('password', 'correct horse 42'), @('password2', 'correct horse 42'))
                $script:hash = Get-EnvValue 'UI_PASSWORD_HASH'
            }

            It 'says how to change it later' {
                $script:r.Content | Should-MatchString 'Settings &gt; Security|Settings > Security'
            }

            It 'stores the password hashed' {
                $script:r.Content | Should-MatchString 'Account boss created'
                $script:hash | Should-BeLikeString 'pbkdf2_sha256:*'
                Get-EnvValue 'UI_USERNAME' | Should-BeString 'boss'
                Get-Content "$script:data/.env" -Raw | Should-NotMatchString 'correct horse'
            }

            It 'no longer changes it from the page' {
                $r = Invoke-Ui POST '/welcome' @(@('username', 'intruder'), @('password', 'another pass 99'), @('password2', 'another pass 99'))
                $r.StatusCode | Should-Be 303
                Get-EnvValue 'UI_PASSWORD_HASH' | Should-BeString $script:hash -CaseSensitive
                (Invoke-Ui GET '/welcome').Location | Should-BeString '/'
            }

            It 'asks for the credentials through the browser' {
                (Invoke-Ui GET '/').StatusCode | Should-Be 401
            }

            It 'refuses a wrong password' {
                Set-TestCredential 'boss' 'CHANGEME'
                (Invoke-Ui GET '/').StatusCode | Should-Be 401
            }

            It 'signed in: redirects the pages to the wizard' {
                Set-TestCredential 'boss' 'correct horse 42'
                $r = Invoke-Ui GET '/'
                $r.StatusCode | Should-Be 303
                $r.Location | Should-BeString '/setup'
            }

            Context 'wizard page 1' {
                BeforeAll {
                    $script:r1 = Invoke-Ui GET '/setup/1'
                }

                It 'is shown' {
                    $script:r1.StatusCode | Should-Be 200
                    $script:r1.Content | Should-MatchString 'Welcome to Mosaic'
                    $script:r1.Content | Should-NotMatchString 'href="/feeds"'
                }

                It 'lists the time zones by continent, with the UTC offset' {
                    $script:r1.Content | Should-MatchString '<select name="timezone"'
                    $script:r1.Content | Should-MatchString '<optgroup label="Europe">'
                    $script:r1.Content | Should-MatchString '<option value="Europe/Paris" selected>Paris \(UTC\+0[12]:00\)</option>'
                }
            }
        }
    }

    Context 'step 1: language and region' {
        BeforeAll {
            $script:r = Invoke-Ui POST '/settings/general' @(@('ui_language', 'fr'), @('default_language', 'fr'), @('timezone', 'Europe/Brussels'), @('next', '/setup/2'))
        }

        It 'saves and goes to the next step' {
            $script:r.StatusCode | Should-Be 303
            $script:r.Location | Should-BeLikeString '/setup/2*'
        }

        It 'creates .env from .env.example' {
            Test-Path "$script:data/.env" | Should-BeTrue
            Get-Content "$script:data/.env" -Raw | Should-MatchString '# ── Language'
        }

        It 'makes .env readable by its owner only' {
            if ($IsWindows) { Set-ItResult -Skipped -Because 'Unix file modes only' }
            (Get-Item "$script:data/.env" -Force).UnixFileMode | Should-Be ([System.IO.UnixFileMode]'UserRead, UserWrite')
        }

        It 'writes the values in .env' {
            Get-EnvValue 'UI_LANGUAGE' | Should-BeString 'fr'
            Get-EnvValue 'DEFAULT_LANGUAGE' | Should-BeString 'fr'
            Get-EnvValue 'MOSAIC_TIMEZONE' | Should-BeString 'Europe/Brussels'
        }

        It 'refuses an unknown time zone' {
            $r = Invoke-Ui POST '/settings/general' @(@('ui_language', 'en'), @('default_language', 'fr'), @('timezone', 'Mars/Olympus'), @('next', '/setup/2'))
            $r.Location | Should-BeLikeString '/setup/1*'
            Get-EnvValue 'MOSAIC_TIMEZONE' | Should-BeString 'Europe/Brussels'
        }
    }

    Context 'no account step any more: 6 steps' {
        It 'makes step 2 the AI engine, without asking the account again' {
            $page = (Invoke-Ui GET '/setup/2').Content
            $page | Should-MatchString 'AI engine'
            $page | Should-NotMatchString 'You are signed in'
            $page | Should-MatchString '>6\. Summary<'
            $page | Should-NotMatchString '7\. '
        }

        It 'has no step 7' {
            (Invoke-Ui GET '/setup/7').Location | Should-BeString '/setup/1'
        }
    }

    Context 'step 2: AI engine' {
        Context 'saved with fast mode' {
            BeforeAll {
                $script:r = Invoke-Ui POST '/settings/ai-engine' @(@('provider', 'ollama'), @('model_scoring', 'mock-model'), @('model_summaries', 'mock-model'),
                    @('ollama_url', $script:mock.Url), @('openrouter_api_key', 'sk-or-secret-123'), @('num_thread', '6'),
                    @('num_ctx_scoring', '32000'), @('num_ctx_summaries', '16000'), @('fast_mode', '1'), @('next', '/setup/2'))
            }

            It 'saves' {
                $script:r.StatusCode | Should-Be 303
                $script:r.Location | Should-BeLikeString '/setup/2*'
            }

            It 'writes the values in .env' {
                Get-EnvValue 'OLLAMA_URL' | Should-BeString $script:mock.Url
                Get-EnvValue 'OLLAMA_NUM_THREAD' | Should-BeString '6'
                Get-EnvValue 'OLLAMA_NUM_CTX_SCORING' | Should-BeString '32000'
                Get-EnvValue 'DEFAULT_SUMMARIES_PROVIDER' | Should-BeString 'ollama'
                Get-EnvValue 'OLLAMA_MODEL_SCORING' | Should-BeString 'mock-model'
            }

            It 'fast mode: no reasoning and a score offset' {
                Get-EnvValue 'OLLAMA_THINK_SCORING' | Should-BeString 'false'
                Get-EnvValue 'OLLAMA_THINK_SUMMARIES' | Should-BeString 'false'
                Get-EnvValue 'SCORE_OFFSET' | Should-BeString '2'
            }

            It 'reuses the commented example line (no duplicate)' {
                @(Get-Content "$script:data/.env" | Where-Object { $_ -match '^\s*#?\s*OLLAMA_THINK_SCORING=' }).Count | Should-Be 1
            }
        }

        Context 'page of step 2' {
            BeforeAll {
                $script:page = (Invoke-Ui GET '/setup/2').Content
            }

            It 'never sends the key back to the page' {
                $script:page | Should-NotMatchString 'sk-or-secret'
                $script:page | Should-MatchString 'leave empty to keep'
            }

            It 'offers the model list of the saved server' {
                $script:page | Should-MatchString '<option value="mock-model" selected>'
                $script:page | Should-MatchString '<option value="other:7b"'
            }

            It 'has one box per pass' {
                $script:page | Should-MatchString 'Pass 1 — scoring'
                $script:page | Should-MatchString 'Pass 2 — summaries'
                $script:page | Should-MatchString 'Shared by both passes'
            }

            It 'wizard: Previous and Next, no Save' {
                $script:page | Should-MatchString 'href="/setup/1" class="btn btn-outline-secondary">← Previous'
                $script:page | Should-NotMatchString '💾'
            }

            It 'knows the installed models (install check)' {
                $script:page | Should-MatchString 'var aiInstalled = \["mock-model", "other:7b"\]'
            }

            It 'knows their size, shown next to the install box' {
                $script:page | Should-MatchString 'var aiInstalledSizes = \[4600000000, 0\]'
                $script:page | Should-MatchString 'id="pull_installed"'
            }
        }

        Context 'model sizes, connection and model tests, install' {
            It 'announces the download size before an install' {
                (Get-Json GET '/settings/ollama-pull/size?model=gemma4:e2b').size | Should-Be 2000
            }

            It 'gives no size for an unknown model' {
                (Get-Json GET '/settings/ollama-pull/size?model=nothing:here').size | Should-BeNull
            }

            It 'tests the connection with the typed address: models listed' {
                $d = Get-Json POST '/settings/test-server' @(@('provider', 'ollama'), @('url', "$($script:mock.Url)/"))
                $d.ok | Should-BeTrue
                @($d.models.name) | Should-BeCollection @('mock-model', 'other:7b')
            }

            It 'reports an unreachable typed address (the saved one is not used)' {
                (Get-Json POST '/settings/test-server' @(@('provider', 'ollama'), @('url', 'http://127.0.0.1:1'))).ok | Should-BeFalse
            }

            It 'OpenAI-compatible: uses the typed address and key' {
                $d = Get-Json POST '/settings/test-server' @(@('provider', 'openai'), @('url', "$($script:mock.Url)/v1"), @('key', 'sk-typed'))
                @($d.models.name) | Should-BeCollection @('mock-large', 'mock-model')
                (Get-LastMockRequest $script:mock).Auth | Should-BeString 'Bearer sk-typed'
            }

            It 'tests a model with the typed address, nothing saved' {
                (Get-Json POST '/settings/test-llm' @(@('provider', 'openai'), @('model', 'mock-model'), @('url', "$($script:mock.Url)/v1"))).ok | Should-BeTrue
                Get-EnvValue 'OPENAI_BASE_URL' | Should-BeFalsy
            }

            It 'starts a model install' {
                (Get-Json POST '/settings/ollama-pull' @(@('url', $script:mock.Url), @('model', 'gemma4:e2b'))).ok | Should-BeTrue
            }

            It 'follows the install to the end' {
                $st = Wait-Pull 'gemma4:e2b'
                $st.done | Should-BeTrue
                $st.total | Should-Be 2000
                $st.completed | Should-Be 2000
                $st.error | Should-BeFalsy
            }

            It 'reports an install error' {
                $null = Invoke-Ui POST '/settings/ollama-pull' @(@('url', $script:mock.Url), @('model', 'no-such-model'))
                $st = Wait-Pull 'no-such-model'
                $st.error | Should-MatchString 'does not exist'
                $st.error | Should-NotMatchString 'disk'
            }

            It 'says plainly that the disk of the Ollama server is full' {
                $null = Invoke-Ui POST '/settings/ollama-pull' @(@('url', $script:mock.Url), @('model', 'full-disk'))
                $st = Wait-Pull 'full-disk'
                $st.error | Should-MatchString 'The disk of the Ollama server is full'
                $st.error | Should-MatchString 'no space left on device'
            }

            It 'gives the sizes in the connection test too' {
                $d = Get-Json POST '/settings/test-server' @(@('provider', 'ollama'), @('url', $script:mock.Url))
                ($d.models | Where-Object name -eq 'mock-model').size | Should-Be 4600000000
            }

            It 'refuses an invalid model name' {
                (Get-Json POST '/settings/ollama-pull' @(@('url', $script:mock.Url), @('model', 'bad name; rm'))).ok | Should-BeFalse
            }
        }

        Context 'checks on the saved values' {
            It 'wizard: the provider must be chosen' {
                (Invoke-Ui POST '/settings/ai-engine' @(@('ollama_url', $script:mock.Url), @('next', '/setup/3'))).Location | Should-BeLikeString '/setup/2*toast_type=danger'
            }

            It 'keeps the key when its field is empty; fast mode off removes its lines' {
                $null = Invoke-Ui POST '/settings/ai-engine' @(@('ollama_url', $script:mock.Url), @('openrouter_api_key', ''), @('num_thread', '0'), @('fast_fields', '1'), @('next', ''))
                Get-EnvValue 'OPENROUTER_API_KEY' | Should-BeString 'sk-or-secret-123'
                Get-EnvValue 'SCORE_OFFSET' | Should-BeNull
            }

            It 'clears the key with "Remove"' {
                $null = Invoke-Ui POST '/settings/ai-engine' @(@('ollama_url', $script:mock.Url), @('clear_openrouter_api_key', '1'), @('next', ''))
                Get-EnvValue 'OPENROUTER_API_KEY' | Should-BeEmptyString
            }

            It 'refuses a non-http address' {
                (Invoke-Ui POST '/settings/ai-engine' @(@('ollama_url', 'file:///etc/passwd'), @('next', '/setup/2'))).Location | Should-BeLikeString '/setup/2*'
                Get-EnvValue 'OLLAMA_URL' | Should-BeString $script:mock.Url
            }

            It 'refuses a line break in a value' {
                $null = Invoke-Ui POST '/settings/ai-engine' @(@('ollama_url', "http://x`nEVIL=1"), @('next', ''))
                Get-Content "$script:data/.env" -Raw | Should-NotMatchString '(?m)^EVIL='
            }
        }

        Context 'fast mode per pass' {
            It 'shows one switch per pass, both off (reasoning on)' {
                $page = (Invoke-Ui GET '/setup/2').Content
                $page | Should-MatchString 'name="fast_scoring" id="fast_scoring" value="1"\s+onchange'
                $page | Should-MatchString 'name="fast_summaries" id="fast_summaries" value="1"\s+onchange'
                $page | Should-NotMatchString 'name="fast_mode"'
                $page | Should-NotMatchString 'name="num_ctx_scoring"'
            }

            It 'fast mode of the scoring only' {
                $null = Invoke-Ui POST '/settings/ai-engine' @(@('provider', 'ollama'), @('model_scoring', 'mock-model'), @('model_summaries', 'mock-model'),
                    @('ollama_url', $script:mock.Url), @('fast_fields', '1'), @('fast_scoring', '1'), @('next', '/setup/3'))
                Get-EnvValue 'OLLAMA_THINK_SCORING' | Should-BeString 'false'
                Get-EnvValue 'SCORE_OFFSET' | Should-BeString '2'
                Get-EnvValue 'OLLAMA_THINK_SUMMARIES' | Should-BeNull
            }

            It 'fast mode of the summaries only (no score offset)' {
                $null = Invoke-Ui POST '/settings/ai-engine' @(@('provider', 'ollama'), @('model_scoring', 'mock-model'), @('model_summaries', 'mock-model'),
                    @('ollama_url', $script:mock.Url), @('fast_fields', '1'), @('fast_summaries', '1'), @('next', '/setup/3'))
                Get-EnvValue 'OLLAMA_THINK_SUMMARIES' | Should-BeString 'false'
                Get-EnvValue 'SCORE_OFFSET' | Should-BeNull
                Get-EnvValue 'OLLAMA_THINK_SCORING' | Should-BeNull
            }
        }
    }

    Context 'step 3: e-mails' {
        It 'saves' {
            $r = Invoke-Ui POST '/settings/mail' @(@('smtp_host', 'smtp.example.com'), @('smtp_port', '587'), @('smtp_security', 'starttls'),
                @('smtp_user', 'me'), @('smtp_password', 'mail-secret'), @('mail_from', 'news@example.com'), @('mail_from_name', 'My news'), @('next', '/setup/4'))
            $r.Location | Should-BeLikeString '/setup/4*'
            Get-EnvValue 'SMTP_HOST' | Should-BeString 'smtp.example.com'
            Get-EnvValue 'SMTP_PASSWORD' | Should-BeString 'mail-secret'
            Get-EnvValue 'MAIL_FROM_NAME' | Should-BeString 'My news'
        }

        It 'saves the administrator address, shown in Settings (issue #28)' {
            $null = Invoke-Ui POST '/settings/mail' @(@('smtp_host', 'smtp.example.com'), @('smtp_port', '587'), @('smtp_security', 'starttls'),
                @('smtp_user', 'me'), @('mail_from', 'news@example.com'), @('mail_from_name', 'My news'), @('admin_email', 'boss@example.com'), @('next', '/setup/4'))
            Get-EnvValue 'ADMIN_EMAIL' | Should-BeString 'boss@example.com'
            Get-EnvValue 'SMTP_PASSWORD' | Should-BeString 'mail-secret'
            (Invoke-Ui GET '/setup/3').Content | Should-MatchString 'name="admin_email"[^>]*value="boss@example.com"'
        }

        It 'refuses an administrator address that is not an e-mail address' {
            $null = Invoke-Ui POST '/settings/mail' @(@('smtp_host', 'smtp.example.com'), @('admin_email', 'not an address'), @('next', '/setup/4'))
            Get-EnvValue 'ADMIN_EMAIL' | Should-BeString 'boss@example.com'
        }

        It 'can empty the administrator address (no alert e-mail)' {
            $null = Invoke-Ui POST '/settings/mail' @(@('smtp_host', 'smtp.example.com'), @('smtp_port', '587'), @('smtp_security', 'starttls'),
                @('smtp_user', 'me'), @('mail_from', 'news@example.com'), @('mail_from_name', 'My news'), @('admin_email_field', '1'), @('admin_email', ''), @('next', '/setup/4'))
            Get-EnvValue 'ADMIN_EMAIL' | Should-BeString ''
        }

        It 'never shows the password in Settings' {
            (Invoke-Ui GET '/settings').Content | Should-NotMatchString 'mail-secret'
        }

        It 'checks the recipient of the test e-mail' {
            (Invoke-Ui POST '/settings/test-mail' @(, @('to', 'not-an-address'))).Content | Should-MatchString '"ok":\s*false'
        }

        It 'sends the test e-mail through the typed server, not the saved one' {
            $r = Invoke-Ui POST '/settings/test-mail' @(@('to', 'me@example.com'), @('smtp_host', '127.0.0.1'), @('smtp_port', '1'), @('smtp_security', 'none'))
            $r.Content | Should-MatchString '"ok":\s*false'
            $r.Content | Should-MatchString 'refused|Errno'
            Get-EnvValue 'SMTP_HOST' | Should-BeString 'smtp.example.com'
        }

        Context 'page of step 3' {
            BeforeAll {
                $script:page = (Invoke-Ui GET '/setup/3').Content
            }

            It 'makes "skip" a real button with a clear label' {
                $script:page | Should-MatchString 'class="btn btn-outline-secondary">⏭ Skip this step \(set up e-mails later\)'
            }

            It 'e-mail step: Previous, no Save' {
                $script:page | Should-MatchString 'href="/setup/2" class="btn btn-outline-secondary">← Previous'
                $script:page | Should-NotMatchString '💾'
            }
        }
    }

    Context 'step 4: feeds' {
        BeforeAll {
            $script:r = Invoke-Ui POST '/setup/feeds' @(@('mode', 'example'), @('categories', 'Science'), @('categories', 'Space'))
            $script:feeds = Get-Content "$script:data/feeds.json" -Raw | ConvertFrom-Json
        }

        It 'keeps only the chosen example categories' {
            $script:r.Location | Should-BeString '/setup/5'
            @($script:feeds.categories.name) | Should-BeCollection @('Science', 'Space')
        }

        It 'keeps the translations' {
            $script:feeds.categories[0].labels.fr | Should-BeString 'Sciences'
        }
    }

    Context 'step 5: first subscriber' {
        BeforeAll {
            $script:r = Invoke-Ui POST '/users' @(@('name', 'Hélène Dupont'), @('email', 'helene@example.com'), @('language', 'fr'), @('delivery_time', '06:30'),
                @('description', 'Likes space.'), @('categories', 'Space'), @('enabled', 'on'), @('send_now', '1'), @('next', '/setup/6'))
            $script:p = Get-Profile 'helene_dupont'
        }

        It 'creates it (accents removed from the folder name)' {
            $script:r.Location | Should-BeString '/setup/6'
            $script:p.name | Should-BeString 'Hélène Dupont'
        }

        It 'saves delivery time, description and categories' {
            $script:p.delivery_time | Should-BeString '06:30'
            $script:p.description | Should-BeString 'Likes space.'
            @($script:p.categories) | Should-BeCollection @('Space')
        }

        It 'triggers a generation with "send now"' {
            Test-Path "$script:data/generate-helene_dupont" | Should-BeTrue
        }

        It 'takes the address of the first subscriber as the administrator address (issue #28)' {
            Get-EnvValue 'ADMIN_EMAIL' | Should-BeString 'helene@example.com'
        }

        It 'keeps the administrator address when a second subscriber is created' {
            $null = Invoke-Ui POST '/users' @(@('name', 'Second Reader'), @('email', 'second@example.com'), @('delivery_time', '07:00'))
            Get-EnvValue 'ADMIN_EMAIL' | Should-BeString 'helene@example.com'
            Remove-Item "$script:data/users/second_reader" -Recurse -Force
        }

        It 'stores every ticked category as the explicit list (null means none for the generator)' {
            $null = Invoke-Ui POST '/users' @(@('name', 'All Cats'), @('email', 'all@example.com'), @('categories', 'Science'), @('categories', 'Space'), @('next', '/setup/6'))
            @((Get-Profile 'all_cats').categories) | Should-BeCollection @('Science', 'Space')
            Remove-Item "$script:data/users/all_cats" -Recurse -Force
        }
    }

    Context 'subscriber page: one Save, description first, advanced settings folded' {
        BeforeAll {
            $null = Invoke-Ui POST '/users' @(@('name', 'Page Test'), @('email', 'page@example.com'), @('categories', 'Space'), @('next', '/setup/6'))
            $script:page = (Invoke-Ui GET '/users/page_test').Content
        }
        AfterAll {
            Remove-Item "$script:data/users/page_test", "$script:data/generate-page_test" -Recurse -Force -ErrorAction SilentlyContinue
        }

        It 'has one Save button for the whole page' {
            [regex]::Matches($script:page, '💾').Count | Should-Be 1
            $script:page | Should-NotMatchString '/description"'
        }

        It 'puts the description first, with tips and examples' {
            $script:page.IndexOf('id="description"') | Should-BeLessThan $script:page.IndexOf('name="email"')
            $script:page | Should-MatchString 'Start from an example'
            $script:page | Should-MatchString 'data-example="Network engineer'
        }

        It 'folds the other models and the memory in the advanced settings' {
            $script:page | Should-MatchString '(?s)id="userAdvanced".*name="or_provider".*id="seen-memory"'
            $script:page | Should-MatchString 'class="collapse mt-3" id="userAdvanced"'
            $script:page | Should-NotMatchString 'active: other models'
        }

        It 'asks for the description on the new-subscriber page' {
            (Invoke-Ui GET '/users/new').Content | Should-MatchString '(?s)Who is this reader.*name="description"'
        }

        It 'Save and generate: saves the description and triggers a generation' {
            $r = Invoke-Ui POST '/users/page_test' @(@('email', 'page@example.com'), @('feeds_selected', 'Space||x'), @('profile_description', 'Likes rockets.'), @('then', 'generate'))
            $r.StatusCode | Should-Be 303
            (Get-Profile 'page_test').description | Should-BeString 'Likes rockets.'
            Test-Path "$script:data/generate-page_test" | Should-BeTrue
        }

        It 'saves nothing with a too long description' {
            $r = Invoke-Ui POST '/users/page_test' @(@('email', 'changed@example.com'), @('profile_description', ('x' * 5000)))
            $r.Location | Should-MatchString 'toast_type=danger'
            (Get-Profile 'page_test').email | Should-BeString 'page@example.com'
        }

        It 'shows the advanced button when other models are active' {
            $null = Invoke-Ui POST '/users/page_test' @(@('email', 'page@example.com'), @('or_provider', 'openai'), @('or_scoring_model', 'mock-model'), @('or_enabled', 'on'), @('or_mode', 'compare'))
            (Invoke-Ui GET '/users/page_test').Content | Should-MatchString 'active: other models — two newsletters'
        }
    }

    Context 'step 6: summary and end' {
        BeforeAll {
            $script:page = (Invoke-Ui GET '/setup/6').Content
        }

        It 'lists the settings' {
            $script:page | Should-MatchString 'Europe/Brussels'
            $script:page | Should-MatchString 'mock-model'
            $script:page | Should-MatchString 'smtp.example.com'
            $script:page | Should-MatchString 'Hélène Dupont'
        }

        It 'shows the account, changed in Settings > Security' {
            $script:page | Should-MatchString '(?s)Administrator account.*boss.*href="/settings#security"'
        }

        It 'finishes: SETUP_COMPLETED=true, dashboard open' {
            (Invoke-Ui POST '/setup/finish' @()).Location | Should-BeString '/'
            Get-EnvValue 'SETUP_COMPLETED' | Should-BeString 'true'
            (Invoke-Ui GET '/').StatusCode | Should-Be 200
        }

        It 'leaves the account unchanged at the end' {
            Get-EnvValue 'UI_PASSWORD_HASH' | Should-BeString $script:hash -CaseSensitive
            Get-EnvValue 'UI_USERNAME' | Should-BeString 'boss'
        }

        It 'keeps the wizard reachable from Settings' {
            (Invoke-Ui GET '/setup/1').StatusCode | Should-Be 200
            (Invoke-Ui GET '/settings').Content | Should-MatchString 'href="/setup"'
        }
    }

    Context 'cross-site forms refused (the browser re-sends the credentials by itself)' {
        BeforeAll {
            $script:form = @(@('ui_language', 'en'), @('default_language', 'fr'), @('timezone', 'Europe/Brussels'), @('next', ''))
        }
        AfterAll {
            $null = Invoke-Ui POST '/settings/general' @(@('ui_language', 'fr'), @('default_language', 'fr'), @('timezone', 'Europe/Brussels'), @('next', ''))
        }

        It 'POST from another site: 403, nothing saved' {
            (Invoke-Ui POST '/settings/general' $script:form @{ Origin = 'https://evil.example' }).StatusCode | Should-Be 403
            Get-EnvValue 'UI_LANGUAGE' | Should-BeString 'fr'
        }

        It 'no Origin but a foreign Referer: 403' {
            (Invoke-Ui POST '/settings/general' $script:form @{ Referer = 'http://evil.example/page' }).StatusCode | Should-Be 403
        }

        It 'opaque origin (sandboxed page): 403' {
            (Invoke-Ui POST '/settings/general' $script:form @{ Origin = 'null' }).StatusCode | Should-Be 403
        }

        It 'POST from the interface itself: accepted' {
            (Invoke-Ui POST '/settings/general' $script:form @{ Origin = $script:ui.BaseUrl }).StatusCode | Should-Be 303
            Get-EnvValue 'UI_LANGUAGE' | Should-BeString 'en'
        }

        It 'behind a reverse proxy (X-Forwarded-Host): accepted' {
            (Invoke-Ui POST '/settings/general' $script:form @{ Origin = 'https://mosaic.example.org'; 'X-Forwarded-Host' = 'mosaic.example.org' }).StatusCode | Should-Be 303
        }
    }

    Context 'settings page: the same forms' {
        Context 'page' {
            BeforeAll {
                $script:page = (Invoke-Ui GET '/settings').Content
            }

            It 'has classic tabs: General, AI settings, E-mails, Security' {
                $script:page | Should-MatchString 'class="nav nav-tabs"'
                $script:page | Should-MatchString 'id="tab-engine-btn"[^>]*>🤖 AI settings'
                $script:page | Should-MatchString 'id="tab-mail-btn"'
                $script:page | Should-MatchString 'id="tab-security-btn"'
                $script:page | Should-NotMatchString 'nav-pills'
            }

            It 'folds the prompts and the context in the advanced settings' {
                $script:page | Should-MatchString '(?s)id="advancedBox".*name="num_ctx_scoring".*/settings/prompt/scoring'
                $script:page | Should-NotMatchString 'id="tab-models-btn"'
            }

            It 'has one fast mode switch per pass, in the models form' {
                $script:page | Should-MatchString '(?s)id="modelsForm".*name="fast_scoring".*name="fast_summaries".*</form>'
                [regex]::Matches($script:page, 'name="fast_scoring"').Count | Should-Be 1
            }
        }

        It 'saves the fast modes with the models' {
            $null = Invoke-Ui POST '/settings/models' @(@('scoring_provider', 'ollama'), @('model_scoring', 'mock-model'), @('summaries_provider', 'ollama'), @('model_summaries', 'mock-model'), @('fast_fields', '1'), @('fast_summaries', '1'))
            Get-EnvValue 'OLLAMA_THINK_SUMMARIES' | Should-BeString 'false'
            Get-EnvValue 'OLLAMA_THINK_SCORING' | Should-BeNull
            Get-EnvValue 'SCORE_OFFSET' | Should-BeNull
        }

        It 'keeps fast modes and contexts when the AI server is saved from Settings' {
            $null = Invoke-Ui POST '/settings/ai-engine' @(@('ollama_url', $script:mock.Url), @('num_thread', '4'), @('next', ''))
            Get-EnvValue 'OLLAMA_THINK_SUMMARIES' | Should-BeString 'false'
            Get-EnvValue 'OLLAMA_NUM_CTX_SCORING' | Should-BeString '32000'
            Get-EnvValue 'OLLAMA_NUM_THREAD' | Should-BeString '4'
        }

        It 'shows the batch size and the new attempts in the advanced settings, with limits and advice (issue #50)' {
            $page = (Invoke-Ui GET '/settings').Content
            $page | Should-MatchString '(?s)id="advancedBox".*name="scoring_batch_size"[^>]*max="200"[^>]*value="40"'
            $page | Should-MatchString 'name="scoring_retries"[^>]*min="0" max="3"[^>]*value="1"'
            $page | Should-MatchString 'name="summary_retries"[^>]*min="0" max="3"[^>]*value="2"'
            $page | Should-MatchString 'name="highlights_retries"[^>]*min="0" max="3"[^>]*value="1"'
            $page | Should-MatchString 'From 10 to 200, or 0 to score everything in one call'
            $page | Should-MatchString '20 to 40, never 0'
        }

        It 'saves the batch size and the new attempts (issue #50)' {
            $r = Invoke-Ui POST '/settings/calls' @(@('scoring_batch_size', '25'), @('scoring_retries', '2'), @('summary_retries', '0'), @('highlights_retries', '3'))
            $r.Location | Should-MatchString 'toast_type=success'
            $r.Location | Should-BeLikeString '*#calls'
            Get-EnvValue 'SCORING_BATCH_SIZE' | Should-BeString '25'
            Get-EnvValue 'SCORING_RETRIES' | Should-BeString '2'
            Get-EnvValue 'SUMMARY_RETRIES' | Should-BeString '0'
            Get-EnvValue 'HIGHLIGHTS_RETRIES' | Should-BeString '3'
            (Invoke-Ui GET '/settings').Content | Should-MatchString 'name="scoring_batch_size"[^>]*value="25"'
        }

        It 'refuses values outside the limits and saves nothing: size <Size>, attempts <Tries>' -ForEach @(@{ Size = '5'; Tries = '1' }, @{ Size = '201'; Tries = '1' }, @{ Size = '40'; Tries = '4' }, @{ Size = '40'; Tries = '-1' }) {
            $r = Invoke-Ui POST '/settings/calls' @(@('scoring_batch_size', $Size), @('scoring_retries', $Tries), @('summary_retries', '1'), @('highlights_retries', '1'))
            $r.Location | Should-MatchString 'toast_type=danger'
            Get-EnvValue 'SCORING_BATCH_SIZE' | Should-BeString '25'
            Get-EnvValue 'SCORING_RETRIES' | Should-BeString '2'
        }

        It 'marks the scoring model in use and warns for one call with a small model (issue #50)' {
            $null = Invoke-Ui POST '/settings/models' @(@('scoring_provider', 'ollama'), @('model_scoring', 'gemma4-e2b-7.2gb'), @('summaries_provider', 'ollama'), @('model_summaries', 'mock-model'))
            (Invoke-Ui GET '/settings').Content | Should-MatchString '(?s)<tr class="table-info">\s*<td>Small:.*?<code>gemma4-e2b-7.2gb</code>'
            $r = Invoke-Ui POST '/settings/calls' @(@('scoring_batch_size', '0'), @('scoring_retries', '1'), @('summary_retries', '2'), @('highlights_retries', '1'))
            $r.Location | Should-MatchString 'toast_type=warning'
            Get-EnvValue 'SCORING_BATCH_SIZE' | Should-BeString '0'
            $null = Invoke-Ui POST '/settings/models' @(@('scoring_provider', 'ollama'), @('model_scoring', 'mock-model'), @('summaries_provider', 'ollama'), @('model_summaries', 'mock-model'))
        }

        It 'shows the points added to the scores in the advanced settings, for every subscriber' {
            $page = (Invoke-Ui GET '/settings').Content
            $page | Should-MatchString '(?s)id="advancedBox".*id="sec-offset".*name="score_offset"[^>]*min="-5" max="5"[^>]*value="0"'
        }

        It 'saves the points added to the scores' {
            $r = Invoke-Ui POST '/settings/score-offset' @(, @('score_offset', '1'))
            $r.Location | Should-MatchString 'toast_type=success'
            $r.Location | Should-BeLikeString '*#offset'
            Get-EnvValue 'SCORE_OFFSET' | Should-BeString '1'
            (Invoke-Ui GET '/settings').Content | Should-MatchString 'name="score_offset"[^>]*value="1"'
        }

        It 'refuses points outside the limits: <Points>' -ForEach @(@{ Points = '6' }, @{ Points = '-6' }) {
            (Invoke-Ui POST '/settings/score-offset' @(, @('score_offset', $Points))).Location | Should-MatchString 'toast_type=danger'
            Get-EnvValue 'SCORE_OFFSET' | Should-BeString '1'
        }

        It 'fast mode of the scoring: suggests 2 points when turned on, then leaves the value chosen alone' {
            $off = @(@('scoring_provider', 'ollama'), @('model_scoring', 'mock-model'), @('summaries_provider', 'ollama'), @('model_summaries', 'mock-model'), @('fast_fields', '1'))
            $on = $off + , @('fast_scoring', '1')
            $null = Invoke-Ui POST '/settings/score-offset' @(, @('score_offset', '0'))
            $null = Invoke-Ui POST '/settings/models' $on
            Get-EnvValue 'SCORE_OFFSET' | Should-BeString '2'
            $null = Invoke-Ui POST '/settings/score-offset' @(, @('score_offset', '0'))
            $null = Invoke-Ui POST '/settings/models' $on
            Get-EnvValue 'SCORE_OFFSET' | Should-BeString '0'
            $null = Invoke-Ui POST '/settings/score-offset' @(, @('score_offset', '1'))
            $null = Invoke-Ui POST '/settings/models' $off
            Get-EnvValue 'SCORE_OFFSET' | Should-BeString '1'
            $null = Invoke-Ui POST '/settings/models' $on
            Get-EnvValue 'SCORE_OFFSET' | Should-BeString '1'
            $null = Invoke-Ui POST '/settings/score-offset' @(, @('score_offset', '2'))
            $null = Invoke-Ui POST '/settings/models' $off
            Get-EnvValue 'SCORE_OFFSET' | Should-BeNull
        }

        It 'names the subscribers whose profile has its own points' {
            $dir = Join-Path $script:data 'users/offset_test'
            $null = New-Item -ItemType Directory $dir -Force
            '{"name":"Offset Test","email":"","enabled":true,"score_offset":1}' | Set-Content "$dir/profile.json"
            try { (Invoke-Ui GET '/settings').Content | Should-MatchString '(?s)id="offsetOwn".*Offset Test \(\+1\)' }
            finally { Remove-Item $dir -Recurse -Force }
            (Invoke-Ui GET '/settings').Content | Should-NotMatchString 'id="offsetOwn"'
        }

        It 'warns for context 0 on a model without num_ctx' {
            $r = Invoke-Ui POST '/settings/context' @(@('num_ctx_scoring', '0'), @('num_ctx_summaries', '20480'))
            $r.Location | Should-MatchString 'toast_type=warning'
            $r.Location | Should-BeLikeString '*#context'
            Get-EnvValue 'OLLAMA_NUM_CTX_SCORING' | Should-BeString '0'
        }

        It 'does not warn for context 0 on a model whose Modelfile sets it' {
            $null = Invoke-Ui POST '/settings/models' @(@('scoring_provider', 'ollama'), @('model_scoring', 'ctx-model'), @('summaries_provider', 'ollama'), @('model_summaries', 'mock-model'))
            (Invoke-Ui POST '/settings/context' @(@('num_ctx_scoring', '0'), @('num_ctx_summaries', '20480'))).Location | Should-MatchString 'toast_type=success'
        }

        It 'saves from Settings and goes back to its tab' {
            $null = Invoke-Ui POST '/settings/context' @(@('num_ctx_scoring', '48000'), @('num_ctx_summaries', '20480'))
            $null = Invoke-Ui POST '/settings/models' @(@('scoring_provider', 'ollama'), @('model_scoring', 'mock-model'), @('summaries_provider', 'ollama'), @('model_summaries', 'mock-model'), @('fast_fields', '1'))
            $r = Invoke-Ui POST '/settings/general' @(@('ui_language', 'en'), @('default_language', 'de'), @('timezone', 'Europe/Paris'), @('next', ''))
            $r.Location | Should-BeLikeString '/settings?*#general'
            Get-EnvValue 'DEFAULT_LANGUAGE' | Should-BeString 'de'
        }

        It 'changes the user name and keeps the password' {
            $null = Invoke-Ui POST '/settings/security' @(@('username', 'boss2'), @('password', ''), @('password2', ''), @('next', ''))
            Get-EnvValue 'UI_USERNAME' | Should-BeString 'boss2'
            Get-EnvValue 'UI_PASSWORD_HASH' | Should-BeString $script:hash -CaseSensitive
        }

        It 'applies the settings without a restart' {
            Set-TestCredential 'boss2' 'correct horse 42'
            (Invoke-Ui GET '/').StatusCode | Should-Be 200
        }
    }

    Context 'renaming a subscriber' {
        BeforeAll {
            Remove-Item "$script:data/generate-helene_dupont"
            New-Item -ItemType Directory -Path "$script:data/archives/helene_dupont" -Force | Out-Null
            Set-Content "$script:data/archives/helene_dupont/2026-12-01.html" '<html></html>'
        }

        It 'renames: the folders follow' {
            (Invoke-Ui POST '/users/helene_dupont/rename' @(, @('new_name', 'Hélène Martin'))).Location | Should-BeLikeString '/users/helene_martin*'
            Test-Path "$script:data/users/helene_martin/profile.json" | Should-BeTrue
            Test-Path "$script:data/users/helene_dupont" | Should-BeFalse
            Test-Path "$script:data/archives/helene_martin/2026-12-01.html" | Should-BeTrue
        }

        It 'updates the display name and keeps the profile' {
            $p = Get-Profile 'helene_martin'
            $p.name | Should-BeString 'Hélène Martin' -CaseSensitive
            $p.delivery_time | Should-BeString '06:30'
        }

        It 'same folder: changes only the display name' {
            (Invoke-Ui POST '/users/helene_martin/rename' @(, @('new_name', 'HÉLÈNE MARTIN'))).Location | Should-BeLikeString '/users/helene_martin*'
            Get-Content "$script:data/users/helene_martin/profile.json" -Raw | Should-MatchString 'HÉLÈNE MARTIN' -CaseSensitive
        }

        It 'refuses the name of another subscriber' {
            $null = Invoke-Ui POST '/users' @(@('name', 'Zoe'), @('email', 'zoe@example.com'))
            (Invoke-Ui POST '/users/zoe/rename' @(, @('new_name', 'Hélène Martin'))).Location | Should-BeLikeString '/users/zoe*toast_type=danger'
            Test-Path "$script:data/users/zoe" | Should-BeTrue
        }

        It 'refuses an empty folder name' {
            (Invoke-Ui POST '/users/zoe/rename' @(, @('new_name', '!!!'))).Location | Should-BeLikeString '*toast_type=danger'
            Test-Path "$script:data/users/zoe" | Should-BeTrue
        }

        It 'does not rename a queued subscriber' {
            [void](Invoke-TestStateDb -Root $script:data -Command 'queue-set' -Data @{ state = @{ queue = @(@{ user = 'zoe'; type = 'daily' }); running = $null; running_since = $null } })
            try {
                (Invoke-Ui POST '/users/zoe/rename' @(, @('new_name', 'Zoé B'))).Location | Should-BeLikeString '*toast_type=danger'
                Test-Path "$script:data/users/zoe" | Should-BeTrue
                Test-Path "$script:data/users/zoe_b" | Should-BeFalse
            } finally { [void](Invoke-TestStateDb -Root $script:data -Command 'queue-set' -Data @{ state = @{ queue = @(); running = $null; running_since = $null } }) }
        }
    }

    Context 'newsletters not sent: readable in the interface' {
        BeforeAll {
            Set-Content "$script:data/archives/helene_martin/2026-12-02.html" '<html><body>Not sent</body></html>'
            '{"2026-12-02": "archived"}' | Set-Content "$script:data/archives/helene_martin/delivery.json"
        }

        It 'dashboard: Read button and "not sent"' {
            $page = (Invoke-Ui GET '/').Content
            $page | Should-MatchString 'href="/users/helene_martin/archives/2026-12-02.html"'
            $page | Should-MatchString 'not sent'
        }

        It 'subscriber page: read the latest newsletter' {
            $page = (Invoke-Ui GET '/users/helene_martin').Content
            $page | Should-MatchString 'Read the latest newsletter \(2026-12-02\)'
            $page | Should-MatchString 'no e-mail settings'
        }

        It 'shows the archive in the browser (not downloaded)' {
            $r = Invoke-Ui GET '/users/helene_martin/archives/2026-12-02.html'
            $r.StatusCode | Should-Be 200
            $r.Headers['content-disposition'] | Should-BeNull
            $r.Content | Should-MatchString 'Not sent'
        }

        It 'refuses other files' {
            (Invoke-Ui GET '/users/helene_martin/archives/delivery.json').StatusCode | Should-Be 400
        }
    }

    Context 'category translations (Feeds page)' {
        It 'saves the translations' {
            $r = Invoke-Ui POST '/feeds/category/Space/rename' @(@('new_name', 'Space'), @('label_en', 'Deep space'), @('label_fr', 'Espace lointain'), @('label_de', 'Weltraum'))
            $space = (Get-Content "$script:data/feeds.json" -Raw | ConvertFrom-Json).categories | Where-Object name -eq 'Space'
            $r.StatusCode | Should-Be 303
            $space.labels.en | Should-BeString 'Deep space'   # the name itself may be in another language
            $space.labels.fr | Should-BeString 'Espace lointain'
            $space.labels.de | Should-BeString 'Weltraum'
        }

        It 'offers them on the Feeds page' {
            $page = (Invoke-Ui GET '/feeds').Content
            $page | Should-MatchString 'name="label_fr"'
            $page | Should-MatchString 'Espace lointain'
        }

        It 'renames with translations; the profiles follow' {
            $null = Invoke-Ui POST '/feeds/category/Space/rename' @(@('new_name', 'Outer space'), @('label_fr', 'Espace'))
            $cats = (Get-Content "$script:data/feeds.json" -Raw | ConvertFrom-Json).categories
            @($cats.name) | Should-BeCollection @('Science', 'Outer space')
            $cats[1].labels.fr | Should-BeString 'Espace'
            $cats[1].labels.de | Should-BeFalsy
            @((Get-Profile 'helene_martin').categories) | Should-BeCollection @('Outer space')
        }

        It 'refuses a duplicate category name' {
            (Invoke-Ui POST '/feeds/category/Outer%20space/rename' @(, @('new_name', 'Science'))).Location | Should-BeLikeString '*toast_type=danger'
        }
    }

    Context 'instance set up by hand (subscribers, no SETUP_COMPLETED): no wizard' {
        BeforeAll {
            Stop-MosaicUi $script:ui
            Get-Content "$script:data/.env" | Where-Object { $_ -notmatch '^(SETUP_COMPLETED|UI_PASSWORD_HASH|UI_USERNAME)=' } | Set-Content "$script:data/.env"
            # Credentials of the container environment (e.g. ui/.env)
            Start-Ui 'old' 'old-password'
            Set-TestCredential 'old' 'old-password'
        }

        It 'accepts the old ui/.env credentials; subscribers exist: no wizard' {
            (Invoke-Ui GET '/').StatusCode | Should-Be 200
        }

        It 'explains the clear-text password in the Security tab' {
            (Invoke-Ui GET '/settings').Content | Should-MatchString 'UI_PASSWORD'
        }
    }

    Context 'account creation closed after the time limit' {
        BeforeAll {
            Restart-Ui -Environment @{ FIRST_RUN_WINDOW_MINUTES = '0.02' }
            Start-Sleep -Seconds 2
        }

        It 'explains the restart on the closed page' {
            $r = Invoke-Ui GET '/welcome'
            $r.Content | Should-MatchString 'Account creation is closed'
            $r.Content | Should-MatchString 'docker compose restart ui'
        }

        It 'creates no account once closed' {
            $null = Invoke-Ui POST '/welcome' @(@('username', 'late'), @('password', 'correct horse 42'), @('password2', 'correct horse 42'))
            Get-EnvValue 'UI_PASSWORD_HASH' | Should-BeNull
        }
    }

    Context 'unattended install: account from the environment, rescue command' {
        BeforeAll {
            Stop-MosaicUi $script:ui
            Get-Content "$script:data/.env" | Where-Object { $_ -notmatch '^(UI_PASSWORD_HASH|UI_USERNAME)=' } | Set-Content "$script:data/.env"
            $script:fileHash = Invoke-Manage 'file-password-42' 'hash-password', '--stdin'
            Set-Content "$script:tmp/admin-secret" $script:fileHash
            Start-Ui -Environment @{ UI_USERNAME = 'auto'; UI_PASSWORD_FILE = "$script:tmp/admin-secret" }
            Set-TestCredential 'auto' 'file-password-42'
        }

        It 'prints a hash with manage.py hash-password' {
            "$script:fileHash" | Should-BeLikeString 'pbkdf2_sha256:*'
        }

        It 'accepts UI_PASSWORD_FILE (hash), without account page' {
            (Invoke-Ui GET '/').StatusCode | Should-Be 200
            (Invoke-Ui GET '/welcome').Location | Should-BeString '/'
        }

        It 'names the file in the Security tab' {
            (Invoke-Ui GET '/settings').Content | Should-MatchString 'UI_PASSWORD_FILE'
        }

        It 'manage.py set-password: the new credentials work at once' {
            $null = Invoke-Manage 'rescue pass 77' 'set-password', '--user', 'rescue', '--stdin'
            Set-TestCredential 'rescue' 'rescue pass 77'
            (Invoke-Ui GET '/').StatusCode | Should-Be 200
            Get-EnvValue 'UI_PASSWORD_HASH' | Should-BeLikeString 'pbkdf2_sha256:*'
        }

        It 'manage.py refuses a short password' {
            $out = Invoke-Manage 'short' 'set-password', '--stdin'
            $LASTEXITCODE | Should-NotBe 0
            "$out" | Should-MatchString '10 characters'
        }
    }
}
