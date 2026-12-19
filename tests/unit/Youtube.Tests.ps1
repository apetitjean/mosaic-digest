#Requires -Version 7.4
# YouTube feed cache (Youtube-Feeds.ps1) and its use by Get-FeedItems, without network access.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"

    $script:Logs = [System.Collections.Generic.List[string]]::new()
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = ''); $script:Logs.Add("$Level $Message") }

    # Fake network. WebMode: ok | fail (permanent 404) | failonce (1st request 404) | failfirst2 (first 2 requests 404)
    $script:WebCalls = 0; $script:WebMode = 'ok'
    function Invoke-WebRequest {
        param($Uri, $TimeoutSec, [switch]$UseBasicParsing, $Headers)
        $script:WebCalls++
        $bad = ($script:WebMode -eq 'fail') -or ($script:WebMode -eq 'failonce' -and $script:WebCalls -le 1) -or ($script:WebMode -eq 'failfirst2' -and $script:WebCalls -le 2)
        if ($bad) { throw 'Response status code does not indicate success: 404 (Not Found).' }
        [pscustomobject]@{ Content = "<feed>$Uri</feed>" }
    }
    . (Join-Path (Get-RepoRoot) 'Youtube-Feeds.ps1')

    # Own folder, not $TestDrive: Pester empties $TestDrive at the end of each block, the cache must outlive them
    $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-yt-$PID-$(Get-Random)"
    New-Item -ItemType Directory -Path $script:tmp -Force | Out-Null
    function Reset-Net([string]$Mode = 'ok') {
        $script:WebCalls = 0; $script:WebMode = $Mode; $script:YtConsecutiveFails = 0
        $script:YtStats = @{ cache = 0; direct = 0; fallback = 0; failed = 0 }; $script:Logs.Clear()
    }
    function Set-CacheAge([string]$Url, [double]$Hours) {
        (Get-Item (Get-YoutubeCacheFile -Url $Url -CacheDir $script:tmp)).LastWriteTime = (Get-Date).AddHours(-$Hours)
    }
    $script:u1 = 'https://www.youtube.com/feeds/videos.xml?channel_id=UCaaaa1111'
    $script:u2 = 'https://www.youtube.com/feeds/videos.xml?channel_id=UCbbbb2222'
}

AfterAll {
    Remove-Item -Recurse -Force $script:tmp -ErrorAction SilentlyContinue
}

Describe 'Get-YoutubeCacheFile' {
    It 'names the cache file after the channel id' {
        Get-YoutubeCacheFile -Url $script:u1 -CacheDir '/c' | Should-BeString '/c/UCaaaa1111.xml'
    }

    It 'gives no cache to a URL without channel_id' {
        Get-YoutubeCacheFile -Url 'https://www.youtube.com/@handle' -CacheDir '/c' | Should-BeNull
    }
}

