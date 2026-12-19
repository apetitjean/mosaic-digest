#Requires -Version 7.4
<#
.SYNOPSIS
    Runs the Pester tests of Mosaic: tests/unit (no network, no LLM) and tests/integration
    (the real web interface, which needs pip install -r ui/requirements.txt).
.DESCRIPTION
    Uses exactly Pester 6.3.0, with the Should-* assertions only (the old "Should -Be" syntax is
    disabled). Writes a JUnit report (test-results/junit.xml by default) and, in GitHub Actions,
    a summary table on the page of the run. The exit code is 1 when a test, a block or a file fails.
    Without the interface requirements the integration tests are skipped, with the reason;
    -RequireUi makes them run anyway, so that they fail instead (CI).
    Install Pester once: Install-PSResource -Name Pester -Version 6.3.0 -Scope CurrentUser -TrustRepository
.EXAMPLE
    pwsh tests/Invoke-Tests.ps1
    pwsh tests/Invoke-Tests.ps1 -Suite Unit
    pwsh tests/Invoke-Tests.ps1 -Suite Integration -RequireUi
#>
param(
    [ValidateSet('All', 'Unit', 'Integration')][string]$Suite = 'All',
    [switch]$RequireUi,
    [string]$ResultPath = (Join-Path $PSScriptRoot '../test-results/junit.xml'),
    [ValidateSet('Normal', 'Detailed')][string]$Verbosity = 'Detailed'
)
$ErrorActionPreference = 'Stop'
$PesterVersion = '6.3.0'

try { Import-Module Pester -RequiredVersion $PesterVersion -ErrorAction Stop }
catch {
    Write-Error "Pester $PesterVersion is needed: Install-PSResource -Name Pester -Version $PesterVersion -Scope CurrentUser -TrustRepository"
    exit 1
}
if ($RequireUi) { $env:MOSAIC_TEST_REQUIRE_UI = '1' }

$paths = switch ($Suite) {
    'Unit'        { @("$PSScriptRoot/unit") }
    'Integration' { @("$PSScriptRoot/integration") }
    default       { @("$PSScriptRoot/unit", "$PSScriptRoot/integration") }
}
$ResultPath = [System.IO.Path]::GetFullPath($ResultPath)
New-Item -ItemType Directory -Path (Split-Path $ResultPath -Parent) -Force | Out-Null

$config = New-PesterConfiguration
$config.Run.Path = $paths
$config.Run.PassThru = $true
$config.Should.DisableV5 = $true
$config.Output.Verbosity = $Verbosity
$config.TestResult.Enabled = $true
$config.TestResult.OutputFormat = 'JUnitXml'
$config.TestResult.OutputPath = $ResultPath
$config.TestResult.TestSuiteName = "mosaic-digest $Suite"

$result = Invoke-Pester -Configuration $config

# GitHub Actions: summary table on the page of the run (no third-party action)
if ($env:GITHUB_STEP_SUMMARY) {
    $icon = if ($result.Result -eq 'Passed') { '✅' } else { '❌' }
    $md = [System.Text.StringBuilder]::new()
    [void]$md.AppendLine("### $icon Tests: $Suite")
    [void]$md.AppendLine('')
    [void]$md.AppendLine('| Passed | Failed | Skipped | Not run | Duration |')
    [void]$md.AppendLine('|---:|---:|---:|---:|---:|')
    [void]$md.AppendLine("| $($result.PassedCount) | $($result.FailedCount) | $($result.SkippedCount) | $($result.NotRunCount) | $([math]::Round($result.Duration.TotalSeconds, 1)) s |")
    $esc = { param($s) ("$s" -replace '\|', '\|' -replace '\r?\n', ' ') }
    if ($result.FailedCount -or $result.FailedBlocksCount -or $result.FailedContainersCount) {
        [void]$md.AppendLine(''); [void]$md.AppendLine('**Failed**'); [void]$md.AppendLine('')
        foreach ($t in $result.Failed) { [void]$md.AppendLine("- ``$(& $esc $t.ExpandedPath)``: $(& $esc ($t.ErrorRecord | Select-Object -First 1))") }
        foreach ($b in $result.FailedBlocks) { [void]$md.AppendLine("- block ``$(& $esc $b.ExpandedPath)``") }
        foreach ($c in $result.FailedContainers) { [void]$md.AppendLine("- file ``$(& $esc $c.Item)``") }
    }
    if ($result.SkippedCount) {
        [void]$md.AppendLine(''); [void]$md.AppendLine('**Skipped**'); [void]$md.AppendLine('')
        foreach ($t in $result.Skipped) { [void]$md.AppendLine("- ``$(& $esc $t.ExpandedPath)``$(if ($t.Reason) { ': ' + (& $esc $t.Reason) })") }
    }
    Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value $md.ToString() -Encoding utf8
}

exit $(if ($result.Result -eq 'Passed') { 0 } else { 1 })
