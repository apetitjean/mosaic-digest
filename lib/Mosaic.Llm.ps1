<#
.SYNOPSIS
    Mosaic LLM access, shared by the daily newsletter and the Sunday digest: model settings read from
    .env, the call to Ollama / an OpenAI-compatible server / OpenRouter, and the model variants of a reader.
.NOTES
    Dot-source this file, then call Import-LlmSetting -Config $cfg. The settings live in the script
    scope of the caller ($script:OllamaUrl, $script:OllamaModelSummary…), where the functions read them.
#>

# Whole number of .env kept within its limits; empty or unreadable = the default
function ConvertTo-BoundedInt([string]$Value, [int]$Default, [int]$Min, [int]$Max) {
    if ($Value -notmatch '^\s*\d{1,9}\s*$') { return $Default }
    return [Math]::Min($Max, [Math]::Max($Min, [int]$Value))
}

# Items per scoring call and new attempts of each pass (issue #50); same defaults and limits in ui/config.py (LLM_CALL_LIMITS)
$script:ScoringBatchSize = 40
$script:ScoringRetries   = 1
$script:SummaryRetries   = 2
$script:HighlightRetries = 1

# Reads the model settings of .env into the script scope of the caller
function Import-LlmSetting {
    param([hashtable]$Config)
    $cfg = $Config
    $script:OllamaUrlBase = if ($cfg["OLLAMA_URL"]) { $cfg["OLLAMA_URL"].TrimEnd("/") } else { "http://localhost:11434" }
    $script:OllamaUrl     = "$($script:OllamaUrlBase)/api/generate"
    $script:OllamaModelScoring = if ($cfg['OLLAMA_MODEL_SCORING']) { $cfg['OLLAMA_MODEL_SCORING'] } else { "gemma4:e4b" }
    $script:OllamaModelSummary = if ($cfg["OLLAMA_MODEL_SUMMARIES"]) { $cfg["OLLAMA_MODEL_SUMMARIES"] } else { "gemma4:e2b" }
    # Context window sent with each Ollama call (num_ctx). 0 = use the model's own setting (e.g. from a Modelfile).
    # Ollama's default context is far too short for a full article list: the prompt would be truncated.
    $script:OllamaNumCtxScoring = if ($null -ne $cfg['OLLAMA_NUM_CTX_SCORING'] -and $cfg['OLLAMA_NUM_CTX_SCORING'] -ne '') { [int]$cfg['OLLAMA_NUM_CTX_SCORING'] } else { 48000 }
    $script:OllamaNumCtxSummary = if ($null -ne $cfg['OLLAMA_NUM_CTX_SUMMARIES'] -and $cfg['OLLAMA_NUM_CTX_SUMMARIES'] -ne '') { [int]$cfg['OLLAMA_NUM_CTX_SUMMARIES'] } else { 20480 }
    # CPU threads Ollama uses per call (num_thread); 0 = Ollama's choice (about the number of physical cores)
    $script:OllamaNumThread = if ($cfg['OLLAMA_NUM_THREAD'] -match '^\d+$') { [int]$cfg['OLLAMA_NUM_THREAD'] } else { 0 }
    # Draft model shipped inside some models (gemma4:e4b, gemma4:e2b…) to write faster: it does on a graphics card,
    # but slows a processor down. auto = turned off when Ollama runs the model without a graphics card.
    $draft = ConvertTo-OptionalBool "$($cfg['OLLAMA_DRAFT'])".Trim()
    $script:OllamaDraft = if ($null -eq $draft) { 'auto' } elseif ($draft) { 'on' } else { 'off' }
    $script:DraftOffCache = @{}
    # Model reasoning per pass: "false" disables it (much faster generation), "true" enables it;
    # missing or any other value = the model's default behaviour (no `think` parameter sent to Ollama).
    # A model without reasoning scores about 2 points lower: SCORE_OFFSET (+2, read by the newsletter) shifts the scores once.
    $script:OllamaThinkSummary = ConvertTo-OptionalBool $cfg["OLLAMA_THINK_SUMMARIES"]
    $script:OllamaThinkScoring = ConvertTo-OptionalBool $cfg["OLLAMA_THINK_SCORING"]
    # OpenRouter — required when provider=openrouter in the global or per-user settings
    $script:OpenRouterApiKey = if ($cfg["OPENROUTER_API_KEY"]) { $cfg["OPENROUTER_API_KEY"] } else { "" }
    $script:OpenRouterUrl    = "https://openrouter.ai/api/v1"
    # Any OpenAI-compatible server (provider "openai"): LM Studio, llama.cpp, vLLM, LocalAI, Ollama's /v1,
    # or a cloud API (OpenAI, Mistral, Groq…). The key is optional for local servers.
    $script:OpenAIBaseUrl    = if ($cfg["OPENAI_BASE_URL"]) { $cfg["OPENAI_BASE_URL"].TrimEnd("/") } else { "https://api.openai.com/v1" }
    $script:OpenAIApiKey     = if ($cfg["OPENAI_API_KEY"]) { $cfg["OPENAI_API_KEY"] } else { "" }
    $script:OpenAITimeoutSec = if ($cfg["OPENAI_TIMEOUT_SEC"]) { [int]$cfg["OPENAI_TIMEOUT_SEC"] } else { 1800 }
    $script:DefaultScoringProvider = if ($cfg["DEFAULT_SCORING_PROVIDER"]) { $cfg["DEFAULT_SCORING_PROVIDER"] } else { "ollama" }
    $script:DefaultSummaryProvider = if ($cfg["DEFAULT_SUMMARIES_PROVIDER"]) { $cfg["DEFAULT_SUMMARIES_PROVIDER"] } else { "ollama" }
    # Scoring answers constrained by a JSON schema (issue #28): Ollama "format", response_format elsewhere. "false" turns it off.
    $script:ScoringStructuredOutput = -not ([string]$cfg['SCORING_STRUCTURED_OUTPUT'] -match '^\s*(false|0|no|off)\s*$')
    # Items per scoring call: 0 = the whole list in one call, else 10 to 200 (issue #50)
    $script:ScoringBatchSize = if ("$($cfg['SCORING_BATCH_SIZE'])".Trim() -match '^0+$') { 0 } else { ConvertTo-BoundedInt $cfg['SCORING_BATCH_SIZE'] 40 10 200 }
    # New attempts at most, per batch (scoring, summaries) or per newsletter (highlights): 0 to 3
    $script:ScoringRetries   = ConvertTo-BoundedInt $cfg['SCORING_RETRIES'] 1 0 3
    $script:SummaryRetries   = ConvertTo-BoundedInt $cfg['SUMMARY_RETRIES'] 2 0 3
    $script:HighlightRetries = ConvertTo-BoundedInt $cfg['HIGHLIGHTS_RETRIES'] 1 0 3
}

