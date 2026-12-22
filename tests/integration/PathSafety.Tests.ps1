#Requires -Version 7.4
# Subscriber path checks (AGENTS.md, invariant 8): a subscriber name taken from a URL, a form, a trigger
# file or the -User parameter must never reach a file outside users/<subscriber>.
# The interface part sends raw HTTP over a socket, so that encoded segments such as %2E%2E reach the
# server exactly as written, then checks that no file of the data folder changed.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
    $names = @(
        '..', '%2E%2E', '%2e%2e', '.', '%2E', '..%2F..', '%2E%2E%2F%2E%2E', '..%5C..', '%5C', '%2Ftmp',
        'alice%2F..', 'alice%2F%2E%2E', 'ALICE%2F..', '%2E%2E%2Fsentinel.txt', 'users%2F..', '%00', 'alice%00',
        '%E2%80%A4%E2%80%A4', '%EF%BC%8E%EF%BC%8E', 'al%C3%AFce', 'nobody', 'evil', 'EVIL'
    )
    $routes = @(
        @{ Method = 'POST'; Pattern = '/users/{0}/delete' }
        @{ Method = 'POST'; Pattern = '/users/{0}/rename'; Body = 'new_name=Moved' }
        @{ Method = 'POST'; Pattern = '/users/{0}'; Body = 'email=x%40example.com&enabled=on' }
        @{ Method = 'GET'; Pattern = '/users/{0}' }
        @{ Method = 'POST'; Pattern = '/users/{0}/generate' }
        @{ Method = 'POST'; Pattern = '/users/{0}/seen/clear-today' }
        @{ Method = 'POST'; Pattern = '/users/{0}/description'; Body = 'content=x' }
        @{ Method = 'POST'; Pattern = '/users/{0}/or_enabled'; Body = 'or_enabled=on' }
        @{ Method = 'POST'; Pattern = '/settings/thresholds/{0}'; Body = 'score_threshold=5' }
        @{ Method = 'GET'; Pattern = '/users/{0}/reports/scoring-2026-12-17.md' }
        @{ Method = 'GET'; Pattern = '/users/{0}/archives/2026-12-17.html' }
        @{ Method = 'GET'; Pattern = '/users/{0}/execution/2026-12-17-1200/report' }
    )
    $maliciousCases = foreach ($n in $names) {
        foreach ($r in $routes) {
            @{ Method = $r.Method; Path = ($r.Pattern -f $n); Body = "$($r.Body)"; ViaSymlink = ($n -in 'evil', 'EVIL') }
        }
    }
}

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"

    # Temporary Mosaic folder, with sentinels outside users/<subscriber>
    function New-SafetyFolder {
        $tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-pathsafety-$PID-$(Get-Random)"
        $data = Join-Path $tmp 'data'
        $repo = Get-RepoRoot
        New-Item -ItemType Directory -Path "$data/users/alice", "$data/users/bob", "$data/archives/alice", "$tmp/outside" -Force | Out-Null
        Copy-Item "$repo/prompts" $data -Recurse
        Copy-Item "$repo/feeds.example.json" $data
        Copy-Item "$repo/.env.example" "$data/.env"
        @{ name = 'Alice'; email = 'alice@example.com'; enabled = $true } | ConvertTo-Json | Set-Content "$data/users/alice/profile.json"
        @{ name = 'Bob'; email = 'bob@example.com'; enabled = $true } | ConvertTo-Json | Set-Content "$data/users/bob/profile.json"
        Set-Content "$data/archives/alice/2026-12-17.html" '<html><body>Alice</body></html>'
        Set-Content "$data/sentinel.txt" 'data root sentinel'
        Set-Content "$data/users/sentinel.txt" 'users sentinel'
        Set-Content "$tmp/sentinel.txt" 'parent of the data folder'
        # A folder outside users/ that looks like a subscriber, reached through a symbolic link users/evil
        @{ name = 'Outside'; email = 'x@example.com' } | ConvertTo-Json | Set-Content "$tmp/outside/profile.json"
        Set-Content "$tmp/outside/keep.txt" 'outside sentinel'
        $symlink = $true
        try { New-Item -ItemType SymbolicLink -Path "$data/users/evil" -Target "$tmp/outside" | Out-Null } catch { $symlink = $false }
        [pscustomobject]@{ Root = $tmp; Data = $data; Symlink = $symlink }
    }
}

