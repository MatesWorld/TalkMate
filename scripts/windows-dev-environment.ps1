# Plain Cargo can select Visual Studio. The local Tauri launcher uses Ninja,
# and both Cargo and CMake record absolute paths including the mapped drive.
function Get-TauriBuildDirectory {
    param(
        [Parameter(Mandatory = $true)][string]$TargetDirectory,
        [Parameter(Mandatory = $true)][ValidateSet("U", "V", "W")][string]$Drive
    )
    # Map the isolated build directory itself. Even one extra component
    # on the mapped drive can exceed the Windows limit inside llama.cpp.
    return Join-Path $TargetDirectory "native-$Drive"
}

function Get-TauriBuildDrives {
    param([Parameter(Mandatory = $true)][string]$TargetDirectory)

    $mappings = @(subst)
    foreach ($letter in @("U", "V", "W")) {
        $directory = Get-TauriBuildDirectory -TargetDirectory $TargetDirectory -Drive $letter
        $mapping = $mappings | Where-Object { $_.StartsWith("$letter`:\:", [StringComparison]::OrdinalIgnoreCase) }
        if ($mapping -eq "$letter`:\: => $directory" -or
            (-not $mapping -and -not (Test-Path "$letter`:"))) {
            [pscustomobject]@{ Letter = $letter; Directory = $directory; Mapped = [bool]$mapping }
        }
    }
}

function Repair-ServeMateBuildCache {
    param([Parameter(Mandatory = $true)][string]$TargetDirectory)

    # llama-cpp-sys-2 skips configuration whenever CMakeCache.txt exists,
    # even if configuration stopped before writing the Ninja project.
    # Cargo puts the hash beside the crate name or in a subdirectory.
    $root = Join-Path $TargetDirectory "server\*\*\build"
    $patterns = @(
        "$root\llama-cpp-sys-2\*\out\build\CMakeCache.txt"
        "$root\llama-cpp-sys-2-*\out\build\CMakeCache.txt"
    )
    foreach ($cache in Get-Item -Path $patterns -ErrorAction SilentlyContinue) {
        $build = $cache.DirectoryName
        $settings = Get-Content -LiteralPath $cache.FullName -Raw
        if ($settings -match '(?m)^CMAKE_GENERATOR:[^=]+=Ninja\r?$' -and
            (Test-Path -LiteralPath "$build\build.ninja" -PathType Leaf) -and
            (Test-Path -LiteralPath "$build\CMakeFiles\rules.ninja" -PathType Leaf) -and
            (Test-Path -LiteralPath "$build\cmake_install.cmake" -PathType Leaf)) {
            continue
        }
        Write-Host "Reconfiguring the incomplete ServeMate build in $build"
        Remove-Item -LiteralPath $cache.FullName -Force
    }
}

