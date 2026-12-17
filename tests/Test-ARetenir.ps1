#Requires -Version 7
<#
.SYNOPSIS
    Tests of the highlights selection (Get-ARetenirArticles), without network access.
.EXAMPLE
    pwsh ./tests/Test-ARetenir.ps1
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
$f = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-ARetenirArticles' }, $true)
Invoke-Expression $f.Extent.Text

$arts = [ordered]@{}; $scores = @{}
for ($i = 1; $i -le 7; $i++) {
    $link = "https://example.test/a$i"
    $arts["Cat$i"] = @([pscustomobject]@{ Link = $link; Title = "Article $i" })
    $scores[$link] = 10 - $i + 1   # 10, 9, 8, 7, 6, 5, 4
}
$arts['Videos'] = @([pscustomobject]@{ Link = 'https://www.youtube.com/watch?v=x'; Title = 'Video' }); $scores['https://www.youtube.com/watch?v=x'] = 10

'== Get-ARetenirArticles'
$r = @(Get-ARetenirArticles -FilteredArticles $arts -Scores $scores)
Assert 'default: 3 articles' ($r.Count -eq 3) "($($r.Count))"
Assert 'the best 3, from highest to lowest score' (($r | ForEach-Object Score) -join ',' -eq '10,9,8')
Assert 'YouTube videos are excluded' (@($r | Where-Object { $_.Key -match 'youtube' }).Count -eq 0)
Assert '-Max 5: only 4 articles (threshold ≥ 7: 10, 9, 8, 7)' (@(Get-ARetenirArticles -FilteredArticles $arts -Scores $scores -Max 5).Count -eq 4)
Assert '-Max 2: 2 articles' (@(Get-ARetenirArticles -FilteredArticles $arts -Scores $scores -Max 2).Count -eq 2)
Assert '-Max 0: at least 1 article' (@(Get-ARetenirArticles -FilteredArticles $arts -Scores $scores -Max 0).Count -eq 1)
Assert 'no article ≥ 7: empty list' (@(Get-ARetenirArticles -FilteredArticles ([ordered]@{ A = @([pscustomobject]@{ Link = 'l'; Title = 't' }) }) -Scores @{ l = 5 }).Count -eq 0)
''
"RESULT: $script:Pass checks passed, $script:Fail failure(s)"
exit $(if ($script:Fail -gt 0) { 1 } else { 0 })
