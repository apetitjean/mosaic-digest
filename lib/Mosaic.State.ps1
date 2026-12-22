# Mosaic.State.ps1 — state data of the worker in the SQLite database (issue #22).
# Dot-sourced by Mosaic.Mail.ps1 (so by the generator and the digest) and by the scheduler. PowerShell 7, no module.
#
# The database and its schema belong to ui/state_db.py, the one data layer of Mosaic: the worker runs it as a
# command (Python 3 is in the worker image already, for direct SMTP), JSON in on stdin, JSON out on stdout.
# Where the database is: MOSAIC_DB, else <Mosaic folder>/state/mosaic.db. The Mosaic folder is given by the
# caller (taken from the paths it works on), so the tests work in their own folders.

function Get-StatePython {
    if ($env:MOSAIC_PYTHON) { return $env:MOSAIC_PYTHON }
    return 'python3'
}

function Invoke-StateDb {
    <# Runs one command of ui/state_db.py and returns its result. Throws when the command fails; the damaged
       old files it set aside while importing them are logged at ERROR. #>
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Command,
        [hashtable]$Data = @{}
    )
    $script = Join-Path (Split-Path $PSScriptRoot -Parent) 'ui/state_db.py'
    $json = ConvertTo-Json -InputObject $Data -Depth 20 -Compress -EscapeHandling EscapeNonAscii   # ASCII both ways
    $out = $json | & (Get-StatePython) $script --root $Root $Command 2>&1
    $text = (@($out) | ForEach-Object { "$_" }) -join "`n"
    $answer = $null
    try { $answer = $text | ConvertFrom-Json -Depth 50 -ErrorAction Stop } catch { }
    if (-not $answer) { throw "State database: no answer to $Command ($($text.Substring(0, [math]::Min(300, $text.Length))))" }
    foreach ($p in @($answer.problems)) { if ($p) { Write-StorageLog $p } }
    if (-not $answer.ok) { throw "State database: $Command failed: $($answer.error)" }
    return , $answer.result
}

# Mosaic folder of a users/<n> or archives/<n> folder
function Get-StateRoot([string]$Path) {
    return (Split-Path (Split-Path $Path -Parent) -Parent)
}
