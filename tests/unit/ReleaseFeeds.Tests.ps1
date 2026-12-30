#Requires -Version 7.4
# Feeds of releases (issue #10, lib/Mosaic.Feeds.ps1): when a project publishes several versions of a
# branch the same day, only the latest one is an item. No network access.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $repo = Get-RepoRoot
    . "$repo/lib/Mosaic.Render.ps1"
    . "$repo/lib/Mosaic.Feeds.ps1"
    $script:DescMaxLen = 200
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = '') }
    function Invoke-WebRequest { param($Uri, $TimeoutSec, [switch]$UseBasicParsing, $Headers, [switch]$AllowInsecureRedirect) [pscustomobject]@{ Content = $script:Body } }
    # Releases "tag" = 'day hour' (day: 0 today, 1 yesterday…), in the order of the feed; "now" is today at 23:00
    function Get-TestTag([object[]]$Releases, [string]$Url = 'https://github.com/acme/tool/releases.atom', [int]$MaxItems = 10) {
        $today = [datetime]::UtcNow.Date
        $entries = foreach ($r in $Releases) {
            "<entry><updated>$($today.AddDays(-$r[1]).AddHours($r[2]).ToString('yyyy-MM-ddTHH:mm:ssZ'))</updated><link rel=`"alternate`" href=`"https://github.com/acme/tool/releases/tag/$($r[0])`"/><title>$($r[0])</title></entry>"
        }
        $script:Body = "<feed xmlns=`"http://www.w3.org/2005/Atom`">$($entries -join '')</feed>"
        $hours = [int][math]::Ceiling(([datetime]::UtcNow - $today.AddDays(-2)).TotalHours)
        @(Get-FeedItem -Url $Url -FeedName 'Tool' -HoursBack $hours -MaxItems $MaxItems | ForEach-Object { $_ } | ForEach-Object Title)
    }
}

Describe 'Get-FeedItem: several versions published the same day' {
    It 'keeps the latest one: <Name>' -ForEach @(
        @{ Name = 'same branch, whichever came last';   Tags = 'v7.6.11', 'v7.6.10';              Expected = 'v7.6.11' }
        @{ Name = 'numbers, not text';                  Tags = 'v1.4.9', 'v1.4.10';               Expected = 'v1.4.10' }
        @{ Name = 'pre-releases';                       Tags = 'v3.4.0-rc.2', 'v3.4.0-rc.10', 'v3.4.0-preview.9'; Expected = 'v3.4.0-rc.10' }
        @{ Name = 'a stable version after its rc';      Tags = 'v2.0.0-rc.1', 'v2.0.0';           Expected = 'v2.0.0' }
        @{ Name = 'a stable version before a preview';  Tags = 'v3.4.0', 'v3.4.1-preview.1';      Expected = 'v3.4.0' }
        @{ Name = 'versions of two numbers';            Tags = 'v1.4', 'v1.5';                    Expected = 'v1.5' }
        @{ Name = 'beta written 0b5';                   Tags = '2026.12.0b5', '2026.12.0';        Expected = '2026.12.0' }
    ) {
        $h = 1
        Get-TestTag @($Tags | ForEach-Object { , @($_, 1, $h++) }) | Should-BeCollection @($Expected)
    }
    It 'keeps the latest of each branch: an LTS is not hidden by the current version' {
        Get-TestTag @(@('v7.7.1', 1, 19), @('v7.6.11', 1, 18), @('v7.6.10', 1, 17), @('v7.8.0-preview.1', 1, 16)) |
            Should-BeCollection @('v7.7.1', 'v7.6.11', 'v7.8.0-preview.1')
    }
    It 'keeps one version per day, pre-releases included' {
        Get-TestTag @(@('v3.4.0-preview.3', 1, 21), @('v3.4.0-preview.2', 2, 20)) | Should-BeCollection @('v3.4.0-preview.3', 'v3.4.0-preview.2')
    }
    It 'does not bring back the older version when the latest one is too old to be collected' {
        # The highest version came out first; at the edge of the period only the other one is recent enough
        $today = [datetime]::UtcNow.Date
        $script:Body = "<feed xmlns=`"http://www.w3.org/2005/Atom`">" + (@(@('v7.6.10', 20), @('v7.6.11', 10)) | ForEach-Object {
            "<entry><updated>$($today.AddDays(-2).AddHours($_[1]).ToString('yyyy-MM-ddTHH:mm:ssZ'))</updated><link href=`"https://github.com/acme/tool/releases/tag/$($_[0])`"/><title>$($_[0])</title></entry>" }) + '</feed>'
        $hours = [int][math]::Floor(([datetime]::UtcNow - $today.AddDays(-2).AddHours(12)).TotalHours)
        (Get-FeedItem -Url 'https://github.com/acme/tool/releases.atom' -FeedName 'Tool' -HoursBack $hours -MaxItems 3).Count | Should-Be 0
    }
    It 'keeps the packages of one repository apart' {
        Get-TestTag @(@('create-tool%409.4.2', 1, 3), @('v8.4.6', 1, 2), @('v8.4.5', 1, 1)) | Should-BeCollection @('create-tool%409.4.2', 'v8.4.6')
    }
    It 'counts MAX_PER_FEED after the choice' {
        Get-TestTag @(@('v2.0.1', 1, 3), @('v2.0.0', 1, 2), @('v1.0.0', 2, 1)) -MaxItems 2 | Should-BeCollection @('v2.0.1', 'v1.0.0')
    }
    It 'leaves the other feeds as they are' {
        Get-TestTag @(@('v7.6.10', 1, 1), @('v7.6.11', 1, 2)) -Url 'https://example.org/news.atom' | Should-BeCollection @('v7.6.10', 'v7.6.11')
    }
}
