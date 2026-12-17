#Requires -Version 7
<#
.SYNOPSIS
    Tests of the YouTube feed cache (Youtube-Feeds.ps1) and its use by Get-FeedItems, without network access.
.EXAMPLE
    pwsh ./tests/Test-Youtube.ps1
#>
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$script:Pass = 0; $script:Fail = 0
function Assert([string]$Label, $Cond, [string]$Detail = '') {
    if ($Cond) { $script:Pass++; "  ok    $Label" } else { $script:Fail++; "  FAIL  $Label $Detail" }
}
function Section([string]$Title) { ''; "== $Title" }

$script:Logs = [System.Collections.Generic.List[string]]::new()
function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = ''); $script:Logs.Add("$Level $Message") }

# Fake network: WebMode = ok | fail (permanent 404) | failonce (1st request 404) | failfirst2 (first 2 requests 404)
$script:WebCalls = 0; $script:WebMode = 'ok'
function Invoke-WebRequest {
    param($Uri, $TimeoutSec, [switch]$UseBasicParsing, $Headers)
    $script:WebCalls++
    $bad = ($script:WebMode -eq 'fail') -or ($script:WebMode -eq 'failonce' -and $script:WebCalls -le 1) -or ($script:WebMode -eq 'failfirst2' -and $script:WebCalls -le 2)
    if ($bad) { throw 'Response status code does not indicate success: 404 (Not Found).' }
    return [pscustomobject]@{ Content = "<feed>$Uri</feed>" }
}
. (Join-Path $Repo 'Youtube-Feeds.ps1')

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) "yt-tests-$PID"
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
function Reset-Net([string]$Mode = 'ok') { $script:WebCalls = 0; $script:WebMode = $Mode; $script:YtConsecutiveFails = 0; $script:YtStats = @{ cache = 0; direct = 0; fallback = 0; failed = 0 }; $script:Logs.Clear() }
function Set-CacheAge([string]$Url, [double]$Hours) {
    $f = Get-YoutubeCacheFile -Url $Url -CacheDir $tmp
    (Get-Item $f).LastWriteTime = (Get-Date).AddHours(-$Hours)
}
$u1 = 'https://www.youtube.com/feeds/videos.xml?channel_id=UCaaaa1111'
$u2 = 'https://www.youtube.com/feeds/videos.xml?channel_id=UCbbbb2222'

Section 'Get-YoutubeCacheFile'
Assert 'cache file named after the channel id' ((Get-YoutubeCacheFile -Url $u1 -CacheDir '/c') -eq '/c/UCaaaa1111.xml')
Assert 'URL without channel_id: no cache' ($null -eq (Get-YoutubeCacheFile -Url 'https://www.youtube.com/@handle' -CacheDir '/c'))

Section 'No cache: live request, then cache written'
Reset-Net 'ok'
$r = Get-YoutubeFeedContent -Url $u1 -CacheDir $tmp -WaitSec 0
Assert 'source "direct", one request' ($r.Source -eq 'direct' -and $script:WebCalls -eq 1 -and $r.Content -match 'UCaaaa1111')
Assert 'the cache is written, no temporary file left' ((Test-Path "$tmp/UCaaaa1111.xml") -and -not (Test-Path "$tmp/UCaaaa1111.xml.tmp") -and ((Get-Content "$tmp/UCaaaa1111.xml" -Raw) -eq $r.Content))

Section 'Recent cache: no request (avoids the night-time 404s)'
Reset-Net 'fail'
$r = Get-YoutubeFeedContent -Url $u1 -CacheDir $tmp -PreferHours 12 -WaitSec 0
Assert 'source "cache", zero request even when YouTube is down' ($r.Source -eq 'cache' -and $script:WebCalls -eq 0 -and $r.Content -match 'UCaaaa1111')
Assert 'statistics: 1 from cache' ($script:YtStats.cache -eq 1)

Section 'Old cache + YouTube answers: refreshed'
Reset-Net 'ok'; Set-CacheAge $u1 20
$before = (Get-Item "$tmp/UCaaaa1111.xml").LastWriteTime
$r = Get-YoutubeFeedContent -Url $u1 -CacheDir $tmp -PreferHours 12 -WaitSec 0
Assert 'live request and cache refreshed' ($r.Source -eq 'direct' -and $script:WebCalls -eq 1 -and (Get-Item "$tmp/UCaaaa1111.xml").LastWriteTime -gt $before.AddHours(10))

Section 'Outage: retries, then fallback cache'
Reset-Net 'failonce'; Set-CacheAge $u1 20
$r = Get-YoutubeFeedContent -Url $u1 -CacheDir $tmp -PreferHours 12 -WaitSec 0
Assert 'transient outage: the 2nd attempt succeeds (2 requests, source "direct")' ($r.Source -eq 'direct' -and $script:WebCalls -eq 2)
Reset-Net 'fail'; Set-CacheAge $u1 30
$r = Get-YoutubeFeedContent -Url $u1 -CacheDir $tmp -PreferHours 12 -MaxHours 72 -MaxTries 3 -WaitSec 0
Assert 'lasting outage: 3 attempts then a 30 h fallback cache' ($r.Source -eq 'fallback' -and $script:WebCalls -eq 3 -and $r.AgeHours -gt 29 -and $r.Content -match 'UCaaaa1111' -and $r.Error -match '404')
Reset-Net 'fail'; Set-CacheAge $u1 100
$r = Get-YoutubeFeedContent -Url $u1 -CacheDir $tmp -PreferHours 12 -MaxHours 72 -WaitSec 0
Assert 'cache too old (100 h > 72 h): failed, no content' ($r.Source -eq 'failed' -and $null -eq $r.Content -and $script:YtStats.failed -eq 1)
Reset-Net 'fail'
$r = Get-YoutubeFeedContent -Url $u2 -CacheDir $tmp -WaitSec 0
Assert 'no cache and YouTube down: failed with the error message' ($r.Source -eq 'failed' -and $null -eq $r.Content -and $r.Error -match '404')

