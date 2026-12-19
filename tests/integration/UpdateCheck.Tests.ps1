#Requires -Version 7.4
# New release check (issue #9): the interface reads the latest release from a fake GitHub API (no
# network), at most once a day, in the background; it shows a banner on the dashboard and a badge in
# the footer for a newer version, can be dismissed per version and turned off, and stays silent on errors.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
    $comparisons = @(
        @{ Candidate = '1.0.1'; Current = '1.0.0'; Newer = $true }
        @{ Candidate = '1.1.0'; Current = '1.0.1'; Newer = $true }
        @{ Candidate = '1.10.0'; Current = '1.9.0'; Newer = $true }
        @{ Candidate = '2.0.0'; Current = '1.99.99'; Newer = $true }
        @{ Candidate = 'v1.2.0'; Current = '1.1.9'; Newer = $true }
        @{ Candidate = 'v1.2.0'; Current = '1.2.0'; Newer = $false }
        @{ Candidate = '1.0.0'; Current = '1.0.1'; Newer = $false }
        @{ Candidate = '1.9.0'; Current = '1.10.0'; Newer = $false }
        @{ Candidate = 'nightly'; Current = '1.0.0'; Newer = $false }
        @{ Candidate = '1.2'; Current = '1.0.0'; Newer = $false }
    )
}

Describe 'Version comparison (issue #9)' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $script:uiDir = Join-Path (Get-RepoRoot) 'ui'
    }

    It '<Candidate> is newer than <Current>: <Newer>' -ForEach $comparisons {
        $code = "import sys; sys.path.insert(0, sys.argv[1]); import update_check; print(update_check.is_newer(sys.argv[2], sys.argv[3]))"
        $out = & (Get-PythonCommand) -c $code $script:uiDir $Candidate $Current 2>&1
        "$out".Trim() | Should-BeString "$Newer"
    }
}