# Servers that refused response_format during this run (issue #28): not asked again
$script:StructuredOutputRefused = @{}

# "true" / "false" → $true / $false; anything else → $null (setting left to the model)
function ConvertTo-OptionalBool([string]$Value) {
    if ($Value -ieq 'true')  { return $true }
    if ($Value -ieq 'false') { return $false }
    return $null
}

# Per-user settings (profile.json) override the global settings (.env); when absent, the global behaviour applies.
#   think_scoring / think_summaries: $true/$false (highlights follow think_summaries: same model)
function Get-EffectiveThink {
    param($Profile, [string]$Field, $GlobalValue)
    if ($Profile -and $Profile.PSObject.Properties[$Field] -and $Profile.$Field -is [bool]) { return [bool]$Profile.$Field }
    return $GlobalValue
}

# Provider, model, reasoning and context window of one pass of a reader: Scoring, or Summary (also used by
# the highlights and the Sunday editorial). Variant: one entry of Get-ModelVariant (comparison newsletters);
# without it, the reader's main variant. Reasoning and context window go to Ollama only ($null and 0 otherwise).
function Resolve-PassModel {
    param($Profile, [ValidateSet('Scoring', 'Summary')][string]$Pass, $Variant = $null)
    if (-not $Profile) { $Profile = [pscustomobject]@{} }
    if (-not $Variant) {
        $variants = @(Get-ModelVariant -Profile $Profile)
        $Variant = $variants | Where-Object { $_.Name -eq 'default' } | Select-Object -First 1
        if (-not $Variant) { $Variant = $variants[0] }
    }
    if ($Pass -eq 'Scoring') {
        $provider = $Variant.ScoringProvider; $model = $Variant.ScoringModel
        $think = Get-EffectiveThink $Profile 'think_scoring' $script:OllamaThinkScoring; $numCtx = [int]$script:OllamaNumCtxScoring
    } else {
        $provider = $Variant.SummaryProvider; $model = $Variant.SummaryModel
        $think = Get-EffectiveThink $Profile 'think_summaries' $script:OllamaThinkSummary; $numCtx = [int]$script:OllamaNumCtxSummary
    }
    if ($provider -ne 'ollama') { $think = $null; $numCtx = 0 }
    [PSCustomObject]@{ Provider = $provider; Model = $model; Think = $think; NumCtx = $numCtx }
}

