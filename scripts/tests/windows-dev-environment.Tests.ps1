$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot "..\windows-dev-environment.ps1")

& {
    $target = Join-Path $env:TEMP 'target'
    $u = Get-TauriBuildDirectory -TargetDirectory $target -Drive U
    $v = Get-TauriBuildDirectory -TargetDirectory $target -Drive V
    if ((Split-Path $u -Parent) -ne $target -or (Split-Path $v -Parent) -ne $target -or $u -eq $v) {
        throw "Plain Cargo or another drive mapping can reuse the same CMake files."
    }
    $temp = [IO.Path]::GetTempPath()
    $fixture = Join-Path $temp ("talkmate-cmake-" + [guid]::NewGuid())
    $root = Join-Path $fixture "server\x86_64-pc-windows-msvc\debug\build"
    $current = Join-Path $root "llama-cpp-sys-2\abc123\out\build"
    $legacy = Join-Path $root "llama-cpp-sys-2-def456\out\build"
    try {
        Repair-ServeMateBuildCache -TargetDirectory $fixture
        foreach ($build in @($current, $legacy)) {
            New-Item -ItemType Directory -Path "$build\CMakeFiles" -Force | Out-Null
        }
        Set-Content "$fixture\CMakeCache.txt" "unrelated"
        Set-Content "$current\CMakeCache.txt" "CMAKE_GENERATOR:INTERNAL=Visual Studio 17 2022"
        Set-Content "$legacy\CMakeCache.txt" "CMAKE_GENERATOR:UNINITIALIZED=Ninja"
        Repair-ServeMateBuildCache -TargetDirectory $fixture
        if ((Test-Path "$current\CMakeCache.txt") -or (Test-Path "$legacy\CMakeCache.txt")) {
            throw "An incompatible or interrupted project would skip configuration."
        }
        Set-Content "$current\CMakeCache.txt" "CMAKE_GENERATOR:UNINITIALIZED=Ninja"
        foreach ($file in @("build.ninja", "CMakeFiles\rules.ninja", "cmake_install.cmake")) {
            Set-Content (Join-Path $current $file) "generated"
        }
        Repair-ServeMateBuildCache -TargetDirectory $fixture
        if (!(Test-Path "$current\CMakeCache.txt") -or !(Test-Path "$fixture\CMakeCache.txt")) {
            throw "A working or unrelated cache was removed."
        }
        Write-Host "PASS: Windows builds isolate Cargo and repair only incomplete ServeMate projects."
    } finally {
        if (Test-Path -LiteralPath $fixture) {
            $path = (Resolve-Path -LiteralPath $fixture).Path
            if ((Split-Path $path -Parent) -ne (Resolve-Path -LiteralPath $temp).Path.TrimEnd('\') -or
                (Split-Path $path -Leaf) -notlike "talkmate-cmake-*") { throw "Unexpected test folder" }
            Remove-Item -LiteralPath $path -Recurse -Force
        }
    }
}

& {
    function Get-Command {
        @([pscustomobject]@{ Source = "C:\bun-node-test\node.exe" },
          [pscustomobject]@{ Source = "C:\nodejs\node.exe" })
    }
    function Get-Item {
        param($LiteralPath)
        $original = if ($LiteralPath -like "*bun-node-test*") { "bun.exe" } else { "node.exe" }
        [pscustomobject]@{ VersionInfo = [pscustomobject]@{ OriginalFilename = $original } }
    }
    if ((Find-DevCommand -Name "node.exe") -ne "C:\nodejs\node.exe") {
        throw "Bun's node shim shadowed the real Node.js installation."
    }
    function Get-Command { [pscustomobject]@{ Source = "C:\bun-node-test\node.exe" } }
    if ($null -ne (Find-DevCommand -Name "node.exe")) {
        throw "Bun's node shim was accepted as the Node.js prerequisite."
    }
    Write-Host "PASS: Node discovery skips Bun shims without executing them."
}

# Keep missing-tool tests independent of what this computer has installed.
& {
    function Test-Path { return $false }
    function Get-ItemPropertyValue { return $null }
    function Find-DevCommand { return $null }
    $failure = $null
    try { Initialize-WindowsDevEnvironment -RepoRoot "C:\TalkMate-test" | Out-Null }
    catch { $failure = $_.Exception.Message }
    foreach ($expected in @("Install Bun", "Install Node.js", "Install Rust", "Rust x64 MSVC",
        "bun install", "WebView2", "Visual Studio", "No dependencies")) {
        if (-not $failure -or -not $failure.Contains($expected)) {
            throw "Missing-prerequisites report did not include '$expected': $failure"
        }
    }
    Write-Host "PASS: missing prerequisites are reported together without installing anything."
}

& {
    function Test-Path { return $false }
    function Get-ItemPropertyValue { return "0.0.0.0" }
    function Find-DevCommand {
        param($Name, $Directory)
        if ($Name -eq "rustc.exe") { return "Invoke-TestRustc" }
        return $null
    }
    function Invoke-TestRustc {
        param([string]$Argument)
        if ($Argument -ne "-vV") { throw "Version argument was split: $Argument" }
        $global:LASTEXITCODE = 0
        return "host: x86_64-pc-windows-gnu"
    }
    $failure = $null
    try { Initialize-WindowsDevEnvironment -RepoRoot "C:\TalkMate-test" | Out-Null }
    catch { $failure = $_.Exception.Message }
    if (-not $failure -or -not $failure.Contains("Rust x64 MSVC") -or -not $failure.Contains("WebView2")) {
        throw "Wrong Rust toolchain or empty WebView2 registration was accepted: $failure"
    }
    if ($failure.Contains("Version argument was split")) { throw $failure }
    Write-Host "PASS: wrong Rust toolchain and uninstalled WebView2 are rejected."
}

& {
    function Test-Path { return $false }
    function Get-ItemPropertyValue { return "130.0.0.0" }
    function Find-DevCommand {
        param($Name, $Directory)
        if ($Name -eq "rustc.exe") { return "Invoke-TestRustc" }
        return $null
    }
    function Invoke-TestRustc {
        param([string]$Argument)
        if ($Argument -ne "-vV") { throw "Version argument was split: $Argument" }
        $global:LASTEXITCODE = 0
        return "host: x86_64-pc-windows-msvc"
    }
    $failure = $null
    try { Initialize-WindowsDevEnvironment -RepoRoot "C:\TalkMate-test" | Out-Null }
    catch { $failure = $_.Exception.Message }
    if (-not $failure -or $failure.Contains("Rust x64 MSVC") -or $failure.Contains("WebView2")) {
        throw "Valid Rust or WebView2 was incorrectly reported missing: $failure"
    }
    Write-Host "PASS: valid Rust and WebView2 are not reported as missing."
}
