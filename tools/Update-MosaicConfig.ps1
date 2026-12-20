#Requires -Version 7
<#
.SYNOPSIS
    Renames the old (French) setting names of a Mosaic folder to their English names.
.DESCRIPTION
    Rewrites .env, the old ui/.env and every users/*/profile.json that still use an old name
    (OLLAMA_MODEL_RESUMES, a_retenir_max…; the tables are in lib/Mosaic.Config.ps1), and records
    CONFIG_SCHEMA in .env. Each file changed is first copied as <file>.pre-migration-<yyyyMMdd-HHmmss>;
    writes are atomic and .env stays private (0600). A damaged profile is left as it is, with an ERROR.
    The worker runs it at every start: a file already migrated is not written again. [MIGRATION] lines
    go to MOSAIC_LOG_FILE.
.PARAMETER Root
    Mosaic folder (default: MOSAIC_DIR, else the parent of tools/).
.EXAMPLE
    pwsh tools/Update-MosaicConfig.ps1 -WhatIf
    Shows what would be renamed, without changing anything.
#>
[CmdletBinding(SupportsShouldProcess)]
param([string]$Root = $(if ($env:MOSAIC_DIR) { $env:MOSAIC_DIR.TrimEnd('/') } else { Split-Path $PSScriptRoot -Parent }))

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../lib/Mosaic.Storage.ps1')
. (Join-Path $PSScriptRoot '../lib/Mosaic.Config.ps1')

try {
    $changed = Invoke-ConfigMigration -Root $Root -WhatIf:$WhatIfPreference
    if ($changed -and -not $WhatIfPreference) { Write-MigrationLog "$changed file(s) migrated to the English setting names" }
    exit 0
} catch {
    Write-MigrationLog "Migration stopped: $($_.Exception.Message)" 'ERROR'
    exit 1
}
