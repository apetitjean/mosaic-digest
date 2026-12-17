#Requires -Version 7
<#
.SYNOPSIS
    Builds a demo newsletter with no LLM and no e-mail, to try Mosaic in a minute.
.DESCRIPTION
    Creates a temporary "demo-<lang>" reader (every category of feeds.json, weather block on),
    collects the real feeds, then runs the generator with -MockAI: simulated scores and summaries,
    nothing sent, nothing marked as seen. The HTML is written to the demo/ folder; the temporary
    reader and its archives are removed afterwards (-Keep to keep them).
    Missing .env or feeds.json are created from their .example templates.
.EXAMPLE
    pwsh tools/Invoke-Demo.ps1
    pwsh tools/Invoke-Demo.ps1 -Language fr -City Lyon
    docker compose run --rm worker pwsh tools/Invoke-Demo.ps1 -Language de -City Berlin
#>
param(
    [string]$Language = '',
    [string]$City = 'Paris',
    [string]$CountryCode = '',
    [switch]$Keep
)
$ErrorActionPreference = 'Stop'
$Root = if ($env:MOSAIC_DIR) { $env:MOSAIC_DIR.TrimEnd('/') } else { Split-Path $PSScriptRoot -Parent }

foreach ($pair in @(@('.env', '.env.example'), @('feeds.json', 'feeds.example.json'))) {
    $target = Join-Path $Root $pair[0]
    if (-not (Test-Path $target)) {
        Copy-Item (Join-Path $Root $pair[1]) $target
        Write-Host "Created $($pair[0]) from $($pair[1])"
    }
}

if (-not $Language) {
    $line = Get-Content (Join-Path $Root '.env') | Where-Object { $_ -match '^\s*DEFAULT_LANGUAGE\s*=' } | Select-Object -First 1
    $Language = if ($line) { ($line -split '=', 2)[1].Trim() } else { 'en' }
}
$Language = $Language.ToLowerInvariant()
if (-not $CountryCode) {
    $CountryCode = switch ($Language) { 'fr' { 'FR' } 'de' { 'DE' } 'es' { 'ES' } 'it' { 'IT' } 'pt' { 'PT' } 'nl' { 'NL' } default { 'FR' } }
}

$feeds   = Get-Content (Join-Path $Root 'feeds.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$cats    = @($feeds.categories | ForEach-Object { $_.name })
$demoId  = "demo-$Language"
$userDir = Join-Path $Root "users/$demoId"
$created = -not (Test-Path $userDir)
$demoName   = "Demo $($Language.ToUpperInvariant())"
$archiveDir = Join-Path $Root "archives/$demoId"   # the generator names it after the reader's folder
$archiveNew = -not (Test-Path $archiveDir)
if ($created) {
    New-Item -ItemType Directory -Path $userDir -Force | Out-Null
    [ordered]@{
        name                 = $demoName
        email                = 'demo@example.invalid'
        enabled              = $true
        language             = $Language
        categories           = $cats
        max_per_cat          = 3
        max_videos_per_cat   = 1
        description          = 'Curious reader interested in AI, software, robotics and home automation.'
        weather_enabled      = $true
        weather_city         = $City
        weather_country_code = $CountryCode
        weather_ephemeris    = $true
        weather_nameday      = $true
    } | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $userDir 'profile.json') -Encoding UTF8
}

$outDir = Join-Path $Root 'demo'
$env:MOSAIC_TEST_OUTPUT_DIR = $outDir
$start = Get-Date
Write-Host "Generating a demo newsletter ($Language) — collecting the feeds takes a minute..."
& pwsh -NoProfile -File (Join-Path $Root 'Invoke-NewsletterGeneration.ps1') -User $demoId -MockAI
$exit = $LASTEXITCODE

if (-not $Keep -and $created) {
    Remove-Item $userDir -Recurse -Force -ErrorAction SilentlyContinue
    if ($archiveNew) { Remove-Item $archiveDir -Recurse -Force -ErrorAction SilentlyContinue }
}

$html = Get-ChildItem $outDir -Filter "newsletter-test-$demoId-*.html" -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -ge $start.AddSeconds(-5) } | Sort-Object LastWriteTime | Select-Object -Last 1
if ($exit -ne 0 -or -not $html) {
    Write-Host "Demo failed (exit code $exit): see the log ($($env:MOSAIC_LOG_FILE ?? '/var/log/newsletter.log'))."
    exit 1
}
Write-Host "Demo newsletter: $($html.FullName)"
Write-Host "Open it in a browser. Scores and summaries are simulated: connect Ollama for the real thing."
