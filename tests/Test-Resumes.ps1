#Requires -Version 7
<#
.SYNOPSIS
    Tests of the targeted summary retry, the think option and the per-language prompts
    (Invoke-NewsletterGeneration.ps1), without Ollama.
.DESCRIPTION
    The main script runs as soon as it is loaded: the functions under test are extracted from its AST,
    then the model call is replaced by a fake whose omissions are controlled.
.EXAMPLE
    pwsh ./tests/Test-Resumes.ps1
#>
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$script:Pass = 0; $script:Fail = 0
function Assert([string]$Label, $Cond, [string]$Detail = '') {
    if ($Cond) { $script:Pass++; "  ok    $Label" } else { $script:Fail++; "  FAIL  $Label $Detail" }
}
function Section([string]$Title) { ''; "== $Title" }

# ─── Load the functions under test ────────────────────────────────────────────
$errs = $null
$ast  = [System.Management.Automation.Language.Parser]::ParseFile("$Repo/Invoke-NewsletterGeneration.ps1", [ref]$null, [ref]$errs)
Assert 'the main script is syntactically valid' (@($errs).Count -eq 0)

# Test doubles (defined before the import: real functions with the same name would replace them)
$script:Logs = [System.Collections.Generic.List[string]]::new()
function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = ''); $script:Logs.Add("$Level $Message") }
$script:LastBody = ''
function Invoke-RestMethod { param($Uri, $Method, $Body, $ContentType, $TimeoutSec); $script:LastBody = [System.Text.Encoding]::UTF8.GetString($Body); return [pscustomobject]@{ response = 'ok' } }

. (Join-Path $Repo 'Mosaic-I18n.ps1')
foreach ($name in 'ConvertTo-OptionalBool', 'Get-EffectiveThink', 'Get-EffectiveScoreOffset', 'Build-ArticleIndex', 'Invoke-LLMCall', 'Invoke-OllamaResumes', 'Invoke-OllamaScoring', 'Invoke-OllamaFaitsMarquants', 'Resolve-ChosenCategories') {
    $f = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
    if (-not $f) { throw "Function not found in the script: $name" }
    Invoke-Expression $f.Extent.Text
}
$script:MockAI            = [System.Management.Automation.SwitchParameter]::new($false)
$script:ResumeBatchSize   = 15
$script:OllamaModelResumes = 'test-model'
$script:OllamaUrl         = 'http://ollama.test/api/generate'
$script:OllamaThinkResumes = $null
$script:OllamaThinkScoring = $null
$script:ScoreOffset = 0
$script:OllamaModelScoring = 'test-model'
$BaseDir = $Repo
Import-MosaicStrings -BaseDir $Repo -Lang 'fr'

# ─── 1. .env option ───────────────────────────────────────────────────────────
Section 'ConvertTo-OptionalBool'
$cases = @(
    @('true', $true), @('TRUE', $true), @('false', $false), @('False', $false), @('', $null), @('yes', $null), @('xyz', $null)
)
foreach ($c in $cases) {
    $k = $c[0]; $exp = $c[1]
    $r = ConvertTo-OptionalBool $k
    Assert "'$k' -> $(if ($null -eq $exp) { 'absent' } else { $exp })" ((($null -eq $exp) -and ($null -eq $r)) -or (($null -ne $exp) -and ($r -is [bool]) -and ($r -eq $exp)))
}
Assert '$null value -> absent' ($null -eq (ConvertTo-OptionalBool $null))

# ─── 2. think parameter sent to Ollama ────────────────────────────────────────
Section 'Invoke-LLMCall: think parameter'
$null = Invoke-LLMCall -Provider 'ollama' -Model 'm' -Prompt 'p'
$b = $script:LastBody | ConvertFrom-Json
Assert 'no think in the body by default (model behaviour unchanged)' (-not $b.PSObject.Properties['think'])
$null = Invoke-LLMCall -Provider 'ollama' -Model 'm' -Prompt 'p' -Think $false
$b = $script:LastBody | ConvertFrom-Json
Assert 'think=false sent' ($b.PSObject.Properties['think'] -and $b.think -eq $false)
$null = Invoke-LLMCall -Provider 'ollama' -Model 'm' -Prompt 'p' -Think $true
$b = $script:LastBody | ConvertFrom-Json
Assert 'think=true sent' ($b.PSObject.Properties['think'] -and $b.think -eq $true)
Assert 'the rest of the body is intact (model, temperature, stream)' ($b.model -eq 'm' -and $b.stream -eq $false -and $b.options.temperature -eq 0.3)