Section 'Circuit breaker'
Reset-Net 'fail'
$urls = 1..9 | ForEach-Object { "https://www.youtube.com/feeds/videos.xml?channel_id=UCbrk$_" }
foreach ($u in $urls) { $null = Get-YoutubeFeedContent -Url $u -CacheDir $tmp -MaxTries 3 -WaitSec 0 -BreakerAfter 5 }
Assert 'after 5 failed feeds, the next ones are tried only once (5×3 + 4×1 = 19 requests)' ($script:WebCalls -eq 19) "($($script:WebCalls))"
Reset-Net 'ok'; $script:YtConsecutiveFails = 7
$null = Get-YoutubeFeedContent -Url $u2 -CacheDir $tmp -WaitSec 0
Assert 'a success resets the circuit breaker' ($script:YtConsecutiveFails -eq 0)

Section 'Invoke-YoutubeCacheRefresh'
$tmp2 = Join-Path $tmp 'refresh'
Reset-Net 'failfirst2'
$res = Invoke-YoutubeCacheRefresh -Urls @($u1, $u2, $u1) -CacheDir $tmp2 -Passes 3 -PauseSec 0 -WaitSec 0
Assert 'duplicates ignored; pass 2 catches up the failures of pass 1: 2 feeds out of 2 cached' ($res.Total -eq 2 -and $res.Ok -eq 2 -and $res.Failed.Count -eq 0) "(total=$($res.Total) ok=$($res.Ok))"
Assert 'both cache files exist' ((Test-Path "$tmp2/UCaaaa1111.xml") -and (Test-Path "$tmp2/UCbbbb2222.xml"))
Reset-Net 'fail'
$res = Invoke-YoutubeCacheRefresh -Urls @('https://www.youtube.com/feeds/videos.xml?channel_id=UCzzzz9999') -CacheDir $tmp2 -Passes 2 -PauseSec 0 -WaitSec 0
Assert 'feed still failing: reported in Failed, no exception' ($res.Ok -eq 0 -and $res.Failed.Count -eq 1)

Section 'Get-FeedItems (extracted from the main script)'
$errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile("$Repo/Invoke-NewsletterGeneration.ps1", [ref]$null, [ref]$errs)
Assert 'the main script is syntactically valid' (@($errs).Count -eq 0)
foreach ($name in 'Remove-HtmlTags', 'Get-FeedItems') {
    $f = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
    Invoke-Expression $f.Extent.Text
}
$script:DescMaxLen = 300
$script:YtWaitSec = 0     # no real wait between retries in the tests
$script:YtCacheDir = (Join-Path $tmp 'items'); $script:YtCachePreferHours = 12; $script:YtCacheMaxHours = 72
$now = [datetime]::UtcNow
$xml = @"
<feed xmlns="http://www.w3.org/2005/Atom"><entry><title>Recent video</title><link rel="alternate" href="https://www.youtube.com/watch?v=AAA"/><published>$($now.AddHours(-2).ToString('o'))</published></entry>
<entry><title>Old video</title><link rel="alternate" href="https://www.youtube.com/watch?v=BBB"/><published>$($now.AddDays(-40).ToString('o'))</published></entry></feed>
"@
New-Item -ItemType Directory -Path $script:YtCacheDir -Force | Out-Null
$ytUrl = 'https://www.youtube.com/feeds/videos.xml?channel_id=UCitems0001'
[System.IO.File]::WriteAllText((Join-Path $script:YtCacheDir 'UCitems0001.xml'), $xml)
(Get-Item (Join-Path $script:YtCacheDir 'UCitems0001.xml')).LastWriteTime = (Get-Date).AddHours(-30)

Reset-Net 'fail'
$items = Get-FeedItems -Url $ytUrl -FeedName 'Test channel' -HoursBack 168 -MaxItems 3 -FeedType 'YouTube'
Assert 'YouTube down: videos come from the fallback cache (1 video in the 168 h window, the old one is dropped)' (@($items).Count -eq 1 -and $items[0].Title -eq 'Recent video' -and $items[0].IsVideo) "($(@($items).Count))"
Assert 'the fallback cache is reported in the log' (@($script:Logs | Where-Object { $_ -match '30(\.\d)? h old cache' }).Count -eq 1)
Reset-Net 'fail'
$items = Get-FeedItems -Url 'https://www.youtube.com/feeds/videos.xml?channel_id=UCnocache01' -FeedName 'No cache' -HoursBack 168 -MaxItems 3 -FeedType 'YouTube'
Assert 'no cache: no video, error logged as before (no exception)' (@($items).Count -eq 0 -and @($script:Logs | Where-Object { $_ -match 'Fetch error \[YouTube\] No cache: .*404' }).Count -eq 1)
Reset-Net 'ok'
$items = Get-FeedItems -Url 'https://example.test/rss.xml' -FeedName 'Blog' -HoursBack 48 -MaxItems 3 -FeedType 'RSS'
Assert 'plain RSS feeds: unchanged live request, no cache' ($script:WebCalls -eq 1 -and $script:YtStats.direct -eq 0 -and $script:YtStats.cache -eq 0)

Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
''
"RESULT: $script:Pass checks passed, $script:Fail failure(s)"
exit $(if ($script:Fail -gt 0) { 1 } else { 0 })
