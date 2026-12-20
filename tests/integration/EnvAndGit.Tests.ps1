#Requires -Version 7.4
# Issue #17: .env stays readable by its owner only on every write, and GIT_AUTOCOMMIT never fails silently.
# Real server (uvicorn) on a disposable Mosaic folder that is also a disposable git repository.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe '.env permissions and GIT_AUTOCOMMIT (issue #17)' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $script:repo = Get-RepoRoot
        $script:port = 18650
        $script:tmp  = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-envgit-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        $script:log  = Join-Path $script:tmp 'newsletter.log'
        New-Item -ItemType Directory -Path "$script:data/users" -Force | Out-Null
        Copy-Item "$script:repo/prompts" $script:data -Recurse
        Copy-Item "$script:repo/.env.example", "$script:repo/.gitignore" $script:data
        Copy-Item "$script:repo/feeds.example.json" "$script:data/feeds.json"

        # A disposable repository with its own identity: nothing from the user's git configuration
        $script:gitEnv = @{ GIT_CONFIG_GLOBAL = '/dev/null'; GIT_CONFIG_NOSYSTEM = '1' }
        function Invoke-Git {
            $saved = @{}
            foreach ($k in $script:gitEnv.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $script:gitEnv[$k]) }
            try { & git -C $script:data @args 2>&1 } finally { foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) } }
        }
        Invoke-Git init -q | Out-Null
        Invoke-Git config user.name 'Mosaic test' | Out-Null
        Invoke-Git config user.email 'test@example.invalid' | Out-Null
        Invoke-Git add -A | Out-Null
        Invoke-Git commit -q -m 'initial' | Out-Null

        function Set-Env([string]$Text, [string]$Mode = 'UserRead, UserWrite, GroupRead, OtherRead') {
            Set-Content "$script:data/.env" $Text -NoNewline
            if (-not $IsWindows) { (Get-Item "$script:data/.env" -Force).UnixFileMode = [System.IO.UnixFileMode]$Mode }
        }
        Set-Env "SETUP_COMPLETED=true`nGIT_AUTOCOMMIT=true`n"
        $script:ui = Start-MosaicUi -DataDir $script:data -Port $script:port -LogFile $script:log -Environment $script:gitEnv
        function Invoke-Ui([string]$Method, [string]$Path, $Form) {
            if ($null -eq $Form) { Invoke-MosaicUi -Ui $script:ui -Method $Method -Path $Path } else { Invoke-MosaicUi -Ui $script:ui -Method $Method -Path $Path -Form $Form }
        }
        function Save-Prompt([string]$Text) {
            Invoke-Ui POST '/settings/prompt/scoring' @{ plang = 'en'; content = $Text }
        }
        function Get-CommitCount { [int](Invoke-Git rev-list --count HEAD) }
        function Get-LogText { if (Test-Path $script:log) { Get-Content $script:log -Raw } else { '' } }
    }

    AfterAll {
        if ($script:ui) { Stop-MosaicUi $script:ui }
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context '.env permissions' {
        It 'makes a pre-existing world-readable .env owner-only when settings are saved' {
            if ($IsWindows) { Set-ItResult -Skipped -Because 'Unix file modes only' }
            Set-Env "SETUP_COMPLETED=true`nGIT_AUTOCOMMIT=true`n" 'UserRead, UserWrite, GroupRead, OtherRead'
            $r = Invoke-Ui POST '/settings/general' @{ ui_language = 'en'; default_language = 'en'; timezone = 'Europe/Paris' }
            $r.StatusCode | Should-Be 303
            (Get-Item "$script:data/.env" -Force).UnixFileMode | Should-Be ([System.IO.UnixFileMode]'UserRead, UserWrite')
            Get-Content "$script:data/.env" -Raw | Should-MatchString 'MOSAIC_TIMEZONE=Europe/Paris'
        }

        It 'leaves no temporary copy of .env behind' {
            @(Get-ChildItem $script:data -Force -Filter '.env*' | Where-Object Name -notin '.env', '.env.example').Count | Should-Be 0
        }
    }

    Context 'GIT_AUTOCOMMIT on, a versioned file' {
        BeforeAll {
            $script:before = Get-CommitCount
            $script:r = Save-Prompt "Scoring prompt v2 {{ARTICLES}}"
        }

        It 'saves the prompt' {
            $script:r.StatusCode | Should-Be 303
            Get-Content "$script:data/prompts/en/scoring.txt" -Raw | Should-MatchString 'v2'
        }

        It 'commits it' {
            Get-CommitCount | Should-Be ($script:before + 1)
            Invoke-Git log -1 --format=%s | Should-BeString 'feat(prompt): update en/scoring.txt'
        }

        It 'does not fail when the content did not change' {
            $before = Get-CommitCount
            (Save-Prompt "Scoring prompt v2 {{ARTICLES}}").StatusCode | Should-Be 303
            Get-CommitCount | Should-Be $before
            Get-LogText | Should-NotMatchString '\[GIT\]'
        }
    }

    Context 'GIT_AUTOCOMMIT on, personal data ignored by git' {
        BeforeAll {
            $script:before = Get-CommitCount
            $script:r = Invoke-Ui POST '/feeds/category' @{ name = 'Test category'; emoji = '🧪' }
        }

        It 'saves feeds.json' {
            $script:r.StatusCode | Should-Be 303
            Get-Content "$script:data/feeds.json" -Raw | Should-MatchString 'Test category'
        }

        It 'never forces feeds.json or users/ into the repository' {
            Get-CommitCount | Should-Be $script:before
            Invoke-Git ls-files feeds.json users | Should-BeNull
        }

        It 'is not reported as a failure' {
            Get-LogText | Should-NotMatchString '\[GIT\]'
            (Invoke-Ui GET '/' $null).Content | Should-NotMatchString 'id="gitAutocommitError"'
        }
    }

    Context 'GIT_AUTOCOMMIT on, git fails' {
        BeforeAll {
            Set-Content "$script:data/.git/index.lock" ''
            $script:before = Get-CommitCount
            $script:r = Save-Prompt "Scoring prompt v3 {{ARTICLES}}"
            $script:page = (Invoke-Ui GET '/' $null).Content
        }
        AfterAll { Remove-Item "$script:data/.git/index.lock" -Force -ErrorAction SilentlyContinue }

        It 'still saves the prompt' {
            $script:r.StatusCode | Should-Be 303
            Get-Content "$script:data/prompts/en/scoring.txt" -Raw | Should-MatchString 'v3'
            Get-CommitCount | Should-Be $script:before
        }

        It 'writes a WARN line with the git error in the log' {
            Get-LogText | Should-MatchString '\[WARN\] \[GIT\] .*index\.lock'
        }

        It 'shows the failure in the interface' {
            $script:page | Should-MatchString 'id="gitAutocommitError"'
            $script:page | Should-MatchString 'index\.lock'
        }

        It 'clears the warning after the next successful commit' {
            Remove-Item "$script:data/.git/index.lock" -Force
            (Save-Prompt "Scoring prompt v4 {{ARTICLES}}").StatusCode | Should-Be 303
            Invoke-Git log -1 --format=%s | Should-BeString 'feat(prompt): update en/scoring.txt'
            (Invoke-Ui GET '/' $null).Content | Should-NotMatchString 'id="gitAutocommitError"'
        }
    }

    Context 'GIT_AUTOCOMMIT off' {
        It 'commits nothing and reports nothing' {
            Set-Env "SETUP_COMPLETED=true`nGIT_AUTOCOMMIT=false`n" 'UserRead, UserWrite'
            $before = Get-CommitCount
            (Save-Prompt "Scoring prompt v5 {{ARTICLES}}").StatusCode | Should-Be 303
            Get-CommitCount | Should-Be $before
            (Invoke-Ui GET '/' $null).Content | Should-NotMatchString 'id="gitAutocommitError"'
        }
    }
}