# ─── 3. Fake model for the summaries ──────────────────────────────────────────
$script:Calls = [System.Collections.Generic.List[object]]::new()
$script:FirstCallOmit = @()   # titles omitted on the first call only
$script:AlwaysOmit    = @()   # titles omitted on every call
$script:Mode          = 'normal'   # normal | invalidfirst | flatfirst
$script:ItemRegex     = '(?m)^- (?:CLE|KEY): (C\d+)\r?\n  (?:TITRE|TITLE): ([^\r\n]+)'
function Invoke-LLMCall {
    param([string]$Provider = 'ollama', [string]$Model, [string]$Prompt, [double]$Temperature = 0.3, [object]$Think = $null)
    $items = @([regex]::Matches($Prompt, $script:ItemRegex) | ForEach-Object { [pscustomobject]@{ Key = $_.Groups[1].Value; Title = $_.Groups[2].Value.Trim() } })
    $script:Calls.Add([pscustomobject]@{ Titles = @($items.Title); Think = $Think; Temperature = $Temperature; Prompt = $Prompt })
    $n = $script:Calls.Count
    if ($script:Mode -eq 'invalidfirst' -and $n -eq 1) { return '{ "resumes": { "C01": "text with "unescaped" quotes" ' }
    $res = [ordered]@{}
    foreach ($it in $items) {
        if ($script:AlwaysOmit -contains $it.Title) { continue }
        if ($n -eq 1 -and $script:FirstCallOmit -contains $it.Title) { continue }
        $res[$it.Key] = "Summary of $($it.Title)"
    }
    if ($script:Mode -eq 'flatfirst' -and $n -eq 1) { return ($res | ConvertTo-Json -Compress) }
    return (@{ resumes = $res } | ConvertTo-Json -Compress)
}
function New-Articles {
    $mk = { param($i) [pscustomobject]@{ Title = "Article $i"; Link = "https://test/$i"; Feed = 'Source'; Date = [datetime]'2026-10-03'; Summary = "context $i" } }
    $d = [ordered]@{}
    $d['Cat A'] = @((& $mk 1), (& $mk 2), (& $mk 3))
    $d['Cat B'] = @((& $mk 4), (& $mk 5), (& $mk 6))
    return $d
}
$testProfile = [pscustomobject]@{ name = 'Test'; language = 'fr'; max_per_cat = 6 }
$template = "Summarise {{ARTICLE_COUNT}} articles for {{USER_NAME}} in {{LANGUAGE}}.`n{{ARTICLES}}`nMax {{MAX_PER_CAT}}"
function Reset-Mock { $script:Calls.Clear(); $script:Logs.Clear(); $script:FirstCallOmit = @(); $script:AlwaysOmit = @(); $script:Mode = 'normal' }
function Invoke-Test { param([switch]$NoTargetedRetry) Invoke-OllamaResumes -ArticlesByCategory (New-Articles) -PromptTemplate $template -Profile $testProfile -NoTargetedRetry:$NoTargetedRetry }

# ─── 4. Every summary present ─────────────────────────────────────────────────
Section 'Summaries: complete answer'
Reset-Mock
$r = Invoke-Test
Assert 'a single model call' ($script:Calls.Count -eq 1) "($($script:Calls.Count))"
Assert '6 summaries, keyed by the article link' ($r.ResumesMap.Count -eq 6 -and $r.ResumesMap['https://test/4'] -eq 'Summary of Article 4')

# ─── 5. think passed by the summaries ─────────────────────────────────────────
Section 'Summaries: think option'
Reset-Mock; $script:OllamaThinkResumes = $false
$null = Invoke-Test
Assert 'think=false passed to the model when OLLAMA_THINK_RESUMES=false' ($script:Calls[0].Think -is [bool] -and $script:Calls[0].Think -eq $false)
Reset-Mock; $script:OllamaThinkResumes = $null
$null = Invoke-Test
Assert 'no think passed when the option is absent' ($null -eq $script:Calls[0].Think)

# ─── 6. Targeted retry ────────────────────────────────────────────────────────
Section 'Summaries: targeted retry on the missing articles'
Reset-Mock; $script:FirstCallOmit = @('Article 2', 'Article 5')
$r = Invoke-Test
Assert 'two calls: the full batch, then the retry' ($script:Calls.Count -eq 2) "($($script:Calls.Count))"
Assert 'the first call covers the 6 articles' ($script:Calls[0].Titles.Count -eq 6)
Assert 'the retry covers ONLY the 2 missing articles' ($script:Calls[1].Titles.Count -eq 2 -and ($script:Calls[1].Titles -contains 'Article 2') -and ($script:Calls[1].Titles -contains 'Article 5')) "($($script:Calls[1].Titles -join ' | '))"
Assert 'the 6 summaries are present, each on the right article' ($r.ResumesMap.Count -eq 6 -and $r.ResumesMap['https://test/2'] -eq 'Summary of Article 2' -and $r.ResumesMap['https://test/5'] -eq 'Summary of Article 5')
Assert 'the summaries of the first call are not overwritten' ($r.ResumesMap['https://test/1'] -eq 'Summary of Article 1' -and $r.ResumesMap['https://test/6'] -eq 'Summary of Article 6')
Assert 'the retry is logged as targeted' (@($script:Logs | Where-Object { $_ -match 'targeted retry' }).Count -eq 1)

