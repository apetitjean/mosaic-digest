#Requires -Version 7.4
# Issue #15, worker side: JSON state files are replaced atomically, and a damaged file is set aside
# (<name>.corrupt-<time>) with an ERROR in the log instead of being silently read as empty and overwritten.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot
    . "$script:repo/Mosaic-Storage.ps1"
    . "$script:repo/Mail-Transport.ps1"
    . "$(Get-RepoRoot)/lib/Mosaic.Feeds.ps1"
    . (Get-ScriptFunction 'Invoke-NewsletterGeneration.ps1' 'Save-DigestCache')

    function Write-Log { param($Message, $Level = 'INFO', $UserName = '') $script:logLines.Add("[$Level] $Message") }
    function New-TestArticle([string[]]$Urls) {
        $d = [System.Collections.Specialized.OrderedDictionary]::new()
        $d['Tech'] = @($Urls | ForEach-Object { [pscustomobject]@{ Link = $_; Title = $_ } })
        $d
    }
    function Get-Corrupt([string]$Dir, [string]$Name) { @(Get-ChildItem $Dir -Force -Filter "$Name.corrupt-*") }
}

Describe 'Write-TextAtomic' {
    BeforeEach { $script:dir = Join-Path $TestDrive ([guid]::NewGuid()); New-Item -ItemType Directory $script:dir | Out-Null }

    It 'writes the file in UTF-8 without BOM and leaves no temporary file' {
        Write-TextAtomic -Path "$script:dir/a.json" -Text '{"é":1}'
        [IO.File]::ReadAllBytes("$script:dir/a.json")[0] | Should-Be ([byte][char]'{')
        Get-Content "$script:dir/a.json" -Raw | Should-BeString '{"é":1}'
        @(Get-ChildItem $script:dir -Force).Count | Should-Be 1
    }

    It 'keeps the previous file whole when the replacement fails' {
        Set-Content "$script:dir/a.json" '{"old":true}' -NoNewline
        # A read-only folder: the temporary file cannot be created, the old file must stay as it was
        if ($IsWindows) { Set-ItResult -Skipped -Because 'Unix file modes only' }
        if ((& id -u) -eq '0') { Set-ItResult -Skipped -Because 'root writes in a read-only folder (Docker test image); the next test covers the failure' }
        (Get-Item $script:dir).UnixFileMode = [IO.UnixFileMode]'UserRead, UserExecute'
        try {
            { Write-TextAtomic -Path "$script:dir/a.json" -Text '{"new":true}' } | Should-Throw
        } finally { (Get-Item $script:dir).UnixFileMode = [IO.UnixFileMode]'UserRead, UserWrite, UserExecute' }
        Get-Content "$script:dir/a.json" -Raw | Should-BeString '{"old":true}'
        @(Get-ChildItem $script:dir -Force).Count | Should-Be 1
    }
}

Describe 'Write-TextAtomic when the final move fails' {
    It 'throws and removes its temporary file (any user, root included)' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid())
        New-Item -ItemType Directory "$dir/a.json/inside" -Force | Out-Null   # a folder where the file should go
        { Write-TextAtomic -Path "$dir/a.json" -Text '{}' } | Should-Throw
        @(Get-ChildItem $dir -Force -Filter '*.tmp').Count | Should-Be 0
        Test-Path "$dir/a.json/inside" | Should-BeTrue
    }
}