function Find-DevCommand {
    param([string]$Name, [string]$Directory)
    $command = Get-Command $Name -All -CommandType Application -ErrorAction SilentlyContinue |
        Where-Object {
            # Bun can put a copy of itself named node.exe first on PATH. It is
            # not the Node.js prerequisite and can hang even on --version.
            $Name -ne "node.exe" -or
                (Get-Item -LiteralPath $_.Source).VersionInfo.OriginalFilename -ne "bun.exe"
        } | Select-Object -First 1
    if ($command) { return $command.Source }
    if ($Directory) {
        $candidate = Join-Path $Directory $Name
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    return $null
}

function Get-VCRuntimeDirectories {
    param([Parameter(Mandatory = $true)][string]$VsRoot)
    $versionFile = Join-Path $VsRoot "VC\Auxiliary\Build\Microsoft.VCRedistVersion.default.txt"
    $version = (Get-Content -LiteralPath $versionFile -ErrorAction Stop).Trim()
    $root = Join-Path $VsRoot "VC\Redist\MSVC\$version\x64"
    # The VC generation folder changes, but the runtime DLL names stay stable.
    foreach ($component in @(
        @{ Filter = "Microsoft.VC*.CRT"; File = "msvcp140.dll" },
        @{ Filter = "Microsoft.VC*.OpenMP"; File = "vcomp140.dll" }
    )) {
        $directory = Get-ChildItem -LiteralPath $root -Directory -Filter $component.Filter -ErrorAction Stop |
            Sort-Object Name | Select-Object -Last 1
        if (-not $directory -or -not (Test-Path -LiteralPath (Join-Path $directory.FullName $component.File) -PathType Leaf)) {
            throw "VC++ runtime $($component.File) not found under: $root"
        }
        $directory.FullName
    }
}

# Changes only this process's environment. No downloads, installs or builds.
function Initialize-WindowsDevEnvironment {
    param([Parameter(Mandatory = $true)][string]$RepoRoot, [switch]$NativeOnly)
    # Existing terminal windows can predate a tool installation. Keep their
    # overrides first, then include newly saved Windows tool paths.
    $env:Path = ((@($env:Path,
        [Environment]::GetEnvironmentVariable("Path", "User"),
        [Environment]::GetEnvironmentVariable("Path", "Machine")) -join ";") -split ";" |
        Where-Object { $_ } | Select-Object -Unique) -join ";"
    $issues = [Collections.Generic.List[string]]::new()
    $architecture = $env:PROCESSOR_ARCHITECTURE
    if ($env:PROCESSOR_ARCHITEW6432) { $architecture = $env:PROCESSOR_ARCHITEW6432 }
    if ($architecture -ne "AMD64" -or -not [Environment]::Is64BitProcess) {
        $issues.Add("Use 64-bit PowerShell on an Intel/AMD Windows laptop. This local launcher does not support Windows ARM.")
    }

    $cargoRoot = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { Join-Path $env:USERPROFILE ".cargo" }
    $bunRoot = if ($env:BUN_INSTALL) { $env:BUN_INSTALL } else { Join-Path $env:USERPROFILE ".bun" }
    $cargoBin = Join-Path $cargoRoot "bin"
    $bunBin = Join-Path $bunRoot "bin"
    $toolDirectories = @()
    foreach ($tool in @(
        @{ Name = "bun.exe"; Directory = $bunBin; Help = "Install Bun from https://bun.sh." },
        @{ Name = "node.exe"; Directory = ""; Help = "Install Node.js LTS from https://nodejs.org (used by the frontend tools)." },
        @{ Name = "cargo.exe"; Directory = $cargoBin; Help = "Install Rust using rustup from https://rustup.rs." },
        @{ Name = "rustc.exe"; Directory = $cargoBin; Help = "Install the Rust x64 MSVC toolchain: rustup default stable-x86_64-pc-windows-msvc." }
    )) {
        $command = Find-DevCommand -Name $tool.Name -Directory $tool.Directory
        if (-not $command) {
            $issues.Add($tool.Help)
            continue
        }
        $toolDirectories += Split-Path $command -Parent
        try {
            [string[]]$arguments = if ($tool.Name -eq "rustc.exe") { "-vV" } else { "--version" }
            $versionOutput = & $command @arguments 2>&1
            if ($LASTEXITCODE -ne 0) { throw "Tool failed" }
            if ($tool.Name -eq "rustc.exe" -and $versionOutput -notcontains "host: x86_64-pc-windows-msvc") {
                $issues.Add($tool.Help)
            }
        } catch { $issues.Add("$($tool.Help) ($($_.Exception.Message))") }
    }
    if ($env:CARGO_BUILD_TARGET -and $env:CARGO_BUILD_TARGET -ne "x86_64-pc-windows-msvc") {
        $issues.Add("Remove CARGO_BUILD_TARGET from this terminal, or set it to x86_64-pc-windows-msvc.")
    }

    $tauriCommand = Join-Path $RepoRoot "node_modules\.bin\tauri.exe"
    if (-not $NativeOnly -and (-not (Test-Path -LiteralPath $tauriCommand -PathType Leaf) -or
        -not (Test-Path -LiteralPath (Join-Path $RepoRoot "node_modules\vite\bin\vite.js") -PathType Leaf))) {
        $issues.Add("Install this repo's packages: run 'bun install' in $RepoRoot.")
    }
    $targetDirectory = Join-Path $RepoRoot "src-tauri\target"
    $availableDrive = Get-TauriBuildDrives -TargetDirectory $targetDirectory | Select-Object -First 1
    if (-not $availableDrive) { $issues.Add("Free one drive letter from U: through W: for the short build path.") }

    # Microsoft's documented runtime registration, checked for both install scopes.
    $webViewInstalled = $false
    foreach ($key in @(
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}",
        "HKCU:\Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}"
    )) {
        $version = Get-ItemPropertyValue -LiteralPath $key -Name pv -ErrorAction SilentlyContinue
        if ($version -and $version -ne "0.0.0.0") { $webViewInstalled = $true }
    }
    if (-not $webViewInstalled) {
        $issues.Add("Install Microsoft Edge WebView2 Evergreen Runtime: https://developer.microsoft.com/microsoft-edge/webview2.")
    }

    $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    $vsRoot = $null
    if (Test-Path -LiteralPath $vswhere -PathType Leaf) {
        $vsRoot = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    }
    $msvcCompiler = $null
    $redistDirectories = @()
    $llvmBin = $null
    $cmakeBin = $null
    $ninjaBin = $null
    if (-not $vsRoot) {
        $issues.Add("Install Visual Studio 2022 Build Tools: Desktop development with C++, Windows SDK, C++ CMake tools and C++ Clang tools.")
    } else {
        try {
            Import-Module (Join-Path $vsRoot "Common7\Tools\Microsoft.VisualStudio.DevShell.dll")
            Enter-VsDevShell -VsInstallPath $vsRoot -SkipAutomaticLocation -DevCmdArguments "-arch=x64 -host_arch=x64" | Out-Host
            $msvcCompiler = Join-Path $env:VCToolsInstallDir "bin\Hostx64\x64\cl.exe"
            if (-not (Test-Path -LiteralPath $msvcCompiler -PathType Leaf)) { throw "Missing cl.exe" }
        } catch { $issues.Add("Repair the Visual Studio Desktop development with C++ workload (the x64 compiler environment could not be loaded).") }

        $llvmBin = Join-Path $vsRoot "VC\Tools\Llvm\x64\bin"
        $cmakeBin = Join-Path $vsRoot "Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin"
        $ninjaBin = Join-Path $vsRoot "Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja"
        foreach ($tool in @(
            @{ Path = (Join-Path $llvmBin "libclang.dll"); Component = "C++ Clang tools for Windows" },
            @{ Path = (Join-Path $cmakeBin "cmake.exe"); Component = "C++ CMake tools for Windows (CMake)" },
            @{ Path = (Join-Path $ninjaBin "ninja.exe"); Component = "C++ CMake tools for Windows (Ninja)" }
        )) {
            if (-not (Test-Path -LiteralPath $tool.Path -PathType Leaf)) {
                $issues.Add("In Visual Studio Installer, add $($tool.Component).")
            }
        }
        $sdkReady = $false
        if ($env:WindowsSdkDir -and $env:WindowsSDKVersion) {
            $sdkVersion = $env:WindowsSDKVersion.TrimEnd('\', '/')
            $sdkInclude = Join-Path $env:WindowsSdkDir "Include\$sdkVersion"
            $sdkReady = (Test-Path -LiteralPath (Join-Path $sdkInclude "um\Windows.h") -PathType Leaf) -and
                (Test-Path -LiteralPath (Join-Path $sdkInclude "ucrt\stdio.h") -PathType Leaf) -and
                (Test-Path -LiteralPath (Join-Path $env:WindowsSdkDir "Lib\$sdkVersion\um\x64\kernel32.lib") -PathType Leaf) -and
                (Test-Path -LiteralPath (Join-Path $env:WindowsSdkDir "Lib\$sdkVersion\ucrt\x64\ucrt.lib") -PathType Leaf) -and
                [bool](Get-Command rc.exe -CommandType Application -ErrorAction SilentlyContinue)
        }
        if (-not $sdkReady) { $issues.Add("In Visual Studio Installer, add or repair the Windows 10/11 SDK.") }

        try {
            $redistDirectories = @(Get-VCRuntimeDirectories -VsRoot $vsRoot)
        } catch { $issues.Add("Repair the Visual Studio C++ runtime files (CRT and OpenMP).") }
    }

    if ($issues.Count) {
        throw "TalkMate setup is not ready. Fix these items, then open a new terminal:`n`n - $($issues -join "`n - ")`n`nNo dependencies have been downloaded or built."
    }
    # LLVM is required by bindgen, but native speech libraries must use MSVC.
    $env:CC = $msvcCompiler
    $env:CXX = $msvcCompiler
    $env:LIBCLANG_PATH = $llvmBin
    $env:CMAKE_GENERATOR = "Ninja"
    $env:TALKMATE_VC_REDIST_DIRS = $redistDirectories -join ";"
    $env:Path = (($toolDirectories + @($llvmBin, $cmakeBin, $ninjaBin)) -join ";") + ";$env:Path"
    Write-Host "Windows development prerequisites are ready."
    return $tauriCommand
}