Reset-Mock; $script:AlwaysOmit = @('Article 3')
$r = Invoke-Test
Assert 'article omitted on every call: bounded stop (1 call + at most 3 retries)' ($script:Calls.Count -ge 2 -and $script:Calls.Count -le 4) "($($script:Calls.Count))"
Assert 'persistent article without summary, the 5 others present, no error' ($r.ResumesMap.Count -eq 5 -and -not $r.ResumesMap.ContainsKey('https://test/3'))
Assert 'the persistent failure is logged' (@($script:Logs | Where-Object { $_ -match 'still missing' }).Count -ge 1)

Reset-Mock; $script:FirstCallOmit = @('Article 1')
$r = Invoke-Test -NoTargetedRetry
Assert '-NoTargetedRetry: the old full-batch retry is kept' ($script:Calls.Count -eq 2 -and $script:Calls[1].Titles.Count -eq 6 -and $r.ResumesMap.Count -eq 6) "($($script:Calls.Count) calls)"

# ─── 7. Cases where the full retry is still used ──────────────────────────────
Section 'Summaries: full retry kept when a targeted one makes no sense'
Reset-Mock; $script:Mode = 'invalidfirst'
$r = Invoke-Test
Assert 'invalid JSON: new attempt on the full batch' ($script:Calls.Count -eq 2 -and $script:Calls[1].Titles.Count -eq 6 -and $r.ResumesMap.Count -eq 6) "($($script:Calls.Count) calls)"
Reset-Mock; $script:Mode = 'flatfirst'
$r = Invoke-Test
Assert 'JSON without the "resumes" wrapper: full-batch retry, not targeted' ($script:Calls.Count -eq 2 -and $script:Calls[1].Titles.Count -eq 6 -and $r.ResumesMap.Count -eq 6) "($($script:Calls.Count) calls)"

# ─── 8. Per-user settings: think and score offset ─────────────────────────────
Section 'Get-EffectiveThink / Get-EffectiveScoreOffset'
$pNone = [pscustomobject]@{ name = 'T'; language = 'fr'; max_per_cat = 6 }
$pFalse = [pscustomobject]@{ name = 'T'; language = 'fr'; max_per_cat = 6; think_scoring = $false; think_resumes = $false; score_offset = 2 }
$pTrue = [pscustomobject]@{ name = 'T'; language = 'fr'; max_per_cat = 6; think_scoring = $true }
Assert 'profile without setting: global setting (absent → $null)' ($null -eq (Get-EffectiveThink $pNone 'think_scoring' $null))
Assert 'profile without setting: global setting (false)' ((Get-EffectiveThink $pNone 'think_scoring' $false) -eq $false)
Assert 'profile think_scoring=false overrides global true' ((Get-EffectiveThink $pFalse 'think_scoring' $true) -eq $false)
Assert 'profile think_scoring=true overrides global false' ((Get-EffectiveThink $pTrue 'think_scoring' $false) -eq $true)
Assert 'a non-boolean setting is ignored' ($null -eq (Get-EffectiveThink ([pscustomobject]@{ think_scoring = 'yes' }) 'think_scoring' $null))
$script:ScoreOffset = 1
Assert 'offset: profile without setting → global (1)' ((Get-EffectiveScoreOffset $pNone) -eq 1)
Assert 'offset: profile score_offset=2 wins' ((Get-EffectiveScoreOffset $pFalse) -eq 2)
$script:ScoreOffset = 0
Assert 'offset: 0 by default' ((Get-EffectiveScoreOffset $pNone) -eq 0)