Describe 'Interface routes and subscriber names that leave users/' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        $script:f = New-SafetyFolder
        $script:tmp = $script:f.Root; $script:data = $script:f.Data
        $script:ui = Start-MosaicUi -DataDir $script:data -Port 18540 -Username 'safety' -Password 'safety-test'
        function Send-Ui([string]$Method, [string]$Path, [string]$Body = '') {
            (Send-RawHttp -Port $script:ui.Port -Method $Method -Path $Path -Body $Body -Authorization $script:ui.Auth).StatusCode
        }
        # Every file and folder under the temporary root (the symbolic link itself, not its target twice), with a hash
        function Get-Snapshot {
            Get-ChildItem $script:tmp -Recurse -Force -Attributes !ReparsePoint |
                Where-Object { $_.FullName -notmatch 'uvicorn\.(out|err)$|newsletter\.log$' } |
                Sort-Object FullName | ForEach-Object {
                    $h = if ($_.PSIsContainer) { 'dir' } else { (Get-FileHash $_.FullName -Algorithm SHA256).Hash }
                    "$($_.FullName.Substring($script:tmp.Length))|$h"
                }
        }
        $script:before = Get-Snapshot
    }
    AfterAll {
        Stop-MosaicUi $script:ui
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    # The contexts below run in order: the legitimate changes come after the malicious requests.
    Context 'malicious subscriber names, every route that builds a path' {
        # Refused before any file is touched: 404 (unknown subscriber), 400, 405 or 422; never a success, a redirect or a crash
        It '<Method> <Path> is refused' -ForEach $maliciousCases {
            if ($ViaSymlink -and -not $script:f.Symlink) { Set-ItResult -Skipped -Because 'symbolic links cannot be created here' }
            $code = Send-Ui $Method $Path $Body
            $code -in 400, 404, 405, 422 | Should-BeTrue -Because "a refused request answers 400, 404, 405 or 422, not $code"
        }
    }

    Context 'after the malicious requests' {
        It 'created, changed or deleted no file anywhere' {
            $diff = Compare-Object $script:before (Get-Snapshot)
            @($diff | ForEach-Object { "$($_.SideIndicator)$($_.InputObject)" }) | Should-BeCollection @()
        }

        It 'left the data root, users/ and parent sentinels intact' {
            Test-Path "$script:data/sentinel.txt" | Should-BeTrue
            Test-Path "$script:data/users/sentinel.txt" | Should-BeTrue
            Test-Path "$script:tmp/sentinel.txt" | Should-BeTrue
        }

        It 'left the subscriber profiles intact' {
            Test-Path "$script:data/users/alice/profile.json" | Should-BeTrue
            Test-Path "$script:data/users/bob/profile.json" | Should-BeTrue
        }

        It 'left the folder behind a symbolic link intact' {
            if (-not $script:f.Symlink) { Set-ItResult -Skipped -Because 'symbolic links cannot be created here' }
            Test-Path "$script:tmp/outside/keep.txt" | Should-BeTrue
            Test-Path "$script:tmp/outside/profile.json" | Should-BeTrue
        }

        It 'wrote no trigger file' {
            @(Get-ChildItem $script:data -Filter 'generate-*' -Force).Count | Should-Be 0
        }

        It 'still shows the dashboard' {
            Send-Ui 'GET' '/' | Should-Be 200
        }
    }

    Context 'legitimate use still works' {
        It 'opens a subscriber page with the name in another case' {
            Send-Ui 'GET' '/users/ALICE' | Should-Be 200
        }

        It 'renames alice to Alicia: 303' {
            Send-Ui 'POST' '/users/alice/rename' 'new_name=Alicia' | Should-Be 303
        }

        It 'moves the folders (users/, archives/)' {
            Test-Path "$script:data/users/alicia/profile.json" | Should-BeTrue
            Test-Path "$script:data/archives/alicia/2026-12-17.html" | Should-BeTrue
            Test-Path "$script:data/users/alice" | Should-BeFalse
        }

        It 'deletes bob: 303' {
            Send-Ui 'POST' '/users/bob/delete' | Should-Be 303
        }

        It 'deleted bob and nothing else' {
            Test-Path "$script:data/users/bob" | Should-BeFalse
            Test-Path "$script:data/users/alicia/profile.json" | Should-BeTrue
            Test-Path "$script:data/sentinel.txt" | Should-BeTrue
            Test-Path "$script:data/users/sentinel.txt" | Should-BeTrue
        }

        It 'refuses to create a subscriber whose folder name would be empty: 400' {
            Send-Ui 'POST' '/users' 'name=..&email=a%40example.com' | Should-Be 400
        }

        It 'refuses to rename to a name with no valid character' {
            Send-Ui 'POST' '/users/alicia/rename' 'new_name=..' | Should-Be 303
            Test-Path "$script:data/users/alicia/profile.json" | Should-BeTrue
        }
    }
}

