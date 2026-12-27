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
# Every e-mail goes through Send-HtmlMail, which takes the sender (MAIL_FROM, MAIL_FROM_NAME) and the transport
# from the settings it is given: the calling script has no variable to set.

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
. (Join-Path $PSScriptRoot 'Mosaic.State.ps1')     # state database (issue #22)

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
        Used for the newsletters, the Sunday digest and the administrator e-mails (issue #28).
    .DESCRIPTION
        A temporary failure (server that does not answer, connection lost, 4xx answer) is tried again, up to
        MaxAttempts in all, after RetryDelaySec seconds; a refusal (5xx, wrong password, certificate) is not.
        Every attempt sends the same message, with the same Message-ID. The scheduler asks for one attempt: it
        must not wait, as it would miss the start time of a newsletter.
    #>
    param([string]$To, [string]$Subject, [string]$Html, [hashtable]$Config,
          [int]$MaxAttempts = 3, [int[]]$RetryDelaySec = @(30, 60), [int]$TimeoutSec = 60)
    if (-not $Config) { $Config = @{} }
    $tmpHtml = Join-Path ([System.IO.Path]::GetTempPath()) "mosaic-mail-$PID-$([guid]::NewGuid().ToString('N')).html"
    [System.IO.File]::WriteAllText($tmpHtml, $Html, [System.Text.Encoding]::UTF8)
    try {
        $env:MOSAIC_HTML_FILE      = $tmpHtml
        $env:MOSAIC_MAIL_FROM      = $(if ($Config['MAIL_FROM']) { [string]$Config['MAIL_FROM'] } else { 'mosaic@localhost' })
        $env:MOSAIC_MAIL_FROM_NAME = [string]$Config['MAIL_FROM_NAME']
        $env:MOSAIC_MAIL_TO        = $To
        $env:MOSAIC_SUBJECT        = $Subject
        $env:MOSAIC_MAIL_TIMEOUT   = [string]$TimeoutSec
        $env:MOSAIC_MAIL_ATTEMPTS  = [string]$MaxAttempts
        $env:MOSAIC_MAIL_DELAYS    = $RetryDelaySec -join ','
        Set-MailTransportEnv -Config $Config
        $result = $script:SendMailPy | python3 2>&1
        if ($LASTEXITCODE -ne 0) { throw "E-mail sending failed: $result" }
        # Sent, but not at the first attempt
        foreach ($line in @($result)) { if ("$line".Trim()) { Write-StorageLog "$line" 'WARN' } }
    }
    finally {
        Remove-Item $tmpHtml -Force -ErrorAction SilentlyContinue
    }
}

function Save-DeliveryStatus {
    # Delivery status of each newsletter, read by the interface: "sent" | "archived" | "failed" for a day
    # ("2026-12-17") or a digest ("2026-12-20-digest"). Table "delivery" of the state database (issue #22); an
    # old archives/<folder>/delivery.json is imported the first time.
    param([string]$ArchiveDir, [string]$Key, [string]$Status)
    try {
        [void](Invoke-StateDb -Root (Get-StateRoot $ArchiveDir) -Command 'delivery-set' -Data @{
            folder = (Split-Path $ArchiveDir -Leaf); key = $Key; status = $Status; legacy = (Join-Path $ArchiveDir 'delivery.json') })
    } catch {
        Write-Warning "Delivery status not recorded: $_"
    }
}

$script:SendMailPy = @'
import base64, os, re, smtplib, ssl, subprocess, sys, time
from email.mime.image import MIMEImage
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

# Images written in the HTML (data:) become inline parts of the message, once each: Gmail does not show data: images
images = {}
def to_inline_part(m):
    cid = images.setdefault((m.group(2), m.group(3)), make_msgid(domain=domain))
    return m.group(1) + "cid:" + cid[1:-1] + '"'
html = re.sub(r'(<img\b[^>]*?\ssrc=")data:image/(png|jpeg|gif);base64,([A-Za-z0-9+/=]+)"', to_inline_part, html)

