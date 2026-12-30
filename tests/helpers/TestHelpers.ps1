#Requires -Version 7.4
<#
.SYNOPSIS
    Shared helpers of the Pester tests. Every *.Tests.ps1 file dot-sources this file, in BeforeAll
    (and in BeforeDiscovery when a -Skip condition needs it):
        BeforeAll { . "$PSScriptRoot/../helpers/TestHelpers.ps1" }
.DESCRIPTION
    - Get-RepoRoot, Get-ScriptFunction: load functions of a Mosaic script without running the script
    - Test-UiRequirement, Test-UiRequired: can the web interface run here, must it (CI)
    - Start-MosaicUi, Stop-MosaicUi: the real server (uvicorn) on a temporary data folder
    - Invoke-MosaicUi: an HTTP request to the interface that never follows redirects (status, Location, cookies, content)
    - Send-RawHttp: an HTTP request sent byte for byte over a socket (paths are never normalised)
    - Start-MockLlmServer, Stop-MockLlmServer, Get-LastMockRequest: fake LLM server (MockLlmServer.ps1)
#>

. "$PSScriptRoot/MockLlmServer.ps1"

function Get-RepoRoot {
    (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
}

function Get-ScriptFunction {
    <#
    .SYNOPSIS
        Returns a script block that defines the named functions of a Mosaic script, taken from its
        syntax tree: the script itself never runs. Dot-source the result where the functions are needed:
            . (Get-ScriptFunction 'Invoke-DigestGeneration.ps1' 'Select-DigestContent', 'Get-YoutubeVideoId')
        Functions of lib/ (functions only) are loaded by dot-sourcing their file: . "$(Get-RepoRoot)/lib/Mosaic.Feeds.ps1"
    #>
    param(
        [Parameter(Mandatory)][string]$Path,     # relative to the repository root, or absolute
        [Parameter(Mandatory)][string[]]$Name
    )
    $file = if ([System.IO.Path]::IsPathRooted($Path)) { $Path } else { Join-Path (Get-RepoRoot) $Path }
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$errors)
    if (@($errors).Count) { throw "$Path has syntax errors: $($errors[0].Message)" }
    $parts = foreach ($n in $Name) {
        $f = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $n }, $true)
        if (-not $f) { throw "Function '$n' not found in $Path" }
        $f.Extent.Text
    }
    [scriptblock]::Create($parts -join "`n`n")
}

function Get-PythonCommand {
    if ($env:PYTHON) { $env:PYTHON } else { 'python3' }
}

function Test-UiRequirement {
    <# True when Python has the web interface requirements (pip install -r ui/requirements.txt). #>
    $python = Get-PythonCommand
    if (-not (Get-Command $python -ErrorAction SilentlyContinue)) { return $false }
    & $python -c "import fastapi, uvicorn, jinja2, multipart, feedparser, httpx" 2>$null
    $LASTEXITCODE -eq 0
}

function Test-UiRequired {
    <# True when the interface tests must run, never be skipped: tests/Invoke-Tests.ps1 -RequireUi (CI). #>
    $env:MOSAIC_TEST_REQUIRE_UI -eq '1'
}

