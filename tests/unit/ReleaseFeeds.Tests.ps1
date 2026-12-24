#Requires -Version 7.4
# Release feeds (issue #10, lib/Mosaic.Feeds.ps1): one item per project, no pre-release, no old version
# whose date was changed, and every grouped release remembered. No network access.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot
    . "$script:repo/lib/Mosaic.Render.ps1"
    . "$script:repo/lib/Mosaic.Storage.ps1"
    . "$script:repo/lib/Mosaic.State.ps1"
    . "$script:repo/lib/Mosaic.YouTube.ps1"
    . "$script:repo/lib/Mosaic.Feeds.ps1"
    . "$script:repo/lib/Mosaic.Selection.ps1"
    $script:DescMaxLen = 200
    $script:Logs = [System.Collections.Generic.List[string]]::new()
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = '') $script:Logs.Add("[$Level] $Message") }

    # Releases: @(tag, age in hours, notes as HTML [, title])
    function New-ReleaseFeed([object[]]$Releases, [string]$Repo = 'https://github.com/acme/tool') {
        $entries = foreach ($r in $Releases) {
            $date = (Get-Date).ToUniversalTime().AddHours(-$r[1]).ToString('yyyy-MM-ddTHH:mm:ssZ')
            $title = if ($r.Count -gt 3) { $r[3] } else { $r[0] }
            "<entry><updated>$date</updated><link rel=`"alternate`" href=`"$Repo/releases/tag/$($r[0])`"/><title>$title</title><content type=`"html`">$([System.Net.WebUtility]::HtmlEncode($r[2]))</content></entry>"
        }
        "<feed xmlns=`"http://www.w3.org/2005/Atom`" xml:lang=`"en-US`"><title>Release notes</title>$($entries -join '')</feed>"
    }
    function Get-TestRelease([object[]]$Releases, [hashtable]$Option = @{}) {
        $script:feedText = New-ReleaseFeed $Releases
        Mock Invoke-WebRequest { @{ Content = $script:feedText } }
        $p = @{ Url = 'https://github.com/acme/tool/releases.atom'; FeedName = 'Tool GitHub Releases'; HoursBack = 48; MaxItems = 3 }
        foreach ($k in $Option.Keys) { $p[$k] = $Option[$k] }
        , @(Get-FeedItem @p | ForEach-Object { $_ })
    }
}

Describe 'Test-ReleaseFeed' {
    It '<Url> (kind "<Kind>") → <Expected>' -ForEach @(
        @{ Url = 'https://github.com/acme/tool/releases.atom'; Kind = ''; Expected = $true }
        @{ Url = 'https://gitlab.com/group/sub/tool/-/releases.atom'; Kind = ''; Expected = $true }
        @{ Url = 'https://git.example.org/acme/tool/releases.rss'; Kind = ''; Expected = $true }
        @{ Url = 'https://github.com/acme/tool/commits.atom'; Kind = ''; Expected = $false }
        @{ Url = 'https://www.nasa.gov/news-release/feed/'; Kind = ''; Expected = $false }
        @{ Url = 'https://example.org/releases.atom'; Kind = ''; Expected = $false }
        @{ Url = 'https://example.org/versions.xml'; Kind = 'releases'; Expected = $true }
        @{ Url = 'https://github.com/acme/tool/releases.atom'; Kind = 'articles'; Expected = $false }
    ) { Test-ReleaseFeed -Url $Url -Kind $Kind | Should-Be $Expected }
}

Describe 'ConvertTo-ReleaseVersion' {
    It '<Tag> is a pre-release' -ForEach @(
        '2026.12.0b5', 'v7.7.0-preview.5', 'v7.7.0-rc.1', '1.0.0-alpha', '1.0a1', '2.0.0.dev3', 'v3.0.0-beta.2',
        'v2-nightly', 'nightly', 'v1.2.0-SNAPSHOT', '6.0.0-M1', 'v15.0.0-canary.12', '1.0-pre' | ForEach-Object { @{ Tag = $_ } }
    ) { (ConvertTo-ReleaseVersion $Tag).IsPrerelease | Should-BeTrue }

    It '<Tag> is a stable version, named <Name>' -ForEach @(
        @{ Tag = 'v7.7.1'; Name = '7.7.1' }, @{ Tag = '2026.12.1'; Name = '2026.12.1' }, @{ Tag = 'release-1.4'; Name = '1.4' }
        @{ Tag = 'v12'; Name = '12' }, @{ Tag = 'v1.2.3-1'; Name = '1.2.3-1' }, @{ Tag = '5.0.0.RELEASE'; Name = '5.0.0.RELEASE' }
        @{ Tag = 'v7.6.11 Release of PowerShell'; Name = '7.6.11' }, @{ Tag = 'alpine-v3.2.0'; Name = '3.2.0' }
    ) {
        $v = ConvertTo-ReleaseVersion $Tag
        $v.IsPrerelease | Should-BeFalse
        $v.Name | Should-BeString $Name
    }

    It 'orders versions by number, a pre-release before its stable version' {
        $tags = 'v7.10.0', 'v7.9.2', 'v7.10.0-rc.2', 'v7.10.0-rc.10', 'v7.10.0-preview.3', 'v7.10', 'v7.10.1'
        @($tags | Where-Object { $_ -ne 'v7.10' } | Sort-Object { (ConvertTo-ReleaseVersion $_).SortKey }) |
            Should-BeCollection @('v7.9.2', 'v7.10.0-preview.3', 'v7.10.0-rc.2', 'v7.10.0-rc.10', 'v7.10.0', 'v7.10.1')
    }
}

