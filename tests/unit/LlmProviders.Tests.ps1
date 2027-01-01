#Requires -Version 7.4
# LLM providers (Invoke-LLMCall) and the per-subscriber model choice (Get-ModelVariant),
# against a local fake server: no real LLM, no Internet.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    . "$(Get-RepoRoot)/lib/Mosaic.Llm.ps1"
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = '') }
}

Describe 'Invoke-LLMCall' {
    BeforeAll {
        $script:mock = Start-MockLlmServer -Port (18000 + (Get-Random -Maximum 900))
    }
    AfterAll {
        Stop-MockLlmServer $script:mock
    }

    Context 'Ollama' {
        BeforeAll {
            $script:OllamaUrl = "$($script:mock.Url)/api/generate"
            $script:answer = Invoke-LLMCall -Provider ollama -Model 'mock-model' -Prompt 'hi' -Temperature 0.2 -NumCtx 48000
            $script:req = Get-LastMockRequest $script:mock
            $script:body = $script:req.Body | ConvertFrom-Json
        }

        It 'returns the answer' {
            $script:answer | Should-BeString 'ollama-ok'
        }

        It 'calls the native endpoint /api/generate' {
            $script:req.Path | Should-BeString '/api/generate'
        }

        It 'sends num_ctx when set' {
            $script:body.options.num_ctx | Should-Be 48000
        }

        It 'sends the temperature' {
            $script:body.options.temperature | Should-Be 0.2
        }

        Context 'num_ctx 0 and think false' {
            BeforeAll {
                $null = Invoke-LLMCall -Provider ollama -Model 'mock-model' -Prompt 'hi' -NumCtx 0 -Think $false
                $script:body = (Get-LastMockRequest $script:mock).Body | ConvertFrom-Json
            }

            It 'leaves num_ctx out when 0' {
                $script:body.options.PSObject.Properties['num_ctx'] | Should-BeNull
            }

            It 'sends think:false' {
                $script:body.think | Should-BeFalse
            }
        }
    }

    Context 'OpenAI-compatible' {
        BeforeAll {
            $script:OpenAIBaseUrl = "$($script:mock.Url)/v1"; $script:OpenAIApiKey = ''; $script:OpenAITimeoutSec = 30
            $script:answer = Invoke-LLMCall -Provider openai -Model 'mock-model' -Prompt 'hello' -Temperature 0.3
            $script:req = Get-LastMockRequest $script:mock
            $script:body = $script:req.Body | ConvertFrom-Json
        }

        It 'returns the answer' {
            $script:answer | Should-BeString 'openai-ok'
        }

        It 'calls <base>/chat/completions' {
            $script:req.Path | Should-BeString '/v1/chat/completions'
        }

        It 'carries the prompt in a user chat message' {
            $script:body.messages[0].role | Should-BeString 'user'
            $script:body.messages[0].content | Should-BeString 'hello'
        }

        It 'sends no Authorization header without a key' {
            $script:req.Auth | Should-BeFalsy
        }

        It 'sends the Bearer key when set' {
            $script:OpenAIApiKey = 'sk-test-123'
            $null = Invoke-LLMCall -Provider openai -Model 'mock-model' -Prompt 'hello'
            (Get-LastMockRequest $script:mock).Auth | Should-BeString 'Bearer sk-test-123'
        }

        It 'raises an HTTP error (the retry logic catches it)' {
            { Invoke-LLMCall -Provider openai -Model 'missing-model' -Prompt 'x' } | Should-Throw
        }
    }

    Context 'Structured output (issue #28)' {
        BeforeAll {
            $script:OllamaUrl = "$($script:mock.Url)/api/generate"
            $script:OpenAIBaseUrl = "$($script:mock.Url)/v1"; $script:OpenAIApiKey = ''; $script:OpenAITimeoutSec = 30
            $script:schema = [ordered]@{ type = 'object'; properties = [ordered]@{ scores = [ordered]@{ type = 'object'
                properties = [ordered]@{ C01 = [ordered]@{ type = 'integer'; minimum = 1; maximum = 10 } }; required = @('C01') } }; required = @('scores') }
        }
        AfterEach { $null = $script:mock.Routes.TryRemove('!response_format', [ref]$null) }

        It 'sends the JSON schema as format to Ollama, whole' {
            $null = Invoke-LLMCall -Provider ollama -Model 'mock-model' -Prompt 'hi' -JsonSchema $script:schema
            $body = (Get-LastMockRequest $script:mock).Body | ConvertFrom-Json
            $body.format.properties.scores.properties.C01.maximum | Should-Be 10
            @($body.format.properties.scores.required) | Should-BeCollection @('C01')
        }

        It 'sends no format without a schema' {
            $null = Invoke-LLMCall -Provider ollama -Model 'mock-model' -Prompt 'hi'
            $body = (Get-LastMockRequest $script:mock).Body | ConvertFrom-Json
            $body.PSObject.Properties.Name -contains 'format' | Should-BeFalse
        }

        It 'sends response_format json_schema to an OpenAI-compatible server' {
            $script:StructuredOutputRefused = @{}
            $answer = Invoke-LLMCall -Provider openai -Model 'mock-model' -Prompt 'hi' -JsonSchema $script:schema
            $answer | Should-BeString 'openai-ok'
            $body = (Get-LastMockRequest $script:mock).Body | ConvertFrom-Json
            $body.response_format.type | Should-BeString 'json_schema'
            $body.response_format.json_schema.schema.properties.scores.required[0] | Should-BeString 'C01'
        }

        It 'asks again without response_format when the server refuses it, and no longer sends it to that server' {
            $script:StructuredOutputRefused = @{}
            $script:mock.Routes['!response_format'] = '1'
            $before = $script:mock.Requests.Count
            $answer = Invoke-LLMCall -Provider openai -Model 'mock-model' -Prompt 'hi' -JsonSchema $script:schema
            $answer | Should-BeString 'openai-ok'
            ($script:mock.Requests.Count - $before) | Should-Be 2
            $null = Invoke-LLMCall -Provider openai -Model 'mock-model' -Prompt 'hi' -JsonSchema $script:schema
            ($script:mock.Requests.Count - $before) | Should-Be 3
            ((Get-LastMockRequest $script:mock).Body | ConvertFrom-Json).PSObject.Properties.Name -contains 'response_format' | Should-BeFalse
        }
    }

    Context 'OpenRouter and unknown provider' {
        It 'gives a clear error for OpenRouter without a key' {
            $script:OpenRouterApiKey = ''
            { Invoke-LLMCall -Provider openrouter -Model 'x/y' -Prompt 'x' } | Should-Throw -ExceptionMessage '*OPENROUTER_API_KEY*'
        }

        It 'gives a clear error for an unknown provider' {
            { Invoke-LLMCall -Provider 'nope' -Model 'x' -Prompt 'x' } | Should-Throw -ExceptionMessage '*Unknown LLM provider*'
        }
    }
}

