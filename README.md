# whisper-vulkan-builder

Build **pywhispercpp / whisper.cpp with the Vulkan backend** on Linux — no CUDA
toolkit required. Works with AMD, Intel and NVIDIA GPUs through the Vulkan
driver.

The `pywhispercpp` wheel on PyPI is CPU-only. This script compiles it from the
source distribution with `GGML_VULKAN=ON`, fixes the two things that commonly
break the build (CMake 4 and pip's build isolation), and repairs the runtime
library path so the result actually loads.

## Why

- PyPI wheels are CPU-only: `Model.system_info()` shows only `CPU : ...`.
- Fedora's `whisper-cpp` package is built with HIP/ROCm, not Vulkan; it does not
  help an NVIDIA card.
- CUDA source builds need `nvcc`, CUDA headers and a large toolkit. Vulkan only
  needs the Vulkan loader, headers, `glslc` and `glslang`.
- Vulkan is cross-vendor: the same build uses an AMD iGPU, an Intel iGPU or an
  NVIDIA dGPU.

Measured on a Ryzen 7 7445HS + RTX 3050 Mobile 4 GB + Radeon 740M, model
`ggml-small.en.bin`, 6.0 s of audio:

| Backend | Latency | Real-time factor |
|---|---|---|
| CPU (6 threads) | ~2.0 s | 0.41× |
| Radeon 740M (Vulkan, device 0) | ~0.72 s | 0.12× |
| RTX 3050 Mobile (Vulkan, device 1) | ~0.17 s | 0.028× |

The first GPU inference after a fresh driver/shader cache pays a one-time
shader compilation cost (seconds). Applications should warm up with a short
silent buffer at model load, as VoxPad does.

## Requirements

Fedora:

```bash
sudo dnf install cmake gcc gcc-c++ glslang spirv-headers-devel \
                 vulkan-loader-devel glslc patchelf
```

Also required: a Python virtualenv for the target application. It must be able
to see `pywhispercpp`'s dependencies (`numpy`, `requests`, …).

If you cannot install the SPIRV headers system-wide, extract the RPMs somewhere
and use `SPIRV_PREFIX` (see below).

## Quick start

From the project that owns the virtualenv:

```bash
# .venv is used by default; override with VENV=/path/to/venv
JOBS=3 /path/to/whisper-vulkan-builder/build-vulkan.sh
```

Then verify:

```bash
.venv/bin/python -c "from pywhispercpp.model import Model; print(Model.system_info())"
```

The Vulkan device list is printed during initialisation (stderr), for example:

```
ggml_vulkan: 0 = AMD Radeon 740M Graphics (RADV PHOENIX2) ...
ggml_vulkan: 1 = NVIDIA GeForce RTX 3050 Laptop GPU (NVIDIA) ...
```

Select a device when constructing the model:

```python
from pywhispercpp.model import Model
model = Model(
    "/path/to/ggml-small.en.bin",
    context_params={"use_gpu": True, "gpu_device": 1},
)
```

`gpu_device` is the Nth Vulkan device (0-based). `vulkaninfo --summary` shows
the driver's enumeration order. On hybrid laptops the discrete GPU is often
index 1.

## Options

All configuration is environment-based:

| Variable | Default | Meaning |
|---|---|---|
| `VENV` | `$PWD/.venv` | virtualenv to install into |
| `PYWHISPERCPP_VERSION` | `1.5.1` | version to build |
| `JOBS` | `3` | CMake parallel jobs; keep low on laptops |
| `SPIRV_PREFIX` | — | prefix containing `include/`, `share/cmake/SPIRV-Headers`, `bin/glslangValidator` |
| `SPIRV_INCLUDE_DIR` | `/usr/include` if valid | directory containing `spirv/unified1/spirv.hpp` |
| `CONSTRAINTS` | `build-constraints.txt` | pip constraints for the build env |
| `TMPDIR` | `$PWD/.build-tmp` | build temp directory; do **not** use a small tmpfs |

## How it works

1. Pins `pip<26`, because pip 26 stopped applying `PIP_CONSTRAINT` to isolated
   build environments.
2. Applies `cmake<4` through that constraint (whisper.cpp's bundled CMake is not
   compatible with CMake 4).
3. Sets `GGML_VULKAN=1` and `-DGGML_VULKAN=ON`.
4. Disables LTO (`CMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF`), which avoids an
   8-way LTRANS link spike that can overwhelm a laptop.
5. Builds from the sdist with `--no-binary pywhispercpp` (a plain
   `pip install pywhispercpp` silently picks the CPU wheel).
6. Runs `patchelf --set-rpath '$ORIGIN'` on the installed `.so` files. Without
   this, `_pywhispercpp.so` keeps a RUNPATH pointing at the deleted build
   directory and import fails with `libwhisper.so.1: cannot open shared object
   file`.
7. Verifies that `libggml-vulkan.so` was installed.

## Troubleshooting

**`ERROR: Could not find a version ...` / it built but still reports CPU**
You installed the prebuilt wheel. Use this script, or pass
`--no-binary pywhispercpp`. Confirm `libggml-vulkan.so*` exists next to
`_pywhispercpp*.so`.

**CMake errors about `target_compile_features` or policy versions**
CMake 4 is being used. The script pins `cmake<4` via constraints; make sure
`pip<26` is installed in the venv (the script does this).

**`fatal error: spirv/unified1/spirv.hpp: No such file or directory`**
SPIRV headers are not in the compiler include path. Fedora:
`sudo dnf install spirv-headers-devel`. Local prefix:

```bash
SPIRV_PREFIX=/tmp/vkprefix/usr JOBS=2 ./build-vulkan.sh
# /tmp/vkprefix/usr must contain include/spirv/... and share/cmake/SPIRV-Headers
```

**`[Errno 122] Disk quota exceeded` during wheel install**
pip built in `/tmp` (often a small tmpfs). Set `TMPDIR` to a directory on a real
disk. The script defaults to `$PWD/.build-tmp`.

**`libwhisper.so.1: cannot open shared object file`**
RUNPATH still points at the build directory. Run:

```bash
SITE=$(.venv/bin/python -c 'import sysconfig;print(sysconfig.get_paths()["platlib"])')
for so in "$SITE"/_pywhispercpp*.so "$SITE"/libwhisper.so* "$SITE"/libggml*.so*; do
    patchelf --set-rpath '$ORIGIN' "$so"
done
```

**First transcription takes several seconds, later ones are fast**
Shader/pipeline compilation. Warm up with a short silent buffer at model load
and the cost is paid once per driver cache.

**Two devices are listed, one is `llvmpipe`**
`llvmpipe` is the CPU Vulkan implementation. Do not select it; indices are
printed at initialisation.

**Backend detection in Python**
`Model.system_info()` does not include a `VULKAN` line on all builds. A robust
check is to look for `libggml-vulkan` in `/proc/self/maps` after loading a
model, or to check that the library file exists next to `_pywhispercpp.so`.

## Reverting to CPU

```bash
.venv/bin/pip install --force-reinstall --no-deps pywhispercpp==1.5.1
```

## License

MIT — see `LICENSE`.

`pywhispercpp` and `whisper.cpp` are MIT. Vulkan headers, `glslc`, `glslang` and
SPIRV-Headers carry their own licenses (Apache-2.0 / BSD-style); they are build
dependencies, not bundled here.