Describe 'Scheduler: trigger files naming no real subscriber are ignored' {
    BeforeAll {
        $script:f = New-SafetyFolder
        $script:tmp = $script:f.Root; $script:data = $script:f.Data
        $script:savedEnv = @{ MOSAIC_DIR = $env:MOSAIC_DIR; MOSAIC_LOG_FILE = $env:MOSAIC_LOG_FILE }
        $env:MOSAIC_DIR = $script:data
        $env:MOSAIC_LOG_FILE = "$script:tmp/newsletter.log"
        New-Item -ItemType Directory -Path "$script:data/users/carol" -Force | Out-Null
        @{ name = 'Carol' } | ConvertTo-Json | Set-Content "$script:data/users/carol/profile.json"
        . "$(Get-RepoRoot)/tools/Invoke-MosaicScheduler.ps1" -NoRun
        $script:JobLauncher = { param($Job) }
        Set-Content "$script:data/generate-a" '..' -NoNewline
        Set-Content "$script:data/generate-b" '../outside' -NoNewline
        Set-Content "$script:data/generate-c" 'nobody' -NoNewline
        Set-Content "$script:data/generate-d" 'carol' -NoNewline
        Invoke-SchedulerTick -Now ([datetime]'2026-12-14T12:00:00')
    }
    AfterAll {
        foreach ($k in $script:savedEnv.Keys) { Set-Item "env:$k" $script:savedEnv[$k] }
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'queues only the real subscriber' {
        $q = Invoke-TestStateDb -Root $script:data -Command 'queue-get'   # state database (issue #22)
        @(@($q.queue) + @($q.running) | Where-Object { $_ } | ForEach-Object { $_.user }) | Should-BeCollection @('carol')
    }

    It 'logs the refusals' {
        Get-Content "$script:tmp/newsletter.log" -Raw | Should-MatchString 'generate-a ignored'
    }

    It 'consumes the trigger files' {
        @(Get-ChildItem $script:data -Filter 'generate-*').Count | Should-Be 0
    }
}

Describe 'Generators: -User accepts a folder name only' {
    BeforeAll {
        $script:f = New-SafetyFolder
    }
    AfterAll {
        Remove-Item $script:f.Root -Recurse -Force -ErrorAction SilentlyContinue
    }

    It '<Script> -User ''../outside'' is refused before running' -ForEach @(
        @{ Script = 'Invoke-NewsletterGeneration.ps1' }
        @{ Script = 'Invoke-DigestGeneration.ps1' }
    ) {
        $out = & pwsh -NoProfile -File "$(Get-RepoRoot)/$Script" -User '../outside' 2>&1 | Out-String
        $LASTEXITCODE | Should-NotBe 0
        $out | Should-MatchString 'ValidatePattern|does not match'
    }

    It 'creates no lock file outside .locks/' {
        Test-Path "$($script:f.Root)/outside.lock" | Should-BeFalse
        Test-Path "$($script:f.Data)/outside.lock" | Should-BeFalse
    }
}