# Statistics of the LLM calls of the run (issue #29). $script:LlmPass names the pass the calls belong to
# (scoring, summaries, highlights), set by the generator before each pass.
$script:LlmCallLog = [System.Collections.Generic.List[object]]::new()
$script:LlmPass = ''

function Add-LlmCallStat {
    param([string]$Provider, [string]$Model, [double]$Temperature, [double]$Seconds, [bool]$Ok,
          $TokensIn = $null, $TokensOut = $null, [double]$GenSeconds = 0, [double]$PromptSeconds = 0, [double]$LoadSeconds = 0,
          $ThinkingChars = $null, $Loaded = $null, $CpuTemp = $null, $ThrottledMs = $null)
    if ($null -eq $script:LlmCallLog) { $script:LlmCallLog = [System.Collections.Generic.List[object]]::new() }
    $script:LlmCallLog.Add([pscustomobject]@{
        Pass = [string]$script:LlmPass; Provider = $Provider; Model = $Model; Temperature = $Temperature
        Seconds = $Seconds; Ok = $Ok
        TokensIn = $(if ($null -ne $TokensIn) { [int]$TokensIn } else { $null })
        TokensOut = $(if ($null -ne $TokensOut) { [int]$TokensOut } else { $null })
        GenSeconds = $GenSeconds; PromptSeconds = $PromptSeconds; LoadSeconds = $LoadSeconds
        ThinkingChars = $ThinkingChars; Loaded = $Loaded; CpuTemp = $CpuTemp; ThrottledMs = $ThrottledMs
    })
}

# Temperature of the processor and time it spent slowed down by heat since the boot, on the machine that runs the
# worker (Linux only; $null when the system does not say). It tells something about Ollama only when Ollama runs on
# the same physical machine. $SysRoot: another root for the tests.
function Get-CpuHeat {
    param([string]$SysRoot = '/sys')
    $temp = $null; $throttled = $null
    try {
        foreach ($zone in [System.IO.Directory]::GetDirectories("$SysRoot/class/thermal", 'thermal_zone*')) {
            $type = [System.IO.File]::ReadAllText("$zone/type").Trim()
            if ($type -notmatch 'x86_pkg_temp|cpu|soc|k10temp') { continue }
            $value = [math]::Round([double][System.IO.File]::ReadAllText("$zone/temp").Trim() / 1000)
            if ($null -eq $temp -or $value -gt $temp) { $temp = $value }
        }
    } catch { }
    try {
        foreach ($cpu in [System.IO.Directory]::GetDirectories("$SysRoot/devices/system/cpu", 'cpu*')) {
            $f = "$cpu/thermal_throttle/package_throttle_total_time_ms"
            if (-not [System.IO.File]::Exists($f)) { continue }
            $value = [long][System.IO.File]::ReadAllText($f).Trim()
            if ($null -eq $throttled -or $value -gt $throttled) { $throttled = $value }
        }
    } catch { }
    [pscustomobject]@{ Temperature = $temp; ThrottledMs = $throttled }
}

# What Ollama really loaded for a model, asked right after a call while it is still in memory (/api/ps): memory
# used, share on the graphics card, context window in force. Only for the passes of a newsletter, unless -Always; never throws.
function Get-OllamaLoadedModel {
    param([string]$Model, [switch]$Always)
    if (-not $Always -and -not $script:LlmPass) { return $null }
    try {
        $r = Invoke-RestMethod -Uri ($script:OllamaUrl -replace '/api/.*$', '/api/ps') -TimeoutSec 5
        $names = @($Model, "${Model}:latest")
        $m = @($r.models | Where-Object { $_ -and ($_.name -in $names -or $_.model -in $names) }) | Select-Object -First 1
        if (-not $m) { return $null }
        return [pscustomobject]@{
            MemoryGB = [math]::Round([double]$m.size / 1e9, 1)
            GpuPercent = $(if ([double]$m.size -gt 0) { [int][math]::Round(100 * [double]$m.size_vram / [double]$m.size) } else { 0 })
            ContextLength = [int]$m.context_length
        }
    } catch { return $null }
}