msg = MIMEMultipart("related" if images else "alternative")
msg["From"]       = formataddr((mail_from_name, mail_from)) if mail_from_name else mail_from
msg["To"]         = mail_to
msg["Subject"]    = Header(subject, "utf-8")
msg["Date"]       = formatdate(localtime=False)
msg["Message-ID"] = make_msgid(domain=domain)
msg["Precedence"] = "bulk"
msg["List-Unsubscribe"] = "<mailto:" + mail_from + "?subject=unsubscribe>"
msg.attach(MIMEText(html, "html", "utf-8"))
for (kind, data), cid in images.items():
    part = MIMEImage(base64.b64decode(data), kind)
    part["Content-ID"] = cid
    part["Content-Disposition"] = "inline"
    msg.attach(part)

class Temporary(Exception):
    """A failure worth another attempt."""

def is_temporary(e):
    if isinstance(e, (ssl.SSLCertVerificationError, smtplib.SMTPNotSupportedError)):
        return False
    if isinstance(e, smtplib.SMTPRecipientsRefused):
        return all(code < 500 for code, _ in e.recipients.values())
    if isinstance(e, smtplib.SMTPResponseException):
        return e.smtp_code < 500
    return isinstance(e, OSError)   # time-out, connection refused or lost (smtplib errors included)

def send_smtp():
    port     = int(env.get("MOSAIC_SMTP_PORT") or 587)
    security = (env.get("MOSAIC_SMTP_SECURITY") or "starttls").lower()
    user     = env.get("MOSAIC_SMTP_USER", "")
    password = env.get("MOSAIC_SMTP_PASSWORD", "")
    timeout  = int(env.get("MOSAIC_MAIL_TIMEOUT") or 60)
    server = None
    try:
        if security == "ssl":
            server = smtplib.SMTP_SSL(host, port, context=ssl.create_default_context(), timeout=timeout)
        else:
            server = smtplib.SMTP(host, port, timeout=timeout)
            if security == "starttls":
                server.starttls(context=ssl.create_default_context())
        if user:
            server.login(user, password)
        server.sendmail(mail_from, [mail_to], msg.as_bytes())
    except Exception as e:
        if server is not None:
            server.close()
        raise (Temporary if is_temporary(e) else RuntimeError)("SMTP: " + str(e))
    try:
        server.quit()
    except Exception:
        pass   # the message is accepted: an error while leaving is not a failed sending

def send_msmtp():
    cmd = ["msmtp"]
    account = env.get("MOSAIC_MSMTP_ACCOUNT", "")
    if account:
        cmd.append("--account=" + account)
    cmd.append(mail_to)
    proc = subprocess.run(cmd, input=msg.as_bytes(), capture_output=True)
    if proc.returncode != 0:
        # sysexits: unknown host, service unavailable, input/output error, temporary failure
        temporary = proc.returncode in (68, 69, 74, 75)
        raise (Temporary if temporary else RuntimeError)("msmtp: " + proc.stderr.decode(errors="replace").strip())

host     = env.get("MOSAIC_SMTP_HOST", "")
attempts = max(1, int(env.get("MOSAIC_MAIL_ATTEMPTS") or 1))
delays   = [int(d) for d in (env.get("MOSAIC_MAIL_DELAYS") or "0").split(",")]
for attempt in range(1, attempts + 1):
    try:
        send_smtp() if host else send_msmtp()
        break
    except Temporary as e:
        if attempt == attempts:
            print(e, file=sys.stderr)
            sys.exit(1)
        delay = delays[min(attempt, len(delays)) - 1]
        print(f"E-mail not sent (attempt {attempt}/{attempts}): {e} - trying again in {delay} s")
        sys.stdout.flush()
        time.sleep(delay)
    except RuntimeError as e:
        print(e, file=sys.stderr)
        sys.exit(1)
'@
