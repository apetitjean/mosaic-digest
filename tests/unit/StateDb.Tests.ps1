#Requires -Version 7.4
# State database (issue #22): ui/state_db.py, used by the interface (import) and the worker (command line,
# lib/Mosaic.State.ps1). Schema versioned in code, old JSON files imported once, writes of several processes at
# the same time, subscribers renamed or deleted, backup.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot
    . "$script:repo/lib/Mosaic.Storage.ps1"
    . "$script:repo/lib/Mosaic.State.ps1"
    . "$script:repo/lib/Mosaic.Feeds.ps1"
    function Write-Log { param($Message, $Level = 'INFO', $UserName = '') $script:logLines.Add("[$Level] $Message") }
    function New-Root { $r = Join-Path $TestDrive ([guid]::NewGuid()); New-Item -ItemType Directory "$r/users", "$r/archives" -Force | Out-Null; $r }
    # Runs Python code against the state_db module of the repository (functions the command line does not offer)
    function Invoke-StatePython([string]$Code) {
        $env:STATE_DB_DIR = Join-Path $script:repo 'ui'
        $out = & python3 -c "import os, sys; sys.path.insert(0, os.environ['STATE_DB_DIR']); import state_db`n$Code" 2>&1
        ($out | ForEach-Object { "$_" }) -join "`n"
    }
    $script:today = (Get-Date).ToString('yyyy-MM-dd')
}

Describe 'Schema' {
    BeforeEach { $script:logLines = [System.Collections.Generic.List[string]]::new() }

    It 'is created at the first use, in <root>/state/mosaic.db, at the current version' {
        $root = New-Root
        Invoke-StateDb -Root $root -Command 'schema-version' | Should-Be 2
        Test-Path "$root/state/mosaic.db" | Should-BeTrue
    }

    It 'is kept as it is when opened again' {
        $root = New-Root
        [void](Invoke-StateDb -Root $root -Command 'seen-add' -Data @{ user = 'a'; urls = @('https://a/1') })
        Invoke-StateDb -Root $root -Command 'schema-version' | Should-Be 2
        Get-TestSeenUrl "$root/users/a" | Should-BeCollection @('https://a/1')
    }

    It 'refuses a database written by a newer Mosaic' {
        $root = New-Root
        [void](Invoke-StateDb -Root $root -Command 'schema-version')
        $db = "$root/state/mosaic.db"
        Invoke-StatePython "import sqlite3; c = sqlite3.connect(r'''$db'''); c.execute('INSERT INTO schema_version VALUES (99)'); c.commit()" | Out-Null
        { Invoke-StateDb -Root $root -Command 'schema-version' } | Should-Throw -ExceptionMessage '*newer than this Mosaic*'
    }

    It 'goes where MOSAIC_DB says' {
        $root = New-Root
        $saved = $env:MOSAIC_DB
        try {
            $env:MOSAIC_DB = "$root/elsewhere/my.db"
            [void](Invoke-StateDb -Root $root -Command 'schema-version')
            Test-Path "$root/elsewhere/my.db" | Should-BeTrue
            Test-Path "$root/state" | Should-BeFalse
        } finally { $env:MOSAIC_DB = $saved }
    }
}