# True when the draft model of this model must be turned off (OLLAMA_DRAFT). In auto, the model is loaded without its
# draft model, with the options of the call to come (so the call does not load it again), then /api/ps tells whether it
# uses a graphics card. Asked once per model and per run; any problem leaves the model as it is. Never throws.
function Test-DraftModelOff {
    param([string]$Model, [System.Collections.IDictionary]$Options)
    if ($script:OllamaDraft -eq 'off') { return $true }
    if ($script:OllamaDraft -ne 'auto') { return $false }
    if ($script:DraftOffCache.ContainsKey($Model)) { return $script:DraftOffCache[$Model] }
    $off = $false
    try {
        $info = Invoke-OllamaRequest -Path '/api/show' -Payload @{ model = $Model } -TimeoutSec 10
        $hasDraft = if ("$($info.parameters)" -match '(?m)^\s*draft_num_predict\s+(-?\d+)') { [int]$Matches[1] -ne 0 }
                    else { "$($info.modelfile)" -match '(?m)^\s*DRAFT\s' }
        if ($hasDraft) {
            $load = [ordered]@{ draft_num_predict = 0 }
            foreach ($k in $Options.Keys) { $load[$k] = $Options[$k] }
            $null = Invoke-OllamaRequest -Path '/api/generate' -Payload @{ model = $Model; stream = $false; options = $load } -TimeoutSec 600
            $loaded = Get-OllamaLoadedModel -Model $Model -Always
            $off = $null -ne $loaded -and $loaded.GpuPercent -eq 0
            if ($off) { Write-Log "${Model}: no graphics card, its draft model is turned off (faster on a processor)" }
        }
    } catch { Write-Log "Draft model of $Model not checked: $_" -Level 'DEBUG' }
    $script:DraftOffCache[$Model] = $off
    return $off
}

