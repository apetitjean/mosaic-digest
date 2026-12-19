#Requires -Version 7
<#
.SYNOPSIS
    Smoke test of the web interface: starts the real server (uvicorn) on a temporary data folder
    and checks every page in English and in French, the language switch and the prompt editor.
.DESCRIPTION
    Needs Python 3 with the UI requirements (pip install -r ui/requirements.txt).
    Without them the test is skipped (exit code 0), unless -Require is given (CI).
.EXAMPLE
    pwsh ./tests/Test-UiSmoke.ps1
#>
param([switch]$Require, [int]$Port = 18080)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$script:Pass = 0; $script:Fail = 0
function Assert([string]$Label, $Cond, [string]$Detail = '') {
    if ($Cond) { $script:Pass++; "  ok    $Label" } else { $script:Fail++; "  FAIL  $Label $Detail" }
}
$python = if ($env:PYTHON) { $env:PYTHON } else { 'python3' }
& $python -c "import fastapi, uvicorn, jinja2, multipart, feedparser, httpx" 2>$null
if ($LASTEXITCODE -ne 0) {
    if ($Require) { 'UI requirements missing (pip install -r ui/requirements.txt)'; exit 1 }
    'SKIPPED: UI requirements not installed (pip install -r ui/requirements.txt)'; exit 0
}

# ── Fake LLM server (Ollama + OpenAI-compatible) ───────────────────────────
. "$PSScriptRoot/helpers/MockLlmServer.ps1"
$mock = Start-MockLlmServer -Port ($Port + 1)

# ── Temporary Mosaic folder ─────────────────────────────────────────────────
$data = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-ui-smoke-$PID"
New-Item -ItemType Directory -Path "$data/users/alice", "$data/users/bob" -Force | Out-Null
Copy-Item "$Repo/prompts" $data -Recurse
Copy-Item "$Repo/feeds.example.json" $data
Copy-Item "$Repo/.env.example" "$data/.env"
(Get-Content "$data/.env") -replace '^OPENAI_BASE_URL=.*', "OPENAI_BASE_URL=$($mock.Url)/v1" -replace '^OLLAMA_URL=.*', "OLLAMA_URL=$($mock.Url)" | Set-Content "$data/.env"
@{ name = 'Alice'; email = 'alice@example.com'; enabled = $true; language = 'fr' } | ConvertTo-Json | Set-Content "$data/users/alice/profile.json"
@{ name = 'Bob'; email = 'bob@example.com'; enabled = $true } | ConvertTo-Json | Set-Content "$data/users/bob/profile.json"
# One real-looking run of Alice: scoring report named with the seconds (as the generator does), archive, log lines
New-Item -ItemType Directory -Path "$data/users/alice/reports", "$data/archives/alice" -Force | Out-Null
Set-Content "$data/users/alice/reports/scoring-2026-12-17-144700.md" '# Scoring report Alice'
Set-Content "$data/archives/alice/2026-12-17.html" '<html><body>Newsletter of Alice</body></html>'
@(
    '2026-12-17 13:01:00 [INFO] ════════ Start v1.0.0 ════════', '2026-12-17 13:20:00 [INFO] [Bob] other run',
    '2026-12-17 13:20:01 [INFO] ════════ End v1.0.0 — total duration: 19min 1s ════════',
    '2026-12-17 14:01:01 [INFO] ════════ Start v1.0.0 ════════', '2026-12-17 14:01:20 [INFO] [Alice] Scoring LLM (ollama/mock, 50 articles)...',
    '2026-12-17 14:05:00 [QUEUE] alice:daily running since 2026-12-17T14:01:00. Waiting.',
    '2026-12-17 14:47:00 [INFO] [Alice] Scoring report → /opt/mosaic/users/alice/reports/scoring-2026-12-17-144700.md',
    '2026-12-17 14:47:00 [INFO] ════════ End v1.0.0 — total duration: 45min 59s ════════', '2026-12-17 14:48:00 [INFO] after the run'
) | Set-Content "$data/newsletter.log"