Describe 'Import of the old JSON state files (import-all, worker start)' {
    BeforeEach { $script:logLines = [System.Collections.Generic.List[string]]::new() }

    It 'an install without old files imports nothing' {
        (Invoke-StateDb -Root (New-Root) -Command 'import-all').imported | Should-Be 0
    }

    It 'imports every old file once and keeps them as .migrated' {
        $root = New-Root
        New-Item -ItemType Directory "$root/users/alice", "$root/archives/alice" -Force | Out-Null
        "[{`"url`": `"https://a/1`", `"date`": `"$script:today`"}]" | Set-Content "$root/users/alice/seen_articles.json"
        '{"2026-12-20": "sent", "2026-12-20-digest": "failed"}' | Set-Content "$root/archives/alice/delivery.json"
        @{ week = 52; year = 2026; articles = @(@{ url = 'https://a/1'; title = 'A'; score = 8; summary = 'S' }) } | ConvertTo-Json -Depth 5 |
            Set-Content "$root/users/alice/weekly_digest_cache.json"
        '{"queue": [{"user": "alice", "type": "daily"}], "running": null, "running_since": null}' | Set-Content "$root/queue.json"

        (Invoke-StateDb -Root $root -Command 'import-all').imported | Should-Be 4
        Get-TestSeenUrl "$root/users/alice" | Should-BeCollection @('https://a/1')
        (Get-TestDeliveryStatus "$root/archives/alice").'2026-12-20-digest' | Should-BeString 'failed'
        $cache = Invoke-StateDb -Root $root -Command 'digest-get' -Data @{ user = 'alice' }
        $cache.week | Should-Be 52
        $cache.articles[0].summary | Should-BeString 'S'
        (Invoke-StateDb -Root $root -Command 'queue-get').queue[0].user | Should-BeString 'alice'
        foreach ($f in 'users/alice/seen_articles.json', 'archives/alice/delivery.json', 'users/alice/weekly_digest_cache.json', 'queue.json') {
            Test-Path "$root/$f" | Should-BeFalse
            Test-Path "$root/$f.migrated" | Should-BeTrue
        }
        (Invoke-StateDb -Root $root -Command 'import-all').imported | Should-Be 0
    }

    It 'sets a damaged or empty file aside, reports it, and imports the others' {
        $root = New-Root
        New-Item -ItemType Directory "$root/users/bob", "$root/archives/bob" -Force | Out-Null
        '[{"url": "https://b/' | Set-Content "$root/users/bob/seen_articles.json" -NoNewline
        Set-Content "$root/archives/bob/delivery.json" '' -NoNewline
        "[{`"url`": `"https://b/2`", `"date`": `"$script:today`"}]" | Set-Content "$root/users/bob/weekly_digest_cache.json"   # not an object: nothing to import
        [void](Invoke-StateDb -Root $root -Command 'import-all')
        ($script:logLines -join "`n") | Should-MatchString '\[ERROR\].*seen_articles\.json.*corrupt-'
        ($script:logLines -join "`n") | Should-MatchString '\[ERROR\].*delivery\.json.*corrupt-'
        @(Get-ChildItem "$root/users/bob" -Filter 'seen_articles.json.corrupt-*').Count | Should-Be 1
        @(Get-ChildItem "$root/archives/bob" -Filter 'delivery.json.corrupt-*').Count | Should-Be 1
        @(Get-TestSeenUrl "$root/users/bob").Count | Should-Be 0
        Invoke-StateDb -Root $root -Command 'digest-get' -Data @{ user = 'bob' } | Should-BeNull
    }

    It 'leaves a symbolic link in users/ alone' -Skip:$IsWindows {
        $root = New-Root
        $outside = Join-Path $TestDrive "outside-$(Get-Random)"
        New-Item -ItemType Directory $outside | Out-Null
        '[]' | Set-Content "$outside/seen_articles.json"
        New-Item -ItemType SymbolicLink -Path "$root/users/link" -Target $outside | Out-Null
        (Invoke-StateDb -Root $root -Command 'import-all').imported | Should-Be 0
        Test-Path "$outside/seen_articles.json" | Should-BeTrue
    }
}

Describe 'Article memory (seen)' {
    BeforeEach { $script:logLines = [System.Collections.Generic.List[string]]::new() }

    It 'keeps 7 days, today included, and forgets older entries at the next write' {
        $root = New-Root
        $old = (Get-Date).AddDays(-7).ToString('yyyy-MM-dd'); $recent = (Get-Date).AddDays(-6).ToString('yyyy-MM-dd')
        [void](Invoke-StateDb -Root $root -Command 'seen-add' -Data @{ user = 'a'; urls = @('https://old'); date = $old })
        [void](Invoke-StateDb -Root $root -Command 'seen-add' -Data @{ user = 'a'; urls = @('https://recent'); date = $recent })
        [void](Invoke-StateDb -Root $root -Command 'seen-add' -Data @{ user = 'a'; urls = @('https://today') })
        Get-TestSeenUrl "$root/users/a" | Should-BeCollection @('https://recent', 'https://today')
        (Invoke-StateDb -Root $root -Command 'seen-counts' -Data @{ user = 'a' }).total | Should-Be 2
    }

    It 'loses nothing when 8 processes write at the same time' {
        $root = New-Root
        $repo = $script:repo
        # Each round starts from a new database: creating it is the moment most likely to collide
        foreach ($round in 1..3) {
            $answers = 1..8 | ForEach-Object -ThrottleLimit 8 -Parallel {
                $n = $_
                $json = @{ user = 'busy'; urls = @(1..5 | ForEach-Object { "https://p$n/$_" }) } | ConvertTo-Json -Compress
                ($json | & python3 "$using:repo/ui/state_db.py" --root "$using:root/$using:round" 'seen-add' 2>&1) -join "`n"
            }
            @($answers | Where-Object { $_ -notmatch '"ok": true' }) | Should-BeCollection @()
            @(Get-TestSeenUrl "$root/$round/users/busy").Count | Should-Be 40
        }
    }

    It 'keeps non-ASCII addresses as they are' {
        $root = New-Root
        Save-UserSeenUrl -UserPath "$root/users/é" -Articles ([ordered]@{ Tech = @([pscustomobject]@{ Link = 'https://exemple.fr/été' }) })
        (Get-UserSeenUrl "$root/users/é").Contains('https://exemple.fr/été') | Should-BeTrue
    }
}