Describe 'ConvertTo-ReleaseNote' {
    It 'keeps what changes, without authors, numbers, hashes nor standard titles' {
        $html = "<h2>What's Changed</h2><ul><li>Expose the detection zones (<a href='u'>#13890</a>, <a>@ale</a>)</li><li>Fix a crash by Ann Lee (@ann) in <a>#12</a></li></ul>" +
                "<h2>New Contributors</h2><ul><li>@bob made their first contribution in #9</li></ul><p>Full Changelog: <a>v1...v2</a></p><ul><li>tool.zip a3f5c0a3f5c0a3f5c0a3f5c0a3f5c0a3f5c0a3f5c0a3f5c0a3f5c0a3f5c0a3f5</li></ul>"
        ConvertTo-ReleaseNote $html | Should-BeString 'Expose the detection zones; Fix a crash'
    }
    It 'keeps the section titles, and drops the ones left empty' {
        ConvertTo-ReleaseNote '<h3>Features</h3><ul><li>Dark mode</li></ul><h3>Fixes</h3><ul><li>Slow start</li><li>Lost file</li></ul><h3>Assets</h3>' |
            Should-BeString 'Features: Dark mode; Fixes: Slow start; Lost file'
    }
    It 'cleans the notes of real projects: <Html>' -ForEach @(
        @{ Html = '<li>Fix Emby fallback (<a>@x</a> - <a>#12</a>) (<a>emby docs</a>)</li>'; Expected = 'Fix Emby fallback' }
        @{ Html = '<li>Keep the memory <a>esphome#24451</a> by <a>@x</a></li>'; Expected = 'Keep the memory' }
        @{ Html = '<li>asset: cache built URLs (<a>#1</a>) (<a>e2abf05</a>)</li>'; Expected = 'asset: cache built URLs' }
        @{ Html = '<li>Update to .NET SDK 11</li>'; Expected = 'Update to .NET SDK 11' }
        @{ Html = '<li>Bump aio to 6.8</li><li>Fix the lights</li>'; Expected = 'Fix the lights' }
        @{ Html = '<li>Bump aio to 6.8</li>'; Expected = 'Bump aio to 6.8' }
    ) { ConvertTo-ReleaseNote $Html | Should-BeString $Expected }
    It 'gives an empty text for empty notes' { ConvertTo-ReleaseNote '' | Should-BeString '' }
}

