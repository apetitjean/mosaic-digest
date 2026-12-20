# Mosaic.Config.ps1 — names of the settings and their migration (issue #19). Dot-sourced by the generator, the
# digest, the worker and tools/Update-MosaicConfig.ps1; needs lib/Mosaic.Storage.ps1 (atomic writes).
#
# Some settings had French names. They are renamed, and the old names are handled twice:
# - in memory: Rename-SettingKey (.env) and Rename-ProfileKey (profile.json) give the old value under the new
#   name when a file was not migrated yet, so a run never misses a setting (old names read until Mosaic 2.0);
# - on disk: Invoke-ConfigMigration rewrites .env, the old ui/.env and every users/*/profile.json, once, with a
#   backup of each file it changes (<file>.pre-migration-<yyyyMMdd-HHmmss>), and records CONFIG_SCHEMA in .env.
# The interface has the same tables (ui/config.py); tests/unit/ConfigMigration.Tests.ps1 checks they match.

$script:ConfigSchema = 2

$script:RenamedEnvKey = [ordered]@{
    'OLLAMA_MODEL_RESUMES'     = 'OLLAMA_MODEL_SUMMARIES'
    'OLLAMA_NUM_CTX_RESUMES'   = 'OLLAMA_NUM_CTX_SUMMARIES'
    'OLLAMA_THINK_RESUMES'     = 'OLLAMA_THINK_SUMMARIES'
    'DEFAULT_RESUMES_PROVIDER' = 'DEFAULT_SUMMARIES_PROVIDER'
    'RESUME_BATCH_SIZE'        = 'SUMMARY_BATCH_SIZE'
}

$script:RenamedProfileKey = [ordered]@{
    'a_retenir_max'    = 'highlights_max'
    'think_resumes'    = 'think_summaries'
    'or_resumes_model' = 'or_summaries_model'
    'model_resumes'    = 'model_summaries'
}

# Keys of each entry of compare_variants (profile.json)
$script:RenamedVariantKey = [ordered]@{
    'resumes_provider' = 'summaries_provider'
    'resumes_model'    = 'summaries_model'
}

function Rename-SettingKey {
    <# Moves old keys of a .env hashtable to their new names (the new one wins when both are set).
       Returns the old names found. #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Setting)
    $found = @()
    foreach ($old in $script:RenamedEnvKey.Keys) {
        if (-not $Setting.Contains($old)) { continue }
        $new = $script:RenamedEnvKey[$old]
        if (-not $Setting.Contains($new) -or "$($Setting[$new])" -eq '') { $Setting[$new] = $Setting[$old] }
        $Setting.Remove($old)
        $found += $old
    }
    return $found
}

function Rename-ObjectKey {
    <# Renames the keys of one object (PSCustomObject from ConvertFrom-Json, or a dictionary) with $Table,
       keeping their place in a dictionary. Returns "old → new" for each key renamed. #>
    param([Parameter(Mandatory)][AllowNull()]$Object, [Parameter(Mandatory)][System.Collections.IDictionary]$Table)
    $done = @()
    if ($null -eq $Object) { return }
    if ($Object -is [System.Collections.IDictionary]) {
        $keys = @($Object.Keys)
        if (-not ($keys | Where-Object { $Table.Contains($_) })) { return }
        $copy = [ordered]@{}
        foreach ($k in $keys) { $copy[$k] = $Object[$k] }
        $Object.Clear()
        foreach ($k in $keys) {
            if ($Table.Contains($k)) {
                $new = $Table[$k]; $done += "$k → $new"
                if ($keys -contains $new) { continue }   # the new key, already there, wins
                $Object[$new] = $copy[$k]
            } else {
                $Object[$k] = $copy[$k]
            }
        }
        return $done
    }
    foreach ($old in @($Table.Keys)) {
        $prop = $Object.PSObject.Properties[$old]
        if (-not $prop) { continue }
        $new = $Table[$old]
        if (-not $Object.PSObject.Properties[$new]) {
            $Object | Add-Member -NotePropertyName $new -NotePropertyValue $prop.Value -Force
        }
        $Object.PSObject.Properties.Remove($old)
        $done += "$old → $new"
    }
    return $done
}

function Rename-ProfileKey {
    <# Renames the old keys of a profile (and of its compare_variants entries). Returns "old → new" for each. #>
    param([Parameter(Mandatory)][AllowNull()]$Profile)
    $done = @(Rename-ObjectKey -Object $Profile -Table $script:RenamedProfileKey)
    $variants = if ($Profile -is [System.Collections.IDictionary]) { $Profile['compare_variants'] }
                elseif ($Profile -and $Profile.PSObject.Properties['compare_variants']) { $Profile.compare_variants }
    foreach ($variant in @($variants | Where-Object { $_ })) {
        $done += @(Rename-ObjectKey -Object $variant -Table $script:RenamedVariantKey | ForEach-Object { "compare_variants: $_" })
    }
    return $done
}

function Write-MigrationLog([string]$Message, [string]$Level = 'INFO') {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [$Level] [MIGRATION] $Message"
    if ($env:MOSAIC_LOG_FILE) { try { Add-Content -Path $env:MOSAIC_LOG_FILE -Value $line -Encoding UTF8 } catch { } }
    Write-Host $line
}

function Backup-ConfigFile {
    <# Copies a file before it is migrated; the copy of a private file (.env) stays private. #>
    param([Parameter(Mandatory)][string]$Path, [switch]$Private)
    $backup = "$Path.pre-migration-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    [System.IO.File]::Copy($Path, $backup, $true)
    if ($Private -and -not $IsWindows) {
        [System.IO.File]::SetUnixFileMode($backup, [System.IO.UnixFileMode]'UserRead, UserWrite')
    }
    return $backup
}