function Invoke-OllamaRequest {
    param([string]$Path, [System.Collections.IDictionary]$Payload, [int]$TimeoutSec)
    Invoke-RestMethod -Uri ($script:OllamaUrl -replace '/api/.*$', $Path) -Method POST -TimeoutSec $TimeoutSec `
        -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes(($Payload | ConvertTo-Json -Depth 5)))
}

# Frees the memory of the scoring model before the summaries: Ollama keeps a model for 5 minutes after its last call,
# so both would be in memory together. Nothing to do when the two passes share a model. Never throws.
function Clear-ScoringModel {
    param($Scoring, $Summary)   # Resolve-PassModel of each pass
    if ($Scoring.Provider -ne 'ollama' -or $Summary.Provider -ne 'ollama') { return }
    if (($Scoring.Model -replace ':latest$') -eq ($Summary.Model -replace ':latest$')) { return }
    try { $null = Invoke-OllamaRequest -Path '/api/generate' -Payload @{ model = $Scoring.Model; stream = $false; keep_alive = 0 } -TimeoutSec 60 }
    catch { Write-Log "Scoring model not unloaded before the summaries: $_" -Level 'DEBUG' }
}

# One LLM call, whatever the provider
function Invoke-LLMCall {
    param(
        [string]$Provider    = 'ollama',
        [string]$Model,
        [string]$Prompt,
        [double]$Temperature = 0.3,
        [object]$Think = $null,  # $false/$true: reasoning off/on (Ollama); $null: model default
        [int]$NumCtx = 0,        # Ollama context window; 0 = model setting
        [int]$TimeoutSec = 0,    # 0 = no limit for Ollama, the provider's own limit otherwise
        $JsonSchema = $null      # JSON schema the answer must follow (issue #28): Ollama "format", response_format elsewhere
    )
    # Statistics of every call (issue #29): counts and times only, for the run history
    $swCall = [System.Diagnostics.Stopwatch]::StartNew()
    $heatBefore = Get-CpuHeat
    try {
        if ($Provider -eq 'ollama') {
            $payload = [ordered]@{
                model   = $Model
                prompt  = $Prompt
                stream  = $false
                options = [ordered]@{ temperature = $Temperature; num_predict = -1 }
            }
            if ($NumCtx -gt 0) { $payload.options['num_ctx'] = $NumCtx }
            if ($script:OllamaNumThread -gt 0) { $payload.options['num_thread'] = $script:OllamaNumThread }
            if (Test-DraftModelOff -Model $Model -Options $payload.options) { $payload.options['draft_num_predict'] = 0 }
            if ($Think -is [bool]) { $payload['think'] = $Think }
            if ($JsonSchema) { $payload['format'] = $JsonSchema }
            $body = $payload | ConvertTo-Json -Depth 20
            $resp = Invoke-RestMethod -Uri $script:OllamaUrl `
                -Method POST `
                -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) `
                -ContentType 'application/json; charset=utf-8' `
                -TimeoutSec $TimeoutSec
            $callSeconds = $swCall.Elapsed.TotalSeconds
            $heat = Get-CpuHeat
            Add-LlmCallStat -Provider $Provider -Model $Model -Temperature $Temperature -Seconds $callSeconds -Ok $true `
                -TokensIn $resp.prompt_eval_count -TokensOut $resp.eval_count -GenSeconds ([double]$resp.eval_duration / 1e9) `
                -PromptSeconds ([double]$resp.prompt_eval_duration / 1e9) -LoadSeconds ([double]$resp.load_duration / 1e9) `
                -ThinkingChars ([string]$resp.thinking).Length -Loaded (Get-OllamaLoadedModel -Model $Model) -CpuTemp $heat.Temperature `
                -ThrottledMs $(if ($null -ne $heat.ThrottledMs -and $null -ne $heatBefore.ThrottledMs) { $heat.ThrottledMs - $heatBefore.ThrottledMs } else { $null })
            return $resp.response
        }
        elseif ($Provider -in 'openrouter', 'openai') {
            $headers = @{}
            if ($Provider -eq 'openrouter') {
                if (-not $script:OpenRouterApiKey) { throw "OPENROUTER_API_KEY missing from .env" }
                $baseUrl = $script:OpenRouterUrl
                $timeout = 300
                $headers['Authorization'] = "Bearer $script:OpenRouterApiKey"
                $headers['X-Title']       = 'Mosaic'
            } else {
                $baseUrl = $script:OpenAIBaseUrl
                $timeout = $script:OpenAITimeoutSec
                if ($script:OpenAIApiKey) { $headers['Authorization'] = "Bearer $script:OpenAIApiKey" }
            }
            if ($TimeoutSec -gt 0) { $timeout = $TimeoutSec }
            $payload = [ordered]@{
                model       = $Model
                messages    = @(@{ role = 'user'; content = $Prompt })
                temperature = $Temperature
            }
            $withSchema = $JsonSchema -and -not $script:StructuredOutputRefused[$baseUrl]
            if ($withSchema) {
                # Not strict: optional objects (categories, languages) are allowed; the prompt still describes the answer
                $payload['response_format'] = [ordered]@{ type = 'json_schema'; json_schema = [ordered]@{ name = 'answer'; strict = $false; schema = $JsonSchema } }
            }
            $send = {
                param($p)
                Invoke-RestMethod -Uri "$baseUrl/chat/completions" `
                    -Method POST `
                    -Headers $headers `
                    -Body ([System.Text.Encoding]::UTF8.GetBytes(($p | ConvertTo-Json -Depth 20))) `
                    -ContentType 'application/json; charset=utf-8' `
                    -TimeoutSec $timeout
            }
            try { $resp = & $send $payload }
            catch {
                # Some OpenAI-compatible servers refuse response_format (400/422): ask again without it, once per server
                $code = try { [int]$_.Exception.Response.StatusCode } catch { 0 }
                if (-not $withSchema -or $code -notin 400, 422) { throw }
                $script:StructuredOutputRefused[$baseUrl] = $true
                Write-Log "Structured output refused by $baseUrl (HTTP $code): asked again without it, prompt only for this run" -Level "WARN"
                $payload.Remove('response_format')
                $resp = & $send $payload
            }
            Add-LlmCallStat -Provider $Provider -Model $Model -Temperature $Temperature -Seconds $swCall.Elapsed.TotalSeconds -Ok $true `
                -TokensIn $resp.usage.prompt_tokens -TokensOut $resp.usage.completion_tokens
            return $resp.choices[0].message.content
        }
        else {
            throw "Unknown LLM provider: '$Provider' (expected 'ollama', 'openai' or 'openrouter')"
        }
    } catch {
        Add-LlmCallStat -Provider $Provider -Model $Model -Temperature $Temperature -Seconds $swCall.Elapsed.TotalSeconds -Ok $false
        throw
    }
}

# ─── Model variants of a profile: one newsletter per variant ──────────────────
function Get-ModelVariant {
    param($Profile)
    # Priority: (1) per-user model override, (2) compare_variants (any list, set by hand), (3) global default
    # Override: or_provider (openrouter|openai), or_*_model, or_enabled, or_mode
    #   replace (default) = the override models INSTEAD of the global ones (1 newsletter)
    #   compare           = global models AND override models (2 newsletters, for comparison)
    $orProvider = if ($Profile.PSObject.Properties['or_provider'] -and $Profile.or_provider -in 'openrouter', 'openai') { $Profile.or_provider } else { 'openrouter' }
    $orMode     = if ($Profile.PSObject.Properties['or_mode'] -and $Profile.or_mode -eq 'compare') { 'compare' } else { 'replace' }
    $orScoringModel = if ($Profile.PSObject.Properties['or_scoring_model'] -and $Profile.or_scoring_model) { $Profile.or_scoring_model } else { '' }
    $orSummaryModel = if ($Profile.PSObject.Properties['or_summaries_model'] -and $Profile.or_summaries_model) { $Profile.or_summaries_model } elseif ($orScoringModel) { $orScoringModel } else { '' }
    $orEnabled      = if ($Profile.PSObject.Properties['or_enabled'] -and $Profile.or_enabled) { [bool]$Profile.or_enabled } else { $false }

    $localScoringModel  = if ($Profile.PSObject.Properties['model_scoring'] -and $Profile.model_scoring) { $Profile.model_scoring } else { $script:OllamaModelScoring }
    $localSummaryModel  = if ($Profile.PSObject.Properties['model_summaries'] -and $Profile.model_summaries) { $Profile.model_summaries } else { $script:OllamaModelSummary }

    if ($orScoringModel -and $orEnabled -and $orMode -eq 'replace') {
        # Override models instead of the global ones (one newsletter)
        @([PSCustomObject]@{
            Name            = 'default'
            ScoringProvider = $orProvider
            ScoringModel    = $orScoringModel
            SummaryProvider = $orProvider
            SummaryModel    = $orSummaryModel
        })
    } elseif ($orScoringModel -and $orEnabled) {
        # Comparison: global models AND override models (2 newsletters)
        $orVariant = [PSCustomObject]@{
            Name            = $orProvider
            ScoringProvider = $orProvider
            ScoringModel    = $orScoringModel
            SummaryProvider = $orProvider
            SummaryModel    = $orSummaryModel
        }
        $localVariant = [PSCustomObject]@{
            Name            = 'local'
            ScoringProvider = $script:DefaultScoringProvider
            ScoringModel    = $localScoringModel
            SummaryProvider = $script:DefaultSummaryProvider
            SummaryModel    = $localSummaryModel
        }
        @($orVariant, $localVariant)
    } elseif ($Profile.PSObject.Properties['compare_variants'] -and $Profile.compare_variants) {
        # compare_variants: one newsletter per listed provider/model pair (advanced, profile.json only)
        @($Profile.compare_variants | ForEach-Object {
            [PSCustomObject]@{
                Name            = if ($_.PSObject.Properties['name']             -and $_.name)             { $_.name }             else { 'default' }
                ScoringProvider = if ($_.PSObject.Properties['scoring_provider'] -and $_.scoring_provider) { $_.scoring_provider } else { 'ollama' }
                ScoringModel    = if ($_.PSObject.Properties['scoring_model']    -and $_.scoring_model)    { $_.scoring_model }    else { $script:OllamaModelScoring }
                SummaryProvider = if ($_.PSObject.Properties['summaries_provider'] -and $_.summaries_provider) { $_.summaries_provider } else { 'ollama' }
                SummaryModel    = if ($_.PSObject.Properties['summaries_model']    -and $_.summaries_model)    { $_.summaries_model }    else { $script:OllamaModelSummary }
            }
        })
    } else {
        @([PSCustomObject]@{
            Name            = 'default'
            ScoringProvider = $script:DefaultScoringProvider
            ScoringModel    = $localScoringModel
            SummaryProvider = $script:DefaultSummaryProvider
            SummaryModel    = $localSummaryModel
        })
    }
}

