#Requires -Version 7.4
# Issue #25: the shared log is rotated when it passes LOG_MAX_MB (LOG_KEEP old files kept), and, when
# ARCHIVE_RETENTION_DAYS is set, archives and scoring reports older than that are removed, once a day, by the worker.
# Defaults: rotation on (20 MB, 5 files), retention off. Only dated archive and report files are ever removed.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot
    . "$script:repo/lib/Mosaic.Storage.ps1"

    function New-TestFile([string]$Path, [int]$Bytes = 10) {
        New-Item -ItemType Directory -Path (Split-Path $Path -Parent) -Force | Out-Null
        [System.IO.File]::WriteAllBytes($Path, [byte[]]::new($Bytes))
    }
    function Get-Name([string]$Dir) { @(Get-ChildItem $Dir -File | Sort-Object Name | ForEach-Object Name) }
}

Describe 'Invoke-LogRotation' {
    BeforeEach {
        $script:dir = Join-Path $TestDrive ([guid]::NewGuid())
        New-Item -ItemType Directory $script:dir | Out-Null
        $script:log = Join-Path $script:dir 'newsletter.log'
    }

    It 'leaves a log under the size as it is' {
        New-TestFile $script:log 1000
        Invoke-LogRotation -Path $script:log -MaxMB 1 -Keep 5 | Should-BeNull
        Get-Name $script:dir | Should-BeCollection @('newsletter.log')
    }

    It 'renames the log as .1 when it passes the size, and says so' {
        New-TestFile $script:log 2MB
        $msg = Invoke-LogRotation -Path $script:log -MaxMB 1 -Keep 5
        $msg | Should-MatchString '^\[ROTATION\] newsletter\.log rotated at 2(\.0)? MB'
        Get-Name $script:dir | Should-BeCollection @('newsletter.log.1')
        (Get-Item "$script:log.1").Length | Should-Be 2MB
    }

    It 'shifts the old files and keeps <Keep> of them' -ForEach @(@{ Keep = 3 }) {
        New-TestFile $script:log 2MB
        1..3 | ForEach-Object { Set-Content "$script:log.$_" "old $_" }
        $null = Invoke-LogRotation -Path $script:log -MaxMB 1 -Keep $Keep
        Get-Name $script:dir | Should-BeCollection @('newsletter.log.1', 'newsletter.log.2', 'newsletter.log.3')
        (Get-Item "$script:log.1").Length | Should-Be 2MB
        (Get-Content "$script:log.2") | Should-BeString 'old 1'
        (Get-Content "$script:log.3") | Should-BeString 'old 2'
    }

    It 'keeps at least one old file (a line written during the rotation is never lost)' {
        New-TestFile $script:log 2MB
        $null = Invoke-LogRotation -Path $script:log -MaxMB 1 -Keep 0
        Get-Name $script:dir | Should-BeCollection @('newsletter.log.1')
    }

    It 'a writer after the rotation starts a new log' {
        New-TestFile $script:log 2MB
        $null = Invoke-LogRotation -Path $script:log -MaxMB 1 -Keep 5
        Add-Content -Path $script:log -Value 'next line'
        Get-Content $script:log | Should-BeString 'next line'
    }

    It 'does nothing when off (LOG_MAX_MB = 0) or when there is no log' {
        New-TestFile $script:log 2MB
        Invoke-LogRotation -Path $script:log -MaxMB 0 -Keep 5 | Should-BeNull
        Invoke-LogRotation -Path (Join-Path $script:dir 'none.log') -MaxMB 1 -Keep 5 | Should-BeNull
        Get-Name $script:dir | Should-BeCollection @('newsletter.log')
    }

    It '-WhatIf renames nothing' {
        New-TestFile $script:log 2MB
        $null = Invoke-LogRotation -Path $script:log -MaxMB 1 -Keep 5 -WhatIf
        Get-Name $script:dir | Should-BeCollection @('newsletter.log')
    }
}

Describe 'Get-ArchiveFileDate' {
    It '<Name> → <Date>' -ForEach @(
        @{ Name = '2026-03-01.html'; Date = '2026-03-01' }
        @{ Name = '2026-03-01.md'; Date = '2026-03-01' }
        @{ Name = '2026-03-01-dryrun.html'; Date = '2026-03-01' }
        @{ Name = '2026-03-01-digest.html'; Date = '2026-03-01' }
        @{ Name = '2026-03-01-local-score+haiku4.5.md'; Date = '2026-03-01' }
        @{ Name = 'scoring-2026-03-01-061502.md'; Date = '2026-03-01' }
        @{ Name = 'delivery.json'; Date = '' }
        @{ Name = 'delivery.json.migrated'; Date = '' }
        @{ Name = '2026-03-01.json'; Date = '' }
        @{ Name = '2026-13-45.html'; Date = '' }
        @{ Name = 'notes-2026-03-01.md'; Date = '' }
    ) {
        $d = Get-ArchiveFileDate -Name $Name
        if ($Date) { $d.ToString('yyyy-MM-dd') | Should-BeString $Date } else { $d | Should-BeNull }
    }
}