function Update-EnvFile {
    <# Renames the old keys of one .env file in place (active and commented lines), and with -RecordSchema sets
       CONFIG_SCHEMA. Writes only when something changes: backup first, then an atomic and private write. #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Shown, [switch]$RecordSchema)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $text  = [System.IO.File]::ReadAllText($Path)
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($l in ($text -split "`r?`n")) { $lines.Add($l) }
    if ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -eq '') { $lines.RemoveAt($lines.Count - 1) }

    $keyRe  = '^\s*(#\s*)?([A-Z][A-Z0-9_]*)\s*='
    $active = @{}; $named = @{}
    foreach ($l in $lines) {
        if ($l -match $keyRe) { $named[$Matches[2]] = $true; if (-not $Matches[1]) { $active[$Matches[2]] = $true } }
    }
    $notes = @(); $out = [System.Collections.Generic.List[string]]::new()
    foreach ($l in $lines) {
        if ($l -match $keyRe -and $script:RenamedEnvKey.Contains($Matches[2])) {
            $old = $Matches[2]; $new = $script:RenamedEnvKey[$old]; $commented = [bool]$Matches[1]
            if (($commented -and $named[$new]) -or (-not $commented -and $active[$new])) {
                if (-not $commented) { $notes += "$old dropped: $new is already set" }
                continue
            }
            $out.Add(($l -replace "^(\s*(?:#\s*)?)$old(\s*=)", "`${1}$new`${2}"))
            if (-not $commented) { $notes += "$old → $new" }
            continue
        }
        $out.Add($l)
    }
    if ($RecordSchema) {
        $i = -1
        for ($k = 0; $k -lt $out.Count; $k++) { if ($out[$k] -match '^\s*CONFIG_SCHEMA\s*=') { $i = $k } }
        $schemaLine = "CONFIG_SCHEMA=$script:ConfigSchema"
        if ($i -lt 0) { $out.Add($schemaLine); $notes += "CONFIG_SCHEMA set to $script:ConfigSchema" }
        elseif ($out[$i].Trim() -ne $schemaLine) {
            $current = ($out[$i] -split '=', 2)[1].Trim()
            if (-not ($current -match '^\d+$' -and [int]$current -ge $script:ConfigSchema)) { $out[$i] = $schemaLine; $notes += "CONFIG_SCHEMA set to $script:ConfigSchema" }
        }
    }
    $newText = ($out -join "`n") + "`n"
    if ($newText -eq $text) { return $false }
    $renamed = @($notes | Where-Object { $_ -notlike 'CONFIG_SCHEMA*' })
    if (-not $PSCmdlet.ShouldProcess($Shown, "Rename settings: $($notes -join '; ')")) { return $false }
    if ($renamed) {
        $backup = Backup-ConfigFile -Path $Path -Private
        Write-MigrationLog "$Shown backed up as $(Split-Path $backup -Leaf)"
    }
    Write-TextAtomic -Path $Path -Text $newText -Private
    foreach ($n in $notes) { Write-MigrationLog "${Shown}: $n" $(if ($n -like '*already set*') { 'WARN' } else { 'INFO' }) }
    return $true
}

function Update-ProfileFile {
    <# Renames the old keys of one profile.json. A damaged file is left as it is (ERROR in the log). #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Shown)
    $text = [System.IO.File]::ReadAllText($Path)
    try { $p = $text | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
    catch { Write-MigrationLog "${Shown}: not valid JSON, left as it is ($($_.Exception.Message))" 'ERROR'; return $false }
    if ($p -isnot [System.Collections.IDictionary]) { Write-MigrationLog "${Shown}: not a JSON object, left as it is" 'ERROR'; return $false }
    $done = @(Rename-ProfileKey -Profile $p)
    if (-not $done) { return $false }
    if (-not $PSCmdlet.ShouldProcess($Shown, "Rename settings: $($done -join '; ')")) { return $false }
    $backup = Backup-ConfigFile -Path $Path
    Write-MigrationLog "$Shown backed up as $(Split-Path $backup -Leaf)"
    Write-TextAtomic -Path $Path -Text ($p | ConvertTo-Json -Depth 32)
    foreach ($d in $done) { Write-MigrationLog "${Shown}: $d" }
    return $true
}

function Invoke-ConfigMigration {
    <# Migrates .env, the old ui/.env and every users/*/profile.json under $Root. Safe to run at every start:
       a file already migrated is not written again. Returns the number of files changed. #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Root)
    $changed = 0
    if (Update-EnvFile -Path (Join-Path $Root '.env') -Shown '.env' -RecordSchema -WhatIf:$WhatIfPreference) { $changed++ }
    if (Update-EnvFile -Path (Join-Path $Root 'ui/.env') -Shown 'ui/.env' -WhatIf:$WhatIfPreference) { $changed++ }
    $users = Join-Path $Root 'users'
    if (Test-Path -LiteralPath $users) {
        foreach ($dir in Get-ChildItem -LiteralPath $users -Directory | Sort-Object Name) {
            if ($dir.LinkType) { continue }   # never follow a link out of users/ (invariant 8)
            $file = Join-Path $dir.FullName 'profile.json'
            if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { continue }
            if (Update-ProfileFile -Path $file -Shown "users/$($dir.Name)/profile.json" -WhatIf:$WhatIfPreference) { $changed++ }
        }
    }
    return $changed
}
