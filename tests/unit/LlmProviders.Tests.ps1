#Requires -Version 7.4
# LLM providers (Invoke-LLMCall) and the per-subscriber model choice (Get-ModelVariants),
# against a local fake server: no real LLM, no Internet.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    . (Get-ScriptFunction 'Invoke-NewsletterGeneration.ps1' 'Invoke-LLMCall', 'Get-ModelVariants')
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

Describe 'Get-ModelVariants' {
    BeforeAll {
        $script:OllamaModelScoring = 'g-score'; $script:OllamaModelResumes = 'g-sum'
        $script:DefaultScoringProvider = 'ollama'; $script:DefaultResumesProvider = 'ollama'
        function Get-Variant([hashtable]$Profile) { @(Get-ModelVariants -Profile ([pscustomobject]$Profile)) }
    }

    It 'without override: one variant with the global models' {
        $v = Get-Variant @{ name = 'a' }
        $v.Count | Should-Be 1
        $v[0].Name | Should-BeString 'default'
        $v[0].ScoringModel | Should-BeString 'g-score'
        $v[0].ResumesProvider | Should-BeString 'ollama'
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
            $script:v[0].ResumesModel | Should-BeString 'x/s'
        }
    }

    It 'OpenAI-compatible override' {
        $v = Get-Variant @{ or_provider = 'openai'; or_scoring_model = 'qwen'; or_resumes_model = 'qwen-small'; or_enabled = $true; or_mode = 'replace' }
        $v.Count | Should-Be 1
        $v[0].ScoringProvider | Should-BeString 'openai'
        $v[0].ResumesProvider | Should-BeString 'openai'
        $v[0].ResumesModel | Should-BeString 'qwen-small'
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
        $v[0].ResumesModel | Should-BeString 'g-sum'
    }
}
