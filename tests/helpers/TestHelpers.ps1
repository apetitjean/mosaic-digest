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
            . (Get-ScriptFunction 'Invoke-NewsletterGeneration.ps1' 'Select-TopVideos', 'Merge-DuplicateItems')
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
    #>
    param(
        [Parameter(Mandatory)][string]$DataDir,
        [Parameter(Mandatory)][int]$Port,
        [string]$Username = 'tester',
        [string]$Password = 'tester-password',
        [string]$LogFile = (Join-Path (Split-Path $DataDir -Parent) 'newsletter.log'),
        [int]$TimeoutSeconds = 30
    )
    $logDir = Split-Path $DataDir -Parent
    $env:MOSAIC_DATA_DIR = $DataDir
    $env:MOSAIC_LOG_FILE = $LogFile
    $env:UI_USERNAME = $Username
    $env:UI_PASSWORD = $Password
    $process = Start-Process (Get-PythonCommand) -ArgumentList '-m', 'uvicorn', 'main:app', '--host', '127.0.0.1', '--port', $Port `
        -WorkingDirectory (Join-Path (Get-RepoRoot) 'ui') -PassThru `
        -RedirectStandardOutput (Join-Path $logDir 'uvicorn.out') -RedirectStandardError (Join-Path $logDir 'uvicorn.err')
    $ui = [pscustomobject]@{
        Process = $process
        Port    = $Port
        BaseUrl = "http://127.0.0.1:$Port"
        Auth    = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${Username}:$Password"))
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
        $headBytes = [Text.Encoding]::ASCII.GetBytes($head.ToString())
        $stream.Write($headBytes, 0, $headBytes.Length)
        if ($bodyBytes.Length) { $stream.Write($bodyBytes, 0, $bodyBytes.Length) }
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
