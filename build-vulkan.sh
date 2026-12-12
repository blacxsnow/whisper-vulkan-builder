#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Dr. Parth Joshi (GitHub: blacxsnow)
#
# Build pywhispercpp / whisper.cpp with the Vulkan backend.
#
# The PyPI pywhispercpp wheel is CPU-only. whisper.cpp's Vulkan backend is
# cross-vendor (AMD, Intel, NVIDIA) and does not need the CUDA toolkit.
#
# Conservative defaults: 3 parallel jobs and a build temp directory on disk,
# not on a small /tmp tmpfs.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INVOKE_DIR="$PWD"
cd "$ROOT"

VENV="${VENV:-$INVOKE_DIR/.venv}"
PY="$VENV/bin/python"
PIP="$VENV/bin/pip"
VERSION="${PYWHISPERCPP_VERSION:-1.5.1}"
JOBS="${JOBS:-3}"
SPIRV_PREFIX="${SPIRV_PREFIX:-}"
SPIRV_INCLUDE_DIR="${SPIRV_INCLUDE_DIR:-}"
CONSTRAINTS="${CONSTRAINTS:-$ROOT/build-constraints.txt}"
TMPDIR="${TMPDIR:-$INVOKE_DIR/.build-tmp}"

if [[ ! -x "$PY" ]]; then
    echo "No Python environment at $VENV" >&2
    echo "Create one first: python3 -m venv --system-site-packages .venv" >&2
    exit 1
fi

if [[ -n "$SPIRV_PREFIX" ]]; then
    export PATH="$SPIRV_PREFIX/bin:$PATH"
    SPIRV_INCLUDE_DIR="${SPIRV_INCLUDE_DIR:-$SPIRV_PREFIX/include}"
fi

for tool in cmake gcc g++ glslc glslangValidator patchelf; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Missing build tool: $tool" >&2
        echo "Fedora: sudo dnf install cmake gcc gcc-c++ glslang spirv-headers-devel vulkan-loader-devel patchelf" >&2
        exit 1
    fi
done

if [[ -z "$SPIRV_INCLUDE_DIR" ]]; then
    if [[ -f /usr/include/spirv/unified1/spirv.hpp ]]; then
        SPIRV_INCLUDE_DIR=/usr/include
    else
        echo "SPIRV headers not found. Install spirv-headers-devel, or set" >&2
        echo "SPIRV_PREFIX (a prefix with include/, share/cmake/SPIRV-Headers, bin/)" >&2
        echo "or SPIRV_INCLUDE_DIR (the directory containing spirv/unified1/spirv.hpp)." >&2
        exit 1
    fi
fi

# whisper.cpp's bundled CMake needs cmake 3.x, and pip >= 26 ignores
# PIP_CONSTRAINT for build isolation. Pin both.
"$PIP" install --quiet 'pip<26'

mkdir -p "$TMPDIR"
export TMPDIR

EXTRA_CMAKE=""
if [[ -n "$SPIRV_PREFIX" ]]; then
    EXTRA_CMAKE=" -DCMAKE_PREFIX_PATH=$SPIRV_PREFIX"
fi

echo "Building pywhispercpp $VERSION with Vulkan ($JOBS jobs)…"
GGML_VULKAN=1 \
CMAKE_BUILD_PARALLEL_LEVEL="$JOBS" \
CMAKE_ARGS="-DGGML_VULKAN=ON -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF -DCMAKE_CXX_FLAGS=-I$SPIRV_INCLUDE_DIR$EXTRA_CMAKE" \
PIP_CONSTRAINT="$CONSTRAINTS" \
"$PIP" install \
    --no-cache-dir --force-reinstall --no-deps --no-binary pywhispercpp \
    "pywhispercpp==$VERSION"

# pip's wheel repair leaves RUNPATH pointing at the build directory, which is
# deleted afterwards. Pin the bundled libraries to their own directory.
SITE="$("$PY" -c 'import sysconfig; print(sysconfig.get_paths()["platlib"])')"
for so in "$SITE"/_pywhispercpp*.so "$SITE"/libwhisper.so* "$SITE"/libggml*.so*; do
    [[ -e "$so" ]] && patchelf --set-rpath '$ORIGIN' "$so"
done

echo
echo "Verifying backend:"
"$PY" - <<'PY'
import sysconfig
from pathlib import Path

site = Path(sysconfig.get_paths()["platlib"])
libs = sorted(site.glob("libggml-vulkan.so*"))
if not libs:
    raise SystemExit("libggml-vulkan was not installed")
print("Vulkan backend library:", libs[0].name)

from pywhispercpp.model import Model
print(Model.system_info())
PY

echo
echo "Done. Select a device in your application's whisper context:"
echo '  context_params={"use_gpu": True, "gpu_device": 1}'
echo "0 is the first Vulkan device; use vulkaninfo --summary to see the order."
