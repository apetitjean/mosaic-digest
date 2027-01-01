#Requires -Version 7.4
# Sign-in page (/login), its "Stay signed in" box and the sessions, against the real server (uvicorn).
# HTTP Basic credentials keep working for scripts: every other integration test uses them.
# The contexts run in order: the last ones change the password.

BeforeDiscovery {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)
}

Describe 'Sign-in page' -Skip:$skipUi -Because 'the web interface requirements are not installed (pip install -r ui/requirements.txt)' {
    BeforeAll {
        . "$PSScriptRoot/../helpers/TestHelpers.ps1"
        $repo = Get-RepoRoot
        $script:data = Join-Path $TestDrive 'mosaic/data'
        New-Item -ItemType Directory -Path "$script:data/users/alice" -Force | Out-Null
        @{ name = 'Alice'; email = 'alice@example.com'; enabled = $true } | ConvertTo-Json | Set-Content "$script:data/users/alice/profile.json"
        Copy-Item "$repo/prompts" $script:data -Recurse
        Copy-Item "$repo/feeds.example.json" $script:data
        Copy-Item "$repo/.env.example" "$script:data/.env"
        $script:ui = Start-MosaicUi -DataDir $script:data -Port 18600
        $script:browser = @{ Accept = 'text/html,application/xhtml+xml,*/*;q=0.8' }

        # A browser request: no Basic credentials, the session cookie when there is one
        function Get-Page([string]$Path, [string]$Cookie = '', [hashtable]$Headers = $script:browser) {
            $h = $Headers.Clone(); if ($Cookie) { $h.Cookie = "mosaic_session=$Cookie" }
            Invoke-MosaicUi $script:ui -Path $Path -Auth '' -Headers $h
        }
        function Send-Page([string]$Path, $Form, [string]$Cookie = '', [hashtable]$Headers = $script:browser) {
            $h = $Headers.Clone(); if ($Cookie) { $h.Cookie = "mosaic_session=$Cookie" }
            Invoke-MosaicUi $script:ui -Method POST -Path $Path -Form $Form -Auth '' -Headers $h
        }
        function Get-SessionCookie($Response) { [regex]::Match($Response.SetCookie, 'mosaic_session=([^;]*)').Groups[1].Value }
        function New-Session([string]$Password = 'tester-password', [switch]$Remember) {
            $form = @{ username = 'tester'; password = $Password; next = '/' }
            if ($Remember) { $form.remember = 'on' }
            Get-SessionCookie (Send-Page '/login' $form)
        }
        # Runs Python code with the modules of the interface, on the data folder of the test
        function Invoke-UiPython([string]$Code) {
            $saved = $env:MOSAIC_DATA_DIR, $env:PYTHONPATH
            $env:MOSAIC_DATA_DIR = $script:data; $env:PYTHONPATH = "$(Get-RepoRoot)/ui"
            try { $Code | & (Get-PythonCommand) - } finally { $env:MOSAIC_DATA_DIR, $env:PYTHONPATH = $saved }
        }
    }
    AfterAll { Stop-MosaicUi $script:ui }

    Context 'without a session' {
        It 'sends a browser to the sign-in page, which comes back to the page asked' {
            $r = Get-Page '/settings?plang=fr'
            $r.StatusCode | Should-Be 303
            $r.Location | Should-BeString '/login?next=%2Fsettings%3Fplang%3Dfr'
        }

        It 'answers 401 with a Basic challenge to a script' {
            $r = Invoke-MosaicUi $script:ui -Path '/api/status' -Auth ''
            $r.StatusCode | Should-Be 401
            $r.Headers['www-authenticate'] | Should-BeLikeString 'Basic*'
        }

        It 'answers 401 without challenge to the script of a page: no password window of the browser' {
            $r = Get-Page '/api/status' -Headers @{ Accept = '*/*'; Referer = "$($script:ui.BaseUrl)/" }
            $r.StatusCode | Should-Be 401
            $r.Headers.ContainsKey('www-authenticate') | Should-BeFalse
        }

        It 'saves nothing from a form and says so' {
            $r = Send-Page '/settings/general' @{ ui_language = 'fr' } -Headers ($script:browser + @{ Referer = "$($script:ui.BaseUrl)/settings" })
            $r.StatusCode | Should-Be 303
            $r.Location | Should-BeString '/login?next=%2Fsettings&unsaved=1'
            Get-Content "$script:data/.env" -Raw | Should-NotMatchString '(?m)^UI_LANGUAGE=fr'
            (Get-Page $r.Location).Content | Should-MatchString 'was not saved'
        }

        It 'shows the form, without the version nor the menu' {
            $r = Get-Page '/login'
            $r.StatusCode | Should-Be 200
            $r.Content | Should-MatchString 'name="remember"'
            $r.Content | Should-NotMatchString 'Mosaic v\d'
            $r.Content | Should-NotMatchString 'href="/settings"'
            $r.Headers['cache-control'] | Should-MatchString 'no-store'
        }

        It 'refuses <Name>' -ForEach @(
            @{ Name = 'a wrong password'; User = 'tester'; Password = 'wrong-password' }
            @{ Name = 'a wrong user name'; User = 'someone'; Password = 'tester-password' }
        ) {
            $r = Send-Page '/login' @{ username = $User; password = $Password; next = '/' }
            $r.StatusCode | Should-Be 401
            $r.SetCookie | Should-NotMatchString 'mosaic_session'
            $r.Content | Should-MatchString 'Wrong user name or password'
            $r.Content | Should-NotMatchString $Password
        }

        It 'refuses a made-up cookie' {
            (Get-Page '/' -Cookie 'x').StatusCode | Should-Be 303
            (Get-Page '/' -Cookie ('A' * 43)).StatusCode | Should-Be 303
        }

        It 'refuses a sign-in form posted from another site' {
            $r = Send-Page '/login' @{ username = 'tester'; password = 'tester-password' } -Headers ($script:browser + @{ Origin = 'https://evil.example' })
            $r.StatusCode | Should-Be 403
        }
    }

    Context 'signed in' {
        It 'opens the pages with a cookie closed to scripts, forgotten with the browser' {
            $r = Send-Page '/login' @{ username = 'tester'; password = 'tester-password'; next = '/settings?plang=fr' }
            $r.StatusCode | Should-Be 303
            $r.Location | Should-BeString '/settings?plang=fr'
            $r.SetCookie | Should-MatchString 'HttpOnly'
            $r.SetCookie | Should-MatchString 'SameSite=lax'
            $r.SetCookie | Should-NotMatchString 'Max-Age|Secure'
            $page = Get-Page '/' -Cookie (Get-SessionCookie $r)
            $page.StatusCode | Should-Be 200
            $page.Content | Should-MatchString 'action="/logout"'
        }

        It 'stays signed in for 30 days with the box ticked' {
            $r = Send-Page '/login' @{ username = 'tester'; password = 'tester-password'; remember = 'on' }
            $r.SetCookie | Should-MatchString 'Max-Age=2592000'
        }

        It 'marks the cookie Secure behind an HTTPS proxy' {
            $r = Send-Page '/login' @{ username = 'tester'; password = 'tester-password' } -Headers ($script:browser + @{ 'X-Forwarded-Proto' = 'https' })
            $r.SetCookie | Should-MatchString 'Secure'
        }

        It 'never goes to another site after the sign-in: <Next>' -ForEach @(
            @{ Next = 'https://evil.example/' }, @{ Next = '//evil.example/' }, @{ Next = '/\evil.example/' }, @{ Next = "/`t/evil.example/" }
            @{ Next = 'settings' }, @{ Next = '/login' }, @{ Next = '' }
        ) {
            $r = Send-Page '/login' @{ username = 'tester'; password = 'tester-password'; next = $Next }
            $r.StatusCode | Should-Be 303
            $r.Location | Should-BeString '/'
        }

        It 'leaves the sign-in page when already signed in' {
            (Get-Page '/login?next=%2Ffeeds' -Cookie (New-Session)).Location | Should-BeString '/feeds'
        }

        It 'keeps neither the cookie nor the password in the state database' {
            $token = New-Session
            $token.Length | Should-BeGreaterThan 40
            $stored = Invoke-UiPython "import json, config, state_db`nprint(json.dumps(state_db.kv_get(state_db.connect(config.DATA_DIR), 'ui.sessions')))"
            $stored | Should-NotMatchString ([regex]::Escape($token))
            $stored | Should-NotMatchString 'tester-password'
        }

        It 'still accepts Basic credentials' {
            $r = Invoke-MosaicUi $script:ui -Path '/'
            $r.StatusCode | Should-Be 200
            $r.Content | Should-NotMatchString 'action="/logout"'
        }

        It 'signs out: the cookie is worth nothing any more' {
            $token = New-Session -Remember; $other = New-Session
            $r = Send-Page '/logout' @{} -Cookie $token
            $r.Location | Should-BeString '/login'
            $r.SetCookie | Should-MatchString 'mosaic_session="?"?;'
            (Get-Page '/' -Cookie $token).StatusCode | Should-Be 303
            (Get-Page '/' -Cookie $other).StatusCode | Should-Be 200
        }
    }

    Context 'time' {
        It 'ends a session at its time' {
            $token = New-Session -Remember
            Invoke-UiPython "import config, state_db`ndef f(s):`n    for v in s.values(): v['expires'] = 1`n    return s`nstate_db.kv_update(state_db.connect(config.DATA_DIR), 'ui.sessions', f)"
            (Get-Page '/' -Cookie $token).StatusCode | Should-Be 303
        }

        It 'starts the 30 days again when the session is used, once a day at most' {
            $token = New-Session -Remember
            (Get-Page '/' -Cookie $token).SetCookie | Should-NotMatchString 'mosaic_session'
            Invoke-UiPython "import config, state_db`ndef f(s):`n    for v in s.values(): v['expires'] -= 2 * 86400`n    return s`nstate_db.kv_update(state_db.connect(config.DATA_DIR), 'ui.sessions', f)"
            $r = Get-Page '/' -Cookie $token
            $r.SetCookie | Should-MatchString "mosaic_session=$token;.*Max-Age=2592000"
            (Get-Page '/' -Cookie $token).SetCookie | Should-NotMatchString 'mosaic_session'
        }
    }

    Context 'password changed' {
        It 'in Settings: this browser stays signed in, the others are signed out' {
            $token = New-Session -Remember; $other = New-Session -Remember
            $r = Send-Page '/settings/security' @{ username = 'tester'; password = 'another pass 42'; password2 = 'another pass 42' } -Cookie $token
            $new = Get-SessionCookie $r
            $r.SetCookie | Should-MatchString 'Max-Age=2592000'
            (Get-Page '/' -Cookie $new).StatusCode | Should-Be 200
            (Get-Page '/' -Cookie $token).StatusCode | Should-Be 303
            (Get-Page '/' -Cookie $other).StatusCode | Should-Be 303
        }

        It 'with manage.py: every browser is signed out' {
            $token = New-Session 'another pass 42' -Remember
            (Get-Page '/' -Cookie $token).StatusCode | Should-Be 200
            Invoke-UiPython "import settings_store`nsettings_store.set_admin('tester', 'third pass 4242')"
            (Get-Page '/' -Cookie $token).StatusCode | Should-Be 303
        }
    }
}
