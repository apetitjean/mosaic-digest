# Mosaic.Storage.ps1 — atomic writes of the files shared with the interface (issue #15).
# Dot-sourced by Mosaic.Mail.ps1 (so by the generator and the digest). PowerShell 7, no module.
#
# - Write-TextAtomic: the new content goes to a temporary file in the same folder, then replaces the old file
#   in one move: a reader (the interface) sees the old file or the new one, never a half-written one, and a
#   crash during the write leaves the old file whole.
# - State data (article memory, delivery statuses, digest cache, queue) are in the state database since issue #22
#   (lib/Mosaic.State.ps1): ui/state_db.py sets a damaged old state file aside when it imports it.

function Write-StorageLog([string]$Message, [string]$Level = 'ERROR') {
    if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log $Message -Level $Level }
    else { Write-Warning $Message }
}

function Write-TextAtomic {
    # -Private: the file is readable by its owner only (0600, for .env), whatever the mode of the old one
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Text, [switch]$Private)
    $dir  = Split-Path $Path -Parent
    if (-not $dir) { $dir = '.' }
    $tmp  = Join-Path $dir (".{0}.{1}.tmp" -f (Split-Path $Path -Leaf), [guid]::NewGuid().ToString('N'))
    try {
        $fs = [System.IO.FileStream]::new($tmp, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write)
        try {
            $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($Text)
            $fs.Write($bytes, 0, $bytes.Length)
            $fs.Flush($true)
        } finally { $fs.Dispose() }
        if ($Private -and -not $IsWindows) { [System.IO.File]::SetUnixFileMode($tmp, [System.IO.UnixFileMode]'UserRead, UserWrite') }
        [System.IO.File]::Move($tmp, $Path, $true)
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw
    }
}

# ─── Rotation of the log, retention of the archives (issue #25) ─────────────────────────────────────────────
# The worker calls these once a minute (log) and once a day (archives); tools/Invoke-MosaicRotation.ps1 runs both
# by hand, -WhatIf to see what would go. Several processes write the log, each opening it for every line: renaming
# it (never copying and emptying it) means a line written during the rotation lands in the file just renamed, never
# nowhere.

$script:ArchiveNameRe = '^(?<date>\d{4}-\d{2}-\d{2})(-[^/\\]*)?\.(html|md)$'
$script:ReportNameRe  = '^scoring-(?<date>\d{4}-\d{2}-\d{2})-\d+\.md$'
$script:ArchiveMinimumDays = 7   # never less than the week of the Sunday digest

function Get-RotationSetting {
    # LOG_MAX_MB (default 20, 0 = no rotation), LOG_KEEP (default 5), ARCHIVE_RETENTION_DAYS (default 0 = keep everything)
    param([hashtable]$Config = @{})
    $num = { param($v, $default) if ("$v".Trim() -match '^\d+(\.\d+)?$') { [double]"$v".Trim() } else { $default } }
    [pscustomobject]@{
        LogMaxMB    = & $num $Config['LOG_MAX_MB'] 20
        LogKeep     = [int](& $num $Config['LOG_KEEP'] 5)
        ArchiveDays = [int](& $num $Config['ARCHIVE_RETENTION_DAYS'] 0)
    }
}

function Invoke-LogRotation {
    # Renames the log as <log>.1 (older files shifted, at most -Keep kept, at least one) once it reaches -MaxMB.
    # Returns the [ROTATION] line to log, or $null when nothing was done.
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path, [double]$MaxMB = 20, [int]$Keep = 5)
    if ($MaxMB -le 0 -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $size = (Get-Item -LiteralPath $Path).Length
    if ($size -lt $MaxMB * 1MB) { return $null }
    $Keep = [Math]::Max(1, $Keep)
    $name = Split-Path $Path -Leaf
    $mb   = [Math]::Round($size / 1MB, 1)
    if (-not $PSCmdlet.ShouldProcess($Path, "Rotate the log ($mb MB, keeping $Keep old file(s))")) { return $null }
    # Files beyond -Keep go, then each one moves up by one
    Get-ChildItem -LiteralPath (Split-Path $Path -Parent) -File -Filter "$name.*" |
        Where-Object { $_.Name -match ('^' + [regex]::Escape($name) + '\.(\d+)$') -and [int]$Matches[1] -ge $Keep } |
        Remove-Item -Force
    for ($i = $Keep - 1; $i -ge 1; $i--) {
        if (Test-Path -LiteralPath "$Path.$i") { [System.IO.File]::Move("$Path.$i", "$Path.$($i + 1)", $true) }
    }
    [System.IO.File]::Move($Path, "$Path.1", $true)
    "[ROTATION] $name rotated at $mb MB, kept as $name.1 ($Keep old file(s) kept)"
}

function Get-ArchiveFileDate {
    # Date of a dated archive (2026-03-01.html, 2026-03-01-digest.md…) or scoring report (scoring-2026-03-01-061502.md);
    # $null for any other file, which is never removed
    param([Parameter(Mandatory)][string]$Name)
    if ($Name -notmatch $script:ArchiveNameRe -and $Name -notmatch $script:ReportNameRe) { return $null }
    $d = [datetime]::MinValue
    if ([datetime]::TryParseExact($Matches['date'], 'yyyy-MM-dd', [cultureinfo]::InvariantCulture, 'None', [ref]$d)) { return $d }
    return $null
}

function Remove-OldArchive {
    # Removes the dated archives (archives/<subscriber>/) and scoring reports (users/<subscriber>/reports/) older than
    # -Days (at least 7), and nothing else: no sub-folder, no other file, no folder reached through a link.
    # Returns the paths removed (or, with -WhatIf, that would be removed), relative to -Root.
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Root, [int]$Days = 0, [datetime]$Now = (Get-Date))
    if ($Days -le 0) { return }
    $Days  = [Math]::Max($script:ArchiveMinimumDays, $Days)
    $limit = $Now.Date.AddDays(-$Days)
    $folders = @(
        foreach ($sub in Get-ChildItem -LiteralPath (Join-Path $Root 'archives') -Directory -ErrorAction SilentlyContinue) { $sub }
        foreach ($sub in Get-ChildItem -LiteralPath (Join-Path $Root 'users') -Directory -ErrorAction SilentlyContinue) {
            if ($sub.LinkType) { continue }
            Get-Item -LiteralPath (Join-Path $sub.FullName 'reports') -ErrorAction SilentlyContinue
        }
    ) | Where-Object { $_ -and -not $_.LinkType }
    foreach ($folder in $folders) {
        foreach ($f in Get-ChildItem -LiteralPath $folder.FullName -File -ErrorAction SilentlyContinue) {
            if ($f.LinkType) { continue }
            $date = Get-ArchiveFileDate -Name $f.Name
            if ($null -eq $date -or $date -ge $limit) { continue }
            $rel = [System.IO.Path]::GetRelativePath($Root, $f.FullName) -replace '\\', '/'
            if ($PSCmdlet.ShouldProcess($rel, 'Remove')) { Remove-Item -LiteralPath $f.FullName -Force }
            $rel
        }
    }
}
