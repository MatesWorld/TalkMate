$ErrorActionPreference = 'Stop'
$target = Join-Path $env:GITHUB_WORKSPACE 'src-tauri\target'
New-Item -ItemType Directory -Force -Path $target | Out-Null
subst T: $target
if ($LASTEXITCODE -ne 0) { throw 'Failed to map T: to the Cargo target directory' }
Add-Content -Path $env:GITHUB_ENV -Value 'CARGO_TARGET_DIR=T:\'
Add-Content -Path $env:GITHUB_ENV -Value 'CMAKE_GENERATOR=Ninja'
ninja --version

# Bindgen needs libclang even when MSVC compiles the native libraries.
$llvmBin = Join-Path $env:ProgramFiles 'LLVM\bin'
if (-not (Test-Path -LiteralPath (Join-Path $llvmBin 'libclang.dll') -PathType Leaf)) {
  throw "libclang.dll not found in $llvmBin"
}
Add-Content -Path $env:GITHUB_ENV -Value "LIBCLANG_PATH=$llvmBin"