Section 'Scoring: think and score offset'
$script:ScoreJson = '{"scores": {"C01": 3, "C02": 9, "C03": 5, "C04": 1}}'
function Invoke-LLMCall {
    param([string]$Provider = 'ollama', [string]$Model, [string]$Prompt, [double]$Temperature = 0.3, [object]$Think = $null)
    $script:Calls.Add([pscustomobject]@{ Think = $Think; Temperature = $Temperature; Model = $Model; Prompt = $Prompt })
    return $script:ScoreJson
}
function New-ScoringArticles {
    $mk = { param($i) [pscustomobject]@{ Title = "Article $i"; Link = "https://test/$i"; Feed = 'Source'; Date = [datetime]'2026-10-03'; Summary = "context $i" } }
    $d = [ordered]@{}; $d['Cat A'] = @((& $mk 1), (& $mk 2)); $d['Cat B'] = @((& $mk 3), (& $mk 4)); return $d
}
function Invoke-ScoringTest($Prof) { Invoke-OllamaScoring -ArticlesByCategory (New-ScoringArticles) -PromptTemplate $template -Profile $Prof }

$script:Calls.Clear(); $script:OllamaThinkScoring = $null; $script:ScoreOffset = 0
$r = Invoke-ScoringTest $pNone
Assert 'no setting: scores unchanged and no think sent' ($r.Scores['https://test/1'] -eq 3 -and $r.Scores['https://test/2'] -eq 9 -and $r.Scores['https://test/3'] -eq 5 -and $r.Scores['https://test/4'] -eq 1 -and $null -eq $script:Calls[0].Think)
Assert 'scoring temperature unchanged (0.2)' ($script:Calls[0].Temperature -eq 0.2)

$script:Calls.Clear()
$r = Invoke-ScoringTest $pFalse
Assert 'profile think_scoring=false: think=false sent' ($script:Calls[0].Think -is [bool] -and $script:Calls[0].Think -eq $false)
Assert 'offset +2: 3→5, 9→10 (clamped), 5→7, 1→3' ($r.Scores['https://test/1'] -eq 5 -and $r.Scores['https://test/2'] -eq 10 -and $r.Scores['https://test/3'] -eq 7 -and $r.Scores['https://test/4'] -eq 3) "($(($r.Scores.GetEnumerator() | Sort-Object Name | ForEach-Object { $_.Value }) -join ','))"
Assert 'the offset is logged' (@($script:Logs | Where-Object { $_ -match 'scores shifted by \+2' }).Count -ge 1)

$script:Calls.Clear(); $script:OllamaThinkScoring = $false; $script:ScoreOffset = -1
$r = Invoke-ScoringTest $pNone
Assert 'global setting: think=false and offset −1 (1 stays clamped to 1)' ($script:Calls[0].Think -eq $false -and $r.Scores['https://test/2'] -eq 8 -and $r.Scores['https://test/4'] -eq 1)
$script:OllamaThinkScoring = $null; $script:ScoreOffset = 0

Section 'Scoring: category choice for items found in several categories (issue #6)'
$script:Calls.Clear()
$r = Invoke-ScoringTest $pNone
Assert 'no candidates: no category rule in the prompt' ($script:Calls[0].Prompt -notmatch 'CATÉGORIES' -and $script:Calls[0].Prompt -notmatch '\{\{CATEGORY_RULE\}\}')
Assert 'no candidates: nothing chosen' ($r.Categories.Count -eq 0)
$d = New-ScoringArticles
$d['Cat A'][0] | Add-Member -NotePropertyName Candidates -NotePropertyValue @('Cat A', 'Cat B')
$script:ScoreJson = '{"scores": {"C01": 8, "C02": 9, "C03": 5, "C04": 1}, "categories": {"C01": "Cat B", "C02": "Cat B"}}'
$script:Calls.Clear()
$r = Invoke-OllamaScoring -ArticlesByCategory $d -PromptTemplate $template -Profile $pNone
Assert 'candidates listed under the item' ($script:Calls[0].Prompt -match 'CATÉGORIES : Cat A \| Cat B' -or $script:Calls[0].Prompt -match 'CATÉGORIES: Cat A \| Cat B')
Assert 'category rule added to the prompt' ($script:Calls[0].Prompt -match '"categories"')
Assert 'the model''s choice is kept' ($r.Categories['https://test/1'] -eq 'Cat B')
Assert 'a choice for a single-category item is ignored' (-not $r.Categories.ContainsKey('https://test/2'))
Assert 'scores still read' ($r.Scores['https://test/1'] -eq 8)
$script:ScoreJson = '{"scores": {"C01": 3, "C02": 9, "C03": 5, "C04": 1}}'

