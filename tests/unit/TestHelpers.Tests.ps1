#Requires -Version 7.4
# Tests of the shared test helpers themselves (tests/helpers/TestHelpers.ps1).

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
}

Describe 'Get-ScriptFunction' {
    BeforeAll {
        $script:sample = Join-Path $TestDrive 'Sample.ps1'
        Set-Content $script:sample @'
throw 'the script body must never run'
function Get-Double([int]$Value) { $Value * 2 }
function Get-Greeting([string]$Name) { "Hello $Name" }
'@
    }

    It 'defines the named functions without running the script' {
        . (Get-ScriptFunction $script:sample 'Get-Double', 'Get-Greeting')
        Get-Double 21 | Should-Be 42
        Get-Greeting 'Léa' | Should-BeString 'Hello Léa'
    }

    It 'fails on a function the script does not have' {
        { Get-ScriptFunction $script:sample 'Get-Missing' } | Should-Throw -ExceptionMessage "*Get-Missing*not found*"
    }

    It 'fails on a script with syntax errors' {
        $broken = Join-Path $TestDrive 'Broken.ps1'
        Set-Content $broken 'function Get-Broken {'
        { Get-ScriptFunction $broken 'Get-Broken' } | Should-Throw -ExceptionMessage '*syntax errors*'
    }

    It 'finds the scripts of the repository from a relative path' {
        . (Get-ScriptFunction 'Invoke-NewsletterGeneration.ps1' 'ConvertTo-NormalizedUrl')
        ConvertTo-NormalizedUrl 'https://youtu.be/dQw4w9WgXcQ' | Should-BeString 'youtube:dQw4w9WgXcQ'
    }
}

Describe 'Send-RawHttp and the fake LLM server' {
    BeforeAll {
        $script:port = 18531
        $script:mock = Start-MockLlmServer -Port $script:port
    }
    AfterAll {
        Stop-MockLlmServer $script:mock
    }

    It 'returns the status, the headers and the body' {
        $r = Send-RawHttp -Port $script:port -Path '/api/tags'
        $r.StatusCode | Should-Be 200
        $r.Headers['content-type'] | Should-BeString 'application/json'
        $r.Body | Should-MatchString 'mock-model:latest'
    }

    It 'sends a POST body and the authorization header' {
        $r = Send-RawHttp -Port $script:port -Method POST -Path '/v1/chat/completions' -Body '{"model":"mock-model"}' -Authorization 'Bearer test-key'
        $r.StatusCode | Should-Be 200
        $last = Get-LastMockRequest $script:mock
        $last.Path | Should-BeString '/v1/chat/completions'
        $last.Auth | Should-BeString 'Bearer test-key'
        $last.Body | Should-BeString '{"model":"mock-model"}'
    }

    It 'reports an error status' {
        (Send-RawHttp -Port $script:port -Path '/nowhere').StatusCode | Should-Be 404
    }
}
