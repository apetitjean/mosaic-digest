#Requires -Version 7.4
# English setting names (issue #19), interface side: a .env or a profile.json not migrated yet still works
# (the old name is read), every save writes the new name and removes the old one, and the configuration
# check warns about the old names until the worker migrates them (tools/Update-MosaicConfig.ps1).
# Real server (uvicorn) on a disposable Mosaic folder.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Old setting names (issue #19)' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $script:repo = Get-RepoRoot
        $script:data = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-names-$PID-$(Get-Random)"
        New-Item -ItemType Directory -Path "$script:data/users/olga" -Force | Out-Null
        Copy-Item "$script:repo/prompts" $script:data -Recurse
        Copy-Item "$script:repo/.env.example" $script:data
        Copy-Item "$script:repo/feeds.example.json" "$script:data/feeds.json"
        $script:firstCat = @((Get-Content "$script:repo/feeds.example.json" -Raw | ConvertFrom-Json).categories)[0].name
        Set-Content "$script:data/.env" (@(
            'SETUP_COMPLETED=true'
            'DEFAULT_RESUMES_PROVIDER=ollama'
            'OLLAMA_MODEL_RESUMES=old-summary-model'
            'OLLAMA_NUM_CTX_RESUMES=12345'
        ) -join "`n") -NoNewline
        [ordered]@{
            name = 'olga'; email = 'olga@example.invalid'; enabled = $true; language = 'en'
            categories = @($script:firstCat); delivery_time = '07:00'; frequency = 'daily'; description = 'Reader'
            a_retenir_max = 4; or_resumes_model = 'old-or-model'; think_resumes = $false
        } | ConvertTo-Json -Depth 5 | Set-Content "$script:data/users/olga/profile.json"
        $script:log = Join-Path $script:data 'ui.log'
        $script:ui = Start-MosaicUi -DataDir $script:data -Port 18710 -LogFile $script:log

        function Invoke-Ui([string]$Method, [string]$Path, $Form) {
            $p = @{ Ui = $script:ui; Method = $Method; Path = $Path; Lang = 'en' }
            if ($PSBoundParameters.ContainsKey('Form')) { $p.Form = $Form }
            Invoke-MosaicUi @p
        }
        function Get-EnvLine { Get-Content "$script:data/.env" }
        function Get-Profile { Get-Content "$script:data/users/olga/profile.json" -Raw | ConvertFrom-Json }
    }

    AfterAll {
        if ($script:ui) { Stop-MosaicUi $script:ui }
        Remove-Item $script:data -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'warns at startup about the old names, with their new names' {
        $text = Get-Content $script:log -Raw
        $text | Should-MatchString '\[CHECK\].*OLLAMA_MODEL_RESUMES.*OLLAMA_MODEL_SUMMARIES'
        $text | Should-MatchString '\[CHECK\].*olga.*a_retenir_max.*highlights_max'
    }

    It 'shows the values of the old .env names on the Settings page' {
        $html = (Invoke-Ui GET '/settings').Content
        $html | Should-MatchString 'value="old-summary-model"'
        $html | Should-MatchString 'value="12345"'
    }

    It 'shows the values of the old profile names on the subscriber page' {
        $html = (Invoke-Ui GET '/users/olga').Content
        $html | Should-MatchString 'name="highlights_max"[^>]*value="4"|value="4"[^>]*name="highlights_max"|name="highlights_max"(?s:.){0,300}value="4"'
        $html | Should-MatchString 'value="old-or-model"'
    }

    It 'saves the models under the new names and removes the old ones' {
        $null = Invoke-Ui POST '/settings/models' @(@('scoring_provider', 'ollama'), @('model_scoring', 'm-scoring'),
            @('summaries_provider', 'ollama'), @('model_summaries', 'm-summaries'))
        $lines = Get-EnvLine
        $lines | Should-ContainCollection 'OLLAMA_MODEL_SUMMARIES=m-summaries'
        $lines | Should-ContainCollection 'DEFAULT_SUMMARIES_PROVIDER=ollama'
        @($lines | Where-Object { $_ -match '^(OLLAMA_MODEL_RESUMES|DEFAULT_RESUMES_PROVIDER)=' }).Count | Should-Be 0
    }

    It 'saves the context size under the new name' {
        $null = Invoke-Ui POST '/settings/context' @(@('num_ctx_scoring', '30000'), @('num_ctx_summaries', '22000'))
        $lines = Get-EnvLine
        $lines | Should-ContainCollection 'OLLAMA_NUM_CTX_SUMMARIES=22000'
        @($lines | Where-Object { $_ -match '^OLLAMA_NUM_CTX_RESUMES=' }).Count | Should-Be 0
    }

    It 'saves the profile under the new names, keeping the values, and drops the old ones' {
        $r = Invoke-Ui POST '/users/olga' @(@('email', 'olga@example.invalid'), @('enabled', 'on'), @('highlights_max', '4'),
            @('delivery_time', '07:00'), @('feeds_selected', $script:firstCat), @('or_summaries_model', 'old-or-model'))
        $r.StatusCode | Should-Be 303
        $p = Get-Profile
        $p.highlights_max | Should-Be 4
        $p.or_summaries_model | Should-Be 'old-or-model'
        $p.think_summaries | Should-BeFalse
        foreach ($old in 'a_retenir_max', 'or_resumes_model', 'think_resumes') { $p.PSObject.Properties[$old] | Should-BeNull }
    }
}
