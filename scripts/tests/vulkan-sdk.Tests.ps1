$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot "..\vulkan-sdk.ps1")

$fixture = Join-Path ([IO.Path]::GetTempPath()) "talkmate-vulkan-test-$([Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $fixture | Out-Null
$previousSdk = $env:VULKAN_SDK
try {
    if (Test-VulkanSdk -Path "") { throw "An empty SDK path must be rejected." }
    if (Test-VulkanSdk -Path $fixture) { throw "An empty SDK folder must be rejected." }

    $required = @("Bin\glslc.exe", "Include\vulkan\vulkan.h", "Lib\vulkan-1.lib")
    foreach ($relativePath in $required) {
        $file = Join-Path $fixture $relativePath
        New-Item -ItemType Directory -Force -Path (Split-Path $file -Parent) | Out-Null
        New-Item -ItemType File -Path $file -Value "test fixture" | Out-Null
    }
    if (-not (Test-VulkanSdk -Path $fixture)) { throw "A complete SDK must be accepted." }

    foreach ($relativePath in $required) {
        $file = Join-Path $fixture $relativePath
        Move-Item -LiteralPath $file -Destination "$file.saved"
        if (Test-VulkanSdk -Path $fixture) { throw "An SDK missing $relativePath must be rejected." }
        New-Item -ItemType File -Path $file | Out-Null
        if (Test-VulkanSdk -Path $fixture) { throw "An SDK with an empty $relativePath must be rejected." }
        Remove-Item -LiteralPath $file
        Move-Item -LiteralPath "$file.saved" -Destination $file
    }
    $overrideFile = Join-Path $fixture "vulkan-sdk.local"
    New-Item -ItemType File -Path $overrideFile -Value (Join-Path $fixture "missing-sdk") | Out-Null
    $env:VULKAN_SDK = $fixture
    if ((Find-VulkanSdk -LocalSdkFile $overrideFile) -ne $fixture) {
        throw "A missing local override must not hide a complete SDK."
    }
    Write-Host "PASS: complete SDK accepted; missing and empty build dependencies rejected; stale override skipped."
} finally {
    $env:VULKAN_SDK = $previousSdk
    $resolved = [IO.Path]::GetFullPath($fixture)
    $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if (-not $resolved.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase) -or
        (Split-Path $resolved -Leaf) -notlike "talkmate-vulkan-test-*") {
        throw "Refusing to clean up outside the temporary test directory."
    }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
