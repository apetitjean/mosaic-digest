#Requires -Version 7.4
# Naming rules of the PowerShell code (issue #19): every function, in the scripts and in the tests, is named
# Verb-Noun with an approved verb (Get-Verb), a singular noun, in English. The names still to rename are listed
# in $script:Pending: a new name breaking the rules fails, and so does a listed name that no longer exists
# (take it off the list once renamed).

Describe 'PowerShell function names' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $repo = Get-RepoRoot
        $approved = @((Get-Verb).Verb)
        # Plural-looking nouns that are singular words
        $singular = 'Status', 'News', 'Analysis', 'Process', 'Address', 'Class', 'Bias', 'Alias', 'Canvas', 'Gas'
        $french = 'Resume', 'Retenir', 'Faits', 'Marquant', 'Jour', 'Meteo', 'Maree', 'Fete', 'Envoi', 'Abonne', 'Lecteur', 'Seuil', 'Titre', 'Semaine', 'Chaine'

        $script:functions = foreach ($file in Get-ChildItem $repo -Recurse -Filter '*.ps1' | Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' }) {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
            foreach ($f in $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
                $verb, $noun = $f.Name -split '-', 2
                $words = if ($noun) { @([regex]::Matches($noun, '[A-Z][a-z0-9]*|[A-Z]+(?![a-z])').Value) } else { @() }
                $plural = @($words | Where-Object { $_ -cmatch '[a-z]s$' -and $_ -notin $singular -and $_ -notmatch '(ss|us|is)$' }) + @($words | Where-Object { $_ -eq 'Extrema' })
                $checked = $f.Name -replace 'OpenMeteo', ''   # Open-Meteo is the name of the weather service
                $problems = @(
                    if (-not $noun) { 'not Verb-Noun' }
                    elseif ($verb -cnotin $approved) { "verb '$verb' is not approved (Get-Verb)" }
                    if ($plural) { "noun '$noun' is plural ($($plural -join ', '))" }
                    foreach ($w in $french) { if ($checked -match $w) { "French word '$w'"; break } }
                )
                [pscustomobject]@{ Name = $f.Name; File = [System.IO.Path]::GetRelativePath($repo, $file.FullName); Problems = $problems }
            }
        }

        # Still to rename (plan of issue #19): one line per name, removed by the change that renames it
        $script:Pending = @(
            'Add-TideMinutes',
            'Archive-DigestCache',
            'ConvertFrom-TideExtrema',
            'Escape-Html',
            'Get-ARetenirArticles',
            'Get-FeedItems',
            'Get-GeoCoordinates',
            'Get-LocalExtrema',
            'Get-ModelVariants',
            'Get-ModelsFooterText',
            'Get-NameDuJour',
            'Get-TidesData',
            'Get-TidesLocalPort',
            'Get-UserArticles',
            'Get-UserSeenUrls',
            'Get-WeatherRisks',
            'Get-WeatherUnits',
            'Import-LlmSettings',
            'Import-MosaicStrings',
            'Import-TidesLocalPorts',
            'Invoke-OllamaFaitsMarquants',
            'Invoke-OllamaResumes',
            'Merge-DuplicateItems',
            'Read-StringsFile',
            'Remove-HtmlTags',
            'Resolve-ChosenCategories',
            'Resolve-DetectedLanguages',
            'Save-UserSeenUrls',
            'Select-ArticlesByScore',
            'Select-ItemsByLanguage',
            'Select-TopVideos',
            'Set-ChosenCategories',
            'Test-ProfileCategories',
            'Tr'
        )
    }

    It 'gives every new function an approved verb, a singular noun and English words' {
        $bad = @($script:functions | Where-Object { $_.Problems.Count -and $_.Name -notin $script:Pending } |
            ForEach-Object { "$($_.Name) in $($_.File): $($_.Problems -join '; ')" })
        $bad | Should-BeCollection @()
    }

    It 'lists only names that still exist (take a renamed one off the list)' {
        $all = @($script:functions.Name)
        @($script:Pending | Where-Object { $_ -notin $all }) | Should-BeCollection @()
    }
}