Describe 'Read-JsonState' {
    BeforeEach {
        $script:logLines = [System.Collections.Generic.List[string]]::new()
        $script:dir = Join-Path $TestDrive ([guid]::NewGuid()); New-Item -ItemType Directory $script:dir | Out-Null
    }

    It 'returns $null for a missing file, without a log line' {
        Read-JsonState -Path "$script:dir/none.json" | Should-BeNull
        $script:logLines.Count | Should-Be 0
    }

    It 'sets a damaged file aside, logs an ERROR and returns $null' {
        Set-Content "$script:dir/s.json" '[{"url": "https://a/1", "da' -NoNewline
        Read-JsonState -Path "$script:dir/s.json" | Should-BeNull
        Test-Path "$script:dir/s.json" | Should-BeFalse
        $kept = Get-Corrupt $script:dir 's.json'
        $kept.Count | Should-Be 1
        Get-Content $kept[0].FullName -Raw | Should-BeString '[{"url": "https://a/1", "da'
        ($script:logLines -join "`n") | Should-MatchString '\[ERROR\].*s\.json.*corrupt-'
    }

    It 'treats an empty file as damaged too' {
        Set-Content "$script:dir/e.json" '' -NoNewline
        Read-JsonState -Path "$script:dir/e.json" | Should-BeNull
        (Get-Corrupt $script:dir 'e.json').Count | Should-Be 1
    }
}

Describe 'State files of the worker' {
    BeforeEach {
        $script:logLines = [System.Collections.Generic.List[string]]::new()
        $script:dir = Join-Path $TestDrive ([guid]::NewGuid()); New-Item -ItemType Directory $script:dir | Out-Null
    }

    It 'seen_articles.json: a damaged memory is kept aside, logged, and a valid one is written' {
        Set-Content "$script:dir/seen_articles.json" '[{"url":' -NoNewline
        $seen = Get-UserSeenUrl -UserPath $script:dir
        $seen.Count | Should-Be 0
        ($script:logLines -join "`n") | Should-MatchString '\[ERROR\].*seen_articles\.json'
        Save-UserSeenUrl -UserPath $script:dir -Articles (New-TestArticle @('https://a/1'))
        (Get-Content "$script:dir/seen_articles.json" -Raw | ConvertFrom-Json).url | Should-BeString 'https://a/1'
        (Get-Corrupt $script:dir 'seen_articles.json').Count | Should-Be 1
    }

    It 'seen_articles.json: keeps the entries of the last 7 days' {
        @(@{ url = 'https://old/1'; date = (Get-Date).AddDays(-2).ToString('yyyy-MM-dd') }) | ConvertTo-Json -AsArray | Set-Content "$script:dir/seen_articles.json"
        Save-UserSeenUrl -UserPath $script:dir -Articles (New-TestArticle @('https://a/1'))
        @((Get-Content "$script:dir/seen_articles.json" -Raw | ConvertFrom-Json).url) | Should-BeCollection @('https://old/1', 'https://a/1')
    }

    It 'delivery.json: a damaged file no longer blocks every later status' {
        Set-Content "$script:dir/delivery.json" '{"2026-12-20": "se' -NoNewline
        Save-DeliveryStatus -ArchiveDir $script:dir -Key '2026-12-21' -Status 'sent'
        (Get-Content "$script:dir/delivery.json" -Raw | ConvertFrom-Json).'2026-12-21' | Should-BeString 'sent'
        (Get-Corrupt $script:dir 'delivery.json').Count | Should-Be 1
        ($script:logLines -join "`n") | Should-MatchString '\[ERROR\].*delivery\.json'
    }

    It 'weekly_digest_cache.json: a damaged cache is kept aside and logged, not silently restarted' {
        Set-Content "$script:dir/weekly_digest_cache.json" '{"week": 51, "articles": [' -NoNewline
        $articles = [System.Collections.Specialized.OrderedDictionary]::new()
        $articles['Tech'] = @([pscustomobject]@{ Link = 'https://a/1'; Title = 'A'; Feed = 'F'; Date = (Get-Date) })
        Save-DigestCache -UserPath $script:dir -Profile ([pscustomobject]@{ score_threshold = 7 }) -FilteredArticles $articles `
                         -TopVideos $null -Scores @{ 'https://a/1' = 8 } -ResumesMap @{ 'https://a/1' = 'r' }
        (Get-Corrupt $script:dir 'weekly_digest_cache.json').Count | Should-Be 1
        ($script:logLines -join "`n") | Should-MatchString '\[ERROR\].*weekly_digest_cache\.json'
        (Get-Content "$script:dir/weekly_digest_cache.json" -Raw | ConvertFrom-Json).articles.Count | Should-Be 1
    }
}