Section 'Highlights: follow the think setting of the summaries'
$script:Calls.Clear(); $script:ScoreJson = '{"faits": ["Fact one.", "Fact two."]}'
$top = @([pscustomobject]@{ Article = [pscustomobject]@{ Title = 'A1' }; Category = 'Cat A'; Score = 9; Key = 'k1' }, [pscustomobject]@{ Article = [pscustomobject]@{ Title = 'A2' }; Category = 'Cat B'; Score = 8; Key = 'k2' })
$f = Invoke-OllamaFaitsMarquants -TopArticles $top -ResumesMap @{ k1 = 'r1'; k2 = 'r2' } -Profile $pFalse
Assert 'profile think_resumes=false: think=false sent to the highlights' ($script:Calls[0].Think -eq $false -and $script:Calls[0].Temperature -eq 0.4 -and @($f).Count -eq 2)
$script:Calls.Clear()
$null = Invoke-OllamaFaitsMarquants -TopArticles $top -ResumesMap @{} -Profile $pNone
Assert 'profile without setting: no think sent to the highlights' ($null -eq $script:Calls[0].Think)

# ─── 9. Prompts follow the subscriber's language ──────────────────────────────
Section 'Per-language prompts'
$script:Calls.Clear()
$null = Invoke-ScoringTest $pNone
Assert 'French subscriber: French scoring prompt and French article labels' ($script:Calls[0].Prompt -match 'Note chaque article' -and $script:Calls[0].Prompt -match '- CLE: C01')
$null = Invoke-OllamaFaitsMarquants -TopArticles $top -ResumesMap @{ k1 = 'r1'; k2 = 'r2' } -Profile $pNone
Assert 'French subscriber: French highlights prompt, language "français"' ($script:Calls[1].Prompt -match 'fait marquant' -and $script:Calls[1].Prompt -match 'Langue : français' -and $script:Calls[1].Prompt -match '\[Catégorie : Cat A\]')

Import-MosaicStrings -BaseDir $Repo -Lang 'en'
$pEn = [pscustomobject]@{ name = 'T'; language = 'en'; max_per_cat = 6 }
$script:Calls.Clear()
$null = Invoke-ScoringTest $pEn
Assert 'English subscriber: English scoring prompt and English article labels' ($script:Calls[0].Prompt -match 'Rate each article' -and $script:Calls[0].Prompt -match '- KEY: C01' -and $script:Calls[0].Prompt -cnotmatch '- CLE:')
$null = Invoke-OllamaFaitsMarquants -TopArticles $top -ResumesMap @{ k1 = 'r1'; k2 = 'r2' } -Profile $pEn
Assert 'English subscriber: English highlights prompt, language "English"' ($script:Calls[1].Prompt -match 'key takeaway' -and $script:Calls[1].Prompt -match 'Language: English')

Import-MosaicStrings -BaseDir $Repo -Lang 'ru'
$pRu = [pscustomobject]@{ name = 'T'; language = 'ru'; max_per_cat = 6 }
$script:Calls.Clear()
$null = Invoke-OllamaFaitsMarquants -TopArticles $top -ResumesMap @{ k1 = 'r1'; k2 = 'r2' } -Profile $pRu
Assert 'language without its own files: English prompt asking for Russian' ($script:Calls[0].Prompt -match 'key takeaway' -and $script:Calls[0].Prompt -match 'Language: Russian')
Import-MosaicStrings -BaseDir $Repo -Lang 'fr'

Section 'Summaries: per-user setting'
$script:Calls.Clear(); Reset-Mock; $script:OllamaThinkResumes = $null
function Invoke-LLMCall {
    param([string]$Provider = 'ollama', [string]$Model, [string]$Prompt, [double]$Temperature = 0.3, [object]$Think = $null)
    $items = @([regex]::Matches($Prompt, $script:ItemRegex) | ForEach-Object { [pscustomobject]@{ Key = $_.Groups[1].Value; Title = $_.Groups[2].Value.Trim() } })
    $script:Calls.Add([pscustomobject]@{ Titles = @($items.Title); Think = $Think; Temperature = $Temperature })
    $res = [ordered]@{}; foreach ($it in $items) { $res[$it.Key] = "Summary of $($it.Title)" }
    return (@{ resumes = $res } | ConvertTo-Json -Compress)
}
$null = Invoke-OllamaResumes -ArticlesByCategory (New-Articles) -PromptTemplate $template -Profile $pFalse
Assert 'profile think_resumes=false: think=false sent to the summaries (no global value)' ($script:Calls[0].Think -eq $false)
$script:Calls.Clear()
$null = Invoke-OllamaResumes -ArticlesByCategory (New-Articles) -PromptTemplate $template -Profile $testProfile
Assert 'profile without setting: no think (previous behaviour)' ($null -eq $script:Calls[0].Think)


''
"RESULT: $script:Pass checks passed, $script:Fail failure(s)"
exit $(if ($script:Fail -gt 0) { 1 } else { 0 })
