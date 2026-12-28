#!/bin/bash
set -euo pipefail
root=$PWD
out=$root/evidence
work=$(mktemp -d)
cd "$work"
test "$(uname -m)" = arm64
sw_vers
clang --version
xcodebuild -version
python -c 'import sys; assert sys.version_info[:3]==(3,12,10)'
python -m venv runtime
runtime/bin/python -m pip install pip==26.0.1
runtime/bin/python -m pip download --platform macosx_13_0_arm64 --only-binary=:all: --no-deps opencv-python-headless==4.13.0.92
echo "1a7d040ac656c11b8c38677cc8cccdc149f98535089dbe5b081e80a4e5903209  $(echo opencv*.whl)" | shasum -a 256 -c -
runtime/bin/python -m pip install --no-deps numpy==2.4.4 opencv*.whl
runtime/bin/python -c 'import cv2;print(cv2.getBuildInformation())' > "$out/reference.txt"
unzip -q opencv*.whl 'cv2/.dylibs/*' -d reference
libs=$work/reference/cv2/.dylibs
avif=libavif.16.3.0.dylib
if [[ "${REUSE_C1:-0}" == 1 ]]; then
  cp "$root"/previous/*.whl "$root"/previous/CMakeCache.txt "$out/"
else
mkdir -p include/avif
curl -fsSL --retry 2 https://raw.githubusercontent.com/AOMediaCodec/libavif/1aadfad932c98c069a1204261b1856f81f3bc199/include/avif/avif.h -o include/avif/avif.h
# The build-time link input only supplies the install name. Package pristine upstream bytes.
cp "$libs/$avif" link.dylib
install_name_tool -id "@loader_path/.dylibs/$avif" link.dylib
otool -D link.dylib
python -m venv builder
source builder/bin/activate
python -m pip install pip==26.0.1
python -m pip install --only-binary=:all: numpy==2.0.2 setuptools==69.5.1 wheel==0.45.1 scikit-build==0.18.1 packaging==25.0 cmake==3.31.4 distro==1.9.0
python -m pip freeze --all > "$out/builder.txt"
git clone --branch 92 --depth 1 https://github.com/opencv/opencv-python.git src
cd src
test "$(git rev-parse HEAD)" = 4ddfc013fd1f13d9b9e379dbebf2cdbeb052e7f8
git submodule update --init --depth 1 opencv multibuild
test "$(git -C opencv rev-parse HEAD)" = b4c5ec4042f097e2a5b386b9d413ec7333d0a184
test "$(git -C multibuild rev-parse HEAD)" = 0714f52ea1ea57a0bc33c7f8b74bae457e1fa8e0
git submodule status > "$out/submodules.txt"
export CI_BUILD=1 ENABLE_HEADLESS=1 ENABLE_CONTRIB=0 MACOSX_DEPLOYMENT_TARGET=13.0
export CMAKE_BUILD_PARALLEL_LEVEL=3
export CMAKE_ARGS="-DWITH_FFMPEG=OFF -DCMAKE_DISABLE_FIND_PACKAGE_libavif=ON -DAVIF_INCLUDE_DIR=$work/include -DAVIF_LIBRARY=$work/link.dylib"
python setup.py bdist_wheel --py-limited-api=cp37 --dist-dir=wheelhouse -v
find _skbuild -name CMakeCache.txt -exec cp {} "$out/" \;
wheel unpack wheelhouse/*.whl -d "$work/unpacked"
cd "$work"
pkg=$(echo unpacked/opencv*)
mkdir -p "$pkg/cv2/.dylibs"
cp "$libs/$avif" "$libs/libaom.3.12.1.dylib" "$libs/libvmaf.3.dylib" "$pkg/cv2/.dylibs/"
wheel pack "$pkg" -d "$out"
deactivate
fi
grep -Fx 'WITH_FFMPEG:BOOL=OFF' "$out/CMakeCache.txt"
pkg=$work/verify
unzip -q "$out"/*.whl -d "$pkg"
for lib in "$avif" libaom.3.12.1.dylib libvmaf.3.dylib; do
  cmp "$libs/$lib" "$pkg/cv2/.dylibs/$lib"
done
shasum -a 256 "$out"/*.whl > "$out/sha256.txt"
for f in "$pkg"/cv2/*.so "$pkg"/cv2/.dylibs/*.dylib; do
  lipo "$f" -verify_arch arm64
  otool -L "$f" >> "$out/native.txt"
done
cat "$out/native.txt"
if grep -E 'lib(avcodec|avdevice|avformat|avfilter|avutil|swscale|swresample)|/opt/homebrew|/usr/local/|/private/var/' "$out/native.txt"; then exit 1; fi
runtime/bin/python -m pip install --no-deps --force-reinstall "$out"/*.whl
runtime/bin/python "$root/phase-c/check.py" "$out"
