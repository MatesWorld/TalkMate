# Pass through all CLI flags. CmdletBinding consumes Tauri's --debug flag.
$TauriArgs = $args

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$repoRoot = Split-Path $PSScriptRoot -Parent
$targetDirectory = Join-Path $repoRoot "src-tauri\target"
. (Join-Path $PSScriptRoot "vulkan-sdk.ps1")
. (Join-Path $PSScriptRoot "windows-dev-environment.ps1")

# Save SDK discovery before Visual Studio can change inherited variables.
# Validate all manual prerequisites before downloading or building anything.
Write-Host "Checking Windows development prerequisites..."
$vulkanRoot = Find-VulkanSdk
try {
    $tauriCommand = Initialize-WindowsDevEnvironment -RepoRoot $repoRoot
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
$runtimeDirectory = Join-Path $repoRoot "src-tauri\runtime-libs"
foreach ($name in @("sherpa-onnx-c-api.dll", "sherpa-onnx-cxx-api.dll", "onnxruntime.dll", "onnxruntime_providers_shared.dll", "DirectML.dll", "DirectML.Debug.dll")) {
    Remove-Item -LiteralPath (Join-Path $runtimeDirectory $name) -Force -ErrorAction SilentlyContinue
}

$createdMapping = $false
$targetDrive = $null
foreach ($letter in @("U", "V", "W")) {
    $buildDirectory = Get-TauriBuildDirectory -TargetDirectory $targetDirectory -Drive $letter
    $mapping = @(subst) | Where-Object { $_ -match "^$letter`:\\:" }
    if ($mapping -eq "$letter`:\: => $buildDirectory") {
        $targetDrive = $letter
        break
    }
    if (-not $mapping -and -not (Test-Path "$letter`:")) {
        New-Item -ItemType Directory -Force -Path $buildDirectory | Out-Null
        subst "$letter`:" $buildDirectory
        if ($LASTEXITCODE -eq 0) {
            $targetDrive = $letter
            $createdMapping = $true
            break
        }
    }
}
if (-not $targetDrive) {
    throw "TalkMate could not reserve a short build drive (U: through W: are occupied)."
}

try {
    $env:CARGO_TARGET_DIR = "$targetDrive`:\"
    $env:CARGO_BUILD_BUILD_DIR = $env:CARGO_TARGET_DIR
    Repair-ServeMateBuildCache -TargetDirectory $env:CARGO_TARGET_DIR
    & $tauriCommand @TauriArgs
    $exitCode = $LASTEXITCODE
} finally {
    if ($createdMapping) {
        subst "$targetDrive`:" /D
    }
}

exit $exitCode
