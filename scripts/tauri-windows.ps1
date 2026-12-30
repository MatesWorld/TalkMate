# Pass through all CLI flags. CmdletBinding consumes Tauri's --debug flag.
$TauriArgs = $args

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$repoRoot = Split-Path $PSScriptRoot -Parent
$localBuild = $TauriArgs.Count -eq 2 -and $TauriArgs[0] -eq "dev-native"
$buildRoot = if ($localBuild) { $TauriArgs[1] } else { $repoRoot }
$targetDirectory = Join-Path $buildRoot "src-tauri\target"
. (Join-Path $PSScriptRoot "vulkan-sdk.ps1")
. (Join-Path $PSScriptRoot "windows-dev-environment.ps1")

# Save SDK discovery before Visual Studio can change inherited variables.
# Validate all manual prerequisites before downloading or building anything.
Write-Host "Checking Windows development prerequisites..."
$vulkanRoot = Find-VulkanSdk
try {
    $tauriCommand = Initialize-WindowsDevEnvironment -RepoRoot $buildRoot -NativeOnly:$localBuild
} catch {
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit 1
}
if (-not $vulkanRoot) {
    $vulkanRoot = Install-TalkMateVulkanSdk
}
Write-Host "Using Vulkan SDK: $vulkanRoot"
Write-Host "Using C/C++ compiler: $env:CXX"
$env:Path = "$vulkanRoot\Bin;$env:Path"
$env:VULKAN_SDK = $vulkanRoot
# Cached native builds can retain an older SDK path; give the linker the validated SDK too.
$env:LIB = "$vulkanRoot\Lib;$env:LIB"

# Speech moved from sherpa-onnx to transcribe.cpp; drop sherpa DLLs older
# launches staged so local installers do not bundle them.
$runtimeDirectory = Join-Path $buildRoot "src-tauri\runtime-libs"
foreach ($name in @("sherpa-onnx-c-api.dll", "sherpa-onnx-cxx-api.dll", "onnxruntime.dll", "onnxruntime_providers_shared.dll", "DirectML.dll", "DirectML.Debug.dll")) {
    Remove-Item -LiteralPath (Join-Path $runtimeDirectory $name) -Force -ErrorAction SilentlyContinue
}

$createdMapping = $false
$targetDrive = $null
foreach ($drive in Get-TauriBuildDrives -TargetDirectory $targetDirectory) {
    if ($drive.Mapped) {
        $targetDrive = $drive.Letter
        break
    }
    New-Item -ItemType Directory -Force -Path $drive.Directory | Out-Null
    subst "$($drive.Letter):" $drive.Directory
    if ($LASTEXITCODE -eq 0) {
        $targetDrive = $drive.Letter
        $createdMapping = $true
        break
    }
}
if (-not $targetDrive) {
    throw "TalkMate could not reserve a short build drive (U: through W: are occupied)."
}

try {
    $env:CARGO_TARGET_DIR = "$targetDrive`:\"
    $env:CARGO_BUILD_BUILD_DIR = $env:CARGO_TARGET_DIR
    Repair-ServeMateBuildCache -TargetDirectory $env:CARGO_TARGET_DIR
    if ($localBuild) {
        # Only hold the short drive while compiling. Running copies live outside Cargo.
        Set-Location -LiteralPath (Join-Path $buildRoot "src-tauri")
        & cargo build --locked --bin talkmate
        if ($LASTEXITCODE -eq 0) {
            [IO.File]::WriteAllText((Join-Path $buildRoot "drive"), $targetDrive)
        }
    } else {
        & $tauriCommand @TauriArgs
    }
    $exitCode = $LASTEXITCODE
} finally {
    if ($createdMapping) {
        subst "$targetDrive`:" /D
    }
}

exit $exitCode
