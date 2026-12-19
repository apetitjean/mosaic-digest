#Requires -Version 7.4
# Starting and stopping the real web interface (tests/helpers/TestHelpers.ps1), the base of every
# integration test. Skipped, with the reason, when the interface requirements are missing,
# unless tests/Invoke-Tests.ps1 -RequireUi asks for them (CI).

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Start-MosaicUi' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $script:root = Join-Path $TestDrive 'mosaic'
        $script:data = Join-Path $script:root 'data'
        # One subscriber: without any, every page sends to the setup wizard
        New-Item -ItemType Directory -Path "$script:data/users/alice" -Force | Out-Null
        @{ name = 'Alice'; email = 'alice@example.com'; enabled = $true } | ConvertTo-Json | Set-Content "$script:data/users/alice/profile.json"
        $repo = Get-RepoRoot
        Copy-Item "$repo/prompts" $script:data -Recurse
        Copy-Item "$repo/feeds.example.json" $script:data
        Copy-Item "$repo/.env.example" "$script:data/.env"
        $script:ui = Start-MosaicUi -DataDir $script:data -Port 18532
    }
    AfterAll {
        Stop-MosaicUi $script:ui
    }

    It 'answers on its port' {
        $script:ui.Process.HasExited | Should-BeFalse
        (Send-RawHttp -Port $script:ui.Port -Path '/').StatusCode | Should-BeGreaterThan 0
    }

    It 'asks for the password' {
        (Send-RawHttp -Port $script:ui.Port -Path '/settings').StatusCode | Should-Be 401
    }

    It 'opens a page with the password' {
        (Send-RawHttp -Port $script:ui.Port -Path '/settings' -Authorization $script:ui.Auth).StatusCode | Should-Be 200
    }

    It 'stops' {
        Stop-MosaicUi $script:ui
        $script:ui.Process.HasExited | Should-BeTrue
    }
}