$env:MOSAIC_DATA_DIR = $data
$env:MOSAIC_LOG_FILE = "$data/newsletter.log"
$env:UI_USERNAME = 'smoke'; $env:UI_PASSWORD = 'smoke-test'   # credentials from the container environment (plain UI_PASSWORD)
Remove-Item Env:UI_LANGUAGE -ErrorAction SilentlyContinue   # test the built-in default
$server = Start-Process $python -ArgumentList '-m', 'uvicorn', 'main:app', '--host', '127.0.0.1', '--port', $Port `
    -WorkingDirectory "$Repo/ui" -PassThru -RedirectStandardOutput "$data/uvicorn.out" -RedirectStandardError "$data/uvicorn.err"
$base = "http://127.0.0.1:$Port"
$auth = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('smoke:smoke-test'))
function Get-Page([string]$Path, [string]$Lang = '') {
    $h = @{ Authorization = $auth }
    if ($Lang) { $h['Cookie'] = "mosaic_lang=$Lang" }
    Invoke-WebRequest "$base$Path" -Headers $h -SkipHttpErrorCheck -TimeoutSec 20
}
# Requests that must NOT follow redirects (303 after a form): plain HttpClient
$handler = [System.Net.Http.HttpClientHandler]::new(); $handler.AllowAutoRedirect = $false; $handler.UseCookies = $false
$client  = [System.Net.Http.HttpClient]::new($handler)
function Invoke-Raw([string]$Method, [string]$Path, [hashtable]$Form = $null, [hashtable]$Headers = @{}) {
    $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), "$base$Path")
    $req.Headers.TryAddWithoutValidation('Authorization', $auth) | Out-Null
    foreach ($k in $Headers.Keys) { $req.Headers.TryAddWithoutValidation($k, $Headers[$k]) | Out-Null }
    if ($Form) {
        $pairs = [System.Collections.Generic.List[System.Collections.Generic.KeyValuePair[string,string]]]::new()
        foreach ($k in $Form.Keys) { $pairs.Add([System.Collections.Generic.KeyValuePair[string,string]]::new($k, $Form[$k])) }
        $req.Content = [System.Net.Http.FormUrlEncodedContent]::new($pairs)
    }
    $resp = $client.SendAsync($req).GetAwaiter().GetResult()
    [pscustomobject]@{
        StatusCode = [int]$resp.StatusCode
        Location   = if ($resp.Headers.Location) { $resp.Headers.Location.OriginalString } else { '' }
        SetCookie  = (($resp.Headers | Where-Object Key -eq 'Set-Cookie').Value) -join '; '
    }
}
function Send-Form([string]$Path, [hashtable]$Form, [string]$Lang = 'en') {
    Invoke-Raw 'POST' $Path $Form @{ Cookie = "mosaic_lang=$Lang" }
}

try {
    $up = $false
    foreach ($i in 1..40) {
        try { $null = Invoke-WebRequest "$base/" -SkipHttpErrorCheck -TimeoutSec 2; $up = $true; break } catch { Start-Sleep -Milliseconds 500 }
    }
    Assert 'server starts' $up (Get-Content "$data/uvicorn.err" -Raw -ErrorAction SilentlyContinue)
    if (-not $up) { throw 'server did not start' }

    '== Authentication'
    $r = Invoke-WebRequest "$base/" -SkipHttpErrorCheck -TimeoutSec 10
    Assert 'no credentials: 401' ($r.StatusCode -eq 401)

    '== Default language (new user: no cookie, no UI_LANGUAGE)'
    $r = Get-Page '/'
    Assert 'English by default' ($r.Content -match '<html lang="en">' -and $r.Content -notmatch '\b(Annuler|Sauvegarder|Réglages|Abonnés)\b')
    $r = Invoke-WebRequest "$base/" -Headers @{ Authorization = $auth; 'Accept-Language' = 'fr-FR,fr;q=0.9' } -SkipHttpErrorCheck -TimeoutSec 20
    Assert 'UI_LANGUAGE empty: a French browser gets French' ($r.Content -match '<html lang="fr">')
    $r = Invoke-WebRequest "$base/" -Headers @{ Authorization = $auth; 'Accept-Language' = 'de-DE,de;q=0.9,fr;q=0.5,en;q=0.7' } -SkipHttpErrorCheck -TimeoutSec 20
    Assert 'browser preferences by weight (en 0.7 before fr 0.5)' ($r.Content -match '<html lang="en">')
    (Get-Content "$data/.env") -replace '^UI_LANGUAGE=.*', 'UI_LANGUAGE=en' | Set-Content "$data/.env"
    $r = Invoke-WebRequest "$base/" -Headers @{ Authorization = $auth; 'Accept-Language' = 'fr-FR,fr;q=0.9' } -SkipHttpErrorCheck -TimeoutSec 20
    Assert 'UI_LANGUAGE chosen: it wins over the browser' ($r.Content -match '<html lang="en">')
    $noAuth = { param($ref) $q = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, "$base/lang/fr"); $q.Headers.TryAddWithoutValidation('Referer', $ref) | Out-Null
                $a = $client.SendAsync($q).GetAwaiter().GetResult(); [pscustomobject]@{ StatusCode = [int]$a.StatusCode; Location = "$($a.Headers.Location)" } }
    $r = & $noAuth "$base/feeds"
    Assert '/lang/ needs no sign-in (first-run page)' ($r.StatusCode -eq 303 -and $r.Location -eq '/feeds') "($($r.StatusCode) $($r.Location))"
    $r = & $noAuth 'https://evil.example/phish?x=1'
    Assert '/lang/ never sends to another site' ($r.StatusCode -eq 303 -and $r.Location -eq '/phish?x=1') "($($r.Location))"

    '== History of a subscriber: the downloads of a run'
    $page = (Get-Page '/users/alice' 'en').Content
    Assert 'history lists the run: report, logs, Read (no HTML download, Read shows it)' ($page -match '/users/alice/execution/2026-12-17-144700/report' -and $page -match '/users/alice/execution/2026-12-17-144700/logs' -and
        $page -match '/users/alice/archives/2026-12-17.html' -and $page -notmatch '/execution/[^"]*/html')
    $r = Get-Page '/users/alice/execution/2026-12-17-144700/report'
    Assert 'scoring report downloaded (time with seconds)' ($r.StatusCode -eq 200 -and $r.Content -match 'Scoring report Alice' -and "$($r.Headers['Content-Disposition'])" -match '2026-12-17-144700-ScoringReport-alice\.md') "($($r.StatusCode))"
    $r = Get-Page '/users/alice/execution/2026-12-17-144700/logs'
    $logText = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
    Assert 'logs of that run only, from Start to End, no queue lines' ($r.StatusCode -eq 200 -and $logText -match '14:01:01.*Start' -and $logText -match 'Scoring LLM' -and $logText -match '45min 59s' -and
        $logText -notmatch 'other run' -and $logText -notmatch 'QUEUE' -and $logText -notmatch 'after the run') "($($r.StatusCode))"
    $r = Get-Page '/users/alice/archives/2026-12-17.html'
    Assert 'the newsletter opens with Read' ($r.StatusCode -eq 200 -and $r.Content -match 'Newsletter of Alice')
    Assert 'old names (HHMM) still accepted, bad ones refused' ((Get-Page '/users/alice/execution/2026-12-17-1447/logs').StatusCode -ne 400 -and (Get-Page '/users/alice/execution/2026-12-17-14470/report').StatusCode -eq 400)

    '== Pages in English and French'
    $pages = '/', '/feeds', '/settings', '/settings?plang=fr', '/logs', '/tracking', '/users/new', '/users/alice', '/users/bob', '/feeds/import-youtube'
    foreach ($lang in 'en', 'fr') {
        foreach ($p in $pages) {
            $r = Get-Page $p $lang
            $frHits = ([regex]::Matches($r.Content, '\b(Annuler|Sauvegarder|Réglages|Abonnés|Catégories)\b')).Count
            $ok = $r.StatusCode -eq 200 -and $(if ($lang -eq 'en') { $frHits -eq 0 } else { $frHits -gt 0 })
            Assert "$lang $p" $ok "(HTTP $($r.StatusCode), French words: $frHits)"
        }
    }
    Assert 'file picker text comes from Mosaic, not the browser' ((Get-Page '/feeds/import-youtube' 'en').Content -match 'Choose a file' -and (Get-Page '/feeds/import-youtube' 'fr').Content -match 'Aucun fichier choisi')
    Assert 'French page declares lang="fr"' ((Get-Page '/' 'fr').Content -match '<html lang="fr">')

    '== Language switch'
    $r = Invoke-Raw 'GET' '/lang/fr' -Headers @{ Referer = "$base/settings?plang=en" }
    Assert '/lang/fr redirects back to the page' ($r.StatusCode -eq 303 -and $r.Location -eq '/settings?plang=en') "($($r.StatusCode) $($r.Location))"
    Assert '/lang/fr sets the cookie' ($r.SetCookie -match 'mosaic_lang=fr')

    '== Prompt editor'
    $r = Send-Form '/settings/prompt/highlights' @{ plang = 'fr'; content = "SMOKE`r`nline" } 'fr'
    Assert 'saving a prompt: 303 with a French toast' ($r.StatusCode -eq 303 -and [uri]::UnescapeDataString($r.Location) -match 'Prompt sauvegardé')
    Assert 'prompt written with \n line ends' ((Get-Content "$data/prompts/fr/highlights.txt" -Raw) -ceq "SMOKE`nline")
    Assert 'unknown prompt kind refused' ((Send-Form '/settings/prompt/evil' @{ plang = 'fr'; content = 'x' }).StatusCode -eq 400)
    Assert 'unknown prompt language refused' ((Send-Form '/settings/prompt/scoring' @{ plang = '../x'; content = 'x' }).StatusCode -eq 400)

    '== Models and connection test'
    $page = (Get-Page '/settings').Content
    Assert 'Ollama models listed' ($page -match '<option value="mock-model"')
    Assert 'OpenAI-compatible models offered' ($page -match '<option value="mock-large">')
    function Test-Llm([string]$Provider, [string]$Model, [string]$Lang = 'en') {
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, "$base/settings/test-llm")
        $req.Headers.TryAddWithoutValidation('Authorization', $auth) | Out-Null
        $req.Headers.TryAddWithoutValidation('Cookie', "mosaic_lang=$Lang") | Out-Null
        $pairs = [System.Collections.Generic.List[System.Collections.Generic.KeyValuePair[string,string]]]::new()
        $pairs.Add([System.Collections.Generic.KeyValuePair[string,string]]::new('provider', $Provider))
        $pairs.Add([System.Collections.Generic.KeyValuePair[string,string]]::new('model', $Model))
        $req.Content = [System.Net.Http.FormUrlEncodedContent]::new($pairs)
        $client.SendAsync($req).GetAwaiter().GetResult().Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
    }
    $r = Test-Llm 'ollama' 'mock-model'
    Assert 'Ollama, installed model: ok' ($r.ok -and $r.message -match 'installed') $r.message
    $r = Test-Llm 'ollama' 'absent:1b'
    Assert 'Ollama, missing model: pull hint' (-not $r.ok -and $r.message -match 'ollama pull absent:1b') $r.message
    $r = Test-Llm 'openai' 'mock-model'
    Assert 'OpenAI-compatible: answer' ($r.ok -and $r.message -match 'answered') $r.message
    $r = Test-Llm 'openai' 'missing-model'
    Assert 'OpenAI-compatible, unknown model: server error shown' (-not $r.ok -and $r.message -match 'not found') $r.message
    $r = Test-Llm 'openrouter' 'x/y'
    Assert 'OpenRouter without key: says so' (-not $r.ok -and $r.message -match 'OpenRouter key') $r.message
    $r = Test-Llm 'evil' 'x'
    Assert 'unknown provider refused' (-not $r.ok)
    $r = Test-Llm 'openai' 'mock-model' 'fr'
    Assert 'message in French' ($r.ok -and $r.message -match 'a répondu') $r.message
    $r = Send-Form '/settings/models' @{ scoring_provider = 'openai'; model_scoring = 'mock-model'; resumes_provider = 'ollama'; model_resumes = 'mock-model' }
    $envText = Get-Content "$data/.env" -Raw
    Assert 'models saved with the OpenAI-compatible provider' ($r.StatusCode -eq 303 -and $envText -match '(?m)^DEFAULT_SCORING_PROVIDER=openai$' -and $envText -match '(?m)^OLLAMA_MODEL_SCORING=mock-model$')
    Assert 'unknown provider not saved' ((Send-Form '/settings/models' @{ scoring_provider = 'evil'; model_scoring = 'x'; resumes_provider = 'ollama'; model_resumes = 'y' }).StatusCode -eq 400)

    '== Per-subscriber models'
    $r = Send-Form '/users/bob' @{ email = 'bob@example.com'; enabled = 'on'; or_provider = 'openai'; or_scoring_model = 'mock-model'; or_enabled = 'on'; or_mode = 'compare' }
    $bob = Get-Content "$data/users/bob/profile.json" -Raw | ConvertFrom-Json
    Assert 'override saved (provider, mode, enabled)' ($r.StatusCode -eq 303 -and $bob.or_provider -eq 'openai' -and $bob.or_mode -eq 'compare' -and $bob.or_enabled)
    Assert 'language falls back to DEFAULT_LANGUAGE' ($bob.language -eq 'en') "($($bob.language))"
    $page = (Get-Page '/users/bob').Content
    Assert 'subscriber page shows the saved choice' ($page -match '<option value="openai" selected' -and $page -match 'id="orModeCompare" value="compare" checked')
    $null = Send-Form '/users/bob' @{ email = 'bob@example.com'; or_provider = 'evil'; or_mode = 'evil' }
    $bob = Get-Content "$data/users/bob/profile.json" -Raw | ConvertFrom-Json
    Assert 'invalid values replaced by the defaults' ($bob.or_provider -eq 'openrouter' -and $bob.or_mode -eq 'replace')

    '== Users'
    $r = Send-Form '/users' @{ name = 'Carol'; email = 'carol@example.com' }
    $carol = Get-Content "$data/users/carol/profile.json" -Raw | ConvertFrom-Json
    Assert 'new user created with DEFAULT_LANGUAGE' ($r.StatusCode -eq 303 -and $carol.language -eq 'en')
    Assert 'no per-user prompt.txt' (-not (Test-Path "$data/users/carol/prompt.txt"))
}
finally {
    if ($server -and -not $server.HasExited) { Stop-Process -Id $server.Id -Force -ErrorAction SilentlyContinue }
    Stop-MockLlmServer $mock
    Remove-Item $data -Recurse -Force -ErrorAction SilentlyContinue
}
''
"RESULT: $script:Pass checks passed, $script:Fail failure(s)"
exit $(if ($script:Fail -gt 0) { 1 } else { 0 })