Describe 'Get-ModelVariant' {
    BeforeAll {
        $script:OllamaModelScoring = 'g-score'; $script:OllamaModelSummary = 'g-sum'
        $script:DefaultScoringProvider = 'ollama'; $script:DefaultSummaryProvider = 'ollama'
        function Get-Variant([hashtable]$Profile) { @(Get-ModelVariant -Profile ([pscustomobject]$Profile)) }
    }

    It 'without override: one variant with the global models' {
        $v = Get-Variant @{ name = 'a' }
        $v.Count | Should-Be 1
        $v[0].Name | Should-BeString 'default'
        $v[0].ScoringModel | Should-BeString 'g-score'
        $v[0].SummaryProvider | Should-BeString 'ollama'
    }

    It 'override set but not enabled: global models' {
        $v = Get-Variant @{ or_scoring_model = 'x/s'; or_enabled = $false }
        $v.Count | Should-Be 1
        $v[0].ScoringModel | Should-BeString 'g-score'
    }

    Context 'enabled, no mode' {
        BeforeAll {
            $script:v = Get-Variant @{ or_scoring_model = 'x/s'; or_enabled = $true }
        }

        It 'replaces the global models (one newsletter, OpenRouter)' {
            $script:v.Count | Should-Be 1
            $script:v[0].Name | Should-BeString 'default'
            $script:v[0].ScoringProvider | Should-BeString 'openrouter'
            $script:v[0].ScoringModel | Should-BeString 'x/s'
        }

        It 'uses the scoring model for the summaries by default' {
            $script:v[0].SummaryModel | Should-BeString 'x/s'
        }
    }

    It 'OpenAI-compatible override' {
        $v = Get-Variant @{ or_provider = 'openai'; or_scoring_model = 'qwen'; or_summaries_model = 'qwen-small'; or_enabled = $true; or_mode = 'replace' }
        $v.Count | Should-Be 1
        $v[0].ScoringProvider | Should-BeString 'openai'
        $v[0].SummaryProvider | Should-BeString 'openai'
        $v[0].SummaryModel | Should-BeString 'qwen-small'
    }

    It 'compare: two newsletters (override, then global)' {
        $v = Get-Variant @{ or_provider = 'openai'; or_scoring_model = 'qwen'; or_enabled = $true; or_mode = 'compare' }
        $v.Count | Should-Be 2
        $v[0].Name | Should-BeString 'openai'
        $v[1].Name | Should-BeString 'local'
        $v[1].ScoringModel | Should-BeString 'g-score'
    }

    It 'falls back to OpenRouter for an unknown override provider' {
        (Get-Variant @{ or_provider = 'evil'; or_scoring_model = 'm'; or_enabled = $true })[0].ScoringProvider | Should-BeString 'openrouter'
    }

    It 'still honours a per-profile local model' {
        $v = Get-Variant @{ model_scoring = 'mine' }
        $v[0].ScoringModel | Should-BeString 'mine'
        $v[0].SummaryModel | Should-BeString 'g-sum'
    }
}

