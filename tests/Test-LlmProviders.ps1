#Requires -Version 7
<#
.SYNOPSIS
    Tests of the LLM providers (Invoke-LLMCall) and of the per-subscriber model choice
    (Get-ModelVariants), against a local fake server: no real LLM, no Internet.
.EXAMPLE
    pwsh ./tests/Test-LlmProviders.ps1
#>
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$script:Pass = 0; $script:Fail = 0
function Assert([string]$Label, $Cond, [string]$Detail = '') {
    if ($Cond) { $script:Pass++; "  ok    $Label" } else { $script:Fail++; "  FAIL  $Label $Detail" }
}
$errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile("$Repo/Invoke-NewsletterGeneration.ps1", [ref]$null, [ref]$errs)
Assert 'the main script is syntactically valid' (@($errs).Count -eq 0)
foreach ($name in 'Invoke-LLMCall', 'Get-ModelVariants') {
    $f = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
    Invoke-Expression $f.Extent.Text
}
. "$PSScriptRoot/helpers/MockLlmServer.ps1"
$port = 18000 + (Get-Random -Maximum 900)
$mock = Start-MockLlmServer -Port $port

try {
    '== Invoke-LLMCall: Ollama'
    $script:OllamaUrl = "$($mock.Url)/api/generate"
    $r = Invoke-LLMCall -Provider ollama -Model 'mock-model' -Prompt 'hi' -Temperature 0.2 -NumCtx 48000
    $req = Get-LastMockRequest $mock; $b = $req.Body | ConvertFrom-Json
    Assert 'answer returned' ($r -eq 'ollama-ok') "($r)"
    Assert 'native endpoint /api/generate' ($req.Path -eq '/api/generate')
    Assert 'num_ctx sent when set' ($b.options.num_ctx -eq 48000)
    Assert 'temperature sent' ($b.options.temperature -eq 0.2)
    $null = Invoke-LLMCall -Provider ollama -Model 'mock-model' -Prompt 'hi' -NumCtx 0 -Think $false
    $b = (Get-LastMockRequest $mock).Body | ConvertFrom-Json
    Assert 'num_ctx omitted when 0' (-not $b.options.PSObject.Properties['num_ctx'])
    Assert 'think:false sent' ($b.think -eq $false)

    '== Invoke-LLMCall: OpenAI-compatible'
    $script:OpenAIBaseUrl = "$($mock.Url)/v1"; $script:OpenAIApiKey = ''; $script:OpenAITimeoutSec = 30
    $r = Invoke-LLMCall -Provider openai -Model 'mock-model' -Prompt 'hello' -Temperature 0.3
    $req = Get-LastMockRequest $mock; $b = $req.Body | ConvertFrom-Json
    Assert 'answer returned' ($r -eq 'openai-ok') "($r)"
    Assert 'endpoint <base>/chat/completions' ($req.Path -eq '/v1/chat/completions')
    Assert 'chat message carries the prompt' ($b.messages[0].role -eq 'user' -and $b.messages[0].content -eq 'hello')
    Assert 'no Authorization header without a key' (-not $req.Auth)
    $script:OpenAIApiKey = 'sk-test-123'
    $null = Invoke-LLMCall -Provider openai -Model 'mock-model' -Prompt 'hello'
    Assert 'Bearer key sent when set' ((Get-LastMockRequest $mock).Auth -eq 'Bearer sk-test-123')
    $threw = $false; try { $null = Invoke-LLMCall -Provider openai -Model 'missing-model' -Prompt 'x' } catch { $threw = $true }
    Assert 'HTTP error is raised (retry logic catches it)' $threw

    '== Invoke-LLMCall: OpenRouter and unknown provider'
    $script:OpenRouterApiKey = ''
    $msg = ''; try { $null = Invoke-LLMCall -Provider openrouter -Model 'x/y' -Prompt 'x' } catch { $msg = "$_" }
    Assert 'OpenRouter without a key: clear error' ($msg -match 'OPENROUTER_API_KEY')
    $msg = ''; try { $null = Invoke-LLMCall -Provider 'nope' -Model 'x' -Prompt 'x' } catch { $msg = "$_" }
    Assert 'unknown provider: clear error' ($msg -match "Unknown LLM provider")
}
finally { Stop-MockLlmServer $mock }

'== Get-ModelVariants'
$script:OllamaModelScoring = 'g-score'; $script:OllamaModelResumes = 'g-sum'
$script:DefaultScoringProvider = 'ollama'; $script:DefaultResumesProvider = 'ollama'
function P([hashtable]$h) { [pscustomobject]$h }
$v = @(Get-ModelVariants -Profile (P @{ name = 'a' }))
Assert 'no override: one variant with the global models' ($v.Count -eq 1 -and $v[0].Name -eq 'default' -and $v[0].ScoringModel -eq 'g-score' -and $v[0].ResumesProvider -eq 'ollama')
$v = @(Get-ModelVariants -Profile (P @{ or_scoring_model = 'x/s'; or_enabled = $false }))
Assert 'override set but not enabled: global models' ($v.Count -eq 1 -and $v[0].ScoringModel -eq 'g-score')
$v = @(Get-ModelVariants -Profile (P @{ or_scoring_model = 'x/s'; or_enabled = $true }))
Assert 'enabled, no mode: replaces (one newsletter, OpenRouter)' ($v.Count -eq 1 -and $v[0].Name -eq 'default' -and $v[0].ScoringProvider -eq 'openrouter' -and $v[0].ScoringModel -eq 'x/s')
Assert 'summaries model defaults to the scoring one' ($v[0].ResumesModel -eq 'x/s')
$v = @(Get-ModelVariants -Profile (P @{ or_provider = 'openai'; or_scoring_model = 'qwen'; or_resumes_model = 'qwen-small'; or_enabled = $true; or_mode = 'replace' }))
Assert 'OpenAI-compatible override' ($v.Count -eq 1 -and $v[0].ScoringProvider -eq 'openai' -and $v[0].ResumesProvider -eq 'openai' -and $v[0].ResumesModel -eq 'qwen-small')
$v = @(Get-ModelVariants -Profile (P @{ or_provider = 'openai'; or_scoring_model = 'qwen'; or_enabled = $true; or_mode = 'compare' }))
Assert 'compare: two newsletters (override + global)' ($v.Count -eq 2 -and $v[0].Name -eq 'openai' -and $v[1].Name -eq 'local' -and $v[1].ScoringModel -eq 'g-score')
$v = @(Get-ModelVariants -Profile (P @{ or_provider = 'evil'; or_scoring_model = 'm'; or_enabled = $true }))
Assert 'unknown override provider falls back to OpenRouter' ($v[0].ScoringProvider -eq 'openrouter')
$v = @(Get-ModelVariants -Profile (P @{ model_scoring = 'mine' }))
Assert 'per-profile local model still honoured' ($v[0].ScoringModel -eq 'mine' -and $v[0].ResumesModel -eq 'g-sum')
''
"RESULT: $script:Pass checks passed, $script:Fail failure(s)"
exit $(if ($script:Fail -gt 0) { 1 } else { 0 })
