# Mosaic.Storage.ps1 — writing and reading the JSON state files of the worker (issue #15).
# Dot-sourced by Mosaic.Mail.ps1 (so by the generator and the digest). PowerShell 7, no module.
#
# - Write-TextAtomic: the new content goes to a temporary file in the same folder, then replaces the old file
#   in one move: a reader (the interface) sees the old file or the new one, never a half-written one, and a
#   crash during the write leaves the old file whole.
# - Read-JsonState: a damaged state file is set aside as <name>.corrupt-<yyyyMMdd-HHmmss> with an ERROR in the
#   log, then treated as missing: the run goes on, the data stays available for recovery, and the next write
#   starts a valid file instead of failing again every day.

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

function Read-JsonState {
    <# Returns the parsed content, or $null when the file is missing or damaged (then set aside and logged). #>
    param([Parameter(Mandatory)][string]$Path, [switch]$AsHashtable)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $raw = [System.IO.File]::ReadAllText($Path)
        if ([string]::IsNullOrWhiteSpace($raw)) { throw 'empty file' }
        $data = if ($AsHashtable) { $raw | ConvertFrom-Json -AsHashtable -ErrorAction Stop } else { $raw | ConvertFrom-Json -ErrorAction Stop }
        return , $data
    } catch {
        $reason = "$_"
        $aside = "$Path.corrupt-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        try {
            Move-Item -LiteralPath $Path -Destination $aside -Force -ErrorAction Stop
            Write-StorageLog "Damaged file $Path ($reason): kept as $(Split-Path $aside -Leaf), a new one is started"
        } catch {
            Write-StorageLog "Damaged file $Path ($reason), and it could not be set aside: $_"
        }
        return $null
    }
}