Describe 'Resolve-PassModel: provider, model, reasoning and context of one pass (issue #19)' {
    BeforeAll {
        $script:OllamaModelScoring = 'g-score'; $script:OllamaModelSummary = 'g-sum'
        $script:DefaultScoringProvider = 'ollama'; $script:DefaultSummaryProvider = 'ollama'
        $script:OllamaThinkScoring = $null; $script:OllamaThinkSummary = $false
        $script:OllamaNumCtxScoring = 48000; $script:OllamaNumCtxSummary = 20480
    }

    It 'gives the global settings of each pass without a profile setting' {
        $p = [pscustomobject]@{ name = 'a' }
        $s = Resolve-PassModel -Profile $p -Pass Scoring
        $s.Provider | Should-BeString 'ollama'; $s.Model | Should-BeString 'g-score'
        $s.Think | Should-BeNull; $s.NumCtx | Should-Be 48000
        $m = Resolve-PassModel -Profile $p -Pass Summary
        $m.Model | Should-BeString 'g-sum'; $m.Think | Should-BeFalse; $m.NumCtx | Should-Be 20480
    }

    It 'takes the reasoning and the model of the profile first' {
        $p = [pscustomobject]@{ think_summaries = $true; model_summaries = 'mine' }
        $m = Resolve-PassModel -Profile $p -Pass Summary
        $m.Model | Should-BeString 'mine'
        $m.Think | Should-BeTrue
    }

    It 'follows the global provider of the pass' {
        $script:DefaultScoringProvider = 'openai'
        try { (Resolve-PassModel -Profile ([pscustomobject]@{}) -Pass Scoring).Provider | Should-BeString 'openai' }
        finally { $script:DefaultScoringProvider = 'ollama' }
    }

    It 'sends neither reasoning nor context to a provider that ignores them' {
        $p = [pscustomobject]@{ or_enabled = $true; or_scoring_model = 'x/s'; think_scoring = $false }
        $s = Resolve-PassModel -Profile $p -Pass Scoring
        $s.Provider | Should-BeString 'openrouter'; $s.Model | Should-BeString 'x/s'
        $s.Think | Should-BeNull; $s.NumCtx | Should-Be 0
    }

    It 'resolves the pass of a given variant (comparison newsletters)' {
        $p = [pscustomobject]@{ or_enabled = $true; or_mode = 'compare'; or_provider = 'openai'; or_scoring_model = 'qwen' }
        $variants = @(Get-ModelVariant -Profile $p)
        (Resolve-PassModel -Profile $p -Pass Summary -Variant $variants[0]).Model | Should-BeString 'qwen'
        (Resolve-PassModel -Profile $p -Pass Summary -Variant $variants[1]).Model | Should-BeString 'g-sum'
    }
}


