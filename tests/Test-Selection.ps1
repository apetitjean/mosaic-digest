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
foreach ($name in 'Select-TopVideos', 'ConvertTo-NormalizedUrl', 'Merge-DuplicateItems', 'Set-ChosenCategories', 'Resolve-ChosenCategories') {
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

'== ConvertTo-NormalizedUrl (issue #6)'
Assert 'scheme, www, trailing slash and fragment ignored' ((ConvertTo-NormalizedUrl 'https://www.Example.com/a/b/#x') -eq (ConvertTo-NormalizedUrl 'http://example.com/a/b'))
Assert 'tracking parameters removed, others kept' ((ConvertTo-NormalizedUrl 'https://ex.com/p?id=3&utm_source=rss&fbclid=z') -eq 'ex.com/p?id=3')
Assert 'path case is kept' ((ConvertTo-NormalizedUrl 'https://ex.com/A') -cne (ConvertTo-NormalizedUrl 'https://ex.com/a'))
Assert 'YouTube: watch, short link and Shorts give the same id' (((ConvertTo-NormalizedUrl 'https://www.youtube.com/watch?v=abcdefghijk&t=3'), (ConvertTo-NormalizedUrl 'https://youtu.be/abcdefghijk'), (ConvertTo-NormalizedUrl 'https://www.youtube.com/shorts/abcdefghijk') | Select-Object -Unique).Count -eq 1)
Assert 'empty URL' ((ConvertTo-NormalizedUrl '') -eq '')

'== Merge-DuplicateItems'
function New-Item2([string]$Link, [string]$Title = 'T') { [pscustomobject]@{ Link = $Link; Title = $Title; Date = Get-Date } }
$in = [ordered]@{
    Tech    = @((New-Item2 'https://ex.com/co2?utm_source=x' 'CO2'), (New-Item2 'https://ex.com/only-tech'))
    Science = @((New-Item2 'https://www.ex.com/co2/' 'CO2'), (New-Item2 'https://ex.com/only-science'))
    Empty   = @()
}
$m = Merge-DuplicateItems -ArticlesByCategory $in
Assert 'one duplicate merged' ($m.Merged -eq 1)
Assert 'kept in its first category' (@($m.Articles.Tech | Where-Object Title -eq 'CO2').Count -eq 1)
Assert 'removed from the second' (@($m.Articles.Science | Where-Object Title -eq 'CO2').Count -eq 0)
$co2 = @($m.Articles.Tech)[0]
Assert 'candidates in the reader''s order' ((@($co2.Candidates) -join ',') -eq 'Tech,Science')
Assert 'a single-category item has one candidate' (@(@($m.Articles.Science)[0].Candidates).Count -eq 1)
Assert 'the first URL is kept as the identity key' ($co2.Link -eq 'https://ex.com/co2?utm_source=x')
Assert 'source objects are not modified' (-not $in.Tech[0].PSObject.Properties['Candidates'])
Assert 'categories are all kept, even empty' (($m.Articles.Keys -join ',') -eq 'Tech,Science,Empty')
$same = Merge-DuplicateItems -ArticlesByCategory ([ordered]@{ A = @((New-Item2 'https://ex.com/x'), (New-Item2 'https://ex.com/x')) })
Assert 'a duplicate feed within one category is harmless' (@($same.Articles.A).Count -eq 1 -and (@(@($same.Articles.A)[0].Candidates) -join ',') -eq 'A')

'== Resolve-ChosenCategories / Set-ChosenCategories'
$keyMap = [ordered]@{ C01 = 'https://ex.com/co2?utm_source=x'; C02 = 'https://ex.com/only-tech'; C03 = 'https://ex.com/only-science' }
$labels = @{ Tech = 'Tech'; Science = 'Sciences'; Empty = 'Vide' }
$ans = '{ "C01": "sciences", "C02": "Science", "C99": "Tech" }' | ConvertFrom-Json
$chosen = Resolve-ChosenCategories -Answer $ans -KeyMap $keyMap -ArticlesByCategory $m.Articles -Labels $labels
Assert 'label answer, case ignored, mapped to the category name' ($chosen['https://ex.com/co2?utm_source=x'] -eq 'Science')
Assert 'single-category items are not moved by the answer' (-not $chosen.ContainsKey('https://ex.com/only-tech'))
Assert 'unknown keys ignored' ($chosen.Count -eq 1)
$bad = Resolve-ChosenCategories -Answer ('{ "C01": "Robotics" }' | ConvertFrom-Json) -KeyMap $keyMap -ArticlesByCategory $m.Articles -Labels $labels
Assert 'a category outside the candidates is refused' ($bad.Count -eq 0)
Assert 'no answer: nothing chosen' ((Resolve-ChosenCategories -Answer $null -KeyMap $keyMap -ArticlesByCategory $m.Articles).Count -eq 0)
$moved = Set-ChosenCategories -ArticlesByCategory $m.Articles -Chosen $chosen
Assert 'the item moves to the chosen category' (@($moved.Science | Where-Object Title -eq 'CO2').Count -eq 1 -and @($moved.Tech | Where-Object Title -eq 'CO2').Count -eq 0)
Assert 'category order kept, empty categories dropped' (($moved.Keys -join ',') -eq 'Tech,Science')
$stay = Set-ChosenCategories -ArticlesByCategory $m.Articles -Chosen @{ 'https://ex.com/co2?utm_source=x' = 'Robotics' }
Assert 'fallback: an invalid choice leaves it in its first candidate' (@($stay.Tech | Where-Object Title -eq 'CO2').Count -eq 1)

''
"RESULT: $script:Pass checks passed, $script:Fail failure(s)"
exit $(if ($script:Fail -gt 0) { 1 } else { 0 })
