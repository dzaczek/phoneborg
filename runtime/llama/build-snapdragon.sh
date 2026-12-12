#!/bin/sh
# Builds llama.cpp for Android with the Adreno GPU (OpenCL) and Hexagon NPU
# backends (ADR-038). Runs inside Qualcomm's toolchain image (NDK + OpenCL SDK
# + Hexagon SDK), see `make llama-snapdragon`. Unlike the static musl build
# (ADR-005) this links against bionic and the vendor's libOpenCL.so and
# libcdsprpc.so, so it is an extra, opt-in build next to the CPU variants.
# Usage: build-snapdragon.sh <llama tag> <out dir>
set -eu
TAG=$1
OUT=$(mkdir -p "$2" && cd "$2" && pwd) # absolute: the build cds into the source
# The upstream preset targets armv8.7a+i8mm (8 Gen 2 and newer). armv8.2-a+fp16
# also runs on Snapdragon 845/855/865 phones, whose Adreno GPUs we use.
ARCH=${ARM_ARCH:-armv8.2-a+fp16}
FLAGS="-march=$ARCH -fvectorize -ffp-model=fast -fno-finite-math-only -D_GNU_SOURCE"
SRC=$(mktemp -d)
git clone --depth 1 --branch "$TAG" https://github.com/ggml-org/llama.cpp "$SRC"
cd "$SRC"
cp docs/backend/snapdragon/CMakeUserPresets.json .
# No web UI on phones: its prebuilt assets are fetched from Hugging Face.
cmake --preset arm64-android-snapdragon-release -B build \
  -DCMAKE_C_FLAGS="$FLAGS" -DCMAKE_CXX_FLAGS="$FLAGS" -DLLAMA_BUILD_TESTS=OFF \
  -DLLAMA_USE_PREBUILT_UI=OFF -DLLAMA_BUILD_UI=OFF
# The htp-v* targets are the NPU skeletons (libggml-htp-v73.so ...) that
# llama-server loads onto the DSP; they are not dependencies of llama-server.
cmake --build build -j "${JOBS:-4}" --target llama-server htp-v73 htp-v75 htp-v79 htp-v81
# Copied from the build tree: cmake --install wants every target built.
rm -rf "$OUT" && mkdir -p "$OUT/lib"
cp build/bin/llama-server "$OUT/"
find build -name 'lib*.so' -exec cp {} "$OUT/lib/" \;
# Strip the arm64 libraries (not the Hexagon skeletons): ~190 MB otherwise.
STRIP=$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip
for f in "$OUT/llama-server" "$OUT"/lib/*.so; do
  case $f in *libggml-htp-*) ;; *) chmod u+w "$f"; "$STRIP" --strip-unneeded "$f" ;; esac
done