# The contexts below run in order: each one starts from the cache the previous ones left.
Describe 'Get-YoutubeFeedContent' {
    Context 'no cache: live request, then cache written' {
        BeforeAll {
            Reset-Net 'ok'
            $script:r = Get-YoutubeFeedContent -Url $script:u1 -CacheDir $script:tmp -WaitSec 0
        }

        It 'gets the feed live, with one request' {
            $script:r.Source | Should-BeString 'direct'
            $script:WebCalls | Should-Be 1
            $script:r.Content | Should-MatchString 'UCaaaa1111'
        }

        It 'writes the cache and leaves no temporary file' {
            Test-Path "$script:tmp/UCaaaa1111.xml" | Should-BeTrue
            Test-Path "$script:tmp/UCaaaa1111.xml.tmp" | Should-BeFalse
            Get-Content "$script:tmp/UCaaaa1111.xml" -Raw | Should-BeString $script:r.Content -CaseSensitive
        }
    }

    Context 'recent cache: no request (avoids the night-time 404s)' {
        BeforeAll {
            Reset-Net 'fail'
            $script:r = Get-YoutubeFeedContent -Url $script:u1 -CacheDir $script:tmp -PreferHours 12 -WaitSec 0
        }

        It 'reads the cache with zero request, even when YouTube is down' {
            $script:r.Source | Should-BeString 'cache'
            $script:WebCalls | Should-Be 0
            $script:r.Content | Should-MatchString 'UCaaaa1111'
        }

        It 'counts 1 feed from the cache' {
            $script:YtStats.cache | Should-Be 1
        }
    }

    It 'refreshes an old cache when YouTube answers' {
        Reset-Net 'ok'; Set-CacheAge $script:u1 20
        $before = (Get-Item "$script:tmp/UCaaaa1111.xml").LastWriteTime
        $r = Get-YoutubeFeedContent -Url $script:u1 -CacheDir $script:tmp -PreferHours 12 -WaitSec 0
        $r.Source | Should-BeString 'direct'
        $script:WebCalls | Should-Be 1
        (Get-Item "$script:tmp/UCaaaa1111.xml").LastWriteTime | Should-BeAfter $before.AddHours(10)
    }

    Context 'outage: retries, then fallback cache' {
        It 'succeeds on the 2nd attempt after a transient outage' {
            Reset-Net 'failonce'; Set-CacheAge $script:u1 20
            $r = Get-YoutubeFeedContent -Url $script:u1 -CacheDir $script:tmp -PreferHours 12 -WaitSec 0
            $r.Source | Should-BeString 'direct'
            $script:WebCalls | Should-Be 2
        }

        It 'makes 3 attempts then uses a 30 h fallback cache during a lasting outage' {
            Reset-Net 'fail'; Set-CacheAge $script:u1 30
            $r = Get-YoutubeFeedContent -Url $script:u1 -CacheDir $script:tmp -PreferHours 12 -MaxHours 72 -MaxTries 3 -WaitSec 0
            $r.Source | Should-BeString 'fallback'
            $script:WebCalls | Should-Be 3
            $r.AgeHours | Should-BeGreaterThan 29
            $r.Content | Should-MatchString 'UCaaaa1111'
            $r.Error | Should-MatchString '404'
        }

        It 'fails without content when the cache is too old (100 h > 72 h)' {
            Reset-Net 'fail'; Set-CacheAge $script:u1 100
            $r = Get-YoutubeFeedContent -Url $script:u1 -CacheDir $script:tmp -PreferHours 12 -MaxHours 72 -WaitSec 0
            $r.Source | Should-BeString 'failed'
            $r.Content | Should-BeNull
            $script:YtStats.failed | Should-Be 1
        }

        It 'fails with the error message without cache when YouTube is down' {
            Reset-Net 'fail'
            $r = Get-YoutubeFeedContent -Url $script:u2 -CacheDir $script:tmp -WaitSec 0
            $r.Source | Should-BeString 'failed'
            $r.Content | Should-BeNull
            $r.Error | Should-MatchString '404'
        }
    }

    Context 'circuit breaker' {
        It 'tries the next feeds only once after 5 failed feeds (5×3 + 4×1 = 19 requests)' {
            Reset-Net 'fail'
            foreach ($i in 1..9) {
                $null = Get-YoutubeFeedContent -Url "https://www.youtube.com/feeds/videos.xml?channel_id=UCbrk$i" -CacheDir $script:tmp -MaxTries 3 -WaitSec 0 -BreakerAfter 5
            }
            $script:WebCalls | Should-Be 19
        }

        It 'is reset by a success' {
            Reset-Net 'ok'; $script:YtConsecutiveFails = 7
            $null = Get-YoutubeFeedContent -Url $script:u2 -CacheDir $script:tmp -WaitSec 0
            $script:YtConsecutiveFails | Should-Be 0
        }
    }
}