Describe 'Remove-OldArchive' {
    BeforeEach {
        $script:root = Join-Path $TestDrive ([guid]::NewGuid())
        foreach ($f in 'archives/alice/2026-01-01.html', 'archives/alice/2026-01-01.md', 'archives/alice/2026-01-01-dryrun.html',
                       'archives/alice/2026-02-20.html', 'archives/alice/2026-02-21-digest.html', 'archives/alice/delivery.json.migrated',
                       'archives/alice/podcast/2026-01-01.mp3', 'archives/bob/2026-01-15-local.md',
                       'users/alice/reports/scoring-2026-01-01-061500.md', 'users/alice/reports/scoring-2026-02-28-061500.md',
                       'users/alice/profile.json', 'users/alice/digest_archives/digest_week_1_2026.json') {
            New-TestFile (Join-Path $script:root $f)
        }
        $script:now = [datetime]'2026-03-01T03:00'
    }

    It 'removes the dated archives and reports older than the retention, and nothing else' {
        $removed = @(Remove-OldArchive -Root $script:root -Days 30 -Now $script:now)
        @($removed | Sort-Object) | Should-BeCollection @(
            'archives/alice/2026-01-01-dryrun.html', 'archives/alice/2026-01-01.html', 'archives/alice/2026-01-01.md',
            'archives/bob/2026-01-15-local.md', 'users/alice/reports/scoring-2026-01-01-061500.md')
        Get-Name "$script:root/archives/alice" | Should-BeCollection @('2026-02-20.html', '2026-02-21-digest.html', 'delivery.json.migrated')
        Test-Path "$script:root/archives/alice/podcast/2026-01-01.mp3" | Should-BeTrue
        Get-Name "$script:root/users/alice/reports" | Should-BeCollection @('scoring-2026-02-28-061500.md')
        Test-Path "$script:root/users/alice/profile.json" | Should-BeTrue
        Test-Path "$script:root/users/alice/digest_archives/digest_week_1_2026.json" | Should-BeTrue
    }

    It 'keeps the day exactly at the limit' {
        $removed = @(Remove-OldArchive -Root $script:root -Days 9 -Now $script:now)   # limit: 2026-02-20
        $removed | Should-NotContainCollection 'archives/alice/2026-02-20.html'
        $removed | Should-ContainCollection 'archives/bob/2026-01-15-local.md'
    }

    It 'never goes below 7 days (the week of the digest)' {
        $removed = @(Remove-OldArchive -Root $script:root -Days 1 -Now $script:now)
        $removed | Should-NotContainCollection 'users/alice/reports/scoring-2026-02-28-061500.md'
        $removed | Should-ContainCollection 'archives/alice/2026-02-20.html'
    }

    It 'removes nothing when off (empty or 0)' {
        @(Remove-OldArchive -Root $script:root -Days 0 -Now $script:now).Count | Should-Be 0
        (Get-ChildItem $script:root -Recurse -File).Count | Should-Be 12
    }

    It '-WhatIf lists what would go and removes nothing' {
        $listed = @(Remove-OldArchive -Root $script:root -Days 30 -Now $script:now -WhatIf)
        $listed.Count | Should-Be 5
        (Get-ChildItem $script:root -Recurse -File).Count | Should-Be 12
    }

    It 'does not follow a link out of the subscriber folders' -Skip:$IsWindows {
        $outside = Join-Path $TestDrive "outside-$([guid]::NewGuid())"
        New-TestFile (Join-Path $outside '2020-01-01.html')
        New-Item -ItemType SymbolicLink -Path (Join-Path $script:root 'archives/mallory') -Target $outside | Out-Null
        $null = Remove-OldArchive -Root $script:root -Days 30 -Now $script:now
        Test-Path (Join-Path $outside '2020-01-01.html') | Should-BeTrue
    }
}

Describe 'Rotation settings (Get-RotationSetting)' {
    It 'defaults: log rotation at 20 MB with 5 old files, archive retention off' {
        $s = Get-RotationSetting -Config @{}
        $s.LogMaxMB | Should-Be 20
        $s.LogKeep | Should-Be 5
        $s.ArchiveDays | Should-Be 0
    }

    It 'reads the values of .env, and ignores a value that is not a number' {
        $s = Get-RotationSetting -Config @{ LOG_MAX_MB = '50'; LOG_KEEP = '2'; ARCHIVE_RETENTION_DAYS = '365' }
        $s.LogMaxMB | Should-Be 50; $s.LogKeep | Should-Be 2; $s.ArchiveDays | Should-Be 365
        $t = Get-RotationSetting -Config @{ LOG_MAX_MB = 'lots'; LOG_KEEP = '-1'; ARCHIVE_RETENTION_DAYS = 'forever' }
        $t.LogMaxMB | Should-Be 20; $t.LogKeep | Should-Be 5; $t.ArchiveDays | Should-Be 0
    }
}

Describe 'Rotation tool (tools/Invoke-MosaicRotation.ps1)' {
    It '-WhatIf lists the files and removes nothing' {
        $root = Join-Path $TestDrive ([guid]::NewGuid())
        New-TestFile (Join-Path $root 'archives/alice/2020-01-01.html')
        'ARCHIVE_RETENTION_DAYS=30' | Set-Content (Join-Path $root '.env')
        $out = & pwsh -NoProfile -File "$script:repo/tools/Invoke-MosaicRotation.ps1" -Root $root -LogFile (Join-Path $root 'none.log') -WhatIf *>&1 | Out-String
        $LASTEXITCODE | Should-Be 0
        $out | Should-MatchString 'archives/alice/2020-01-01\.html'
        Test-Path (Join-Path $root 'archives/alice/2020-01-01.html') | Should-BeTrue
    }
}
