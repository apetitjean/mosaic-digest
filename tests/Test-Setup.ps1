#Requires -Version 7
<#
.SYNOPSIS
    First run and instance settings: account created on the first page (or from the environment), setup wizard, settings saved in .env,
    subscriber renaming, category translations (UI and newsletter side), connection and e-mail tests
    with the typed values, model install, newsletters archived without e-mail settings.
.DESCRIPTION
    Starts the real server (uvicorn) on an empty temporary Mosaic folder (no .env, no subscriber).
    Needs Python 3 with the UI requirements; skipped without them unless -Require (CI).
.EXAMPLE
    pwsh ./tests/Test-Setup.ps1
#>
param([switch]$Require, [int]$Port = 18090)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$script:Pass = 0; $script:Fail = 0
function Assert([string]$Label, $Cond, [string]$Detail = '') {
    if ($Cond) { $script:Pass++; "  ok    $Label" } else { $script:Fail++; "  FAIL  $Label $Detail" }
}

'== Newsletter side: category labels (Mosaic-I18n.ps1)'
$tmpFeeds = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-labels-$PID.json"
@{ categories = @(
    @{ name = 'Science'; labels = @{ fr = 'Sciences'; de = ' ' }; emoji = '🔬'; feeds = @() },
    @{ name = 'Tech'; feeds = @() }
) } | ConvertTo-Json -Depth 5 | Set-Content $tmpFeeds -Encoding UTF8
. "$Repo/Mosaic-I18n.ps1"
Import-CategoryMeta -FeedsFile $tmpFeeds
Import-MosaicStrings -BaseDir $Repo -Lang 'fr'
Assert 'French newsletter: translated name' ((Get-CategoryMeta 'Science').Label -eq 'Sciences')
Assert 'no translation: the name itself' ((Get-CategoryMeta 'Tech').Label -eq 'Tech')
Import-MosaicStrings -BaseDir $Repo -Lang 'de'
Assert 'blank translation ignored' ((Get-CategoryMeta 'Science').Label -eq 'Science')
Import-MosaicStrings -BaseDir $Repo -Lang 'en'
Assert 'English newsletter: the name' ((Get-CategoryMeta 'Science').Label -eq 'Science')
Remove-Item $tmpFeeds -Force
$example = Get-Content "$Repo/feeds.example.json" -Raw | ConvertFrom-Json
Assert 'every example category has a French name' (@($example.categories | Where-Object { -not $_.labels.fr }).Count -eq 0)

'== No e-mail settings: archived only (Mail-Transport.ps1)'
. "$Repo/Mail-Transport.ps1"
Assert 'SMTP_HOST set: e-mail configured' (Test-MailConfigured -Config @{ SMTP_HOST = 'smtp.example.com' })
if (-not (Get-Command msmtp -ErrorAction SilentlyContinue)) {
    Assert 'nothing set and no msmtp: not configured' (-not (Test-MailConfigured -Config @{}))
}
$tmpArch = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-delivery-$PID"
Save-DeliveryStatus -ArchiveDir $tmpArch -Key '2026-12-01' -Status 'sent'
Save-DeliveryStatus -ArchiveDir $tmpArch -Key '2026-12-02' -Status 'archived'
Save-DeliveryStatus -ArchiveDir $tmpArch -Key '2026-12-01' -Status 'failed'
$dj = Get-Content "$tmpArch/delivery.json" -Raw | ConvertFrom-Json
Assert 'delivery.json: one status per day, updated' ($dj.'2026-12-01' -eq 'failed' -and $dj.'2026-12-02' -eq 'archived')
Remove-Item $tmpArch -Recurse -Force

$python = if ($env:PYTHON) { $env:PYTHON } else { 'python3' }
& $python -c "import fastapi, uvicorn, jinja2, multipart, feedparser, httpx" 2>$null
if ($LASTEXITCODE -ne 0) {
    if ($Require) { 'UI requirements missing (pip install -r ui/requirements.txt)'; exit 1 }
    ''; "RESULT: $script:Pass checks passed, $script:Fail failure(s) (UI part SKIPPED: requirements not installed)"
    exit $(if ($script:Fail -gt 0) { 1 } else { 0 })
}

. "$PSScriptRoot/helpers/MockLlmServer.ps1"
$mock = Start-MockLlmServer -Port ($Port + 1)

# ── Empty Mosaic folder: what a fresh clone looks like ──────────────────────
$data = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-setup-$PID"
New-Item -ItemType Directory -Path "$data/users" -Force | Out-Null
Copy-Item "$Repo/prompts" $data -Recurse
Copy-Item "$Repo/feeds.example.json", "$Repo/.env.example" $data
$env:MOSAIC_DATA_DIR = $data
$env:MOSAIC_LOG_FILE = "$data/newsletter.log"
$env:OLLAMA_REGISTRY_URL = $mock.Url   # model sizes asked before an install
foreach ($v in 'UI_USERNAME', 'UI_PASSWORD', 'UI_PASSWORD_FILE', 'FIRST_RUN_WINDOW_MINUTES', 'UI_LANGUAGE', 'OLLAMA_URL') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }

function Start-Ui {
    $p = Start-Process $python -ArgumentList '-m', 'uvicorn', 'main:app', '--host', '127.0.0.1', '--port', $Port `
        -WorkingDirectory "$Repo/ui" -PassThru -RedirectStandardOutput "$data/uvicorn.out" -RedirectStandardError "$data/uvicorn.err"
    foreach ($i in 1..40) {
        try { $null = Invoke-WebRequest "http://127.0.0.1:$Port/" -SkipHttpErrorCheck -TimeoutSec 2; return $p } catch { Start-Sleep -Milliseconds 500 }
    }
    throw "server did not start: $(Get-Content "$data/uvicorn.err" -Raw -ErrorAction SilentlyContinue)"
}
$base = "http://127.0.0.1:$Port"
$handler = [System.Net.Http.HttpClientHandler]::new(); $handler.AllowAutoRedirect = $false; $handler.UseCookies = $false
$client  = [System.Net.Http.HttpClient]::new($handler)
$script:Auth = ''
function Set-Credentials([string]$User, [string]$Password) {
    $script:Auth = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${User}:$Password"))
}
function Invoke-Ui([string]$Method, [string]$Path, $Form = $null, [hashtable]$Headers = @{}) {
    $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), "$base$Path")
    foreach ($k in $Headers.Keys) { $req.Headers.TryAddWithoutValidation($k, $Headers[$k]) | Out-Null }
    if ($script:Auth) { $req.Headers.TryAddWithoutValidation('Authorization', $script:Auth) | Out-Null }
    $req.Headers.TryAddWithoutValidation('Cookie', 'mosaic_lang=en') | Out-Null
    if ($null -ne $Form) {
        # A list of pairs: the same field may repeat (checkboxes)
        $pairs = [System.Collections.Generic.List[System.Collections.Generic.KeyValuePair[string,string]]]::new()
        foreach ($kv in $Form) { $pairs.Add([System.Collections.Generic.KeyValuePair[string,string]]::new($kv[0], $kv[1])) }
        $req.Content = [System.Net.Http.FormUrlEncodedContent]::new($pairs)
    }
    $resp = $client.SendAsync($req).GetAwaiter().GetResult()
    [pscustomobject]@{
        StatusCode = [int]$resp.StatusCode
        Location   = if ($resp.Headers.Location) { $resp.Headers.Location.OriginalString } else { '' }
        SetCookie  = (($resp.Headers | Where-Object Key -eq 'Set-Cookie').Value -join '; ')
        Content    = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    }
}
function Get-EnvValue([string]$Key) {
    $line = Get-Content "$data/.env" -ErrorAction SilentlyContinue | Where-Object { $_ -match "^$Key=" } | Select-Object -Last 1
    if ($line) { ($line -split '=', 2)[1] } else { $null }
}

$server = $null
try {
    $server = Start-Ui

    '== First run: no account, the first page creates it'
    Start-Sleep -Milliseconds 300
    Assert 'the log says how to create the account' ((Get-Content "$data/uvicorn.out" -Raw) -match 'no administrator account yet' -and (Get-Content "$data/uvicorn.out" -Raw) -notmatch 'password:')
    $r = Invoke-Ui GET '/'
    Assert 'pages redirect to the account creation' ($r.StatusCode -eq 303 -and $r.Location -eq '/welcome')
    Assert 'wizard too' ((Invoke-Ui GET '/setup/1').Location -eq '/welcome')
    Assert 'no setting can be saved before' ((Invoke-Ui POST '/settings/general' @(@('ui_language', 'fr'), @('next', ''))).StatusCode -eq 403)
    $r = Invoke-Ui GET '/welcome'
    Assert 'account page shown, with its time limit' ($r.StatusCode -eq 200 -and $r.Content -match 'Create the account' -and $r.Content -match 'open 30 minutes')
    $r = Invoke-Ui GET '/lang/fr'
    Assert 'EN/FR switch works before any account (no sign-in)' ($r.StatusCode -eq 303 -and $r.Location -eq '/' -and $r.SetCookie -match 'mosaic_lang=fr') "($($r.Location))"
    $r = Invoke-Ui POST '/welcome' @(@('username', 'boss'), @('password', 'short'), @('password2', 'short'))
    Assert 'short password refused' ($r.Content -match '10 characters at least' -and -not (Get-EnvValue 'UI_PASSWORD_HASH'))
    $r = Invoke-Ui POST '/welcome' @(@('username', 'boss'), @('password', 'correct horse 42'), @('password2', 'correct horse 43'))
    Assert 'different passwords refused' ($r.Content -match 'two passwords differ' -and -not (Get-EnvValue 'UI_PASSWORD_HASH'))
    $r = Invoke-Ui POST '/welcome' @(@('username', 'bad name'), @('password', 'correct horse 42'), @('password2', 'correct horse 42'))
    Assert 'invalid user name refused' ($r.Content -match 'letters, digits' -and -not (Get-EnvValue 'UI_PASSWORD_HASH'))
    $r = Invoke-Ui POST '/welcome' @(@('username', 'boss'), @('password', 'correct horse 42'), @('password2', 'correct horse 42'))
    $hash = Get-EnvValue 'UI_PASSWORD_HASH'
    Assert 'account created, with how to change it later' ($r.Content -match 'Settings &gt; Security|Settings > Security')
    Assert 'account created, password stored hashed' ($r.Content -match 'Account boss created' -and $hash -like 'pbkdf2_sha256:*' -and
        (Get-EnvValue 'UI_USERNAME') -eq 'boss' -and (Get-Content "$data/.env" -Raw) -notmatch 'correct horse')
    $r = Invoke-Ui POST '/welcome' @(@('username', 'intruder'), @('password', 'another pass 99'), @('password2', 'another pass 99'))
    Assert 'once created, the page no longer changes it' ($r.StatusCode -eq 303 -and (Get-EnvValue 'UI_PASSWORD_HASH') -eq $hash -and (Invoke-Ui GET '/welcome').Location -eq '/')
    Assert 'no sign-in: asked by the browser' ((Invoke-Ui GET '/').StatusCode -eq 401)
    Set-Credentials 'boss' 'CHANGEME'
    Assert 'wrong password refused' ((Invoke-Ui GET '/').StatusCode -eq 401)
    Set-Credentials 'boss' 'correct horse 42'
    $r = Invoke-Ui GET '/'
    Assert 'signed in: pages redirect to the wizard' ($r.StatusCode -eq 303 -and $r.Location -eq '/setup')
    $r = Invoke-Ui GET '/setup/1'
    Assert 'wizard page 1 shown' ($r.StatusCode -eq 200 -and $r.Content -match 'Welcome to Mosaic' -and $r.Content -notmatch 'href="/feeds"')
    Assert 'time zone: drop-down list by continent, with the UTC offset' ($r.Content -match '<select name="timezone"' -and $r.Content -match '<optgroup label="Europe">' -and
        $r.Content -match '<option value="Europe/Paris" selected>Paris \(UTC\+0[12]:00\)</option>')

    '== Step 1: language and region'
    $r = Invoke-Ui POST '/settings/general' @(@('ui_language', 'fr'), @('default_language', 'fr'), @('timezone', 'Europe/Brussels'), @('next', '/setup/2'))
    Assert 'saved, next step' ($r.StatusCode -eq 303 -and $r.Location -like '/setup/2*')
    Assert '.env created from .env.example' ((Test-Path "$data/.env") -and (Get-Content "$data/.env" -Raw) -match '# ── Language')
    if (-not $IsWindows) { $mode = (Get-Item "$data/.env" -Force).UnixFileMode.ToString(); Assert '.env readable by its owner only' ((Get-Item "$data/.env" -Force).UnixFileMode -eq ([System.IO.UnixFileMode]'UserRead, UserWrite')) "($mode)" }
    Assert 'values in .env' ((Get-EnvValue 'UI_LANGUAGE') -eq 'fr' -and (Get-EnvValue 'DEFAULT_LANGUAGE') -eq 'fr' -and (Get-EnvValue 'MOSAIC_TIMEZONE') -eq 'Europe/Brussels')
    $r = Invoke-Ui POST '/settings/general' @(@('ui_language', 'en'), @('default_language', 'fr'), @('timezone', 'Mars/Olympus'), @('next', '/setup/2'))
    Assert 'unknown time zone refused' ($r.Location -like '/setup/1*' -and (Get-EnvValue 'MOSAIC_TIMEZONE') -eq 'Europe/Brussels')

    '== No account step any more: 6 steps'
    $page = (Invoke-Ui GET '/setup/2').Content
    Assert 'step 2 is the AI engine, the account is not asked again' ($page -match 'AI engine' -and $page -notmatch 'You are signed in' -and $page -match '>6\. Summary<' -and $page -notmatch '7\. ')
    Assert 'no step 7' ((Invoke-Ui GET '/setup/7').Location -eq '/setup/1')

    '== Step 2: AI engine'
    $r = Invoke-Ui POST '/settings/ai-engine' @(@('provider', 'ollama'), @('model_scoring', 'mock-model'), @('model_resumes', 'mock-model'),
        @('ollama_url', $mock.Url), @('openrouter_api_key', 'sk-or-secret-123'), @('num_thread', '6'),
        @('num_ctx_scoring', '32000'), @('num_ctx_resumes', '16000'), @('fast_mode', '1'), @('next', '/setup/2'))
    Assert 'saved' ($r.StatusCode -eq 303 -and $r.Location -like '/setup/2*')
    Assert 'values in .env' ((Get-EnvValue 'OLLAMA_URL') -eq $mock.Url -and (Get-EnvValue 'OLLAMA_NUM_THREAD') -eq '6' -and
        (Get-EnvValue 'OLLAMA_NUM_CTX_SCORING') -eq '32000' -and (Get-EnvValue 'DEFAULT_RESUMES_PROVIDER') -eq 'ollama' -and (Get-EnvValue 'OLLAMA_MODEL_SCORING') -eq 'mock-model')
    Assert 'fast mode: no reasoning + score offset' ((Get-EnvValue 'OLLAMA_THINK_SCORING') -eq 'false' -and (Get-EnvValue 'OLLAMA_THINK_RESUMES') -eq 'false' -and (Get-EnvValue 'SCORE_OFFSET') -eq '2')
    Assert 'commented example line reused (no duplicate)' (@(Get-Content "$data/.env" | Where-Object { $_ -match '^\s*#?\s*OLLAMA_THINK_SCORING=' }).Count -eq 1)
    $page = (Invoke-Ui GET '/setup/2').Content
    Assert 'the key is never sent back to the page' ($page -notmatch 'sk-or-secret' -and $page -match 'leave empty to keep')
    Assert 'model list of the saved server offered' ($page -match '<option value="mock-model" selected>' -and $page -match '<option value="other:7b"')
    Assert 'one box per pass' ($page -match 'Pass 1 — scoring' -and $page -match 'Pass 2 — summaries' -and $page -match 'Shared by both passes')
    Assert 'wizard: Previous and Next, no Save' ($page -match 'href="/setup/1" class="btn btn-outline-secondary">← Previous' -and $page -notmatch '💾')
    Assert 'installed models known to the page (install check)' ($page -match 'var aiInstalled = \["mock-model", "other:7b"\]')
    Assert 'with their size, shown next to the install box' ($page -match 'var aiInstalledSizes = \[4600000000, 0\]' -and $page -match 'id="pull_installed"')
    $r = Invoke-Ui GET '/settings/ollama-pull/size?model=gemma4:e2b'
    Assert 'download size announced before an install' ((($r.Content | ConvertFrom-Json).size) -eq 2000)
    Assert 'unknown model: no size' ($null -eq ((Invoke-Ui GET '/settings/ollama-pull/size?model=nothing:here').Content | ConvertFrom-Json).size)
    $r = Invoke-Ui POST '/settings/test-server' @(@('provider', 'ollama'), @('url', "$($mock.Url)/"))
    $d = $r.Content | ConvertFrom-Json
    Assert 'connection test with the typed address: models listed' ($d.ok -and ($d.models.name -join ',') -eq 'mock-model,other:7b')
    $r = Invoke-Ui POST '/settings/test-server' @(@('provider', 'ollama'), @('url', 'http://127.0.0.1:1'))
    Assert 'unreachable typed address reported (saved one not used)' (($r.Content | ConvertFrom-Json).ok -eq $false)
    $r = Invoke-Ui POST '/settings/test-server' @(@('provider', 'openai'), @('url', "$($mock.Url)/v1"), @('key', 'sk-typed'))
    Assert 'OpenAI-compatible: typed address and key used' ((($r.Content | ConvertFrom-Json).models.name -join ',') -eq 'mock-large,mock-model' -and
        (Get-LastMockRequest $mock).Auth -eq 'Bearer sk-typed')
    $r = Invoke-Ui POST '/settings/test-llm' @(@('provider', 'openai'), @('model', 'mock-model'), @('url', "$($mock.Url)/v1"))
    Assert 'model test with the typed address, nothing saved' (($r.Content | ConvertFrom-Json).ok -and -not (Get-EnvValue 'OPENAI_BASE_URL'))
    $r = Invoke-Ui POST '/settings/ollama-pull' @(@('url', $mock.Url), @('model', 'gemma4:e2b'))
    Assert 'model install started' (($r.Content | ConvertFrom-Json).ok)
    $st = $null
    foreach ($i in 1..20) { $st = (Invoke-Ui GET "/settings/ollama-pull/status?url=$([uri]::EscapeDataString($mock.Url))&model=gemma4:e2b").Content | ConvertFrom-Json; if (-not $st.running) { break }; Start-Sleep -Milliseconds 200 }
    Assert 'install followed to the end' ($st.done -and $st.total -eq 2000 -and $st.completed -eq 2000 -and -not $st.error)
    $null = Invoke-Ui POST '/settings/ollama-pull' @(@('url', $mock.Url), @('model', 'no-such-model'))
    foreach ($i in 1..20) { $st = (Invoke-Ui GET "/settings/ollama-pull/status?url=$([uri]::EscapeDataString($mock.Url))&model=no-such-model").Content | ConvertFrom-Json; if (-not $st.running) { break }; Start-Sleep -Milliseconds 200 }
    Assert 'install error reported' ($st.error -match 'does not exist' -and $st.error -notmatch 'disk')
    $null = Invoke-Ui POST '/settings/ollama-pull' @(@('url', $mock.Url), @('model', 'full-disk'))
    foreach ($i in 1..20) { $st = (Invoke-Ui GET "/settings/ollama-pull/status?url=$([uri]::EscapeDataString($mock.Url))&model=full-disk").Content | ConvertFrom-Json; if (-not $st.running) { break }; Start-Sleep -Milliseconds 200 }
    Assert 'full disk of the Ollama server said plainly' ($st.error -match 'The disk of the Ollama server is full' -and $st.error -match 'no space left on device') $st.error
    Assert 'connection test gives the sizes too' ((((Invoke-Ui POST '/settings/test-server' @(@('provider', 'ollama'), @('url', $mock.Url))).Content | ConvertFrom-Json).models | Where-Object name -eq 'mock-model').size -eq 4600000000)
    $r = Invoke-Ui POST '/settings/ollama-pull' @(@('url', $mock.Url), @('model', 'bad name; rm'))
    Assert 'invalid model name refused' (($r.Content | ConvertFrom-Json).ok -eq $false)
    $r = Invoke-Ui POST '/settings/ai-engine' @(@('ollama_url', $mock.Url), @('next', '/setup/3'))
    Assert 'wizard: the provider must be chosen' ($r.Location -like '/setup/2*toast_type=danger')
    $null = Invoke-Ui POST '/settings/ai-engine' @(@('ollama_url', $mock.Url), @('openrouter_api_key', ''), @('num_thread', '0'), @('fast_fields', '1'), @('next', ''))
    Assert 'empty key field keeps the key; fast mode off removes its lines' ((Get-EnvValue 'OPENROUTER_API_KEY') -eq 'sk-or-secret-123' -and $null -eq (Get-EnvValue 'SCORE_OFFSET'))
    $null = Invoke-Ui POST '/settings/ai-engine' @(@('ollama_url', $mock.Url), @('clear_openrouter_api_key', '1'), @('next', ''))
    Assert '"Remove" clears the key' ((Get-EnvValue 'OPENROUTER_API_KEY') -eq '')
    $r = Invoke-Ui POST '/settings/ai-engine' @(@('ollama_url', 'file:///etc/passwd'), @('next', '/setup/2'))
    Assert 'non-http address refused' ($r.Location -like '/setup/2*' -and (Get-EnvValue 'OLLAMA_URL') -eq $mock.Url)
    $r = Invoke-Ui POST '/settings/ai-engine' @(@('ollama_url', "http://x`nEVIL=1"), @('next', ''))
    Assert 'line break in a value refused' ((Get-Content "$data/.env" -Raw) -notmatch '(?m)^EVIL=')

    $page = (Invoke-Ui GET '/setup/2').Content
    Assert 'one fast mode switch per pass, both off (reasoning on)' ($page -match 'name="fast_scoring" id="fast_scoring" value="1"\s+onchange' -and $page -match 'name="fast_resumes" id="fast_resumes" value="1"\s+onchange' -and $page -notmatch 'name="fast_mode"' -and $page -notmatch 'name="num_ctx_scoring"')
    $null = Invoke-Ui POST '/settings/ai-engine' @(@('provider', 'ollama'), @('model_scoring', 'mock-model'), @('model_resumes', 'mock-model'),
        @('ollama_url', $mock.Url), @('fast_fields', '1'), @('fast_scoring', '1'), @('next', '/setup/3'))
    Assert 'fast mode of the scoring only' ((Get-EnvValue 'OLLAMA_THINK_SCORING') -eq 'false' -and (Get-EnvValue 'SCORE_OFFSET') -eq '2' -and $null -eq (Get-EnvValue 'OLLAMA_THINK_RESUMES'))
    $null = Invoke-Ui POST '/settings/ai-engine' @(@('provider', 'ollama'), @('model_scoring', 'mock-model'), @('model_resumes', 'mock-model'),
        @('ollama_url', $mock.Url), @('fast_fields', '1'), @('fast_resumes', '1'), @('next', '/setup/3'))
    Assert 'fast mode of the summaries only (no score offset)' ((Get-EnvValue 'OLLAMA_THINK_RESUMES') -eq 'false' -and $null -eq (Get-EnvValue 'SCORE_OFFSET') -and $null -eq (Get-EnvValue 'OLLAMA_THINK_SCORING'))

    '== Step 3: e-mails'
    $r = Invoke-Ui POST '/settings/mail' @(@('smtp_host', 'smtp.example.com'), @('smtp_port', '587'), @('smtp_security', 'starttls'),
        @('smtp_user', 'me'), @('smtp_password', 'mail-secret'), @('mail_from', 'news@example.com'), @('mail_from_name', 'My news'), @('next', '/setup/4'))
    Assert 'saved' ($r.Location -like '/setup/4*' -and (Get-EnvValue 'SMTP_HOST') -eq 'smtp.example.com' -and (Get-EnvValue 'SMTP_PASSWORD') -eq 'mail-secret' -and (Get-EnvValue 'MAIL_FROM_NAME') -eq 'My news')
    Assert 'password not shown in Settings' ((Invoke-Ui GET '/settings').Content -notmatch 'mail-secret')
    $r = Invoke-Ui POST '/settings/test-mail' @(,@('to', 'not-an-address'))
    Assert 'test mail: recipient checked' ($r.Content -match '"ok":\s*false')
    $r = Invoke-Ui POST '/settings/test-mail' @(@('to', 'me@example.com'), @('smtp_host', '127.0.0.1'), @('smtp_port', '1'), @('smtp_security', 'none'))
    Assert 'test mail uses the typed server, not the saved one' ($r.Content -match '"ok":\s*false' -and $r.Content -match 'refused|Errno' -and (Get-EnvValue 'SMTP_HOST') -eq 'smtp.example.com') $r.Content
    $page = (Invoke-Ui GET '/setup/3').Content
    Assert 'skip is a real button with a clear label' ($page -match 'class="btn btn-outline-secondary">⏭ Skip this step \(set up e-mails later\)')
    Assert 'e-mail step: Previous, no Save' ($page -match 'href="/setup/2" class="btn btn-outline-secondary">← Previous' -and $page -notmatch '💾')

    '== Step 4: feeds'
    $r = Invoke-Ui POST '/setup/feeds' @(@('mode', 'example'), @('categories', 'Science'), @('categories', 'Space'))
    $feeds = Get-Content "$data/feeds.json" -Raw | ConvertFrom-Json
    Assert 'chosen example categories only' ($r.Location -eq '/setup/5' -and ($feeds.categories.name -join ',') -eq 'Science,Space')
    Assert 'translations kept' ($feeds.categories[0].labels.fr -eq 'Sciences')

    '== Step 5: first subscriber'
    $r = Invoke-Ui POST '/users' @(@('name', 'Hélène Dupont'), @('email', 'helene@example.com'), @('language', 'fr'), @('delivery_time', '06:30'),
        @('description', 'Likes space.'), @('categories', 'Space'), @('enabled', 'on'), @('send_now', '1'), @('next', '/setup/6'))
    $p = Get-Content "$data/users/helene_dupont/profile.json" -Raw | ConvertFrom-Json
    Assert 'created (accents removed from the folder name)' ($r.Location -eq '/setup/6' -and $p.name -eq 'Hélène Dupont')
    Assert 'delivery time, description, categories' ($p.delivery_time -eq '06:30' -and $p.description -eq 'Likes space.' -and ($p.categories -join ',') -eq 'Space')
    Assert '"send now" triggers a generation' (Test-Path "$data/generate-helene_dupont")
    $null = Invoke-Ui POST '/users' @(@('name', 'All Cats'), @('email', 'all@example.com'), @('categories', 'Science'), @('categories', 'Space'), @('next', '/setup/6'))
    Assert 'every category ticked: stored as the explicit list (null means none for the generator)' (((Get-Content "$data/users/all_cats/profile.json" -Raw | ConvertFrom-Json).categories -join ',') -eq 'Science,Space')
    Remove-Item "$data/users/all_cats" -Recurse -Force

    '== Subscriber page: one Save, description first, advanced settings folded'
    $null = Invoke-Ui POST '/users' @(@('name', 'Page Test'), @('email', 'page@example.com'), @('categories', 'Space'), @('next', '/setup/6'))
    $page = (Invoke-Ui GET '/users/page_test').Content
    Assert 'one Save button for the whole page' (([regex]::Matches($page, '💾')).Count -eq 1 -and $page -notmatch '/description"')
    Assert 'description first, with tips and examples' ($page.IndexOf('id="description"') -lt $page.IndexOf('name="email"') -and $page -match 'Start from an example' -and $page -match 'data-example="Network engineer')
    Assert 'other models and memory in folded advanced settings' ($page -match '(?s)id="userAdvanced".*name="or_provider".*id="seen-memory"' -and $page -match 'class="collapse mt-3" id="userAdvanced"' -and $page -notmatch 'active: other models')
    Assert 'new-subscriber page asks for the description' ((Invoke-Ui GET '/users/new').Content -match '(?s)Who is this reader.*name="description"')
    $r = Invoke-Ui POST '/users/page_test' @(@('email', 'page@example.com'), @('feeds_selected', 'Space||x'), @('profile_description', 'Likes rockets.'), @('then', 'generate'))
    $pt = Get-Content "$data/users/page_test/profile.json" -Raw | ConvertFrom-Json
    Assert 'Save and generate: description saved, generation triggered' ($r.StatusCode -eq 303 -and $pt.description -eq 'Likes rockets.' -and (Test-Path "$data/generate-page_test"))
    $r = Invoke-Ui POST '/users/page_test' @(@('email', 'changed@example.com'), @('profile_description', ('x' * 5000)))
    Assert 'too long description: nothing saved' ($r.Location -match 'toast_type=danger' -and (Get-Content "$data/users/page_test/profile.json" -Raw | ConvertFrom-Json).email -eq 'page@example.com')
    $null = Invoke-Ui POST '/users/page_test' @(@('email', 'page@example.com'), @('or_provider', 'openai'), @('or_scoring_model', 'mock-model'), @('or_enabled', 'on'), @('or_mode', 'compare'))
    Assert 'advanced button shows when other models are active' ((Invoke-Ui GET '/users/page_test').Content -match 'active: other models — two newsletters')
    Remove-Item "$data/users/page_test", "$data/generate-page_test" -Recurse -Force -ErrorAction SilentlyContinue

    '== Step 6: summary and end'
    $page = (Invoke-Ui GET '/setup/6').Content
    Assert 'summary lists the settings' ($page -match 'Europe/Brussels' -and $page -match 'mock-model' -and $page -match 'smtp.example.com' -and $page -match 'Hélène Dupont')
    Assert 'summary: the account, changed in Settings > Security' ($page -match '(?s)Administrator account.*boss.*href="/settings#security"')
    $r = Invoke-Ui POST '/setup/finish' @()
    Assert 'finished: SETUP_COMPLETED=true, dashboard open' ($r.Location -eq '/' -and (Get-EnvValue 'SETUP_COMPLETED') -eq 'true' -and (Invoke-Ui GET '/').StatusCode -eq 200)
    Assert 'the account is unchanged at the end' ((Get-EnvValue 'UI_PASSWORD_HASH') -eq $hash -and (Get-EnvValue 'UI_USERNAME') -eq 'boss')
    Set-Credentials 'boss' 'correct horse 42'
    Assert 'wizard still reachable from Settings' ((Invoke-Ui GET '/setup/1').StatusCode -eq 200 -and (Invoke-Ui GET '/settings').Content -match 'href="/setup"')

    '== Cross-site forms refused (the browser re-sends the credentials by itself)'
    $form = @(@('ui_language', 'en'), @('default_language', 'fr'), @('timezone', 'Europe/Brussels'), @('next', ''))
    $r = Invoke-Ui POST '/settings/general' $form @{ Origin = 'https://evil.example' }
    Assert 'POST from another site: 403, nothing saved' ($r.StatusCode -eq 403 -and (Get-EnvValue 'UI_LANGUAGE') -eq 'fr')
    $r = Invoke-Ui POST '/settings/general' $form @{ Referer = 'http://evil.example/page' }
    Assert 'no Origin but a foreign Referer: 403' ($r.StatusCode -eq 403)
    $r = Invoke-Ui POST '/settings/general' $form @{ Origin = 'null' }
    Assert 'opaque origin (sandboxed page): 403' ($r.StatusCode -eq 403)
    $r = Invoke-Ui POST '/settings/general' $form @{ Origin = $base }
    Assert 'POST from the interface itself: accepted' ($r.StatusCode -eq 303 -and (Get-EnvValue 'UI_LANGUAGE') -eq 'en')
    $r = Invoke-Ui POST '/settings/general' $form @{ Origin = 'https://mosaic.example.org'; 'X-Forwarded-Host' = 'mosaic.example.org' }
    Assert 'behind a reverse proxy (X-Forwarded-Host): accepted' ($r.StatusCode -eq 303)
    $null = Invoke-Ui POST '/settings/general' @(@('ui_language', 'fr'), @('default_language', 'fr'), @('timezone', 'Europe/Brussels'), @('next', ''))

    '== Settings page: the same forms'
    $page = (Invoke-Ui GET '/settings').Content
    Assert 'classic tabs: General, AI settings, E-mails, Security' ($page -match 'class="nav nav-tabs"' -and $page -match 'id="tab-engine-btn"[^>]*>🤖 AI settings' -and $page -match 'id="tab-mail-btn"' -and $page -match 'id="tab-security-btn"' -and $page -notmatch 'nav-pills')
    Assert 'prompts and context folded in the advanced settings' ($page -match '(?s)id="advancedBox".*name="num_ctx_scoring".*/settings/prompt/scoring' -and $page -notmatch 'id="tab-models-btn"')
    Assert 'one fast mode switch per pass, in the models form' ($page -match '(?s)id="modelsForm".*name="fast_scoring".*name="fast_resumes".*</form>' -and ([regex]::Matches($page, 'name="fast_scoring"')).Count -eq 1)
    $null = Invoke-Ui POST '/settings/models' @(@('scoring_provider', 'ollama'), @('model_scoring', 'mock-model'), @('resumes_provider', 'ollama'), @('model_resumes', 'mock-model'), @('fast_fields', '1'), @('fast_resumes', '1'))
    Assert 'fast modes saved with the models' ((Get-EnvValue 'OLLAMA_THINK_RESUMES') -eq 'false' -and $null -eq (Get-EnvValue 'OLLAMA_THINK_SCORING') -and $null -eq (Get-EnvValue 'SCORE_OFFSET'))
    $null = Invoke-Ui POST '/settings/ai-engine' @(@('ollama_url', $mock.Url), @('num_thread', '4'), @('next', ''))
    Assert 'AI server saved from Settings keeps fast modes and contexts' ((Get-EnvValue 'OLLAMA_THINK_RESUMES') -eq 'false' -and (Get-EnvValue 'OLLAMA_NUM_CTX_SCORING') -eq '32000' -and (Get-EnvValue 'OLLAMA_NUM_THREAD') -eq '4')
    $r = Invoke-Ui POST '/settings/context' @(@('num_ctx_scoring', '0'), @('num_ctx_resumes', '20480'))
    Assert 'context 0 on a model without num_ctx: warning' ($r.Location -match 'toast_type=warning' -and $r.Location -like '*#context' -and (Get-EnvValue 'OLLAMA_NUM_CTX_SCORING') -eq '0')
    $null = Invoke-Ui POST '/settings/models' @(@('scoring_provider', 'ollama'), @('model_scoring', 'ctx-model'), @('resumes_provider', 'ollama'), @('model_resumes', 'mock-model'))
    $r = Invoke-Ui POST '/settings/context' @(@('num_ctx_scoring', '0'), @('num_ctx_resumes', '20480'))
    Assert 'context 0 on a model whose Modelfile sets it: no warning' ($r.Location -match 'toast_type=success')
    $null = Invoke-Ui POST '/settings/context' @(@('num_ctx_scoring', '48000'), @('num_ctx_resumes', '20480'))
    $null = Invoke-Ui POST '/settings/models' @(@('scoring_provider', 'ollama'), @('model_scoring', 'mock-model'), @('resumes_provider', 'ollama'), @('model_resumes', 'mock-model'), @('fast_fields', '1'))
    $r = Invoke-Ui POST '/settings/general' @(@('ui_language', 'en'), @('default_language', 'de'), @('timezone', 'Europe/Paris'), @('next', ''))
    Assert 'saved from Settings, back to its tab' ($r.Location -like '/settings?*#general' -and (Get-EnvValue 'DEFAULT_LANGUAGE') -eq 'de')
    $null = Invoke-Ui POST '/settings/security' @(@('username', 'boss2'), @('password', ''), @('password2', ''), @('next', ''))
    Assert 'user name changed, password kept' ((Get-EnvValue 'UI_USERNAME') -eq 'boss2' -and (Get-EnvValue 'UI_PASSWORD_HASH') -eq $hash)
    Set-Credentials 'boss2' 'correct horse 42'
    Assert 'settings apply without a restart' ((Invoke-Ui GET '/').StatusCode -eq 200)

    '== Renaming a subscriber'
    Remove-Item "$data/generate-helene_dupont"
    New-Item -ItemType Directory -Path "$data/archives/helene_dupont" -Force | Out-Null
    Set-Content "$data/archives/helene_dupont/2026-12-01.html" '<html></html>'
    $r = Invoke-Ui POST '/users/helene_dupont/rename' @(,@('new_name', 'Hélène Martin'))
    Assert 'renamed: folders follow' ($r.Location -like '/users/helene_martin*' -and (Test-Path "$data/users/helene_martin/profile.json") -and
        -not (Test-Path "$data/users/helene_dupont") -and (Test-Path "$data/archives/helene_martin/2026-12-01.html")) "($($r.StatusCode) $($r.Location))"
    Assert 'display name updated, profile kept' ((Get-Content "$data/users/helene_martin/profile.json" -Raw | ConvertFrom-Json) | ForEach-Object { $_.name -eq 'Hélène Martin' -and $_.delivery_time -eq '06:30' })
    $r = Invoke-Ui POST '/users/helene_martin/rename' @(,@('new_name', 'HÉLÈNE MARTIN'))
    Assert 'same folder: only the display name changes' ($r.Location -like '/users/helene_martin*' -and (Get-Content "$data/users/helene_martin/profile.json" -Raw) -match 'HÉLÈNE MARTIN')
    $null = Invoke-Ui POST '/users' @(@('name', 'Zoe'), @('email', 'zoe@example.com'))
    $r = Invoke-Ui POST '/users/zoe/rename' @(,@('new_name', 'Hélène Martin'))
    Assert 'name of another subscriber refused' ($r.Location -like '/users/zoe*toast_type=danger' -and (Test-Path "$data/users/zoe"))
    $r = Invoke-Ui POST '/users/zoe/rename' @(,@('new_name', '!!!'))
    Assert 'empty folder name refused' ($r.Location -like '*toast_type=danger' -and (Test-Path "$data/users/zoe"))
    '{"queue":[{"user":"zoe","type":"daily"}],"running":null,"running_since":null}' | Set-Content "$data/queue.json"
    $r = Invoke-Ui POST '/users/zoe/rename' @(,@('new_name', 'Zoé B'))
    Assert 'queued subscriber not renamed' ($r.Location -like '*toast_type=danger' -and (Test-Path "$data/users/zoe") -and -not (Test-Path "$data/users/zoe_b"))
    Remove-Item "$data/queue.json"

    '== Newsletters not sent: readable in the interface'
    Set-Content "$data/archives/helene_martin/2026-12-02.html" '<html><body>Not sent</body></html>'
    '{"2026-12-02": "archived"}' | Set-Content "$data/archives/helene_martin/delivery.json"
    $page = (Invoke-Ui GET '/').Content
    Assert 'dashboard: read button + "not sent"' ($page -match 'href="/users/helene_martin/archives/2026-12-02.html"' -and $page -match 'not sent')
    $page = (Invoke-Ui GET '/users/helene_martin').Content
    Assert 'subscriber page: read the latest newsletter' ($page -match 'Read the latest newsletter \(2026-12-02\)' -and $page -match 'no e-mail settings')
    $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, "$base/users/helene_martin/archives/2026-12-02.html")
    $req.Headers.TryAddWithoutValidation('Authorization', $script:Auth) | Out-Null
    $resp = $client.SendAsync($req).GetAwaiter().GetResult()
    Assert 'archive shown in the browser (not downloaded)' ([int]$resp.StatusCode -eq 200 -and -not $resp.Content.Headers.ContentDisposition -and
        $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult() -match 'Not sent')
    Assert 'other files refused' ((Invoke-Ui GET '/users/helene_martin/archives/delivery.json').StatusCode -eq 400)

    '== Category translations (Feeds page)'
    $r = Invoke-Ui POST '/feeds/category/Space/rename' @(@('new_name', 'Space'), @('label_fr', 'Espace lointain'), @('label_de', 'Weltraum'))
    $space = (Get-Content "$data/feeds.json" -Raw | ConvertFrom-Json).categories | Where-Object name -eq 'Space'
    Assert 'translations saved' ($r.StatusCode -eq 303 -and $space.labels.fr -eq 'Espace lointain' -and $space.labels.de -eq 'Weltraum')
    $page = (Invoke-Ui GET '/feeds').Content
    Assert 'Feeds page offers them' ($page -match 'name="label_fr"' -and $page -match 'Espace lointain')
    $r = Invoke-Ui POST '/feeds/category/Space/rename' @(@('new_name', 'Outer space'), @('label_fr', 'Espace'))
    $cats = (Get-Content "$data/feeds.json" -Raw | ConvertFrom-Json).categories
    $sub = Get-Content "$data/users/helene_martin/profile.json" -Raw | ConvertFrom-Json
    Assert 'rename + translations; profiles follow' (($cats.name -join ',') -eq 'Science,Outer space' -and $cats[1].labels.fr -eq 'Espace' -and
        -not $cats[1].labels.de -and ($sub.categories -join ',') -eq 'Outer space')
    $r = Invoke-Ui POST '/feeds/category/Outer%20space/rename' @(,@('new_name', 'Science'))
    Assert 'duplicate category name refused' ($r.Location -like '*toast_type=danger')

    '== Instance set up by hand (subscribers, no SETUP_COMPLETED): no wizard'
    Stop-Process -Id $server.Id -Force; $server.WaitForExit()
    $lines = Get-Content "$data/.env" | Where-Object { $_ -notmatch '^(SETUP_COMPLETED|UI_PASSWORD_HASH|UI_USERNAME)=' }
    $lines | Set-Content "$data/.env"
    $env:UI_USERNAME = 'old'; $env:UI_PASSWORD = 'old-password'   # container environment (e.g. ui/.env)
    $server = Start-Ui
    Set-Credentials 'old' 'old-password'
    Assert 'old ui/.env credentials accepted, subscribers exist: no wizard' ((Invoke-Ui GET '/').StatusCode -eq 200)
    Assert 'Security tab explains the clear-text password' ((Invoke-Ui GET '/settings').Content -match 'UI_PASSWORD')

    '== Account creation closed after the time limit'
    Stop-Process -Id $server.Id -Force; $server.WaitForExit()
    Remove-Item Env:UI_USERNAME, Env:UI_PASSWORD -ErrorAction SilentlyContinue
    $env:FIRST_RUN_WINDOW_MINUTES = '0.02'
    $server = Start-Ui
    Start-Sleep -Seconds 2
    $r = Invoke-Ui GET '/welcome'
    Assert 'closed page explains the restart' ($r.Content -match 'Account creation is closed' -and $r.Content -match 'docker compose restart ui')
    $null = Invoke-Ui POST '/welcome' @(@('username', 'late'), @('password', 'correct horse 42'), @('password2', 'correct horse 42'))
    Assert 'no account created once closed' ($null -eq (Get-EnvValue 'UI_PASSWORD_HASH'))
    Remove-Item Env:FIRST_RUN_WINDOW_MINUTES

    '== Unattended install: account from the environment, rescue command'
    Stop-Process -Id $server.Id -Force; $server.WaitForExit()
    Get-Content "$data/.env" | Where-Object { $_ -notmatch '^(UI_PASSWORD_HASH|UI_USERNAME)=' } | Set-Content "$data/.env"
    $fileHash = ('file-password-42' | & $python "$Repo/ui/manage.py" hash-password --stdin)
    Assert 'manage.py hash-password prints a hash' ($fileHash -like 'pbkdf2_sha256:*')
    Set-Content "$data/admin-secret" $fileHash
    $env:UI_USERNAME = 'auto'; $env:UI_PASSWORD_FILE = "$data/admin-secret"
    $server = Start-Ui
    Set-Credentials 'auto' 'file-password-42'
    Assert 'UI_PASSWORD_FILE (hash) accepted, no account page' ((Invoke-Ui GET '/').StatusCode -eq 200 -and (Invoke-Ui GET '/welcome').Location -eq '/')
    Assert 'Security tab names the file' ((Invoke-Ui GET '/settings').Content -match 'UI_PASSWORD_FILE')
    'rescue pass 77' | & $python "$Repo/ui/manage.py" set-password --user rescue --stdin | Out-Null
    Set-Credentials 'rescue' 'rescue pass 77'
    Assert 'manage.py set-password: new credentials work at once' ((Invoke-Ui GET '/').StatusCode -eq 200 -and (Get-EnvValue 'UI_PASSWORD_HASH') -like 'pbkdf2_sha256:*')
    $out = 'short' | & $python "$Repo/ui/manage.py" set-password --stdin 2>&1
    Assert 'manage.py refuses a short password' ($LASTEXITCODE -ne 0 -and "$out" -match '10 characters')
}
finally {
    if ($server -and -not $server.HasExited) { Stop-Process -Id $server.Id -Force -ErrorAction SilentlyContinue }
    Stop-MockLlmServer $mock
    foreach ($v in 'UI_USERNAME', 'UI_PASSWORD', 'UI_PASSWORD_FILE', 'FIRST_RUN_WINDOW_MINUTES', 'OLLAMA_REGISTRY_URL') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
    Remove-Item $data -Recurse -Force -ErrorAction SilentlyContinue
}
''
"RESULT: $script:Pass checks passed, $script:Fail failure(s)"
exit $(if ($script:Fail -gt 0) { 1 } else { 0 })
