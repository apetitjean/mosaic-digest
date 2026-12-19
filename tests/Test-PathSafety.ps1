#Requires -Version 7
<#
.SYNOPSIS
    Regression test of the subscriber path checks: a subscriber name taken from a URL, a form,
    a trigger file or the -User parameter must never reach a file outside users/<subscriber>.
.DESCRIPTION
    Starts the real server (uvicorn) on a temporary data folder and sends every request as raw
    HTTP over a socket, so that encoded segments such as %2E%2E reach the server exactly as written
    (an HTTP client library could normalise them). After the malicious requests, every file of the
    data folder must be unchanged. Then checks that a legitimate rename and deletion still work,
    and that the scheduler and both generators refuse such names.
    Needs Python 3 with the UI requirements (pip install -r ui/requirements.txt). Without them the
    HTTP part is skipped, unless -Require is given (CI).
.EXAMPLE
    pwsh ./tests/Test-PathSafety.ps1
#>
param([switch]$Require, [int]$Port = 18090)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$script:Pass = 0; $script:Fail = 0
function Assert([string]$Label, $Cond, [string]$Detail = '') {
    if ($Cond) { $script:Pass++; "  ok    $Label" } else { $script:Fail++; "  FAIL  $Label $Detail" }
}

# ── Temporary Mosaic folder, with sentinels outside users/<subscriber> ─────
$tmp  = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-pathsafety-$PID"
$data = Join-Path $tmp 'data'
New-Item -ItemType Directory -Path "$data/users/alice", "$data/users/bob", "$data/archives/alice", "$tmp/outside" -Force | Out-Null
Copy-Item "$Repo/prompts" $data -Recurse
Copy-Item "$Repo/feeds.example.json" $data
Copy-Item "$Repo/.env.example" "$data/.env"
@{ name = 'Alice'; email = 'alice@example.com'; enabled = $true } | ConvertTo-Json | Set-Content "$data/users/alice/profile.json"
@{ name = 'Bob'; email = 'bob@example.com'; enabled = $true } | ConvertTo-Json | Set-Content "$data/users/bob/profile.json"
Set-Content "$data/archives/alice/2026-12-17.html" '<html><body>Alice</body></html>'
Set-Content "$data/sentinel.txt" 'data root sentinel'
Set-Content "$data/users/sentinel.txt" 'users sentinel'
Set-Content "$tmp/sentinel.txt" 'parent of the data folder'
# A folder outside users/ that looks like a subscriber, reached through a symbolic link users/evil
@{ name = 'Outside'; email = 'x@example.com' } | ConvertTo-Json | Set-Content "$tmp/outside/profile.json"
Set-Content "$tmp/outside/keep.txt" 'outside sentinel'
$symlinkOk = $true
try { New-Item -ItemType SymbolicLink -Path "$data/users/evil" -Target "$tmp/outside" | Out-Null } catch { $symlinkOk = $false }

function Get-Snapshot {
    # Every file and folder under the temporary root (the symbolic link itself, not its target twice), with a hash
    Get-ChildItem $tmp -Recurse -Force -Attributes !ReparsePoint | Where-Object { $_.FullName -notmatch 'uvicorn\.(out|err)$|newsletter\.log$' } |
        Sort-Object FullName | ForEach-Object {
            $h = if ($_.PSIsContainer) { 'dir' } else { (Get-FileHash $_.FullName -Algorithm SHA256).Hash }
            "$($_.FullName.Substring($tmp.Length))|$h"
        }
}

