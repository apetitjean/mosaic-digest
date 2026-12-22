#Requires -Version 7.4
# Issue #25, interface side: after a rotation, the feeds in error of the last 7 days are still found in the rotated
# logs (newsletter.log.1 …), and the Logs page keeps reading the current log.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Feeds in error after a log rotation (issue #25)' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $repo = Get-RepoRoot
        $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-rotation-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        New-Item -ItemType Directory -Path "$script:data/users/alice" -Force | Out-Null
        @{ name = 'alice'; email = 'alice@example.invalid'; enabled = $true; categories = @('AI & Agentic AI') } | ConvertTo-Json | Set-Content "$script:data/users/alice/profile.json"
        Copy-Item "$repo/prompts" $script:data -Recurse
        Copy-Item "$repo/feeds.example.json" "$script:data/feeds.json"
        Copy-Item "$repo/.env.example" "$script:data/.env"
        $script:log = Join-Path $script:tmp 'newsletter.log'
        $stamp = { param($h) (Get-Date).AddHours(-$h).ToString('yyyy-MM-dd HH:mm:ss') }
        "$(& $stamp 1) [INFO] current log" | Set-Content $script:log
        "$(& $stamp 30) [WARN] Fetch error [RSS] GitHub Blog: Response status code does not indicate success: 404 (Not Found)." | Set-Content "$script:log.1"
        "$(& $stamp 400) [WARN] Fetch error [RSS] GitHub Blog: too old to count" | Set-Content "$script:log.2"
        (Get-Item "$script:log.2").LastWriteTime = (Get-Date).AddDays(-17)
        $script:ui = Start-MosaicUi -DataDir $script:data -Port 18730 -Username 'rt' -Password 'rt-test' -LogFile $script:log
    }
    AfterAll {
        Stop-MosaicUi $script:ui
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'flags a feed whose error is in the rotated log' {
        $page = (Invoke-MosaicUi $script:ui -Path '/feeds' -Lang 'en').Content
        $page | Should-MatchString '(?s)feed-health.*data-reason="Response status code does not indicate success: 404'
        $page | Should-MatchString '1× over 7 days'
    }

    It 'the Logs page reads the current log only' {
        $logs = (Invoke-MosaicUi $script:ui -Path '/api/logs?n=50').Content
        $logs | Should-MatchString 'current log'
        $logs | Should-NotMatchString 'Fetch error'
    }
}