function Start-MosaicUi {
    <#
    .SYNOPSIS
        Starts the real web interface (uvicorn) on a data folder and waits until it answers.
        The server log goes next to the data folder (uvicorn.out / uvicorn.err), not inside it.
        The variables are given to the server process only: the environment of the test session is never changed.
        An empty -Username starts it without account (first run). -Environment adds variables or, with $null, removes them.
    #>
    param(
        [Parameter(Mandatory)][string]$DataDir,
        [Parameter(Mandatory)][int]$Port,
        [string]$Username = 'tester',
        [string]$Password = 'tester-password',
        [string]$LogFile = (Join-Path (Split-Path $DataDir -Parent) 'newsletter.log'),
        [hashtable]$Environment = @{},
        [int]$TimeoutSeconds = 30
    )
    $logDir = Split-Path $DataDir -Parent
    # Variables that change the behaviour of the interface are cleared unless given
    $vars = @{
        MOSAIC_DATA_DIR = $DataDir; MOSAIC_LOG_FILE = $LogFile
        UI_USERNAME = $null; UI_PASSWORD = $null; UI_PASSWORD_HASH = $null; UI_PASSWORD_FILE = $null
        UI_LANGUAGE = $null; FIRST_RUN_WINDOW_MINUTES = $null
        # No request to GitHub from the tests: the new release check (#9) is off unless a test turns it on
        UPDATE_CHECK = 'false'; UPDATE_CHECK_URL = $null
        # Nor for the feed catalogue (#8): nothing answers at this address
        FEED_CATALOG_URL = 'http://127.0.0.1:9/kite_feeds.json'
    }
    if ($Username) { $vars.UI_USERNAME = $Username; $vars.UI_PASSWORD = $Password }
    foreach ($k in $Environment.Keys) { $vars[$k] = $Environment[$k] }
    $process = Start-Process (Get-PythonCommand) -ArgumentList '-m', 'uvicorn', 'main:app', '--host', '127.0.0.1', '--port', $Port `
        -WorkingDirectory (Join-Path (Get-RepoRoot) 'ui') -PassThru -Environment $vars `
        -RedirectStandardOutput (Join-Path $logDir 'uvicorn.out') -RedirectStandardError (Join-Path $logDir 'uvicorn.err')
    $ui = [pscustomobject]@{
        Process = $process
        Port    = $Port
        BaseUrl = "http://127.0.0.1:$Port"
        Auth    = if ($Username) { 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${Username}:$Password")) } else { '' }
        LogDir  = $logDir
    }
    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([datetime]::UtcNow -lt $deadline) {
        if ($process.HasExited) { break }
        try { $null = Send-RawHttp -Port $Port -Method GET -Path '/'; return $ui } catch { Start-Sleep -Milliseconds 300 }
    }
    Stop-MosaicUi $ui
    $err = Get-Content (Join-Path $logDir 'uvicorn.err') -Raw -ErrorAction SilentlyContinue
    throw "The web interface did not start on port ${Port}: $err"
}

function Get-BasicAuth([string]$User, [string]$Password) {
    'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${User}:$Password"))
}

function Invoke-MosaicUi {
    <#
    .SYNOPSIS
        Sends one request to the interface and never follows a redirect. Returns StatusCode, Location,
        SetCookie, Headers (response and content headers, lower-case names) and Content (UTF-8 text).
        -Form: a hashtable, or a list of pairs @(@('name', 'value'), …) when a field repeats (checkboxes);
        an empty list sends an empty form. -Auth: the Authorization value, the server's account by default, '' for none.
        -Lang: sends the mosaic_lang cookie.
        -Json: an object sent as a JSON body (the routes of the page scripts).
    #>
    param(
        [Parameter(Mandatory)]$Ui,
        [string]$Method = 'GET',
        [Parameter(Mandatory)][string]$Path,
        $Form,
        [hashtable]$Headers = @{},
        $Auth = $null,
        [string]$Lang = '',
        $Json
    )
    $handler = [System.Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false; $handler.UseCookies = $false
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [timespan]::FromSeconds(30)
    try {
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), "$($Ui.BaseUrl)$Path")
        $authValue = if ($null -eq $Auth) { $Ui.Auth } else { $Auth }
        if ($authValue) { $req.Headers.TryAddWithoutValidation('Authorization', $authValue) | Out-Null }
        if ($Lang) { $req.Headers.TryAddWithoutValidation('Cookie', "mosaic_lang=$Lang") | Out-Null }
        foreach ($k in $Headers.Keys) { $req.Headers.TryAddWithoutValidation($k, [string]$Headers[$k]) | Out-Null }
        if ($PSBoundParameters.ContainsKey('Form')) {
            $pairs = [System.Collections.Generic.List[System.Collections.Generic.KeyValuePair[string, string]]]::new()
            if ($Form -is [System.Collections.IDictionary]) {
                foreach ($k in $Form.Keys) { $pairs.Add([System.Collections.Generic.KeyValuePair[string, string]]::new($k, $Form[$k])) }
            } else {
                foreach ($kv in @($Form)) { $pairs.Add([System.Collections.Generic.KeyValuePair[string, string]]::new($kv[0], $kv[1])) }
            }
            $req.Content = [System.Net.Http.FormUrlEncodedContent]::new($pairs)
        }
        if ($PSBoundParameters.ContainsKey('Json')) {
            $req.Content = [System.Net.Http.StringContent]::new(($Json | ConvertTo-Json -Depth 5 -Compress), [Text.Encoding]::UTF8, 'application/json')
        }
        $resp = $client.SendAsync($req).GetAwaiter().GetResult()
        $hdrs = @{}
        foreach ($h in @($resp.Headers) + @($resp.Content.Headers)) { $hdrs[$h.Key.ToLowerInvariant()] = $h.Value -join ', ' }
        [pscustomobject]@{
            StatusCode = [int]$resp.StatusCode
            Location   = if ($resp.Headers.Location) { $resp.Headers.Location.OriginalString } else { '' }
            SetCookie  = (($resp.Headers | Where-Object Key -eq 'Set-Cookie').Value -join '; ')
            Headers    = $hdrs
            Content    = [Text.Encoding]::UTF8.GetString($resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult())
        }
    } finally { $client.Dispose() }
}
function Stop-MosaicUi($Ui) {
    if ($Ui -and $Ui.Process -and -not $Ui.Process.HasExited) {
        Stop-Process -Id $Ui.Process.Id -Force -ErrorAction SilentlyContinue
        $Ui.Process.WaitForExit(5000) | Out-Null
    }
}

