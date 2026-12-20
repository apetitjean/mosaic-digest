#Requires -Version 7.4
# Footer line with the models of the newsletter and, for Ollama, whether reasoning was on (issue #3),
# without network access.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot
    . "$script:repo/Mosaic-I18n.ps1"
    . "$(Get-RepoRoot)/Mosaic-Llm.ps1"
    . (Get-ScriptFunction 'Invoke-NewsletterGeneration.ps1' 'Get-ThinkLabel', 'Get-ModelsFooterText')
    function New-Variant([string]$ScoringProvider = 'ollama', [string]$ResumesProvider = 'ollama') {
        [pscustomobject]@{ ScoringProvider = $ScoringProvider; ScoringModel = 'model-s'; ResumesProvider = $ResumesProvider; ResumesModel = 'model-r' }
    }
}

Describe 'Get-ThinkLabel (issue #3)' {
    BeforeAll { Import-MosaicStrings -BaseDir $script:repo -Lang 'en' }

    It 'names the <Case> setting for Ollama' -ForEach @(
        @{ Case = 'fast'; Think = $false; Expected = 'fast mode' }
        @{ Case = 'reasoning'; Think = $true; Expected = 'reasoning on' }
        @{ Case = 'model default'; Think = $null; Expected = 'model default reasoning' }
    ) {
        Get-ThinkLabel -Provider 'ollama' -Think $Think | Should-BeString $Expected -CaseSensitive
    }

    It 'says nothing for a provider that ignores the setting (<Provider>)' -ForEach @(@{ Provider = 'openai' }, @{ Provider = 'openrouter' }) {
        Get-ThinkLabel -Provider $Provider -Think $false | Should-BeEmptyString
    }
}

Describe 'Get-ModelsFooterText (issue #3)' {
    Context 'English' {
        BeforeAll { Import-MosaicStrings -BaseDir $script:repo -Lang 'en' }

        It 'gives the state of each pass, from the profile first' {
            $profile = [pscustomobject]@{ think_scoring = $false }
            $text = Get-ModelsFooterText -Variant (New-Variant) -Profile $profile -GlobalThinkScoring $true -GlobalThinkResumes $true
            $text | Should-BeString 'Scoring: model-s (local Ollama, fast mode) · Summaries: model-r (local Ollama, reasoning on)' -CaseSensitive
        }

        It 'falls back to the global settings, then to the model default' {
            $text = Get-ModelsFooterText -Variant (New-Variant) -Profile ([pscustomobject]@{}) -GlobalThinkScoring $false -GlobalThinkResumes $null
            $text | Should-BeString 'Scoring: model-s (local Ollama, fast mode) · Summaries: model-r (local Ollama, model default reasoning)' -CaseSensitive
        }

        It 'shows the provider alone when it ignores the setting' {
            $text = Get-ModelsFooterText -Variant (New-Variant -ScoringProvider 'openrouter' -ResumesProvider 'openai') -Profile ([pscustomobject]@{}) -GlobalThinkScoring $false -GlobalThinkResumes $false
            $text | Should-BeString 'Scoring: model-s (OpenRouter) · Summaries: model-r (OpenAI-compatible API)' -CaseSensitive
        }
    }

    Context 'French' {
        BeforeAll { Import-MosaicStrings -BaseDir $script:repo -Lang 'fr' }

        It 'is translated' {
            $text = Get-ModelsFooterText -Variant (New-Variant) -Profile ([pscustomobject]@{}) -GlobalThinkScoring $false -GlobalThinkResumes $true
            $text | Should-MatchString 'mode rapide'
            $text | Should-MatchString 'raisonnement activé'
        }
    }
}
