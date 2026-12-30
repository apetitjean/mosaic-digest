#Requires -Version 7.4
# Read-FeedCategory (lib/Mosaic.Feeds.ps1): a feed whose site is slow or overloaded is asked again once, after the
# others. The sites are a real server on this computer, so that the errors are those of PowerShell.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    . "$PSScriptRoot/../helpers/MockLlmServer.ps1"
    $repo = Get-RepoRoot
    . "$repo/lib/Mosaic.I18n.ps1"
    . "$repo/lib/Mosaic.Feeds.ps1"
    . "$repo/lib/Mosaic.Render.ps1"
    $script:DescMaxLen = 500
    $script:Logs = [System.Collections.Generic.List[string]]::new()
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = ''); $script:Logs.Add("$Level $Message") }
    $script:mock = Start-MockLlmServer -Port 18743
    $script:Rss = "<rss version=`"2.0`"><channel><title>T</title><item><title>One</title><link>https://ex.org/1</link><pubDate>$((Get-Date).ToUniversalTime().ToString('r'))</pubDate></item></channel></rss>"

    # Each name: a feed whose site gives these answers, one after the other, then the last one again
    function Read-Test([System.Collections.Specialized.OrderedDictionary]$Answers) {
        $script:Logs.Clear(); $script:Left = @{}
        foreach ($name in $Answers.Keys) { $script:Left["/$name"] = [System.Collections.Generic.Queue[string]]::new([string[]]@($Answers[$name])) }
        $categories = @(
            @{ name = 'First'; feeds = @($Answers.Keys | ForEach-Object { [pscustomobject]@{ name = $_; url = "$($script:mock.Url)/$_" } }) }
            @{ name = 'Second'; feeds = @() }) | ForEach-Object { [pscustomobject]$_ }
        Read-FeedCategory -Category $categories -HoursBack 24 -HoursBackYoutube 24 -MaxPerFeed 3 -RetryWaitSec 0
    }
    function Get-Error { @($script:Logs | Where-Object { $_ -match '^WARN Fetch error' }) }
    # Sets the next answer of the site just before it is asked
    $script:RealRequest = Get-Command Invoke-WebRequest -CommandType Cmdlet
    function Invoke-WebRequest {
        param($Uri, $TimeoutSec, [switch]$UseBasicParsing, $Headers, [switch]$AllowInsecureRedirect)
        $path = ([uri]$Uri).AbsolutePath
        $answer = if ($script:Left[$path].Count -gt 1) { $script:Left[$path].Dequeue() } else { $script:Left[$path].Peek() }
        $script:Asked = @($script:Asked) + $path.Trim('/')
        if ($answer -eq 'timeout') { & $script:RealRequest -Uri $script:SlowUrl -TimeoutSec 1; return }
        if ($answer -eq 'nobody') { & $script:RealRequest -Uri 'http://127.0.0.1:1/' -TimeoutSec 5; return }
        $script:mock.Routes[$path] = $answer
        & $script:RealRequest -Uri $Uri -TimeoutSec 5 -Headers $Headers
    }
    # A site that accepts the connection and never answers
    $script:slow = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $script:slow.Start()
    $script:SlowUrl = "http://127.0.0.1:$($script:slow.LocalEndpoint.Port)/"
}

AfterAll {
    Stop-MockLlmServer $script:mock
    $script:slow.Stop()
}

Describe 'Read-FeedCategory: second try' {
    BeforeEach { $script:Asked = @() }

    It 'reads a feed that failed for a passing reason (<Answer>), after the others' -ForEach @(
        @{ Answer = '!429' }, @{ Answer = '!500' }, @{ Answer = '!503' }, @{ Answer = 'timeout' }, @{ Answer = 'nobody' }
    ) {
        $r = Read-Test ([ordered]@{ busy = @($Answer, $script:Rss); good = @($script:Rss) })
        ($script:Asked -join ' ') | Should-BeString 'busy good busy'
        $r.Articles['First'].Count | Should-Be 2
        @($r.Sources | Where-Object Failed).Count | Should-Be 0
        (Get-Error).Count | Should-Be 0
        @($script:Logs | Where-Object { $_ -match 'INFO \[RSS\] busy: .*second try' }).Count | Should-Be 1
    }

    It 'gives one error when the second try fails too' {
        $r = Read-Test ([ordered]@{ busy = @('!503'); good = @($script:Rss) })
        ($script:Asked -join ' ') | Should-BeString 'busy good busy'
        (Get-Error).Count | Should-Be 1
        Get-Error | Should-MatchString 'Fetch error \[RSS\] busy: .*503'
        @($r.Sources | Where-Object Failed).Count | Should-Be 1
    }

    It 'does not ask again a site that refuses or a text that is not a feed (<Answer>)' -ForEach @(
        @{ Answer = '!403' }, @{ Answer = '!404' }, @{ Answer = '<html><body><br></body></html>' }
    ) {
        $r = Read-Test ([ordered]@{ bad = @($Answer); good = @($script:Rss) })
        ($script:Asked -join ' ') | Should-BeString 'bad good'
        (Get-Error).Count | Should-Be 1
        @($r.Sources | Where-Object Failed).Url | Should-BeString "$($script:mock.Url)/bad"
    }

    It 'stops after five failures in a row: without Internet, the collection would last twice as long' {
        $answers = [ordered]@{}
        1..8 | ForEach-Object { $answers["f$_"] = @('!503') }
        $r = Read-Test $answers
        $script:Asked.Count | Should-Be 13
        (Get-Error).Count | Should-Be 8
        @($r.Sources | Where-Object Failed).Count | Should-Be 8
    }

    It 'counts the feeds and the articles, and keeps an empty category' {
        $r = Read-Test ([ordered]@{ busy = @('!503', $script:Rss); good = @($script:Rss); empty = @('<rss version="2.0"><channel><title>T</title></channel></rss>') })
        "$($r.RssArticles) $($r.RssFeeds) $($r.Videos) $($r.YoutubeFeeds)" | Should-BeString '2 2 0 0'
        ($r.Articles.Keys -join ', ') | Should-BeString 'First, Second'
        $r.Sources.Count | Should-Be 3
    }

    It 'waits before asking again' {
        $script:Logs.Clear(); $script:Left = @{ '/busy' = [System.Collections.Generic.Queue[string]]::new([string[]]@('!503', $script:Rss)) }
        $time = Measure-Command {
            $null = Read-FeedCategory -Category ([pscustomobject]@{ name = 'C'; feeds = @([pscustomobject]@{ name = 'busy'; url = "$($script:mock.Url)/busy" }) }) -HoursBack 24 -HoursBackYoutube 24 -MaxPerFeed 3 -RetryWaitSec 2
        }
        $time.TotalSeconds | Should-BeGreaterThan 1.8
    }
}
