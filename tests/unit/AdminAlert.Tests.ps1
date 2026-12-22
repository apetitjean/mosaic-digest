#Requires -Version 7.4
# Issue #28: when a newsletter is built without scores (or with partial scores), the administrator, and only the
# administrator, gets one short e-mail, and the interface can show the problem. Subscribers are never told.
# The e-mail transport is a fake: no SMTP, no msmtp.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $repo = Get-RepoRoot
    $script:Logs = [System.Collections.Generic.List[string]]::new()
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = '')
        $script:Logs.Add("$Level $Message")
    }
    . (Join-Path $repo 'lib/Mosaic.I18n.ps1')
    . (Join-Path $repo 'lib/Mosaic.Storage.ps1')
    . (Join-Path $repo 'lib/Mosaic.Mail.ps1')
    . (Join-Path $repo 'lib/Mosaic.Alert.ps1')
    $script:BaseDir = $repo
    Import-MosaicString -BaseDir $repo -Lang 'fr'      # the subscriber's language, kept after the alert

    $script:Sent = [System.Collections.Generic.List[object]]::new()
    $script:MailFails = $false
    function Send-HtmlMail {
        param([string]$To, [string]$Subject, [string]$Html, [hashtable]$Config)
        if ($script:MailFails) { throw 'smtp down' }
        $script:Sent.Add([pscustomobject]@{ To = $To; Subject = $Subject; Html = $Html })
    }
    function Test-MailConfigured { param([hashtable]$Config) $true }

    function New-Outcome([string]$Status, [int]$Scored = 0, [int]$Expected = 160, [string]$Reason = '', [string]$Variant = 'default') {
        [pscustomobject]@{ Variant = $Variant; Status = $Status; Scored = $Scored; Expected = $Expected; Reason = $Reason }
    }
}

Describe 'Send-ScoringAlert (issue #28)' {
    BeforeEach { $script:Sent.Clear(); $script:Logs.Clear(); $script:MailFails = $false }

    It 'sends one e-mail to the administrator only, with the subscriber, the date, the error and what was done' {
        $cfg = @{ ADMIN_EMAIL = 'admin@example.invalid' }
        $outcomes = @((New-Outcome 'Missing' -Reason "Scoring JSON parsing error: Expected ':' but got: C"))
        $r = Send-ScoringAlert -Config $cfg -UserName 'alice' -Date '2026-12-22' -Outcomes $outcomes
        $r | Should-BeTrue
        $script:Sent.Count | Should-Be 1
        $script:Sent[0].To | Should-BeString 'admin@example.invalid'
        $script:Sent[0].Subject | Should-MatchString 'alice'
        $script:Sent[0].Subject | Should-MatchString '2026-12-22'
        $script:Sent[0].Html | Should-MatchString 'Expected &#39;:&#39; but got: C|Expected &apos;:&apos; but got: C|Expected '':'' but got: C'
        $script:Sent[0].Html | Should-MatchString 'most recent articles'
        $script:Sent[0].Html | Should-MatchString 'not told'
    }

    It 'sends one e-mail for several variants of the same newsletter' {
        $cfg = @{ ADMIN_EMAIL = 'admin@example.invalid' }
        $outcomes = @((New-Outcome 'Missing' -Variant 'local' -Reason 'boom'), (New-Outcome 'Partial' 150 160 -Variant 'openrouter'))
        $null = Send-ScoringAlert -Config $cfg -UserName 'alice' -Date '2026-12-22' -Outcomes $outcomes
        $script:Sent.Count | Should-Be 1
        $script:Sent[0].Html | Should-MatchString 'openrouter'
        $script:Sent[0].Html | Should-MatchString '150/160'
    }

    It 'sends nothing when every scoring is complete, even after a retry' {
        $cfg = @{ ADMIN_EMAIL = 'admin@example.invalid' }
        $r = Send-ScoringAlert -Config $cfg -UserName 'alice' -Date '2026-12-22' -Outcomes @((New-Outcome 'Complete' 160), (New-Outcome 'Complete after retry' 160))
        $r | Should-BeFalse
        $script:Sent.Count | Should-Be 0
    }

    It 'sends nothing without ADMIN_EMAIL, and says so in the log' {
        $r = Send-ScoringAlert -Config @{ ADMIN_EMAIL = '' } -UserName 'alice' -Date '2026-12-22' -Outcomes @((New-Outcome 'Missing'))
        $r | Should-BeFalse
        $script:Sent.Count | Should-Be 0
        @($script:Logs | Where-Object { $_ -match 'ADMIN_EMAIL' }).Count | Should-Be 1
    }

    It 'never fails the run when the alert cannot be sent' {
        $script:MailFails = $true
        $r = Send-ScoringAlert -Config @{ ADMIN_EMAIL = 'admin@example.invalid' } -UserName 'alice' -Date '2026-12-22' -Outcomes @((New-Outcome 'Missing'))
        $r | Should-BeFalse
        @($script:Logs | Where-Object { $_ -match '^WARN .*alert' }).Count | Should-Be 1
    }

    It 'writes the e-mail in the administrator language (UI_LANGUAGE) and keeps the subscriber strings' {
        $null = Send-ScoringAlert -Config @{ ADMIN_EMAIL = 'admin@example.invalid'; UI_LANGUAGE = 'en' } -UserName 'alice' -Date '2026-12-22' -Outcomes @((New-Outcome 'Missing'))
        $script:Sent[0].Subject | Should-MatchString 'scoring'
        $script:StringsLang | Should-BeString 'fr'
        $null = Send-ScoringAlert -Config @{ ADMIN_EMAIL = 'admin@example.invalid'; UI_LANGUAGE = 'fr' } -UserName 'alice' -Date '2026-12-22' -Outcomes @((New-Outcome 'Missing'))
        $script:Sent[1].Subject | Should-MatchString 'notation'
    }

    It 'escapes HTML in the error line' {
        $null = Send-ScoringAlert -Config @{ ADMIN_EMAIL = 'a@example.invalid' } -UserName 'alice' -Date '2026-12-22' -Outcomes @((New-Outcome 'Missing' -Reason '<script>x</script>'))
        $script:Sent[0].Html | Should-NotMatchString '<script>'
    }
}

Describe 'Save-ScoringOutcome (issue #28)' {
    It 'records the last scoring outcome of the subscriber for the interface (state database, issue #22)' {
        $root = Join-Path $TestDrive 'mosaic'
        $dir = "$root/users/alice"
        New-Item -ItemType Directory $dir -Force | Out-Null
        Save-ScoringOutcome -UserPath $dir -Date '2026-12-22' -Outcomes @((New-Outcome 'Partial' 150 160 -Reason 'cut'))
        Save-ScoringOutcome -UserPath $dir -Date '2026-12-22' -Outcomes @((New-Outcome 'Partial' 150 160 -Reason 'cut'))
        $rows = @(Invoke-TestStateDb -Root $root -Command 'scoring-outcomes' | ForEach-Object { $_ })
        $rows.Count | Should-Be 1   # the latest outcome replaces the previous one
        $rows[0].user | Should-BeString 'alice'
        $rows[0].date | Should-BeString '2026-12-22'
        $rows[0].status | Should-BeString 'Partial'
        $rows[0].scored | Should-Be 150
        $rows[0].expected | Should-Be 160
        $rows[0].reason | Should-BeString 'cut'
        $rows[0].variant | Should-BeString 'default'
    }
}
