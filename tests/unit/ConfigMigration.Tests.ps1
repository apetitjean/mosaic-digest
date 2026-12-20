#Requires -Version 7.4
# English names of the settings (issue #19): the renaming tables of lib/Mosaic.Config.ps1, the in-memory
# fallback for old names, and the automatic migration of .env and profile.json files
# (tools/Update-MosaicConfig.ps1, run by the worker at startup).

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    . "$(Get-RepoRoot)/lib/Mosaic.Storage.ps1"
    . "$(Get-RepoRoot)/lib/Mosaic.Config.ps1"
    $script:tool = Join-Path (Get-RepoRoot) 'tools/Update-MosaicConfig.ps1'

    function New-TestRoot {
        $root = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-migration-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path "$root/users" -Force | Out-Null
        return $root
    }
    function Set-TestProfile([string]$Root, [string]$Name, [string]$Json) {
        New-Item -ItemType Directory -Path "$Root/users/$Name" -Force | Out-Null
        [System.IO.File]::WriteAllText("$Root/users/$Name/profile.json", $Json)
    }
    function Invoke-TestMigration([string]$Root, [switch]$WhatIf) {
        $log = Join-Path $Root 'migration.log'
        $env:MOSAIC_LOG_FILE = $log
        try {
            $out = & pwsh -NoProfile -File $script:tool -Root $Root -WhatIf:$WhatIf 2>&1
            $code = $LASTEXITCODE
        } finally { Remove-Item Env:MOSAIC_LOG_FILE -ErrorAction SilentlyContinue }
        [pscustomobject]@{
            ExitCode = $code
            Output   = ($out | Out-String)
            Log      = if (Test-Path $log) { Get-Content $log -Raw } else { '' }
        }
    }
    function Get-Backup([string]$Path) { @(Get-ChildItem -Path "$Path.pre-migration-*" -Force -ErrorAction SilentlyContinue) }

    $script:oldEnv = @(
        '# Mosaic settings'
        'OLLAMA_URL=http://ollama:11434'
        '# Model of the summaries'
        'OLLAMA_MODEL_RESUMES=gemma4:e2b'
        'OLLAMA_NUM_CTX_RESUMES=20480'
        '# OLLAMA_THINK_RESUMES=false'
        'DEFAULT_RESUMES_PROVIDER=ollama'
        'RESUME_BATCH_SIZE=12'
        'SMTP_PASSWORD=s3cret'
    ) -join "`n"
    $script:oldProfile = @'
{
  "name": "Élodie",
  "a_retenir_max": 4,
  "think_resumes": false,
  "or_scoring_model": "model-a",
  "or_resumes_model": "model-b",
  "compare_variants": [
    {
      "name": "local",
      "scoring_provider": "ollama",
      "resumes_provider": "ollama",
      "resumes_model": "gemma4:e2b"
    }
  ],
  "categories": [
    "AI"
  ]
}
'@
}

