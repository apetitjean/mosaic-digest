# Mosaic.Mail.ps1 — e-mail sending, shared (dot-sourced) by
# Invoke-NewsletterGeneration.ps1 and Invoke-DigestGeneration.ps1.
#
# Two transports, chosen by .env:
#   - direct SMTP when SMTP_HOST is set (SMTP_PORT, SMTP_USER, SMTP_PASSWORD,
#     SMTP_SECURITY = starttls | ssl | none): nothing to install;
#   - otherwise msmtp, with the MSMTP_ACCOUNT account or, if unset, the default account of ~/.msmtprc;
#   - neither (Test-MailConfigured): the newsletter is only archived, readable in the interface.
#
# The message is built in Python (standard library). Every value goes through environment
# variables of the child process: nothing is interpolated into the Python code, and the
# password never appears on a command line.
# Variables expected from the caller: MOSAIC_HTML_FILE, MOSAIC_MAIL_FROM, MOSAIC_MAIL_FROM_NAME,
# MOSAIC_MAIL_TO, MOSAIC_SUBJECT.

function Set-MailTransportEnv {
    param([hashtable]$Config)
    if (-not $Config) { $Config = @{} }
    $env:MOSAIC_SMTP_HOST      = [string]$Config['SMTP_HOST']
    $env:MOSAIC_SMTP_PORT      = $(if ($Config['SMTP_PORT']) { [string]$Config['SMTP_PORT'] } else { '587' })
    $env:MOSAIC_SMTP_USER      = [string]$Config['SMTP_USER']
    $env:MOSAIC_SMTP_PASSWORD  = [string]$Config['SMTP_PASSWORD']
    $env:MOSAIC_SMTP_SECURITY  = $(if ($Config['SMTP_SECURITY']) { [string]$Config['SMTP_SECURITY'] } else { 'starttls' })
    $env:MOSAIC_MSMTP_ACCOUNT  = [string]$Config['MSMTP_ACCOUNT']
}

. (Join-Path $PSScriptRoot 'Mosaic.Storage.ps1')   # atomic writes, damaged state files (issue #15)

function Test-MailConfigured {
    # True when a transport is set up: SMTP_HOST, or msmtp with an account (MSMTP_ACCOUNT or a msmtprc file).
    # Without one, the newsletter is only archived (readable in the interface) instead of failing.
    param([hashtable]$Config)
    if (-not $Config) { $Config = @{} }
    if ([string]$Config['SMTP_HOST']) { return $true }
    if (-not (Get-Command msmtp -ErrorAction SilentlyContinue)) { return $false }
    if ([string]$Config['MSMTP_ACCOUNT']) { return $true }
    return (Test-Path (Join-Path $HOME '.msmtprc')) -or (Test-Path '/etc/msmtprc')
}

function Send-HtmlMail {
    <#
    .SYNOPSIS
        Sends one HTML e-mail with the transport of .env (direct SMTP or msmtp). Throws when sending fails.
        Used for the newsletters and for the administrator e-mails (issue #28).
    #>
    param([string]$To, [string]$Subject, [string]$Html, [hashtable]$Config)
    $tmpHtml = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-mail-$PID-$([guid]::NewGuid().ToString('N')).html"
    [System.IO.File]::WriteAllText($tmpHtml, $Html, [System.Text.Encoding]::UTF8)
    try {
        $env:MOSAIC_HTML_FILE      = $tmpHtml
        $env:MOSAIC_MAIL_FROM      = $script:MailFrom
        $env:MOSAIC_MAIL_FROM_NAME = $script:MailFromName
        $env:MOSAIC_MAIL_TO        = $To
        $env:MOSAIC_SUBJECT        = $Subject
        Set-MailTransportEnv -Config $Config
        $result = $script:SendMailPy | python3 2>&1
        if ($LASTEXITCODE -ne 0) { throw "E-mail sending failed: $result" }
    }
    finally {
        Remove-Item $tmpHtml -Force -ErrorAction SilentlyContinue
    }
}

function Save-DeliveryStatus {
    # archives/<folder>/delivery.json, read by the interface: { "2026-12-17": "sent" | "archived" | "failed", ... }
    param([string]$ArchiveDir, [string]$Key, [string]$Status)
    try {
        if (-not (Test-Path $ArchiveDir)) { New-Item -ItemType Directory -Path $ArchiveDir -Force | Out-Null }
        $file = Join-Path $ArchiveDir 'delivery.json'
        $data = [ordered]@{}
        $old = Read-JsonState -Path $file -AsHashtable
        if ($old -is [System.Collections.IDictionary]) {
            foreach ($k in ($old.Keys | Sort-Object | Select-Object -Last 400)) { $data[$k] = $old[$k] }
        }
        $data[$Key] = $Status
        Write-TextAtomic -Path $file -Text ($data | ConvertTo-Json)
    } catch {
        Write-Warning "delivery.json not updated: $_"
    }
}

$SendMailPy = @'
import os, smtplib, ssl, subprocess, sys
from email.mime.multipart import MIMEMultipart
from email.mime.text import MIMEText
from email.header import Header
from email.utils import formatdate, make_msgid, formataddr

env = os.environ
html_file      = env["MOSAIC_HTML_FILE"]
mail_from      = env["MOSAIC_MAIL_FROM"]
mail_from_name = env.get("MOSAIC_MAIL_FROM_NAME", "")
mail_to        = env["MOSAIC_MAIL_TO"]
subject        = env["MOSAIC_SUBJECT"]

with open(html_file, "r", encoding="utf-8") as f:
    html = f.read()

domain = mail_from.rsplit("@", 1)[-1] if "@" in mail_from else "localhost"
msg = MIMEMultipart("alternative")
msg["From"]       = formataddr((mail_from_name, mail_from)) if mail_from_name else mail_from
msg["To"]         = mail_to
msg["Subject"]    = Header(subject, "utf-8")
msg["Date"]       = formatdate(localtime=False)
msg["Message-ID"] = make_msgid(domain=domain)
msg["Precedence"] = "bulk"
msg["List-Unsubscribe"] = "<mailto:" + mail_from + "?subject=unsubscribe>"
msg.attach(MIMEText(html, "html", "utf-8"))

host = env.get("MOSAIC_SMTP_HOST", "")
if host:
    port     = int(env.get("MOSAIC_SMTP_PORT") or 587)
    security = (env.get("MOSAIC_SMTP_SECURITY") or "starttls").lower()
    user     = env.get("MOSAIC_SMTP_USER", "")
    password = env.get("MOSAIC_SMTP_PASSWORD", "")
    try:
        if security == "ssl":
            server = smtplib.SMTP_SSL(host, port, context=ssl.create_default_context(), timeout=60)
        else:
            server = smtplib.SMTP(host, port, timeout=60)
            if security == "starttls":
                server.starttls(context=ssl.create_default_context())
        with server:
            if user:
                server.login(user, password)
            server.sendmail(mail_from, [mail_to], msg.as_bytes())
    except Exception as e:
        print("SMTP: " + str(e), file=sys.stderr)
        sys.exit(1)
    sys.exit(0)

cmd = ["msmtp"]
account = env.get("MOSAIC_MSMTP_ACCOUNT", "")
if account:
    cmd.append("--account=" + account)
cmd.append(mail_to)
proc = subprocess.run(cmd, input=msg.as_bytes(), capture_output=True)
if proc.returncode != 0:
    print(proc.stderr.decode(), file=sys.stderr)
sys.exit(proc.returncode)
'@
