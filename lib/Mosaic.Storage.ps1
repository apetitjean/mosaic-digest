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