Describe 'Get-FeedItem: a feed of releases gives one item' {
    It 'names the project and its latest stable version, with the notes of each release' {
        $r = Get-TestRelease @(@('v7.6.11', 2, '<p>Old branch fix</p>'), @('v7.7.1', 3, '<p>New shell</p>'), @('v7.7.0', 300, '<p>Before</p>'))
        $r.Count | Should-Be 1
        $r[0].Title   | Should-BeString 'Tool 7.7.1'
        $r[0].Link    | Should-BeString 'https://github.com/acme/tool/releases/tag/v7.7.1'
        $r[0].Summary | Should-BeString '7.7.1: New shell — 7.6.11: Old branch fix'
        $r[0].IsVideo | Should-BeFalse
        $r[0].Language | Should-BeString 'en'
    }
    It 'skips the pre-releases, even when they are the only news' {
        (Get-TestRelease @(, @('v3.4.0-preview.5', 2, '<p>x</p>'))).Count | Should-Be 0
        $r = Get-TestRelease @(@('v3.4.0-preview.5', 2, '<p>x</p>'), @('v3.3.1', 3, '<p>y</p>'))
        $r[0].Title | Should-BeString 'Tool 3.3.1'
        $r[0].Summary | Should-BeString '3.3.1: y'
    }
    It 'reads a pre-release named only in the title' {
        (Get-TestRelease @(, @('build-512', 2, '<p>x</p>', 'Tool 4 beta 2'))).Count | Should-Be 0
    }
    It 'keeps the pre-releases when the feed asks for them' {
        $r = Get-TestRelease @(@('v3.4.0-preview.5', 2, '<p>x</p>'), @('v3.4.0-preview.4', 9, '<p>w</p>')) @{ IncludePrerelease = $true }
        $r.Count | Should-Be 1
        $r[0].Title | Should-BeString 'Tool 3.4.0-preview.5'
    }
    It 'ignores an old version whose date was changed after a newer one of the same branch' {
        $feed = @(@('v7.7.1', 200, '<p>n</p>'), @('v7.6.11', 200, '<p>n</p>'), @('v7.6.10', 2, '<p>old</p>'), @('v7.6.9', 1, '<p>older</p>'))
        (Get-TestRelease $feed).Count | Should-Be 0
    }
    It 'keeps the maintenance release of an older branch' {
        $r = Get-TestRelease @(@('v7.7.1', 200, '<p>n</p>'), @('v7.6.12', 2, '<p>security fix</p>'))
        $r[0].Title | Should-BeString 'Tool 7.6.12'
    }
    It 'is not limited by MAX_PER_FEED, which counts items' {
        $r = Get-TestRelease @(@('v1.0.4', 1, '<p>d</p>'), @('v1.0.3', 2, '<p>c</p>'), @('v1.0.2', 3, '<p>b</p>'), @('v1.0.1', 4, '<p>a</p>')) @{ MaxItems = 1 }
        $r.Count | Should-Be 1
        @($r[0].Releases).Count | Should-Be 4
    }
    It 'cuts long notes, and leaves room for the other releases' {
        $r = Get-TestRelease @(@('v2.0.0', 1, "<p>$('x' * 3000)</p>"), @('v1.9.9', 2, "<p>$('y' * 3000)</p>"))
        ($r[0].Summary.Length -le 620) | Should-BeTrue
        $r[0].Summary | Should-MatchString '^2\.0\.0: x+… — 1\.9\.9: y+…$'
    }
    It 'puts the versions of the project before those of its other packages' {
        $r = Get-TestRelease @(@('create-tool%409.4.2', 1, '<p>a</p>'), @('v8.4.6', 2, '<p>b</p>'), @('tool-v8.4.5', 3, '<p>c</p>'))
        $r[0].Title | Should-BeString 'Tool 8.4.6'
        $r[0].Summary | Should-BeString '8.4.6: b — 8.4.5: c — create-tool 9.4.2: a'
        (Get-TestRelease @(, @('create-tool%409.4.2', 1, '<p>a</p>')))[0].Title | Should-BeString 'Tool create-tool 9.4.2'
    }
    It 'kind "articles" reads the feed as before' {
        (Get-TestRelease @(@('v1.0.1', 1, 'x'), @('v1.0.0', 2, 'y')) @{ Kind = 'articles' }).Count | Should-Be 2
    }
}

Describe 'Release items and the memory of a reader' {
    BeforeAll {
        function Get-ReaderItem([object[]]$Releases, [string[]]$Seen) {
            $all = [System.Collections.Specialized.OrderedDictionary]::new()
            $all['Tech'] = [System.Collections.Generic.List[PSCustomObject]](Get-TestRelease $Releases)
            $set = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Seen | ForEach-Object { "https://github.com/acme/tool/releases/tag/$_" }))
            $r = Get-UserArticle -AllArticles $all -Profile ([pscustomobject]@{ name = 'reader'; categories = @('Tech') }) -SeenUrls $set
            , @($r['Tech'])
        }
        $script:three = @(@('v7.7.1', 2, '<p>new</p>'), @('v7.6.11', 3, '<p>fix</p>'), @('v7.7.0', 30, '<p>big</p>'))
    }
    It 'shows only the releases this reader has not received' {
        $r = Get-ReaderItem $script:three @('v7.7.0')
        $r[0].Title   | Should-BeString 'Tool 7.7.1'
        $r[0].Summary | Should-BeString '7.7.1: new — 7.6.11: fix'
    }
    It 'gives the item of another branch when the latest version was already sent' {
        (Get-ReaderItem $script:three @('v7.7.1', 'v7.7.0'))[0].Title | Should-BeString 'Tool 7.6.11'
    }
    It 'gives nothing when every release was sent' {
        (Get-ReaderItem $script:three @('v7.7.1', 'v7.7.0', 'v7.6.11')).Count | Should-Be 0
    }
    It 'does not change the item of the other readers' {
        $items = Get-TestRelease $script:three
        $null = Select-UnseenRelease -Item $items[0] -SeenUrls ([System.Collections.Generic.HashSet[string]]::new([string[]]@('https://github.com/acme/tool/releases/tag/v7.7.1')))
        $items[0].Title | Should-BeString 'Tool 7.7.1'
        @($items[0].Releases).Count | Should-Be 3
    }
    It 'remembers every grouped release once sent' {
        $user = Join-Path $TestDrive 'users/reader'
        New-Item -ItemType Directory $user -Force | Out-Null
        $sent = [System.Collections.Specialized.OrderedDictionary]::new(); $sent['Tech'] = Get-TestRelease $script:three
        Save-UserSeenUrl -UserPath $user -Articles $sent
        Get-TestSeenUrl $user | Should-BeCollection @('v7.6.11', 'v7.7.0', 'v7.7.1' | ForEach-Object { "https://github.com/acme/tool/releases/tag/$_" })
    }
}
