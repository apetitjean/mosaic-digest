#Requires -Version 7
<#
.SYNOPSIS
    Fake LLM server for the tests (dot-source it): answers like Ollama (/api/tags, /api/generate, /api/pull)
    and like an OpenAI-compatible API (/v1/models, /v1/chat/completions), and records each request.
    $mock.Routes[<path>] = <JSON or XML> adds an answer at run time, also in place of a built-in one (a value starting with "<" is sent as XML); a value "!<code>" answers that HTTP status; $mock.Routes["!response_format"] = "1" makes /v1/chat/completions refuse response_format with a 400.
.EXAMPLE
    . ./tests/helpers/MockLlmServer.ps1
    $mock = Start-MockLlmServer -Port 18434
    ... $mock.Requests (path, authorization header, body) ...
    Stop-MockLlmServer $mock
#>
function Start-MockLlmServer([int]$Port = 18434) {
    $requests = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
    $routes = [System.Collections.Concurrent.ConcurrentDictionary[string, string]]::new()
    $listener = [System.Net.HttpListener]::new()
    $listener.Prefixes.Add("http://127.0.0.1:$Port/")
    $listener.Start()
    $ps = [powershell]::Create()
    $null = $ps.AddScript({
        param($listener, $requests, $routes)
        while ($listener.IsListening) {
            try { $ctx = $listener.GetContext() } catch { break }
            $req  = $ctx.Request
            $body = [System.IO.StreamReader]::new($req.InputStream).ReadToEnd()
            $requests.Enqueue([pscustomobject]@{ Path = $req.Url.AbsolutePath; Query = $req.Url.Query; Auth = $req.Headers['Authorization']; UserAgent = $req.UserAgent; Body = $body })
            $status = 200
            $answer = $null
            # A route set at run time wins over the built-in answers (the reference newsletter sets /api/generate)
            # Routes["!response_format"] set: a server that refuses response_format (HTTP 400), as some OpenAI-compatible ones do
            $json = if ($routes.ContainsKey('!response_format') -and $body -match '"response_format"') { $status = 400; '{"error":{"message":"response_format is not supported"}}' }
            elseif ($routes.TryGetValue($req.Url.AbsolutePath, [ref]$answer)) {
                if ($answer.StartsWith('!')) { $status = [int]$answer.Substring(1); '{"message":"error"}' } else { $answer }
            } else { switch ($req.Url.AbsolutePath) {
                '/api/tags'            { '{"models":[{"name":"mock-model:latest","size":4600000000},{"name":"other:7b"}]}' }
                '/api/generate'        { '{"response":"ollama-ok","done":true}' }
                '/api/show'            { if ($body -match 'ctx-model') { '{"parameters":"num_ctx 48000\ntemperature 1"}' } else { '{"parameters":"temperature 1"}' } }
                '/v2/library/gemma4/manifests/e2b' { '{"config":{"size":500},"layers":[{"size":1000},{"size":500}]}' }
                '/api/pull'            {
                    if ($body -match 'no-such-model') { '{"error":"pull model manifest: file does not exist"}' }
                    elseif ($body -match 'full-disk') { "{`"status`":`"pulling manifest`"}`n{`"error`":`"write /root/.ollama/models/blobs/sha256-1234-partial: no space left on device`"}" }
                    else { "{`"status`":`"pulling manifest`"}`n{`"status`":`"pulling 1234`",`"digest`":`"sha256:1234`",`"total`":2000,`"completed`":2000}`n{`"status`":`"success`"}" }
                }
                '/v1/models'           { '{"object":"list","data":[{"id":"mock-model"},{"id":"mock-large"}]}' }
                '/v1/chat/completions' {
                    if ($body -match '"model"\s*:\s*"missing-model"') { $status = 404; '{"error":{"message":"model missing-model not found"}}' }
                    else { '{"choices":[{"index":0,"message":{"role":"assistant","content":"openai-ok"}}]}' }
                }
                default                { $status = 404; '{"error":"not found"}' }
            } }
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
            $ctx.Response.StatusCode = $status
            $ctx.Response.ContentType = if ($json.StartsWith('<')) { 'application/rss+xml; charset=utf-8' } else { 'application/json' }
            $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
            $ctx.Response.Close()
        }
    }).AddArgument($listener).AddArgument($requests).AddArgument($routes)
    $handle = $ps.BeginInvoke()
    [pscustomobject]@{ Listener = $listener; PowerShell = $ps; Handle = $handle; Requests = $requests; Routes = $routes; Url = "http://127.0.0.1:$Port" }
}

function Stop-MockLlmServer($Mock) {
    if (-not $Mock) { return }
    try { $Mock.Listener.Stop(); $Mock.Listener.Close() } catch { }
    try { $Mock.PowerShell.Stop(); $Mock.PowerShell.Dispose() } catch { }
}

function Get-LastMockRequest($Mock) {
    $all = $Mock.Requests.ToArray()
    if ($all.Count) { $all[-1] } else { $null }
}