Describe 'Invoke-YoutubeCacheRefresh' {
    BeforeAll {
        $script:tmp2 = Join-Path $script:tmp 'refresh'
        Reset-Net 'failfirst2'
        $script:res = Invoke-YoutubeCacheRefresh -Urls @($script:u1, $script:u2, $script:u1) -CacheDir $script:tmp2 -Passes 3 -PauseSec 0 -WaitSec 0
    }

    It 'ignores duplicates and catches up the failures of pass 1 in pass 2: 2 feeds out of 2 cached' {
        $script:res.Total | Should-Be 2
        $script:res.Ok | Should-Be 2
        $script:res.Failed.Count | Should-Be 0
    }

    It 'writes both cache files' {
        Test-Path "$script:tmp2/UCaaaa1111.xml" | Should-BeTrue
        Test-Path "$script:tmp2/UCbbbb2222.xml" | Should-BeTrue
    }

    It 'reports a feed still failing in Failed, without exception' {
        Reset-Net 'fail'
        $res = Invoke-YoutubeCacheRefresh -Urls @('https://www.youtube.com/feeds/videos.xml?channel_id=UCzzzz9999') -CacheDir $script:tmp2 -Passes 2 -PauseSec 0 -WaitSec 0
        $res.Ok | Should-Be 0
        $res.Failed.Count | Should-Be 1
    }
}

Describe 'Get-FeedItems (main script)' {
    BeforeAll {
        . (Get-ScriptFunction 'Invoke-NewsletterGeneration.ps1' 'Remove-HtmlTags', 'Get-FeedItems', 'Get-FeedLanguage', 'ConvertTo-LanguageCode')
        $script:DescMaxLen = 300
        $script:YtWaitSec = 0     # no real wait between retries
        $script:YtCacheDir = Join-Path $script:tmp 'items'; $script:YtCachePreferHours = 12; $script:YtCacheMaxHours = 72
        $now = [datetime]::UtcNow
        $xml = @"
<feed xmlns="http://www.w3.org/2005/Atom"><entry><title>Recent video</title><link rel="alternate" href="https://www.youtube.com/watch?v=AAA"/><published>$($now.AddHours(-2).ToString('o'))</published></entry>
<entry><title>Old video</title><link rel="alternate" href="https://www.youtube.com/watch?v=BBB"/><published>$($now.AddDays(-40).ToString('o'))</published></entry></feed>
"@
        New-Item -ItemType Directory -Path $script:YtCacheDir -Force | Out-Null
        $file = Join-Path $script:YtCacheDir 'UCitems0001.xml'
        [System.IO.File]::WriteAllText($file, $xml)
        (Get-Item $file).LastWriteTime = (Get-Date).AddHours(-30)
    }

    Context 'YouTube down, 30 h old cache' {
        BeforeAll {
            Reset-Net 'fail'
            $items = Get-FeedItems -Url 'https://www.youtube.com/feeds/videos.xml?channel_id=UCitems0001' -FeedName 'Test channel' -HoursBack 168 -MaxItems 3 -FeedType 'YouTube'
            $script:items = @($items)
        }

        It 'takes the videos from the fallback cache (the 40-day-old one is out of the 168 h window)' {
            $script:items.Count | Should-Be 1
            $script:items[0].Title | Should-BeString 'Recent video'
            $script:items[0].IsVideo | Should-BeTrue
        }

        It 'reports the fallback cache in the log' {
            @($script:Logs | Where-Object { $_ -match '30(\.\d)? h old cache' }).Count | Should-Be 1
        }
    }

    It 'returns no video and logs the error as before without cache (no exception)' {
        Reset-Net 'fail'
        $items = Get-FeedItems -Url 'https://www.youtube.com/feeds/videos.xml?channel_id=UCnocache01' -FeedName 'No cache' -HoursBack 168 -MaxItems 3 -FeedType 'YouTube'
        @($items).Count | Should-Be 0
        @($script:Logs | Where-Object { $_ -match 'Fetch error \[YouTube\] No cache: .*404' }).Count | Should-Be 1
    }

    It 'keeps the live request without cache for plain RSS feeds' {
        Reset-Net 'ok'
        $null = Get-FeedItems -Url 'https://example.test/rss.xml' -FeedName 'Blog' -HoursBack 48 -MaxItems 3 -FeedType 'RSS'
        $script:WebCalls | Should-Be 1
        $script:YtStats.direct | Should-Be 0
        $script:YtStats.cache | Should-Be 0
    }
}