Describe 'Renaming tables' {
    It 'renames every old name to an English one with no French word left' {
        foreach ($table in $script:RenamedEnvKey, $script:RenamedProfileKey, $script:RenamedVariantKey) {
            foreach ($new in $table.Values) { $new | Should-NotMatchString '(?i)resume|retenir|fait' }
        }
        $script:RenamedEnvKey['OLLAMA_MODEL_RESUMES'] | Should-Be 'OLLAMA_MODEL_SUMMARIES'
        $script:RenamedProfileKey['a_retenir_max'] | Should-Be 'highlights_max'
        $script:RenamedVariantKey['resumes_model'] | Should-Be 'summaries_model'
    }

    It 'gives the interface the same tables (ui/config.py)' {
        $py = Get-Content (Join-Path (Get-RepoRoot) 'ui/config.py') -Raw
        foreach ($pair in @(
                @{ Name = 'RENAMED_ENV_KEYS'; Table = $script:RenamedEnvKey },
                @{ Name = 'RENAMED_PROFILE_KEYS'; Table = $script:RenamedProfileKey },
                @{ Name = 'RENAMED_VARIANT_KEYS'; Table = $script:RenamedVariantKey })) {
            $block = [regex]::Match($py, "(?s)$($pair.Name)\s*=\s*\{(.*?)\}").Groups[1].Value
            $found = [ordered]@{}
            foreach ($m in [regex]::Matches($block, '"([^"]+)"\s*:\s*"([^"]+)"')) { $found[$m.Groups[1].Value] = $m.Groups[2].Value }
            ($found.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ';' |
                Should-Be (($pair.Table.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ';')
        }
    }
}

Describe 'Old names read in memory (fallback for one release)' {
    It 'moves an old .env key to its new name' {
        $cfg = @{ OLLAMA_MODEL_RESUMES = 'm1'; RESUME_BATCH_SIZE = '9'; OLLAMA_URL = 'u' }
        $found = Rename-SettingKey -Setting $cfg
        $cfg['OLLAMA_MODEL_SUMMARIES'] | Should-Be 'm1'
        $cfg['SUMMARY_BATCH_SIZE'] | Should-Be '9'
        $cfg.ContainsKey('OLLAMA_MODEL_RESUMES') | Should-BeFalse
        $found.Count | Should-Be 2
    }

    It 'keeps the new .env key when both are set' {
        $cfg = @{ OLLAMA_MODEL_RESUMES = 'old'; OLLAMA_MODEL_SUMMARIES = 'new' }
        $null = Rename-SettingKey -Setting $cfg
        $cfg['OLLAMA_MODEL_SUMMARIES'] | Should-Be 'new'
        $cfg.ContainsKey('OLLAMA_MODEL_RESUMES') | Should-BeFalse
    }

    It 'renames the keys of a profile read by ConvertFrom-Json, compare_variants included' {
        $p = $script:oldProfile | ConvertFrom-Json
        $found = Rename-ProfileKey -Profile $p
        $p.highlights_max | Should-Be 4
        $p.think_summaries | Should-BeFalse
        $p.or_summaries_model | Should-Be 'model-b'
        $p.compare_variants[0].summaries_model | Should-Be 'gemma4:e2b'
        $p.compare_variants[0].summaries_provider | Should-Be 'ollama'
        $p.PSObject.Properties['a_retenir_max'] | Should-BeNull
        $p.compare_variants[0].PSObject.Properties['resumes_model'] | Should-BeNull
        $found.Count | Should-Be 5
    }

    It 'leaves a profile with the new names as it is' {
        $p = '{"highlights_max": 2, "think_summaries": true}' | ConvertFrom-Json
        @(Rename-ProfileKey -Profile $p).Count | Should-Be 0
        $p.highlights_max | Should-Be 2
    }
}

Describe 'The generator reads a profile not migrated yet' {
    BeforeAll {
        . (Get-ScriptFunction 'Invoke-NewsletterGeneration.ps1' 'Get-UserProfile')
        $script:DefaultLanguage = 'en'; $script:DefaultScoreThreshold = 7; $script:DefaultMinArticlesKept = 3
        $script:userDir = Join-Path $TestDrive 'olga'
        New-Item -ItemType Directory -Path $script:userDir -Force | Out-Null
        [System.IO.File]::WriteAllText("$script:userDir/profile.json", $script:oldProfile)
    }

    It 'gives the old values under the new names' {
        $p = Get-UserProfile $script:userDir
        $p.highlights_max | Should-Be 4
        $p.think_summaries | Should-BeFalse
        $p.or_summaries_model | Should-Be 'model-b'
        $p.compare_variants[0].summaries_model | Should-Be 'gemma4:e2b'
    }
}

Describe 'Update-MosaicConfig.ps1' {
    BeforeEach { $script:root = New-TestRoot }
    AfterEach  { Remove-Item $script:root -Recurse -Force -ErrorAction SilentlyContinue }

    It 'renames the .env keys in place, keeps comments, order and values, and records the schema' {
        [System.IO.File]::WriteAllText("$root/.env", $script:oldEnv + "`n")
        $r = Invoke-TestMigration $root
        $r.ExitCode | Should-Be 0
        $lines = Get-Content "$root/.env"
        $lines | Should-BeCollection @(
            '# Mosaic settings'
            'OLLAMA_URL=http://ollama:11434'
            '# Model of the summaries'
            'OLLAMA_MODEL_SUMMARIES=gemma4:e2b'
            'OLLAMA_NUM_CTX_SUMMARIES=20480'
            '# OLLAMA_THINK_SUMMARIES=false'
            'DEFAULT_SUMMARIES_PROVIDER=ollama'
            'SUMMARY_BATCH_SIZE=12'
            'SMTP_PASSWORD=s3cret'
            'CONFIG_SCHEMA=2'
        )
    }

    It 'keeps a backup of the old .env, private like the .env itself' {
        [System.IO.File]::WriteAllText("$root/.env", $script:oldEnv + "`n")
        $null = Invoke-TestMigration $root
        $backup = Get-Backup "$root/.env"
        $backup.Count | Should-Be 1
        (Get-Content $backup[0].FullName -Raw) | Should-Be ($script:oldEnv + "`n")
        if (-not $IsWindows) {
            $private = [System.IO.UnixFileMode]'UserRead, UserWrite'
            [System.IO.File]::GetUnixFileMode("$root/.env") | Should-Be $private
            [System.IO.File]::GetUnixFileMode($backup[0].FullName) | Should-Be $private
        }
    }

    It 'drops the old key when the new one is already set, and says so' {
        [System.IO.File]::WriteAllText("$root/.env", "OLLAMA_MODEL_RESUMES=old`nOLLAMA_MODEL_SUMMARIES=new`n")
        $r = Invoke-TestMigration $root
        Get-Content "$root/.env" | Should-BeCollection @('OLLAMA_MODEL_SUMMARIES=new', 'CONFIG_SCHEMA=2')
        $r.Log | Should-MatchString '\[MIGRATION\].*OLLAMA_MODEL_RESUMES.*already'
    }

    It 'renames the profile keys, compare_variants included, and keeps the rest as it was' {
        Set-TestProfile $root 'elodie' $script:oldProfile
        $r = Invoke-TestMigration $root
        $r.ExitCode | Should-Be 0
        $text = Get-Content "$root/users/elodie/profile.json" -Raw
        $text | Should-NotMatchString 'resumes|a_retenir'
        $expected = $script:oldProfile -replace '"a_retenir_max"', '"highlights_max"' -replace '"think_resumes"', '"think_summaries"' `
            -replace '"or_resumes_model"', '"or_summaries_model"' -replace '"resumes_provider"', '"summaries_provider"' -replace '"resumes_model"', '"summaries_model"'
        ($text.Trim() -replace "`r`n", "`n") | Should-Be ($expected.Trim() -replace "`r`n", "`n")
        (Get-Backup "$root/users/elodie/profile.json").Count | Should-Be 1
        $r.Log | Should-MatchString '\[MIGRATION\] users/elodie/profile.json: a_retenir_max → highlights_max'
    }

    It 'leaves a damaged profile untouched, logs an ERROR and migrates the others' {
        Set-TestProfile $root 'broken' '{"a_retenir_max": 3,'
        Set-TestProfile $root 'fine' '{"a_retenir_max": 2}'
        $r = Invoke-TestMigration $root
        Get-Content "$root/users/broken/profile.json" -Raw | Should-Be '{"a_retenir_max": 3,'
        (Get-Backup "$root/users/broken/profile.json").Count | Should-Be 0
        (Get-Content "$root/users/fine/profile.json" -Raw | ConvertFrom-Json).highlights_max | Should-Be 2
        $r.Log | Should-MatchString '\[ERROR\].*\[MIGRATION\].*users/broken/profile.json'
    }

    It 'changes nothing on a second run: no file written, no new backup' {
        [System.IO.File]::WriteAllText("$root/.env", $script:oldEnv + "`n")
        Set-TestProfile $root 'elodie' $script:oldProfile
        $null = Invoke-TestMigration $root
        $before = @(Get-ChildItem $root -Recurse -File -Force | Where-Object Name -ne 'migration.log' |
                    ForEach-Object { "$($_.FullName)|$($_.LastWriteTimeUtc.Ticks)" })
        Start-Sleep -Milliseconds 50
        $r = Invoke-TestMigration $root
        $after = @(Get-ChildItem $root -Recurse -File -Force | Where-Object Name -ne 'migration.log' |
                   ForEach-Object { "$($_.FullName)|$($_.LastWriteTimeUtc.Ticks)" })
        $after | Should-BeCollection $before
        $r.ExitCode | Should-Be 0
    }

    It 'only says what it would change with -WhatIf' {
        [System.IO.File]::WriteAllText("$root/.env", $script:oldEnv + "`n")
        Set-TestProfile $root 'elodie' $script:oldProfile
        $r = Invoke-TestMigration $root -WhatIf
        Get-Content "$root/.env" -Raw | Should-Be ($script:oldEnv + "`n")
        Get-Content "$root/users/elodie/profile.json" -Raw | Should-Be $script:oldProfile
        (Get-Backup "$root/.env").Count | Should-Be 0
        $r.Output | Should-MatchString 'OLLAMA_MODEL_RESUMES'
        $r.Output | Should-MatchString 'a_retenir_max'
    }

    It 'migrates the old ui/.env too, without recording the schema there' {
        New-Item -ItemType Directory -Path "$root/ui" -Force | Out-Null
        [System.IO.File]::WriteAllText("$root/ui/.env", "OLLAMA_MODEL_RESUMES=m`n")
        $null = Invoke-TestMigration $root
        Get-Content "$root/ui/.env" | Should-BeCollection @('OLLAMA_MODEL_SUMMARIES=m')
    }

    It 'does nothing without a .env or a profile (fresh install)' {
        $r = Invoke-TestMigration $root
        $r.ExitCode | Should-Be 0
        Test-Path "$root/.env" | Should-BeFalse
    }

    It 'records the schema of an up-to-date .env once, without a backup' {
        [System.IO.File]::WriteAllText("$root/.env", "OLLAMA_URL=u`n")
        $null = Invoke-TestMigration $root
        Get-Content "$root/.env" | Should-BeCollection @('OLLAMA_URL=u', 'CONFIG_SCHEMA=2')
        (Get-Backup "$root/.env").Count | Should-Be 0
    }

    It 'is run by the worker at startup, its lines in the shared log' {
        foreach ($d in 'tools', 'lib') { Copy-Item (Join-Path (Get-RepoRoot) $d) $root -Recurse }
        [System.IO.File]::WriteAllText("$root/.env", "OLLAMA_MODEL_RESUMES=m`n")
        $log = Join-Path $root 'worker.log'
        $psi = [System.Diagnostics.ProcessStartInfo]::new('pwsh')
        foreach ($a in '-NoProfile', '-File', "$root/tools/Start-MosaicWorker.ps1") { $psi.ArgumentList.Add($a) }
        $psi.Environment['MOSAIC_DIR'] = $root; $psi.Environment['MOSAIC_LOG_FILE'] = $log
        $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $worker = [System.Diagnostics.Process]::Start($psi)
        try {
            $deadline = (Get-Date).AddSeconds(30)
            while ((Get-Date) -lt $deadline -and -not ((Test-Path $log) -and (Get-Content $log -Raw) -match 'Started \(root')) { Start-Sleep -Milliseconds 200 }
        } finally { if (-not $worker.HasExited) { $worker.Kill($true) }; $worker.WaitForExit() }
        Get-Content "$root/.env" | Should-BeCollection @('OLLAMA_MODEL_SUMMARIES=m', 'CONFIG_SCHEMA=2')
        $text = Get-Content $log -Raw
        $text | Should-MatchString '\[MIGRATION\] \.env: OLLAMA_MODEL_RESUMES → OLLAMA_MODEL_SUMMARIES'
        ([regex]::Matches($text, 'OLLAMA_MODEL_RESUMES → OLLAMA_MODEL_SUMMARIES')).Count | Should-Be 1
    }
}
