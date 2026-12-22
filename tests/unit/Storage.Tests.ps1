#Requires -Version 7.4
# Issue #15, worker side: JSON state files are replaced atomically, and a damaged file is set aside
# (<name>.corrupt-<time>) with an ERROR in the log instead of being silently read as empty and overwritten.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot
    . "$script:repo/lib/Mosaic.Storage.ps1"
    . "$script:repo/lib/Mosaic.Mail.ps1"
    . "$(Get-RepoRoot)/lib/Mosaic.Feeds.ps1"
    . "$(Get-RepoRoot)/lib/Mosaic.Delivery.ps1"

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

Describe 'Old state files imported into the state database (issue #22)' {
    BeforeEach {
        $script:logLines = [System.Collections.Generic.List[string]]::new()
        $script:root = Join-Path $TestDrive ([guid]::NewGuid())
        $script:dir = "$script:root/users/reader"; $script:arch = "$script:root/archives/reader"
        New-Item -ItemType Directory $script:dir, $script:arch -Force | Out-Null
    }

    It 'seen_articles.json: a damaged memory is kept aside and logged, the memory starts empty' {
        Set-Content "$script:dir/seen_articles.json" '[{"url":' -NoNewline
        $seen = Get-UserSeenUrl -UserPath $script:dir
        $seen.Count | Should-Be 0
        ($script:logLines -join "`n") | Should-MatchString '\[ERROR\].*seen_articles\.json'
        Save-UserSeenUrl -UserPath $script:dir -Articles (New-TestArticle @('https://a/1'))
        Get-TestSeenUrl $script:dir | Should-BeCollection @('https://a/1')
        (Get-Corrupt $script:dir 'seen_articles.json').Count | Should-Be 1
    }

    It 'seen_articles.json: imported once with the entries of the last 7 days, then kept as .migrated' {
        @(@{ url = 'https://old/1'; date = (Get-Date).AddDays(-2).ToString('yyyy-MM-dd') }
          @{ url = 'https://older/1'; date = (Get-Date).AddDays(-9).ToString('yyyy-MM-dd') }) | ConvertTo-Json -AsArray | Set-Content "$script:dir/seen_articles.json"
        Save-UserSeenUrl -UserPath $script:dir -Articles (New-TestArticle @('https://a/1'))
        Get-TestSeenUrl $script:dir | Should-BeCollection @('https://a/1', 'https://old/1')
        Test-Path "$script:dir/seen_articles.json" | Should-BeFalse
        Test-Path "$script:dir/seen_articles.json.migrated" | Should-BeTrue
    }

    It 'seen_articles.json: an empty file is damaged too' {
        Set-Content "$script:dir/seen_articles.json" '' -NoNewline
        (Get-UserSeenUrl -UserPath $script:dir).Count | Should-Be 0
        (Get-Corrupt $script:dir 'seen_articles.json').Count | Should-Be 1
    }

    It 'delivery.json: imported with the new status; a damaged file no longer blocks every later status' {
        Set-Content "$script:arch/delivery.json" '{"2026-12-20": "se' -NoNewline
        Save-DeliveryStatus -ArchiveDir $script:arch -Key '2026-12-21' -Status 'sent'
        (Get-TestDeliveryStatus $script:arch).'2026-12-21' | Should-BeString 'sent'
        (Get-Corrupt $script:arch 'delivery.json').Count | Should-Be 1
        ($script:logLines -join "`n") | Should-MatchString '\[ERROR\].*delivery\.json'
    }

    It 'delivery.json: the statuses of an old file are kept' {
        '{"2026-12-19": "sent", "2026-12-20": "failed"}' | Set-Content "$script:arch/delivery.json"
        Save-DeliveryStatus -ArchiveDir $script:arch -Key '2026-12-20' -Status 'sent'
        $d = Get-TestDeliveryStatus $script:arch
        $d.'2026-12-19' | Should-BeString 'sent'
        $d.'2026-12-20' | Should-BeString 'sent'
    }

    It 'weekly_digest_cache.json: a damaged cache is kept aside and logged, not silently restarted' {
        Set-Content "$script:dir/weekly_digest_cache.json" '{"week": 51, "articles": [' -NoNewline
        $articles = [System.Collections.Specialized.OrderedDictionary]::new()
        $articles['Tech'] = @([pscustomobject]@{ Link = 'https://a/1'; Title = 'A'; Feed = 'F'; Date = (Get-Date) })
        Save-DigestCache -UserPath $script:dir -Profile ([pscustomobject]@{ score_threshold = 7 }) -FilteredArticles $articles `
                         -TopVideos $null -Scores @{ 'https://a/1' = 8 } -SummaryMap @{ 'https://a/1' = 'r' }
        (Get-Corrupt $script:dir 'weekly_digest_cache.json').Count | Should-Be 1
        ($script:logLines -join "`n") | Should-MatchString '\[ERROR\].*weekly_digest_cache\.json'
        (Invoke-TestStateDb -Root $script:root -Command 'digest-get' -Data @{ user = 'reader' }).articles.Count | Should-Be 1
    }
}
