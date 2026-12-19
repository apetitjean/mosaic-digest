#Requires -Version 7
<#
.SYNOPSIS
    Tests of the item selection after scoring (videos, duplicates, categories), without network access.
.EXAMPLE
    pwsh ./tests/Test-Selection.ps1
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
foreach ($name in 'Select-TopVideos') {
    $f = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
    Invoke-Expression $f.Extent.Text
}

function New-Video([string]$Id, [int]$DaysAgo) {
    [pscustomobject]@{ Link = "https://www.youtube.com/watch?v=$Id"; Title = "Video $Id"; Date = (Get-Date).AddDays(-$DaysAgo); IsVideo = $true }
}

'== Select-TopVideos (issue #5)'
$vids = [ordered]@{ Tech = @((New-Video 'a' 1), (New-Video 'b' 2), (New-Video 'c' 3)); Science = @((New-Video 'd' 1)) }
$scores = @{ 'https://www.youtube.com/watch?v=a' = 4; 'https://www.youtube.com/watch?v=b' = 8; 'https://www.youtube.com/watch?v=c' = 7; 'https://www.youtube.com/watch?v=d' = 3 }
$r = Select-TopVideos -VideosByCategory $vids -Scores $scores -MaxPerCat 3 -Threshold 7
Assert 'a video below the threshold is left out' (@($r.Tech | Where-Object Link -match 'v=a').Count -eq 0)
Assert 'videos at or above the threshold are kept, best score first' ((@($r.Tech) | ForEach-Object { $_.Link -replace '.*v=' }) -join ',' -eq 'b,c')
Assert 'a category with no video above the threshold disappears' (-not $r.Contains('Science'))
$r = Select-TopVideos -VideosByCategory $vids -Scores $scores -MaxPerCat 1 -Threshold 7
Assert 'MaxPerCat still applies' (@($r.Tech).Count -eq 1)
$r = Select-TopVideos -VideosByCategory $vids -Scores @{ 'https://www.youtube.com/watch?v=x' = 9 } -MaxPerCat 3 -Threshold 7
Assert 'a video the model did not score is left out' ($r.Count -eq 0)
$r = Select-TopVideos -VideosByCategory $vids -Scores $null -MaxPerCat 2 -Threshold 7
Assert 'scoring failed: the most recent videos are kept' ((@($r.Tech) | ForEach-Object { $_.Link -replace '.*v=' }) -join ',' -eq 'a,b')
Assert 'scoring failed: every category keeps its videos' ($r.Contains('Science'))
$r = Select-TopVideos -VideosByCategory $vids -Scores $scores -MaxPerCat 3 -Threshold 3
Assert 'a lower threshold (profile setting) is honoured' (@($r.Science).Count -eq 1)

''
"RESULT: $script:Pass checks passed, $script:Fail failure(s)"
exit $(if ($script:Fail -gt 0) { 1 } else { 0 })