Describe 'Ollama without a graphics card: draft model and memory' {
    BeforeAll {
        # A fake Ollama: what /api/show says of the model and where /api/ps says it is loaded depend on the test
        function Invoke-RestMethod {
            param($Uri, $Method, $Body, $ContentType, $TimeoutSec)
            $sent = if ($Body) { [System.Text.Encoding]::UTF8.GetString([byte[]]$Body) | ConvertFrom-Json -AsHashtable } else { $null }
            $script:asked.Add([pscustomobject]@{ Path = ([uri]$Uri).AbsolutePath; Body = $sent })
            switch -Regex ($Uri) {
                '/api/show$' { if ($script:showFails) { throw 'HTTP 500' }; return [pscustomobject]@{ parameters = $script:parameters; modelfile = $script:modelfile } }
                '/api/ps$'   { return [pscustomobject]@{ models = @([pscustomobject]@{ name = 'm:latest'; model = 'm:latest'; size = 8e9; size_vram = $script:vram; context_length = 48000 }) } }
                default      { if ($script:generateFails) { throw 'HTTP 500' }; return [pscustomobject]@{ response = 'ok' } }
            }
        }
        function Invoke-TestCall([string]$Model = 'm') { Invoke-LLMCall -Provider ollama -Model $Model -Prompt 'p' -NumCtx 48000 }
        function Get-PromptBody { @($script:asked | Where-Object { $_.Path -eq '/api/generate' -and $_.Body.prompt }) | ForEach-Object Body }
    }
    BeforeEach {
        $script:asked = [System.Collections.Generic.List[object]]::new()
        $script:parameters = "draft_num_predict              3`ntemperature                    1"; $script:modelfile = ''
        $script:vram = 0; $script:showFails = $false; $script:generateFails = $false; $script:LlmPass = ''
        Import-LlmSetting -Config @{ OLLAMA_URL = 'http://ollama.invalid'; OLLAMA_NUM_THREAD = '6' }
    }

    It 'turns the draft model off when the model is loaded without a graphics card' {
        Invoke-TestCall | Should-BeString 'ok'
        (Get-PromptBody).options.draft_num_predict | Should-Be 0
    }

    It 'loads the model for the check with the options of the call, so that it is loaded once' {
        $null = Invoke-TestCall
        $load = @($script:asked | Where-Object { $_.Path -eq '/api/generate' -and -not $_.Body.prompt })
        $load.Count | Should-Be 1
        $load[0].Body.options.num_ctx | Should-Be 48000
        $load[0].Body.options.num_thread | Should-Be 6
        $load[0].Body.options.draft_num_predict | Should-Be 0
    }

    It 'checks each model once per run' {
        $null = Invoke-TestCall; $null = Invoke-TestCall
        @($script:asked | Where-Object Path -EQ '/api/show').Count | Should-Be 1
        @(Get-PromptBody).Count | Should-Be 2
        @(Get-PromptBody)[1].options.draft_num_predict | Should-Be 0
    }

    It 'keeps the draft model on a graphics card, even a partial one' {
        $script:vram = 2e9
        $null = Invoke-TestCall
        (Get-PromptBody).options.ContainsKey('draft_num_predict') | Should-BeFalse
    }

    It 'changes nothing for a model without a draft model' {
        $script:parameters = 'temperature 1'
        $null = Invoke-TestCall
        (Get-PromptBody).options.ContainsKey('draft_num_predict') | Should-BeFalse
        @($script:asked | Where-Object Path -EQ '/api/generate').Count | Should-Be 1
    }

    It 'recognises a draft model named in the Modelfile only, and one already turned off' {
        $script:parameters = 'temperature 1'; $script:modelfile = "FROM /a/b`nDRAFT /a/c"
        $null = Invoke-TestCall
        (Get-PromptBody).options.draft_num_predict | Should-Be 0
        Import-LlmSetting -Config @{ OLLAMA_URL = 'http://ollama.invalid' }
        $script:asked.Clear(); $script:parameters = 'draft_num_predict 0'
        $null = Invoke-TestCall
        @($script:asked | Where-Object Path -EQ '/api/generate').Count | Should-Be 1
    }

    It 'sends the call as before when Ollama does not answer the check' {
        $script:showFails = $true
        Invoke-TestCall | Should-BeString 'ok'
        (Get-PromptBody).options.ContainsKey('draft_num_predict') | Should-BeFalse
    }

    It 'OLLAMA_DRAFT=false turns it off everywhere, true leaves it to the model, without any check' {
        $script:vram = 8e9
        Import-LlmSetting -Config @{ OLLAMA_URL = 'http://ollama.invalid'; OLLAMA_DRAFT = 'false' }
        $null = Invoke-TestCall
        (Get-PromptBody).options.draft_num_predict | Should-Be 0
        $script:asked.Count | Should-Be 1
        $script:asked.Clear(); $script:vram = 0
        Import-LlmSetting -Config @{ OLLAMA_URL = 'http://ollama.invalid'; OLLAMA_DRAFT = 'true' }
        $null = Invoke-TestCall
        (Get-PromptBody).options.ContainsKey('draft_num_predict') | Should-BeFalse
        $script:asked.Count | Should-Be 1
    }

    Context 'Clear-ScoringModel' {
        BeforeAll {
            function New-PassModel([string]$Provider, [string]$Model) { [pscustomobject]@{ Provider = $Provider; Model = $Model; Think = $null; NumCtx = 0 } }
        }

        It 'unloads the scoring model when the summaries use another Ollama model' {
            Clear-ScoringModel -Scoring (New-PassModel ollama 'big') -Summary (New-PassModel ollama 'small')
            $script:asked.Count | Should-Be 1
            $script:asked[0].Path | Should-BeString '/api/generate'
            $script:asked[0].Body.model | Should-BeString 'big'
            $script:asked[0].Body.keep_alive | Should-Be 0
            $script:asked[0].Body.ContainsKey('prompt') | Should-BeFalse
        }

        It 'does nothing with one model for both passes, or a pass outside Ollama' {
            Clear-ScoringModel -Scoring (New-PassModel ollama 'same') -Summary (New-PassModel ollama 'same')
            Clear-ScoringModel -Scoring (New-PassModel ollama 'same:latest') -Summary (New-PassModel ollama 'same')
            Clear-ScoringModel -Scoring (New-PassModel openai 'big') -Summary (New-PassModel ollama 'small')
            Clear-ScoringModel -Scoring (New-PassModel ollama 'big') -Summary (New-PassModel openrouter 'small')
            $script:asked.Count | Should-Be 0
        }

        It 'never stops the newsletter' {
            $script:generateFails = $true
            Clear-ScoringModel -Scoring (New-PassModel ollama 'big') -Summary (New-PassModel ollama 'small')
            $script:asked.Count | Should-Be 1
        }
    }
}
