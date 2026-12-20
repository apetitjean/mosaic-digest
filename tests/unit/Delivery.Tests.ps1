#Requires -Version 7.4
# Issue #16: the articles of a newsletter are remembered (seen_articles.json) only once it was delivered —
# sent, or archived when there are no e-mail settings. A failed sending remembers nothing, so the articles
# stay eligible for "Generate now" or the next run.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot
    . "$script:repo/Mail-Transport.ps1"
    . "$(Get-RepoRoot)/lib/Mosaic.Feeds.ps1"
    . (Get-ScriptFunction 'Invoke-NewsletterGeneration.ps1' 'Complete-Delivery')

    function Write-Log { param($Message, $Level = 'INFO', $UserName = '') $script:logLines.Add("[$Level] $Message") }
    $script:cfg = @{ SMTP_HOST = 'smtp.example.invalid' }

    function New-TestArticle([string[]]$Urls) {
        $d = [System.Collections.Specialized.OrderedDictionary]::new()
        $d['Tech'] = @($Urls | ForEach-Object { [pscustomobject]@{ Link = $_; Title = $_ } })
        $d
    }
    function Get-Seen([string]$UserPath) {
        $f = Join-Path $UserPath 'seen_articles.json'
        if (-not (Test-Path $f)) { return @() }
        @(Get-Content $f -Raw | ConvertFrom-Json | ForEach-Object url)
    }
    function Get-Status([string]$Dir, [string]$Key) {
        $f = Join-Path $Dir 'delivery.json'
        if (-not (Test-Path $f)) { return $null }
        (Get-Content $f -Raw | ConvertFrom-Json).$Key
    }
    function Invoke-Delivery([string]$Root, [bool]$Already = $false, [string]$Key = '2026-12-21') {
        Complete-Delivery -HtmlContent '<html></html>' -Profile ([pscustomobject]@{ name = 'Alice'; email = 'alice@example.invalid' }) `
            -DeliveryDir "$Root/archives" -DeliveryKey $Key -UserPath "$Root/user" `
            -Articles (New-TestArticle @('https://a.example/1', 'https://a.example/2')) -AlreadyRemembered $Already -UserName 'Alice'
    }
}

Describe 'Complete-Delivery (issue #16)' {
    BeforeEach {
        $script:logLines = [System.Collections.Generic.List[string]]::new()
        $script:sent = 0
        $script:root = Join-Path $TestDrive ([guid]::NewGuid())
        New-Item -ItemType Directory -Path "$script:root/user", "$script:root/archives" -Force | Out-Null
    }

    Context 'the e-mail is sent' {
        BeforeAll { function Send-Newsletter { $script:sent++ } }

        It 'records "sent" and remembers the articles once' {
            Invoke-Delivery $script:root | Should-BeTrue
            Get-Status "$script:root/archives" '2026-12-21' | Should-BeString 'sent'
            Get-Seen "$script:root/user" | Should-BeCollection @('https://a.example/1', 'https://a.example/2')
        }

        It 'does not remember them twice for a second variant (compare mode)' {
            Invoke-Delivery $script:root | Out-Null
            Invoke-Delivery $script:root -Already $true -Key '2026-12-21-openrouter' | Should-BeTrue
            $script:sent | Should-Be 2
            @(Get-Seen "$script:root/user").Count | Should-Be 2
            Get-Status "$script:root/archives" '2026-12-21-openrouter' | Should-BeString 'sent'
        }
    }

    Context 'sending fails' {
        BeforeAll { function Send-Newsletter { throw 'SMTP refused' } }

        It 'records "failed", remembers nothing and still fails the run' {
            { Invoke-Delivery $script:root } | Should-Throw
            Get-Status "$script:root/archives" '2026-12-21' | Should-BeString 'failed'
            @(Get-Seen "$script:root/user").Count | Should-Be 0
        }

        It 'says in the log that the articles stay eligible' {
            try { Invoke-Delivery $script:root } catch { }
            ($script:logLines -join "`n") | Should-MatchString '\[ERROR\].*not remembered'
        }
    }

    Context 'retry after a failure' {
        It 'remembers the articles once the next sending works' {
            function Send-Newsletter { throw 'SMTP refused' }
            try { Invoke-Delivery $script:root } catch { }
            @(Get-Seen "$script:root/user").Count | Should-Be 0
            function Send-Newsletter { $script:sent++ }
            Invoke-Delivery $script:root | Should-BeTrue
            Get-Status "$script:root/archives" '2026-12-21' | Should-BeString 'sent'
            @(Get-Seen "$script:root/user").Count | Should-Be 2
        }
    }

    Context 'no e-mail settings' {
        BeforeAll {
            function Send-Newsletter { $script:sent++ }
            function Test-MailConfigured { param($Config) $false }
        }

        It 'archives only, sends nothing and remembers the articles (readable in the interface)' {
            Invoke-Delivery $script:root | Should-BeTrue
            $script:sent | Should-Be 0
            Get-Status "$script:root/archives" '2026-12-21' | Should-BeString 'archived'
            @(Get-Seen "$script:root/user").Count | Should-Be 2
        }
    }
}