try {
    $python = if ($env:PYTHON) { $env:PYTHON } else { 'python3' }
    & $python -c "import fastapi, uvicorn, jinja2, multipart, feedparser, httpx" 2>$null
    $uiReady = $LASTEXITCODE -eq 0
    if (-not $uiReady -and $Require) { 'UI requirements missing (pip install -r ui/requirements.txt)'; exit 1 }

    if (-not $uiReady) {
        'SKIPPED (HTTP part): UI requirements not installed (pip install -r ui/requirements.txt)'
    } else {
        $env:MOSAIC_DATA_DIR = $data
        $env:MOSAIC_LOG_FILE = "$tmp/newsletter.log"
        $env:UI_USERNAME = 'safety'; $env:UI_PASSWORD = 'safety-test'
        $server = Start-Process $python -ArgumentList '-m', 'uvicorn', 'main:app', '--host', '127.0.0.1', '--port', $Port `
            -WorkingDirectory "$Repo/ui" -PassThru -RedirectStandardOutput "$tmp/uvicorn.out" -RedirectStandardError "$tmp/uvicorn.err"
        $auth = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('safety:safety-test'))

        # Raw HTTP/1.1 request over a socket: the path is sent byte for byte, never normalised
        function Send-Raw([string]$Method, [string]$Path, [string]$Body = '') {
            $tcp = [System.Net.Sockets.TcpClient]::new('127.0.0.1', $Port)
            try {
                $stream = $tcp.GetStream(); $stream.ReadTimeout = 20000
                $bytes = [Text.Encoding]::UTF8.GetBytes($Body)
                $head = "$Method $Path HTTP/1.1`r`nHost: 127.0.0.1:$Port`r`nAuthorization: $auth`r`nConnection: close`r`n"
                if ($Method -eq 'POST') { $head += "Content-Type: application/x-www-form-urlencoded`r`nContent-Length: $($bytes.Length)`r`n" }
                $req = [Text.Encoding]::ASCII.GetBytes("$head`r`n")
                $stream.Write($req, 0, $req.Length); if ($bytes.Length) { $stream.Write($bytes, 0, $bytes.Length) }
                $reader = [System.IO.StreamReader]::new($stream)
                $status = $reader.ReadLine()
                if ($status -match '^HTTP/1\.[01] (\d{3})') { [int]$Matches[1] } else { 0 }
            } finally { $tcp.Dispose() }
        }

        $up = $false
        for ($i = 0; $i -lt 60; $i++) {
            try { if ((Send-Raw 'GET' '/') -gt 0) { $up = $true; break } } catch { Start-Sleep -Milliseconds 500 }
        }
        if (-not $up) { throw "uvicorn did not start: $(Get-Content "$tmp/uvicorn.err" -Raw)" }

        '== Malicious subscriber names, every route that builds a path'
        $before = Get-Snapshot
        $names = @(
            '..', '%2E%2E', '%2e%2e', '.', '%2E', '..%2F..', '%2E%2E%2F%2E%2E', '..%5C..', '%5C', '%2Ftmp',
            'alice%2F..', 'alice%2F%2E%2E', 'ALICE%2F..', '%2E%2E%2Fsentinel.txt', 'users%2F..', '%00', 'alice%00',
            '%E2%80%A4%E2%80%A4', '%EF%BC%8E%EF%BC%8E', 'al%C3%AFce', 'nobody', 'evil', 'EVIL'
        )
        $routes = @(
            @{ M = 'POST'; P = '/users/{0}/delete' }
            @{ M = 'POST'; P = '/users/{0}/rename'; B = 'new_name=Moved' }
            @{ M = 'POST'; P = '/users/{0}'; B = 'email=x%40example.com&enabled=on' }
            @{ M = 'GET';  P = '/users/{0}' }
            @{ M = 'POST'; P = '/users/{0}/generate' }
            @{ M = 'POST'; P = '/users/{0}/seen/clear-today' }
            @{ M = 'POST'; P = '/users/{0}/description'; B = 'content=x' }
            @{ M = 'POST'; P = '/users/{0}/or_enabled'; B = 'or_enabled=on' }
            @{ M = 'POST'; P = '/settings/thresholds/{0}'; B = 'score_threshold=5' }
            @{ M = 'GET';  P = '/users/{0}/reports/scoring-2026-12-17.md' }
            @{ M = 'GET';  P = '/users/{0}/archives/2026-12-17.html' }
            @{ M = 'GET';  P = '/users/{0}/execution/2026-12-17-1200/report' }
        )
        $bad = [System.Collections.Generic.List[string]]::new()
        foreach ($n in $names) {
            if ($n -match '^(evil|EVIL)$' -and -not $symlinkOk) { continue }
            foreach ($r in $routes) {
                $path = $r.P -f $n
                $code = Send-Raw $r.M $path ($r.B ?? '')
                # Refused before any file is touched: 404 (unknown subscriber), 400, 405 or 422; never a success, a redirect or a crash
                if ($code -notin 400, 404, 405, 422) { $bad.Add("$($r.M) $path -> $code") }
            }
        }
        Assert "every malicious request refused ($($names.Count) names × $($routes.Count) routes)" ($bad.Count -eq 0) ($bad -join '; ')
        $after = Get-Snapshot
        $diff = Compare-Object $before $after
        Assert 'no file created, changed or deleted anywhere' ($null -eq $diff) (($diff | ForEach-Object { "$($_.SideIndicator)$($_.InputObject)" }) -join '; ')
        Assert 'data root, users/ and parent sentinels intact' ((Test-Path "$data/sentinel.txt") -and (Test-Path "$data/users/sentinel.txt") -and (Test-Path "$tmp/sentinel.txt"))
        Assert 'subscriber profiles intact' ((Test-Path "$data/users/alice/profile.json") -and (Test-Path "$data/users/bob/profile.json"))
        if ($symlinkOk) { Assert 'folder behind a symbolic link intact' ((Test-Path "$tmp/outside/keep.txt") -and (Test-Path "$tmp/outside/profile.json")) }
        Assert 'no trigger file written' (-not (Get-ChildItem $data -Filter 'generate-*' -Force))
        Assert 'dashboard still lists the real subscribers only' ((Send-Raw 'GET' '/') -eq 200)

        '== Legitimate use still works'
        Assert 'subscriber page (name in another case)' ((Send-Raw 'GET' '/users/ALICE') -eq 200)
        Assert 'rename alice -> Alicia: 303' ((Send-Raw 'POST' '/users/alice/rename' 'new_name=Alicia') -eq 303)
        Assert 'folders moved (users/, archives/)' ((Test-Path "$data/users/alicia/profile.json") -and (Test-Path "$data/archives/alicia/2026-12-17.html") -and -not (Test-Path "$data/users/alice"))
        Assert 'delete bob: 303' ((Send-Raw 'POST' '/users/bob/delete') -eq 303)
        Assert 'bob deleted, nothing else' (-not (Test-Path "$data/users/bob") -and (Test-Path "$data/users/alicia/profile.json") -and (Test-Path "$data/sentinel.txt") -and (Test-Path "$data/users/sentinel.txt"))
        Assert 'creating a subscriber whose folder name would be empty: 400' ((Send-Raw 'POST' '/users' 'name=..&email=a%40example.com') -eq 400)
        Assert 'renaming to a name with no valid character: refused' ((Send-Raw 'POST' '/users/alicia/rename' 'new_name=..') -eq 303 -and (Test-Path "$data/users/alicia/profile.json"))
    }

    '== Scheduler: trigger files naming no real subscriber are ignored'
    $env:MOSAIC_DIR = $data
    $env:MOSAIC_LOG_FILE = "$tmp/newsletter.log"
    New-Item -ItemType Directory -Path "$data/users/carol" -Force | Out-Null
    @{ name = 'Carol' } | ConvertTo-Json | Set-Content "$data/users/carol/profile.json"
    . "$Repo/tools/Invoke-MosaicScheduler.ps1" -NoRun
    $script:Launched = [System.Collections.Generic.List[string]]::new()
    $script:JobLauncher = { param($Job) $script:Launched.Add("$($Job.user):$($Job.type)") }
    Set-Content "$data/generate-a" '..' -NoNewline
    Set-Content "$data/generate-b" '../outside' -NoNewline
    Set-Content "$data/generate-c" 'nobody' -NoNewline
    Set-Content "$data/generate-d" 'carol' -NoNewline
    Invoke-SchedulerTick -Now ([datetime]'2026-12-14T12:00:00')
    $q = Get-Content "$data/queue.json" -Raw | ConvertFrom-Json
    $users = @(@($q.queue) + @($q.running) | Where-Object { $_ } | ForEach-Object { $_.user })
    Assert 'only the real subscriber is queued' (($users -join ',') -eq 'carol') ($users -join ',')
    Assert 'refusals logged' ((Get-Content "$tmp/newsletter.log" -Raw) -match 'generate-a ignored')
    Assert 'trigger files consumed' (-not (Get-ChildItem $data -Filter 'generate-*'))

    '== Generators: -User accepts a folder name only'
    foreach ($script in 'Invoke-NewsletterGeneration.ps1', 'Invoke-DigestGeneration.ps1') {
        $out = & pwsh -NoProfile -File "$Repo/$script" -User '../outside' 2>&1 | Out-String
        Assert "$script -User '../outside' refused before running" ($LASTEXITCODE -ne 0 -and $out -match 'ValidatePattern|does not match') ($out.Trim() -split "`n" | Select-Object -First 2)
    }
    Assert 'no lock file created outside .locks/' (-not (Test-Path "$tmp/outside.lock") -and -not (Test-Path "$data/outside.lock"))
}
finally {
    if ($server -and -not $server.HasExited) { Stop-Process -Id $server.Id -Force -ErrorAction SilentlyContinue }
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
''
"RESULT: $script:Pass checks passed, $script:Fail failure(s)"
exit $(if ($script:Fail -gt 0) { 1 } else { 0 })
