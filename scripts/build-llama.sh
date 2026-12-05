#!/usr/bin/env sh
# Builds the llama.cpp static libraries that puny links with -Dllama=true.
# Usage: scripts/build-llama.sh [llama.cpp dir] [backend: cpu]
# Uses zig as the C and C++ compiler so llama.cpp and puny share one libc++.
set -eu

SRC="$(cd "${1:-../llama.cpp}" && pwd)"
BACKEND="${2:-cpu}"
if [ "$BACKEND" != "cpu" ]; then
    echo "only the cpu backend is wired up; got '$BACKEND'" >&2
    exit 1
fi

BUILD="$SRC/build-puny"
mkdir -p "$BUILD"

# CMake wants single executables, so wrap "zig cc" and "zig c++".
ZIG="$(command -v zig)"
printf '#!/bin/sh\nexec "%s" cc "$@"\n' "$ZIG" > "$BUILD/zig-cc"
printf '#!/bin/sh\nexec "%s" c++ "$@"\n' "$ZIG" > "$BUILD/zig-c++"
chmod +x "$BUILD/zig-cc" "$BUILD/zig-c++"

cmake -S "$SRC" -B "$BUILD" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER="$BUILD/zig-cc" \
    -DCMAKE_CXX_COMPILER="$BUILD/zig-c++" \
    -DBUILD_SHARED_LIBS=OFF \
    -DLLAMA_BUILD_COMMON=ON -DLLAMA_BUILD_TESTS=OFF \
    -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_SERVER=OFF -DLLAMA_BUILD_TOOLS=OFF \
    -DLLAMA_OPENSSL=OFF -DGGML_NATIVE=ON \
    -DGGML_OPENMP=OFF -DGGML_METAL=OFF -DGGML_BLAS=OFF -DGGML_ACCELERATE=OFF

# Build only the libraries puny links. The app target does not build with zig cc.
cmake --build "$BUILD" --target llama-common llama

echo "Static libraries under $BUILD:"
find "$BUILD" \( -name '*.a' -o -name '*.lib' \) -not -path '*/CMakeFiles/*'
echo "Next: zig build -Dllama=true -Dllama-src=\"$SRC\""
