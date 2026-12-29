# The finished installer is also the Windows update. Install it only on a
# disposable GitHub runner, apart from the build tools and signing keys.
param(
    [Parameter(Mandatory)][string]$Folder,
    [Parameter(Mandatory)][string]$Version
)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

if ($env:RUNNER_ENVIRONMENT -ne "github-hosted" -or $env:RUNNER_OS -ne "Windows") {
    throw "The installer check needs a fresh GitHub-hosted Windows runner."
}

function Invoke-ReleaseCheck {
    param([string]$File, [string]$Argument)
    $process = Start-Process -FilePath $File -ArgumentList $Argument -WindowStyle Hidden -PassThru -Wait
    if ($process.ExitCode -ne 0) {
        throw "$File $Argument failed with exit code $($process.ExitCode)"
    }
}

$installer = Join-Path $Folder "TalkMate_${Version}_x64-setup.exe"
Invoke-ReleaseCheck $installer "/S"

$versions = Join-Path $env:LOCALAPPDATA "TalkMate\versions"
$selected = Get-Content -LiteralPath (Join-Path $versions "selected") -Raw
if ($selected -ne $Version) {
    throw "The installer selected '$selected' instead of '$Version'."
}

$app = Join-Path $versions $Version
Invoke-ReleaseCheck (Join-Path $app "talkmate.exe") "--asr-status"
Invoke-ReleaseCheck (Join-Path $app "talkmate-server.exe") "--version"
