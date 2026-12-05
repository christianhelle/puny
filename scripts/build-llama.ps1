# Builds the llama.cpp static libraries that puny links with -Dllama=true.
# Usage: scripts/build-llama.ps1 [-Src ..\llama.cpp] [-Backend cpu]
# Uses zig as the C and C++ compiler so llama.cpp and puny share one libc++.
param(
    [string]$Src = "../llama.cpp",
    [ValidateSet("cpu")]
    [string]$Backend = "cpu"
)

$ErrorActionPreference = "Stop"
$Src = (Resolve-Path $Src).Path
$Build = Join-Path $Src "build-puny"
New-Item -ItemType Directory -Force $Build | Out-Null

# CMake wants single executables, so wrap "zig cc" and "zig c++".
$zig = (Get-Command zig).Source
Set-Content -Path (Join-Path $Build "zig-cc.cmd") -Value "@echo off`r`n`"$zig`" cc %*"
Set-Content -Path (Join-Path $Build "zig-c++.cmd") -Value "@echo off`r`n`"$zig`" c++ %*"

cmake -S $Src -B $Build -G Ninja `
    -DCMAKE_BUILD_TYPE=Release `
    -DCMAKE_C_COMPILER="$Build/zig-cc.cmd" `
    -DCMAKE_CXX_COMPILER="$Build/zig-c++.cmd" `
    -DBUILD_SHARED_LIBS=OFF `
    -DLLAMA_BUILD_COMMON=ON -DLLAMA_BUILD_TESTS=OFF `
    -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_SERVER=OFF -DLLAMA_BUILD_TOOLS=OFF `
    -DLLAMA_OPENSSL=OFF -DGGML_NATIVE=ON `
    -DGGML_OPENMP=OFF -DGGML_METAL=OFF -DGGML_BLAS=OFF -DGGML_ACCELERATE=OFF
if ($LASTEXITCODE -ne 0) { throw "cmake configure failed" }

# Build only the libraries puny links. The app target does not build with zig cc.
cmake --build $Build --target llama-common llama
if ($LASTEXITCODE -ne 0) { throw "cmake build failed" }

Write-Host "Static libraries under ${Build}:"
Get-ChildItem -Path $Build -Recurse -Include *.a, *.lib | Where-Object { $_.FullName -notmatch "CMakeFiles" } | ForEach-Object { Write-Host $_.FullName }
Write-Host "Next: zig build -Dllama=true -Dllama-src=`"$Src`""
