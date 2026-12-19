#Requires -Version 7.4
# Categories of a reader that no longer exist in feeds.json (issue #1): what the generator logs and
# whether it goes on, without network access.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    . (Get-ScriptFunction 'Invoke-NewsletterGeneration.ps1' 'Test-ProfileCategories')
    function Write-Log([string]$Message, [string]$Level = 'INFO', [string]$UserName = '') { $script:logLines.Add("[$Level] $Message") }
    function Invoke-Check([object]$Categories) {
        $script:logLines = [System.Collections.Generic.List[string]]::new()
        $profile = [pscustomobject]@{ name = 'Carol'; categories = $Categories }
        Test-ProfileCategories -Profile $profile -KnownNames 'Science', 'Space', 'Tech'
    }
}

Describe 'Test-ProfileCategories (issue #1)' {
    It 'goes on without a word when every category exists' {
        Invoke-Check @('Science', 'Space') | Should-BeTrue
        $script:logLines | Should-BeCollection @()
    }

    It 'names the unknown categories and goes on with the others' {
        Invoke-Check @('Science', 'Ghost', 'Old one') | Should-BeTrue
        $script:logLines | Should-BeCollection @('[WARN] Unknown categories ignored: Ghost, Old one')
    }

    It 'stops with an explicit message when no category exists any more' {
        Invoke-Check @('Ghost') | Should-BeFalse
        $script:logLines.Count | Should-Be 2
        $script:logLines[0] | Should-BeString '[WARN] Unknown categories ignored: Ghost'
        $script:logLines[1] | Should-MatchString 'None of the categories of the profile exists in feeds.json'
    }

    It 'stops with an explicit message when the profile has no category' -ForEach @(
        @{ Case = 'null'; Categories = $null }, @{ Case = 'empty list'; Categories = @() }
    ) {
        Invoke-Check $Categories | Should-BeFalse
        $script:logLines | Should-BeCollection @('[WARN] No category selected in the profile — newsletter skipped')
    }

    It 'matches the names as the collection does (case ignored)' {
        Invoke-Check @('science') | Should-BeTrue
        $script:logLines | Should-BeCollection @()
    }
}
