#Requires -Version 7.4
# No third-party resource (issue #61): the pages of the interface and the newsletters load nothing from another
# host, and the Bootstrap files shipped with Mosaic are the published ones.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $repo = Get-RepoRoot
    $templates = Get-ChildItem "$repo/ui/templates" -Filter *.html -Recurse | ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } }
    # SHA-256 published with Bootstrap 5.3.3 (npm package, dist/)
    $vendored = @(
        @{ File = 'bootstrap.min.css'; Hash = '3C8F27E6009CCFD710A905E6DCF12D0EE3C6F2AC7DA05B0572D3E0D12E736FC8' }
        @{ File = 'bootstrap.bundle.min.js'; Hash = '0833B2E9C3A26C258476C46266E6877FC75218625162E0460BE9A3A098A61C6C' }
    )
}

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot

    # Addresses on another host loaded when the document is displayed: a link to click (<a href>) is not one
    function Get-RemoteResource([string]$Html) {
        $patterns = @(
            '(?i)<(?:script|img|iframe|source|video|audio|embed|input)\b[^>]*?\ssrc\s*=\s*["'']?((?:https?:)?//[^"''\s>]+)'
            '(?i)<link\b[^>]*?\shref\s*=\s*["'']?((?:https?:)?//[^"''\s>]+)'
            '(?i)<object\b[^>]*?\sdata\s*=\s*["'']?((?:https?:)?//[^"''\s>]+)'
            '(?i)url\(\s*["'']?((?:https?:)?//[^"''\s)]+)'
            '(?i)@import\s+["'']((?:https?:)?//[^"'']+)'
        )
        foreach ($p in $patterns) { foreach ($m in [regex]::Matches($Html, $p)) { $m.Groups[1].Value } }
    }
}

Describe 'Search for remote resources' {
    It 'finds <Html>' -ForEach @(
        @{ Html = '<link href="https://cdn.example/a.css" rel="stylesheet">' }
        @{ Html = '<script src="//cdn.example/a.js"></script>' }
        @{ Html = "<img width='1' src='https://img.example/a.png'>" }
        @{ Html = '<style>@import "https://cdn.example/a.css";</style>' }
        @{ Html = '<p style="background:url(https://img.example/a.png)">' }
    ) {
        @(Get-RemoteResource $Html).Count | Should-Be 1
    }

    It 'accepts local files and links' {
        @(Get-RemoteResource '<link href="/static/a.css"><script src="/static/a.js"></script><a href="https://example.org/">x</a>').Count | Should-Be 0
    }
}

Describe 'Web interface without third-party resource' {
    It 'loads nothing from another host: <Name>' -ForEach $templates {
        @(Get-RemoteResource (Get-Content $Path -Raw)) -join ', ' | Should-BeString ''
    }

    It 'ships the published file: <File>' -ForEach $vendored {
        (Get-FileHash "$script:repo/ui/static/bootstrap-5.3.3/$File" -Algorithm SHA256).Hash | Should-BeString $Hash
    }

    It 'ships the license of Bootstrap' {
        Get-Content "$script:repo/ui/static/bootstrap-5.3.3/LICENSE" -Raw | Should-MatchString 'The MIT License'
    }

    It 'uses every file from the folder shipped' {
        $base = Get-Content "$script:repo/ui/templates/base.html" -Raw
        foreach ($m in [regex]::Matches($base, '/static/([^"?]+)')) { Test-Path "$script:repo/ui/static/$($m.Groups[1].Value)" | Should-BeTrue }
        [regex]::Matches($base, '/static/').Count | Should-Be 2
    }
}

Describe 'Newsletters without third-party resource' {
    # expected.html is compared with a whole generation by ReferenceNewsletter.Tests.ps1
    It 'loads nothing from another host in the newsletter' {
        $html = Get-Content "$script:repo/tests/fixtures/reference/expected.html" -Raw
        $html | Should-MatchString 'class="nl-yt-link"'
        @(Get-RemoteResource $html) -join ', ' | Should-BeString ''
    }

    It 'marks each video with an image that is inside the newsletter' {
        $html = Get-Content "$script:repo/tests/fixtures/reference/expected.html" -Raw
        [regex]::Matches($html, '<img class="nl-yt-mark" src="data:image/png;base64,[^"]+"[^>]*alt="YouTube"').Count | Should-Be ([regex]::Matches($html, 'class="nl-yt-link"').Count)
    }

    It 'has no remote image in the code, apart from the thumbnails of the Sunday digest' {
        $found = foreach ($f in Get-ChildItem "$script:repo/*.ps1", "$script:repo/lib/*.ps1") {
            Get-RemoteResource ((Get-Content $f.FullName -Raw) -replace '`"', '"')
        }
        @($found | Where-Object { $_ -notlike 'https://i.ytimg.com/vi/*' }) -join ', ' | Should-BeString ''
    }
}
