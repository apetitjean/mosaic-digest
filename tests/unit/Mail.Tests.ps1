#Requires -Version 7.4
# Sending of the e-mails with the real code of lib/Mosaic.Mail.ps1, against a small SMTP server on 127.0.0.1:
# sender read in the settings (the scheduler sets no variable of its own), new attempts after a temporary
# failure only, and the administrator report sent by the scheduler from end to end.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    . "$PSScriptRoot/../helpers/MockSmtpServer.ps1"
    $script:repo = Get-RepoRoot
    . "$script:repo/lib/Mosaic.Mail.ps1"
    . "$script:repo/lib/Mosaic.I18n.ps1"
    . "$script:repo/lib/Mosaic.RunHistory.ps1"
    $script:logLines = [System.Collections.Generic.List[string]]::new()
    function Write-Log { param($Message, $Level = 'INFO', $UserName = '') $script:logLines.Add("[$Level] $Message") }

    function Get-TestConfig { @{ SMTP_HOST = '127.0.0.1'; SMTP_PORT = "$($script:server.Port)"; SMTP_SECURITY = 'none'
                                 MAIL_FROM = 'news@example.invalid'; MAIL_FROM_NAME = 'My news' } }
    function Send-TestMail([hashtable]$Config = (Get-TestConfig), [hashtable]$More = @{}) {
        Send-HtmlMail -To 'reader@example.invalid' -Subject 'Hello' -Html '<p>Text</p>' -Config $Config -RetryDelaySec 0, 0 @More
    }
    function Get-MessageId([string]$Text) { [regex]::Match($Text, '(?mi)^Message-ID:\s*(\S+)').Groups[1].Value }
}

