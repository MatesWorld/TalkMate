$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot "windows-dev-environment.ps1")
try {
    Initialize-WindowsDevEnvironment -RepoRoot (Split-Path $PSScriptRoot -Parent) | Out-Null
} catch {
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit 1
}
