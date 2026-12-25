# Used by the local Windows launcher and GitHub-hosted Windows builds, not the release workflow.
function Test-VulkanSdk {
    param([string]$Path)

    if (-not $Path) { return $false }
    foreach ($relativePath in @("Bin\glslc.exe", "Include\vulkan\vulkan.h", "Lib\vulkan-1.lib")) {
        $file = Get-Item -LiteralPath (Join-Path $Path $relativePath) -ErrorAction SilentlyContinue
        if (-not $file -or $file.PSIsContainer -or $file.Length -eq 0) { return $false }
    }
    return $true
}

function Find-VulkanSdk {
    param([string]$LocalSdkFile = (Join-Path $PSScriptRoot "vulkan-sdk.local"))

    $candidates = @()
    # Prefer the machine-local override, but validate it like every other SDK.
    if ([IO.File]::Exists($LocalSdkFile)) {
        $localSdk = [IO.File]::ReadAllText($LocalSdkFile).Trim()
        if ($localSdk) { $candidates += $localSdk }
    }
    foreach ($scope in @("Process", "User", "Machine")) {
        $configuredSdk = [Environment]::GetEnvironmentVariable("VULKAN_SDK", $scope)
        if ($configuredSdk) { $candidates += $configuredSdk }
    }

    $localAppDataDirectories = @(
        $env:LOCALAPPDATA,
        [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    ) | Where-Object { $_ } | Select-Object -Unique
    $sdkParents = @($localAppDataDirectories | ForEach-Object {
        Join-Path $_ "LunarG\VulkanSDK"
    }) + @("C:\VulkanSDK", (Join-Path $env:LOCALAPPDATA "TalkMate\dev\vulkan-sdk"))
    foreach ($sdkParent in $sdkParents) {
        if (Test-Path -LiteralPath $sdkParent) {
            $candidates += Get-ChildItem -LiteralPath $sdkParent -Directory -ErrorAction SilentlyContinue |
                Sort-Object { try { [version]$_.Name } catch { [version]"0.0" } } -Descending |
                Select-Object -ExpandProperty FullName
        }
    }
    $glslc = Get-Command "glslc.exe" -ErrorAction SilentlyContinue
    if ($glslc) { $candidates += Split-Path (Split-Path $glslc.Source -Parent) -Parent }

    foreach ($candidate in $candidates | Select-Object -Unique) {
        if (Test-VulkanSdk -Path $candidate) {
            return (Resolve-Path -LiteralPath $candidate).Path
        }
    }
    return $null
}

function Install-TalkMateVulkanSdk {
    $version = "1.4.357.0"
    # From https://sdk.lunarg.com/sdk/sha/<version>/windows/<installer>.txt
    $sha256 = "81f474711e9042f4cd22b31b2f7a8870db2e428b21586fb43dd80150be97310d"
    $sdkParent = Join-Path $env:LOCALAPPDATA "TalkMate\dev\vulkan-sdk"
    $sdkRoot = Join-Path $sdkParent $version
    if (Test-VulkanSdk -Path $sdkRoot) { return $sdkRoot }

    # Preserve an incomplete installation; install into a fresh folder instead.
    if (Test-Path -LiteralPath $sdkRoot) {
        $sdkRoot = Join-Path $sdkParent "$version-$([Guid]::NewGuid().ToString('N'))"
    }
    New-Item -ItemType Directory -Force -Path $sdkParent | Out-Null
    $installer = Join-Path $sdkParent "installer-$([Guid]::NewGuid().ToString('N')).exe"
    try {
        Write-Host "No complete Vulkan SDK found. Downloading the official SDK $version (first run only)..."
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $previousProgressPreference = $ProgressPreference
        try {
            $ProgressPreference = "SilentlyContinue"
            Invoke-WebRequest -UseBasicParsing `
                -Uri "https://sdk.lunarg.com/sdk/download/$version/windows/vulkansdk-windows-X64-$version.exe" `
                -OutFile $installer
        } finally {
            $ProgressPreference = $previousProgressPreference
        }
        if ((Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash -ne $sha256) {
            throw "The downloaded Vulkan SDK installer does not match its published checksum."
        }
        $signature = Get-AuthenticodeSignature -LiteralPath $installer
        if ($signature.Status -ne [System.Management.Automation.SignatureStatus]::Valid) {
            throw "The downloaded Vulkan SDK installer does not have a valid signature."
        }

        Write-Host "Installing Vulkan development files into $sdkRoot ..."
        # LunarG's copy-only mode leaves system PATH, registry and drivers alone.
        $installation = Start-Process -FilePath $installer -ArgumentList @(
            "--root", "`"$sdkRoot`"", "--accept-licenses", "--default-answer",
            "--confirm-command", "install", "copy_only=1"
        ) -WindowStyle Hidden -Wait -PassThru
        if ($installation.ExitCode -ne 0) {
            throw "Vulkan SDK installation failed (exit $($installation.ExitCode)). See $sdkRoot\InstallationLog.txt."
        }
        if (-not (Test-VulkanSdk -Path $sdkRoot)) {
            throw "Vulkan SDK installation is incomplete at $sdkRoot. Expected Bin\glslc.exe, Include\vulkan\vulkan.h and Lib\vulkan-1.lib."
        }
        return $sdkRoot
    } finally {
        if (Test-Path -LiteralPath $installer) {
            Remove-Item -LiteralPath $installer -Force
        }
    }
}