function Send-RawHttp {
    <#
    .SYNOPSIS
        Sends one HTTP/1.1 request over a socket, the path byte for byte (an HTTP client library
        could decode or normalise segments such as %2E%2E), and returns StatusCode, Headers (lower-case
        names) and Body, as received (a chunked body is not decoded).
        A POST body is sent as application/x-www-form-urlencoded.
    #>
    param(
        [Parameter(Mandatory)][int]$Port,
        [ValidateSet('GET', 'POST')][string]$Method = 'GET',
        [Parameter(Mandatory)][string]$Path,
        [string]$Body = '',
        [string]$Authorization = '',
        [hashtable]$Headers = @{},
        [int]$TimeoutMilliseconds = 20000
    )
    $tcp = [System.Net.Sockets.TcpClient]::new('127.0.0.1', $Port)
    try {
        $stream = $tcp.GetStream()
        $stream.ReadTimeout = $TimeoutMilliseconds
        $bodyBytes = [Text.Encoding]::UTF8.GetBytes($Body)
        $head = [System.Text.StringBuilder]::new()
        [void]$head.Append("$Method $Path HTTP/1.1`r`nHost: 127.0.0.1:$Port`r`nConnection: close`r`n")
        if ($Authorization) { [void]$head.Append("Authorization: $Authorization`r`n") }
        foreach ($k in $Headers.Keys) { [void]$head.Append("${k}: $($Headers[$k])`r`n") }
        if ($Method -eq 'POST') {
            [void]$head.Append("Content-Type: application/x-www-form-urlencoded`r`nContent-Length: $($bodyBytes.Length)`r`n")
        }
        [void]$head.Append("`r`n")
        # Head and body in one write: when the server answers (and closes) as soon as it has read the head,
        # a body still in flight reached a closed socket and the reply was lost in a reset (random CI failure)
        $headBytes = [Text.Encoding]::ASCII.GetBytes($head.ToString())
        $request = [byte[]]::new($headBytes.Length + $bodyBytes.Length)
        [Array]::Copy($headBytes, 0, $request, 0, $headBytes.Length)
        [Array]::Copy($bodyBytes, 0, $request, $headBytes.Length, $bodyBytes.Length)
        $stream.Write($request, 0, $request.Length)
        $stream.Flush()
        $reader = [System.IO.StreamReader]::new($stream, [Text.Encoding]::UTF8)
        $all = $reader.ReadToEnd()
    } finally { $tcp.Dispose() }
    $split = $all.IndexOf("`r`n`r`n")
    $headText = if ($split -ge 0) { $all.Substring(0, $split) } else { $all }
    $lines = $headText -split "`r`n"
    $status = if ($lines[0] -match '^HTTP/1\.[01] (\d{3})') { [int]$Matches[1] } else { 0 }
    $hdrs = @{}
    foreach ($l in $lines | Select-Object -Skip 1) {
        $i = $l.IndexOf(':')
        if ($i -gt 0) { $hdrs[$l.Substring(0, $i).Trim().ToLowerInvariant()] = $l.Substring($i + 1).Trim() }
    }
    [pscustomobject]@{
        StatusCode = $status
        Headers    = $hdrs
        Body       = if ($split -ge 0) { $all.Substring($split + 4) } else { '' }
    }
}

# State database of a Mosaic folder (issue #22), read and written by the tests through ui/state_db.py, the same
# code as the interface and the worker. Returns the result of the command (an object, a list or $null).
function Invoke-TestStateDb {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Command, [hashtable]$Data = @{})
    $json = ConvertTo-Json -InputObject $Data -Depth 20 -Compress -EscapeHandling EscapeNonAscii
    $text = ($json | & python3 (Join-Path (Get-RepoRoot) 'ui/state_db.py') --root $Root $Command 2>&1) -join "`n"
    $answer = $text | ConvertFrom-Json -Depth 50
    if (-not $answer.ok) { throw "state_db $Command failed: $($answer.error)" }
    return , $answer.result
}

# Articles remembered for a subscriber folder (users/<n>), as a list of URLs
function Get-TestSeenUrl([string]$UserPath) {
    @(Invoke-TestStateDb -Root (Split-Path (Split-Path $UserPath -Parent) -Parent) -Command 'seen-get' -Data @{ user = (Split-Path $UserPath -Leaf) } |
        ForEach-Object { $_ })
}

# Delivery statuses of an archive folder (archives/<n>): { "2026-12-21": "sent", ... }
function Get-TestDeliveryStatus([string]$ArchiveDir) {
    Invoke-TestStateDb -Root (Split-Path (Split-Path $ArchiveDir -Parent) -Parent) -Command 'delivery-get' -Data @{ folder = (Split-Path $ArchiveDir -Leaf) }
}