Describe 'New release check (issue #9)' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $repo = Get-RepoRoot
        $script:current = [regex]::Match((Get-Content "$repo/ui/config.py" -Raw), 'APP_VERSION = "([^"]+)"').Groups[1].Value
        $script:mock = Start-MockLlmServer -Port 18591
        $script:releasePath = '/repos/test/mosaic/releases/latest'
        function Set-Release([string]$Tag, [bool]$Prerelease = $false) {
            $script:mock.Routes[$script:releasePath] = (@{ tag_name = $Tag; html_url = "https://example.org/releases/$Tag"; prerelease = $Prerelease; draft = $false } | ConvertTo-Json -Compress)
        }
        Set-Release 'v99.0.0'

        $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-update-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        New-Item -ItemType Directory -Path "$script:data/users/hana" -Force | Out-Null
        Copy-Item "$repo/prompts" $script:data -Recurse
        Copy-Item "$repo/feeds.example.json" "$script:data/feeds.json"
        Copy-Item "$repo/.env.example" "$script:data/.env"
        @{ name = 'Hana'; email = 'hana@example.com'; enabled = $true; categories = @('Science') } | ConvertTo-Json | Set-Content "$script:data/users/hana/profile.json"
        $script:cache = "$script:data/cache/update-check.json"
        $script:ui = Start-MosaicUi -DataDir $script:data -Port 18590 -Username 'upd' -Password 'upd-test' -Environment @{ UPDATE_CHECK = $null; UPDATE_CHECK_URL = "$($script:mock.Url)$($script:releasePath)" }

        function Get-Page([string]$Path = '/') { (Invoke-MosaicUi $script:ui -Path $Path -Lang 'en').Content }
        function Get-ReleaseRequests { @($script:mock.Requests.ToArray() | Where-Object Path -eq $script:releasePath) }
        # The check runs in the background: wait for the cache to name the expected release
        function Wait-Cache([string]$Tag) {
            foreach ($i in 1..50) {
                if ((Test-Path $script:cache) -and (Get-Content $script:cache -Raw) -match [regex]::Escape($Tag)) { return }
                Start-Sleep -Milliseconds 100
            }
            throw "update-check.json never named $Tag"
        }
        # Makes the cached result two days old, so the next page starts a new check
        function Set-CacheExpired {
            $c = Get-Content $script:cache -Raw | ConvertFrom-Json -AsHashtable
            $c.checked_at = [DateTimeOffset]::UtcNow.AddDays(-2).ToUnixTimeSeconds()
            $c | ConvertTo-Json | Set-Content $script:cache
        }
        function Invoke-Recheck([string]$Tag) {
            Set-CacheExpired
            $null = Get-Page '/'
            Wait-Cache $Tag
            Start-Sleep -Milliseconds 200
        }
    }
    AfterAll {
        Stop-MosaicUi $script:ui
        Stop-MockLlmServer $script:mock
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context 'a newer release' {
        BeforeAll {
            Wait-Cache 'v99.0.0'      # checked at start-up
            $script:page = Get-Page '/'
        }

        It 'shows a banner on the dashboard, with both versions' {
            $script:page | Should-MatchString "Mosaic 99\.0\.0 is available \(you have $([regex]::Escape($script:current))\)"
        }

        It 'links the release notes and gives the update command' {
            $script:page | Should-MatchString 'href="https://example\.org/releases/v99\.0\.0"'
            $script:page | Should-MatchString 'git pull &amp;&amp; docker compose up -d --build'
        }

        It 'shows a badge next to the version in the footer of every page' {
            Get-Page '/feeds' | Should-MatchString '(?s)<footer.*Mosaic 99\.0\.0 is available.*</footer>'
        }

        It 'asks GitHub at most once a day, whatever the number of pages' {
            1..3 | ForEach-Object { $null = Get-Page '/' }
            (Get-ReleaseRequests).Count | Should-Be 1
        }

        It 'sends no version and no identifier' {
            $req = (Get-ReleaseRequests)[0]
            $req.Query | Should-BeEmptyString
            $req.UserAgent | Should-BeString 'mosaic-digest' -CaseSensitive
        }
    }

    Context 'dismissing the banner' {
        BeforeAll {
            $script:r = Invoke-MosaicUi $script:ui -Method POST -Path '/update/dismiss' -Form @(, @('version', '99.0.0')) -Lang 'en'
        }

        It 'hides the banner for that version' {
            $script:r.StatusCode | Should-Be 303
            Get-Page '/' | Should-NotMatchString 'Mosaic 99\.0\.0 is available \(you have'
        }

        It 'keeps the footer badge' {
            Get-Page '/' | Should-MatchString '(?s)<footer.*Mosaic 99\.0\.0 is available.*</footer>'
        }

        It 'shows the banner again for the next version' {
            Set-Release 'v100.0.0'
            Invoke-Recheck 'v100.0.0'
            Get-Page '/' | Should-MatchString 'Mosaic 100\.0\.0 is available \(you have'
            (Get-ReleaseRequests).Count | Should-Be 2
        }
    }

    Context 'nothing to show' {
        It 'shows nothing for the same version' {
            Set-Release "v$($script:current)"
            Invoke-Recheck "v$($script:current)"
            Get-Page '/' | Should-NotMatchString 'is available'
        }

        It 'shows nothing for an older version' {
            Set-Release 'v0.9.0'
            Invoke-Recheck 'v0.9.0'
            Get-Page '/' | Should-NotMatchString 'is available'
        }

        It 'ignores a pre-release' {
            Set-Release 'v200.0.0' -Prerelease $true
            Set-CacheExpired
            $null = Get-Page '/'
            Start-Sleep -Milliseconds 800
            Get-Page '/' | Should-NotMatchString 'is available'
        }

        It 'stays silent when GitHub fails, and logs it' {
            $script:mock.Routes[$script:releasePath] = '!503'
            Set-CacheExpired
            $r = Invoke-MosaicUi $script:ui -Path '/' -Lang 'en'
            Start-Sleep -Milliseconds 800
            $r.StatusCode | Should-Be 200
            Get-Page '/' | Should-NotMatchString 'is available'
            Get-Content (Join-Path $script:ui.LogDir 'newsletter.log') -Raw -ErrorAction SilentlyContinue | Should-MatchString '\[UPDATE\].*503'
        }
    }

    Context 'turned off' {
        BeforeAll {
            Set-Release 'v300.0.0'
            Invoke-Recheck 'v300.0.0'
            $script:before = (Get-ReleaseRequests).Count
            $script:r = Invoke-MosaicUi $script:ui -Method POST -Path '/settings/general' -Lang 'en' -Form @(@('ui_language', 'en'), @('default_language', 'en'),
                @('timezone', 'Europe/Paris'), @('update_check_field', '1'), @('next', ''))
        }

        It 'is a setting of Settings > General, on by default, with what it sends' {
            $page = Get-Page '/settings'
            $page | Should-MatchString 'name="update_check"'
            $page | Should-MatchString 'nothing about this install is sent'
        }

        It 'saves UPDATE_CHECK=false in .env' {
            $script:r.StatusCode | Should-Be 303
            Get-Content "$script:data/.env" | Should-ContainCollection 'UPDATE_CHECK=false'
        }

        It 'shows nothing and asks GitHub nothing any more' {
            Set-CacheExpired
            Get-Page '/' | Should-NotMatchString 'is available'
            Start-Sleep -Milliseconds 500
            (Get-ReleaseRequests).Count | Should-Be $script:before
        }

        It 'keeps the setting when the general form is saved by the wizard without the field' {
            $null = Invoke-MosaicUi $script:ui -Method POST -Path '/settings/general' -Lang 'en' -Form @(@('ui_language', 'en'), @('default_language', 'en'), @('timezone', 'Europe/Paris'), @('next', ''))
            Get-Content "$script:data/.env" | Should-ContainCollection 'UPDATE_CHECK=false'
        }

        It 'can be turned on again' {
            $null = Invoke-MosaicUi $script:ui -Method POST -Path '/settings/general' -Lang 'en' -Form @(@('ui_language', 'en'), @('default_language', 'en'),
                @('timezone', 'Europe/Paris'), @('update_check_field', '1'), @('update_check', 'on'), @('next', ''))
            Get-Content "$script:data/.env" | Should-ContainCollection 'UPDATE_CHECK=true'
            Get-Page '/' | Should-MatchString 'Mosaic 300\.0\.0 is available'
        }
    }
}