Describe 'Send-HtmlMail' {
    BeforeEach { $script:logLines.Clear(); $script:server = $null; Remove-Item Env:MOSAIC_MAIL_* -ErrorAction SilentlyContinue }
    AfterEach { Stop-MockSmtpServer $script:server }

    It 'takes the sender from the settings, without any variable of the calling script' {
        $script:server = Start-MockSmtpServer
        Send-TestMail
        $script:server.State.Messages.Count | Should-Be 1
        $script:server.State.Messages[0] | Should-MatchString '(?m)^From: My news <news@example\.invalid>'
        $script:logLines.Count | Should-Be 0
    }

    It 'without MAIL_FROM, uses mosaic@localhost' {
        $script:server = Start-MockSmtpServer
        $cfg = Get-TestConfig; $cfg.Remove('MAIL_FROM'); $cfg.Remove('MAIL_FROM_NAME')
        Send-TestMail $cfg
        $script:server.State.Messages[0] | Should-MatchString '(?m)^From: mosaic@localhost'
    }

    It 'tries again after a temporary failure (<Mode>), and says so in the log' -ForEach @(@{ Mode = 'busy' }, @{ Mode = 'drop' }) {
        $script:server = Start-MockSmtpServer $Mode, $Mode, 'ok'
        Send-TestMail
        $script:server.State.Connections | Should-Be 3
        $script:server.State.Messages.Count | Should-Be 1
        ($script:logLines -join "`n") | Should-MatchString '\[WARN\].*attempt 2/3'
    }

    It 'gives up after 3 attempts' {
        $script:server = Start-MockSmtpServer 'busy'
        { Send-TestMail } | Should-Throw -ExceptionMessage '*E-mail sending failed*try again later*'
        $script:server.State.Connections | Should-Be 3
    }

    It 'does not insist when the server refuses for good' {
        $script:server = Start-MockSmtpServer 'reject'
        { Send-TestMail } | Should-Throw -ExceptionMessage '*E-mail sending failed*'
        $script:server.State.Connections | Should-Be 1
    }

    It 'a message accepted is sent, whatever the server answers to QUIT' {
        $script:server = Start-MockSmtpServer 'badquit'
        Send-TestMail
        $script:server.State.Connections | Should-Be 1
        $script:server.State.Messages.Count | Should-Be 1
    }

    It 'turns an image written in the HTML into one inline part, whatever the number of times it is shown' {
        $script:server = Start-MockSmtpServer
        $png = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes("$script:repo/lib/youtube-mark.png"))
        $img = "<img class=`"x`" src=`"data:image/png;base64,$png`" width=`"16`">"
        Send-HtmlMail -To 'reader@example.invalid' -Subject 'Hello' -Html "<p>$img A</p><p>$img B</p>" -Config (Get-TestConfig)
        $raw = $script:server.State.Messages[0]
        $raw | Should-MatchString '(?m)^Content-Type: multipart/related'
        [regex]::Matches($raw, '(?m)^Content-Type: image/png').Count | Should-Be 1
        [regex]::Matches($raw, '(?m)^Content-Disposition: inline').Count | Should-Be 1
        $cid = [regex]::Match($raw, '(?m)^Content-ID: <([^>]+)>').Groups[1].Value
        $body = [regex]::Match($raw, '(?s)Content-Type: text/html.*?\r?\n\r?\n(.*?)\r?\n--').Groups[1].Value
        $html = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($body -replace '\s')))
        [regex]::Matches($html, [regex]::Escape("src=`"cid:$cid`"")).Count | Should-Be 2
        $html | Should-NotMatchString 'data:image'
        ($raw -replace '\s') | Should-MatchString ([regex]::Escape($png))
    }

    It 'without an image, the message has no other part' {
        $script:server = Start-MockSmtpServer
        Send-TestMail
        $script:server.State.Messages[0] | Should-MatchString '(?m)^Content-Type: multipart/alternative'
        $script:server.State.Messages[0] | Should-NotMatchString 'Content-ID'
    }

    It 'makes one attempt only when asked' {
        $script:server = Start-MockSmtpServer 'busy'
        { Send-TestMail -More @{ MaxAttempts = 1 } } | Should-Throw
        $script:server.State.Connections | Should-Be 1
    }
}

Describe 'Administrator report sent for real' {
    BeforeEach {
        Remove-Item Env:MOSAIC_MAIL_* -ErrorAction SilentlyContinue
        $script:logLines.Clear()
        $script:root = Join-Path $TestDrive ([guid]::NewGuid())
        New-Item -ItemType Directory $script:root | Out-Null
        function Set-ReportEnv {
            @('ADMIN_EMAIL=admin@example.invalid', 'RUN_REPORT=true', 'RUN_REPORT_TIME=07:30', 'MAIL_FROM=news@example.invalid',
              'SMTP_HOST=127.0.0.1', "SMTP_PORT=$($script:server.Port)", 'SMTP_SECURITY=none') | Set-Content "$script:root/.env"
        }
        function Invoke-Tick([string]$Time) { Invoke-RunReportTick -Root $script:root -Now ([datetime]"2026-12-22T$Time") }
    }
    AfterEach { Stop-MockSmtpServer $script:server }

    It 'reaches the mail server with the sender of the settings' {
        $script:server = Start-MockSmtpServer
        Set-ReportEnv
        Invoke-Tick '07:30' | Should-BeTrue
        $script:server.State.Messages.Count | Should-Be 1
        $script:server.State.Messages[0] | Should-MatchString '(?m)^From: news@example\.invalid'
        $script:server.State.Messages[0] | Should-MatchString '(?m)^To: admin@example\.invalid'
    }

    It 'is tried again 3 minutes later, without waiting on the spot, then sent once' {
        $script:server = Start-MockSmtpServer 'busy', 'ok'
        Set-ReportEnv
        Invoke-Tick '07:30' | Should-BeFalse
        $script:server.State.Connections | Should-Be 1
        Invoke-Tick '07:31' | Should-BeFalse
        $script:server.State.Connections | Should-Be 1
        Invoke-Tick '07:33' | Should-BeTrue
        Invoke-Tick '07:36' | Should-BeFalse
        $script:server.State.Messages.Count | Should-Be 1
    }
}
