# Mosaic.Alert.ps1 — what the administrator, and only the administrator, is told about a newsletter (issue #28).
# Dot-sourced by Invoke-NewsletterGeneration.ps1 after Mosaic.I18n.ps1, Mosaic.Storage.ps1 and Mosaic.Mail.ps1.
#
# One scoring outcome per model variant of a newsletter:
#   [pscustomobject]@{ Variant; Status (Complete | Complete after retry | Partial | Missing); Scored; Expected; Reason }
# Subscribers are never told: nothing of it goes into a newsletter.

function Test-ScoringProblem($Outcome) { $Outcome.Status -in 'Missing', 'Partial' }

function Save-ScoringOutcome {
    <#
    .SYNOPSIS
        Scoring outcome of the latest newsletter of a subscriber (table scoring_outcome of the state database,
        issue #22), read by the dashboard to show a newsletter built without scores (or with partial scores).
    #>
    param([string]$UserPath, [string]$Date, [object[]]$Outcomes)
    $results = @(foreach ($o in @($Outcomes)) {
        @{ variant = [string]$o.Variant; status = [string]$o.Status; scored = [int]$o.Scored
           expected = [int]$o.Expected; reason = [string]$o.Reason }
    })
    try {
        [void](Invoke-StateDb -Root (Get-StateRoot $UserPath) -Command 'scoring-outcome-set' -Data @{
            user = (Split-Path $UserPath -Leaf); date = $Date; results = $results })
    } catch { Write-Log "Scoring outcome not recorded: $_" -Level "WARN" }
}

function New-ScoringAlertMessage {
    <#
    .SYNOPSIS
        Subject and HTML of the administrator e-mail for the scoring problems of one newsletter, in the language of
        the strings loaded when it is called.
    #>
    param([string]$UserName, [string]$Date, [object[]]$Problems)
    $enc = { param($t) [System.Net.WebUtility]::HtmlEncode([string]$t) }
    $rows = foreach ($p in $Problems) {
        $status = if ($p.Status -eq 'Missing') { Tr 'alert.scoring.missing' } else { Tr 'alert.scoring.partial' $p.Scored $p.Expected }
        $done   = if ($p.Status -eq 'Missing') { Tr 'alert.scoring.missing_done' } else { Tr 'alert.scoring.partial_done' }
        $variant = if ($p.Variant -and $p.Variant -ne 'default') { " <span style=`"color:#888`">[$(& $enc $p.Variant)]</span>" } else { '' }
        $reason  = if ($p.Reason) { "<br><code style=`"font-size:12px;color:#555`">$(& $enc $p.Reason)</code>" } else { '' }
        "<li style=`"margin-bottom:10px`"><strong>$(& $enc $status)</strong>$variant$reason<br>$(& $enc $done)</li>"
    }
    $subject = Tr 'alert.scoring.subject' $UserName $Date
    $html = @"
<!DOCTYPE html>
<html><head><meta charset="utf-8"></head>
<body style="font-family:Arial,Helvetica,sans-serif;font-size:14px;color:#222;max-width:640px">
<p>$(& $enc (Tr 'alert.scoring.intro' $UserName $Date))</p>
<ul style="padding-left:18px">$($rows -join '')</ul>
<p style="color:#666;font-size:12px">$(& $enc (Tr 'alert.scoring.footer'))</p>
</body></html>
"@
    [pscustomobject]@{ Subject = $subject; Html = $html }
}

function Send-ScoringAlert {
    <#
    .SYNOPSIS
        One e-mail to ADMIN_EMAIL when a newsletter was built without scores or with partial scores (every variant
        in one message). Nothing without ADMIN_EMAIL or without a problem. Never throws: a failed alert is a WARN line.
        Written in the administrator language (UI_LANGUAGE, else English); the subscriber strings are kept.
    #>
    param([hashtable]$Config, [string]$UserName, [string]$Date, [object[]]$Outcomes)
    $problems = @(@($Outcomes) | Where-Object { Test-ScoringProblem $_ })
    if ($problems.Count -eq 0) { return $false }
    $to = ([string]$Config['ADMIN_EMAIL']).Trim()
    if (-not $to) {
        Write-Log "Scoring problem: no alert e-mail, ADMIN_EMAIL is not set (Settings › E-mails)" -Level "INFO" -UserName $UserName
        return $false
    }
    if (-not (Test-MailConfigured -Config $Config)) {
        Write-Log "Scoring problem: no alert e-mail, no e-mail settings" -Level "WARN" -UserName $UserName
        return $false
    }
    $adminLang = ([string]$Config['UI_LANGUAGE']).Trim().ToLower()
    if (-not $adminLang) { $adminLang = 'en' }
    $saved = @{ Strings = $script:Strings; Lang = $script:StringsLang; Culture = $script:Culture }
    try {
        Import-MosaicString -BaseDir $script:BaseDir -Lang $adminLang
        $msg = New-ScoringAlertMessage -UserName $UserName -Date $Date -Problems $problems
    }
    finally {
        $script:Strings = $saved.Strings; $script:StringsLang = $saved.Lang; $script:Culture = $saved.Culture
    }
    try {
        Send-HtmlMail -To $to -Subject $msg.Subject -Html $msg.Html -Config $Config
        Write-Log "Scoring alert e-mailed to the administrator" -UserName $UserName
        return $true
    }
    catch {
        Write-Log "Scoring alert e-mail not sent: $_" -Level "WARN" -UserName $UserName
        return $false
    }
}
