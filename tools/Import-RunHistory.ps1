#Requires -Version 7
<#
.SYNOPSIS
    Adds the newsletters of old log files to the run history (Statistics page).
.DESCRIPTION
    The run history starts with version 1.6.0. This script reads older logs of Mosaic and records each newsletter
    found: times, models, items. With -OllamaLog, also the tokens, the speed, the threads and the version of Ollama.
    It can be run again: a newsletter already recorded by Mosaic is never touched, one imported before is replaced.
    Only the subscribers that still exist are imported. -WhatIf counts and changes nothing.
.PARAMETER LogFile
    Logs of Mosaic, the current one or older ones.
.PARAMETER Utc
    The times of these logs are in UTC (a machine whose clock shows UTC). Local time otherwise.
.PARAMETER OllamaLog
    Output of: journalctl -u ollama --no-pager -o short-iso
.EXAMPLE
    docker compose exec worker pwsh tools/Import-RunHistory.ps1 -LogFile /var/log/mosaic/newsletter.log -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string[]]$LogFile,
    [switch]$Utc,
    [string]$OllamaLog = '',
    [string]$Root = $(if ($env:MOSAIC_DIR) { $env:MOSAIC_DIR.TrimEnd('/') } else { Split-Path $PSScriptRoot -Parent })
)
$ErrorActionPreference = 'Stop'
$lib = Join-Path (Split-Path $PSScriptRoot -Parent) 'lib'
. "$lib/Mosaic.Storage.ps1"
. "$lib/Mosaic.State.ps1"
. "$lib/Mosaic.RunImport.ps1"

foreach ($f in @($LogFile) + @($OllamaLog | Where-Object { $_ })) { if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { throw "File not found: $f" } }
$known = @(Get-ChildItem (Join-Path $Root 'users') -Directory -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName 'profile.json') } | ForEach-Object { $_.Name })
$calls = if ($OllamaLog) { @(ConvertFrom-OllamaLog -Path (Convert-Path -LiteralPath $OllamaLog)) } else { @() }
if ($OllamaLog) { Write-Output "Ollama: $($calls.Count) call(s) read" }
foreach ($f in $LogFile) {
    $all = @(ConvertFrom-MosaicLog -Path (Convert-Path -LiteralPath $f) -Utc:$Utc -OllamaCall $calls)
    $records = @($all | Where-Object { $_.user -in $known })
    $measured = @($records | Where-Object { @($_.llm | Where-Object { $_.Contains('tokens_per_second') }).Count }).Count
    Write-Output "${f}: $($records.Count) newsletter(s), $measured with the speed of the models, $($all.Count - $records.Count) of unknown subscribers left out"
    if ($records.Count -eq 0) { continue }
    if ($PSCmdlet.ShouldProcess((Join-Path $Root 'state/mosaic.db'), "import $($records.Count) newsletter(s)")) {
        $r = Invoke-StateDb -Root $Root -Command 'run-import' -Data @{ records = $records }
        Write-Output "  added: $($r.added), replaced: $($r.replaced), already recorded by Mosaic: $($r.kept)"
    }
}
