#Requires -Version 7.4
# Issue #15, interface side: JSON files are replaced atomically, a damaged file is reported and never
# overwritten, writes of the interface do not overwrite each other, and "clear today's memory" waits for the
# subscriber's generation. Real server (uvicorn) on a disposable Mosaic folder.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Interface storage (issue #15)' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $script:repo = Get-RepoRoot
        $script:port = 18670
        $script:tmp  = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-storage-$PID-$(Get-Random)"
        $script:data = Join-Path $script:tmp 'data'
        $script:log  = Join-Path $script:tmp 'newsletter.log'
        New-Item -ItemType Directory -Path "$script:data/users" -Force | Out-Null
        Copy-Item "$script:repo/prompts" $script:data -Recurse
        Copy-Item "$script:repo/.env.example" $script:data
        Copy-Item "$script:repo/feeds.example.json" "$script:data/feeds.json"
        Set-Content "$script:data/.env" "SETUP_COMPLETED=true`n" -NoNewline
        $script:ui = Start-MosaicUi -DataDir $script:data -Port $script:port -LogFile $script:log

        function Invoke-Ui([string]$Method, [string]$Path, $Form) {
            if ($null -eq $Form) { Invoke-MosaicUi -Ui $script:ui -Method $Method -Path $Path }
            else { Invoke-MosaicUi -Ui $script:ui -Method $Method -Path $Path -Form $Form }
        }
        function Get-LogText { if (Test-Path $script:log) { Get-Content $script:log -Raw } else { '' } }
        Invoke-Ui POST '/users' @{ name = 'reader'; email = 'reader@example.invalid'; delivery_time = '07:00' } | Out-Null
        $script:python = if ($env:PYTHON) { $env:PYTHON } else { 'python3' }
    }

    AfterAll {
        if ($script:ui) { Stop-MosaicUi $script:ui }
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context 'atomic writes' {
        It 'keeps the old file whole and leaves no temporary file when the replacement fails' {
            $dir = Join-Path $script:tmp 'atomic'
            New-Item -ItemType Directory $dir -Force | Out-Null
            Set-Content "$dir/f.json" '{"old": true}' -NoNewline
            $code = @'
import os, sys
sys.path.insert(0, sys.argv[1])
import storage
def boom(*a, **k): raise OSError("disk full")
os.replace = boom
try:
    storage.write_json_atomic(__import__("pathlib").Path(sys.argv[2]), {"new": True})
except OSError:
    print("raised")
'@
            $out = & $script:python -c $code (Join-Path $script:repo 'ui') "$dir/f.json"
            $out | Should-BeString 'raised'
            Get-Content "$dir/f.json" -Raw | Should-BeString '{"old": true}'
            @(Get-ChildItem $dir -Force).Count | Should-Be 1
        }

        It 'saves feeds.json without leaving a temporary file' {
            (Invoke-Ui POST '/feeds/category' @{ name = 'Atomic'; emoji = '🧪' }).StatusCode | Should-Be 303
            Get-Content "$script:data/feeds.json" -Raw | ConvertFrom-Json | Should-NotBeNull
            @(Get-ChildItem $script:data -Force -Filter '*.tmp').Count | Should-Be 0
        }
    }

    Context 'writes of the interface at the same time' {
        It 'loses no category when 12 are added at once' {
            $client = [System.Net.Http.HttpClient]::new()
            $client.DefaultRequestHeaders.Add('Authorization', $script:ui.Auth)
            $tasks = foreach ($i in 1..12) {
                $fields = [System.Collections.Generic.Dictionary[string, string]]::new()
                $fields['name'] = "Parallel $i"; $fields['emoji'] = '🧪'
                $form = [System.Net.Http.FormUrlEncodedContent]::new($fields)
                $client.PostAsync("$($script:ui.BaseUrl)/feeds/category", $form)
            }
            [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($tasks))
            $client.Dispose()
            $names = @((Get-Content "$script:data/feeds.json" -Raw | ConvertFrom-Json).categories.name)
            foreach ($i in 1..12) { $names | Should-ContainCollection @("Parallel $i") }
        }
    }

    Context 'a damaged feeds.json' {
        BeforeAll {
            Copy-Item "$script:data/feeds.json" "$script:tmp/feeds.good"
            Set-Content "$script:data/feeds.json" '{"categories": [ {"name": "Te' -NoNewline
            $script:page = Invoke-Ui GET '/feeds' $null
            $script:post = Invoke-Ui POST '/feeds/category' @{ name = 'Never'; emoji = '🧪' }
        }
        AfterAll { Copy-Item "$script:tmp/feeds.good" "$script:data/feeds.json" -Force }

        It 'is reported with the name of the file' {
            $script:page.StatusCode | Should-Be 500
            $script:page.Content | Should-MatchString 'feeds\.json'
            $script:page.Content | Should-MatchString 'damaged'
        }

        It 'is never overwritten' {
            $script:post.StatusCode | Should-Be 500
            Get-Content "$script:data/feeds.json" -Raw | Should-BeString '{"categories": [ {"name": "Te'
        }

        It 'writes an ERROR line in the log' {
            Get-LogText | Should-MatchString '\[ERROR\] \[STORAGE\] .*feeds\.json'
        }
    }

    Context 'a damaged profile.json' {
        BeforeAll {
            Copy-Item "$script:data/users/reader/profile.json" "$script:tmp/profile.good"
            Set-Content "$script:data/users/reader/profile.json" '{"name": "reader", "ema' -NoNewline
        }
        AfterAll { Copy-Item "$script:tmp/profile.good" "$script:data/users/reader/profile.json" -Force }

        It 'is reported on the subscriber page' {
            $r = Invoke-Ui GET '/users/reader' $null
            $r.StatusCode | Should-Be 500
            $r.Content | Should-MatchString 'profile\.json'
        }

        It 'does not break the dashboard' {
            (Invoke-Ui GET '/' $null).StatusCode | Should-Be 200
        }

        It 'is never overwritten by a save' {
            (Invoke-Ui POST '/users/reader' @{ email = 'x@example.invalid'; delivery_time = '08:00' }).StatusCode | Should-Be 500
            Get-Content "$script:data/users/reader/profile.json" -Raw | Should-BeString '{"name": "reader", "ema'
        }
    }

    Context "clear today's memory" {
        BeforeAll {
            $today = (Get-Date).ToString('yyyy-MM-dd')
            $script:seen = "[{`"url`": `"https://a/1`", `"date`": `"$today`"}]"
            Set-Content "$script:data/users/reader/seen_articles.json" $script:seen -NoNewline
        }

        It 'is refused while a generation of the subscriber is pending' {
            Set-Content "$script:data/generate-reader" 'reader'
            try {
                $r = Invoke-Ui POST '/users/reader/seen/clear-today' @{}
                $r.StatusCode | Should-Be 409
                Get-Content "$script:data/users/reader/seen_articles.json" -Raw | Should-BeString $script:seen
            } finally { Remove-Item "$script:data/generate-reader" -Force -ErrorAction SilentlyContinue }
        }

        It 'works once the generation is over' {
            $r = Invoke-Ui POST '/users/reader/seen/clear-today' @{}
            $r.StatusCode | Should-Be 200
            ($r.Content | ConvertFrom-Json).cleared | Should-Be 1
            # The old file was imported into the state database first (issue #22), then cleared there
            Test-Path "$script:data/users/reader/seen_articles.json.migrated" | Should-BeTrue
            @(Get-TestSeenUrl "$script:data/users/reader").Count | Should-Be 0
        }
    }
}