Describe 'Subscribers renamed or deleted, backup' {
    BeforeEach { $script:logLines = [System.Collections.Generic.List[string]]::new() }

    It 'a renamed subscriber keeps their memory, digest cache and delivery statuses' {
        $root = New-Root
        [void](Invoke-StateDb -Root $root -Command 'seen-add' -Data @{ user = 'zoe'; urls = @('https://z/1') })
        [void](Invoke-StateDb -Root $root -Command 'delivery-set' -Data @{ folder = 'zoe'; key = '2026-12-21'; status = 'sent' })
        [void](Invoke-StateDb -Root $root -Command 'digest-add' -Data @{ user = 'zoe'; year = 2026; week = 52; entries = @(@{ url = 'https://z/1' }) })
        Invoke-StatePython "c = state_db.connect(r'''$root'''); state_db.rename_user(c, 'zoe', 'zoe_b')" | Should-BeString ''
        Get-TestSeenUrl "$root/users/zoe_b" | Should-BeCollection @('https://z/1')
        @(Get-TestSeenUrl "$root/users/zoe").Count | Should-Be 0
        (Get-TestDeliveryStatus "$root/archives/zoe_b").'2026-12-21' | Should-BeString 'sent'
        (Invoke-StateDb -Root $root -Command 'digest-get' -Data @{ user = 'zoe_b' }).articles.Count | Should-Be 1
    }

    It 'a deleted subscriber is forgotten, their delivery statuses stay with the archives' {
        $root = New-Root
        [void](Invoke-StateDb -Root $root -Command 'seen-add' -Data @{ user = 'max'; urls = @('https://m/1') })
        [void](Invoke-StateDb -Root $root -Command 'delivery-set' -Data @{ folder = 'max'; key = '2026-12-21'; status = 'sent' })
        Invoke-StatePython "c = state_db.connect(r'''$root'''); state_db.delete_user(c, 'max')" | Should-BeString ''
        @(Get-TestSeenUrl "$root/users/max").Count | Should-Be 0
        (Get-TestDeliveryStatus "$root/archives/max").'2026-12-21' | Should-BeString 'sent'
    }

    It 'backs the database up while it is in use, into a database that opens' {
        $root = New-Root
        [void](Invoke-StateDb -Root $root -Command 'seen-add' -Data @{ user = 'a'; urls = @('https://a/1') })
        [void](Invoke-StateDb -Root $root -Command 'backup' -Data @{ file = "$root/backup/copy.db" })
        $saved = $env:MOSAIC_DB
        try {
            $env:MOSAIC_DB = "$root/backup/copy.db"
            Get-TestSeenUrl "$root/users/a" | Should-BeCollection @('https://a/1')
        } finally { $env:MOSAIC_DB = $saved }
    }
}

Describe 'Durations of the last generations (run-durations)' {
    BeforeAll {
        # One record: start "HH:mm" on a day of December 2026, duration in seconds
        function Add-TestRun($Root, [string]$User, [int]$Day, [string]$Start, [int]$Seconds, [string]$Result = 'sent', [string]$Variant = 'default') {
            $s = [datetime]::new(2026, 12, $Day) + [timespan]$Start
            $f = { param($d) $d.ToString('yyyy-MM-ddTHH:mm:ss', [cultureinfo]::InvariantCulture) }
            [void](Invoke-StateDb -Root $Root -Command 'run-add' -Data @{ record = @{ user = $User; date = (& $f $s).Substring(0, 10); variant = $Variant
                started = (& $f $s); finished = (& $f $s.AddSeconds($Seconds)); result = $Result } })
        }
        function Get-TestDuration($Root) { Invoke-StateDb -Root $Root -Command 'run-durations' }
    }

    It 'gives the longest of the last 2 generations, in minutes rounded up' {
        $root = New-Root
        Add-TestRun $root 'a' 4 '06:00' 6000   # the 3rd from the end: forgotten
        Add-TestRun $root 'a' 5 '06:00' 300
        Add-TestRun $root 'a' 6 '06:00' 421 'failed'
        Add-TestRun $root 'b' 6 '06:00' 60
        $r = Get-TestDuration $root
        $r.a | Should-Be 8
        $r.b | Should-Be 1
    }

    It 'leaves out the tests and the newsletters without content' {
        $root = New-Root
        Add-TestRun $root 'a' 1 '06:00' 300
        Add-TestRun $root 'a' 2 '06:00' 3000 'dry-run'
        Add-TestRun $root 'a' 3 '06:00' 3000 'skipped'
        (Get-TestDuration $root).a | Should-Be 5
    }

    It 'counts the variants of one generation together, two generations of a day apart' {
        $root = New-Root
        # The start of a variant is moved back by the collection time: it overlaps the variant before
        Add-TestRun $root 'a' 1 '06:00' 600 'sent' 'a'
        Add-TestRun $root 'a' 1 '06:09' 660 'sent' 'b'
        Add-TestRun $root 'a' 1 '09:00' 300
        (Get-TestDuration $root).a | Should-Be 20
    }

    It 'never gives more than 180 minutes, and nothing without history' {
        $root = New-Root
        @((Get-TestDuration $root).PSObject.Properties).Count | Should-Be 0
        Add-TestRun $root 'a' 1 '06:00' 36000
        (Get-TestDuration $root).a | Should-Be 180
    }
}
