# Parses a PowerShell file with the language parser and reports syntax errors (exit code 1 if any).
param([string]$FilePath)

if (-not $FilePath) {
    Write-Host "Usage: Test-PowerShellSyntax.ps1 -FilePath <path>"
    exit 2
}

$errors = $null
$null = [System.Management.Automation.Language.Parser]::ParseFile($FilePath, [ref]$null, [ref]$errors)
if ($errors.Count -gt 0) {
    $errors | ForEach-Object { Write-Host "ERROR line $($_.Extent.StartLineNumber): $($_.Message)" }
    exit 1
}
Write-Host "AST OK — $FilePath"
