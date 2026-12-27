#!/usr/bin/env bash
set -euo pipefail

# Production source build for the Focus-Points macOS ARM64 ImageMagick
# distribution. This script only writes its macOS output under bin/ImageMagick.
# Run on an Apple Silicon macOS 15 GitHub-hosted runner.

readonly IM_VERSION="7.1.2-37"
readonly IM_SHA256="cca061f7a353652c837f5d47c7aef95b33b41aa3583073a04e24620bba9cfe7f"
readonly JPEG_TURBO_VERSION="3.1.3"
readonly JPEG_TURBO_SHA256="075920b826834ac4ddf97661cc73491047855859affd671d52079c6867c1c6c0"
readonly PNG_VERSION=1.6.59
readonly PNG_SHA256=2540302a1844ad2b2b501977abecfa850f265f97b78f065a712ab4074a89f5b5
readonly Z_VERSION=1.4
readonly Z_SHA256=02dd159783677a749c04adbdd02b55b8a2bcc7e054f51b76b549199a916ad584
readonly MIN_MACOS_VERSION="${MACOSX_DEPLOYMENT_TARGET:-14.0}"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
script_path="$script_dir/build.sh"
plugin_root="$(cd -- "$script_dir/../.." && pwd -P)"
output_parent="$plugin_root/bin/ImageMagick"
output_dir="${OUTPUT_DIR:-$output_parent/macos-arm64}"
archive_path="${ARCHIVE_PATH:-$output_parent/ImageMagick-macos-arm64.tar.gz}"
runner_temp="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
diagnostics_dir="${IMAGEMAGICK_DIAGNOSTICS_DIR:-$runner_temp/imagemagick-macos-arm64-build-logs}"
mkdir -p "$diagnostics_dir"

# Autoconf's path expansion in ImageMagick 7.1.2-37 treats spaces in PREFIX
# paths as shell token separators. Keep all source/build/install paths simple;
# spaces are still tested in runtime image and relocated-install paths below.
work_parent="$runner_temp"
if [[ "$work_parent" == *' '* ]]; then
  work_parent=/tmp
fi
work_dir="$(mktemp -d "$work_parent/focuspoints-imagemagick-XXXXXX")"
build_dir="$work_dir/build"
stage_dir="$work_dir/stage"

cleanup() {
  local config_log_path="$build_dir/ImageMagick-$IM_VERSION/config.log"
  if [[ -f "$config_log_path" ]]; then
    cp "$config_log_path" "$diagnostics_dir/config.log" \
      || printf 'WARNING: could not preserve %s\n' "$config_log_path" >&2
  fi
  rm -rf "$work_dir"
}
trap cleanup EXIT

fail() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "Required build command is missing: $1"
}

for command_name in curl tar shasum clang clang++ make cmake otool lipo sw_vers awk grep find cp mkdir mv du sysctl env sort diff stat; do
  require_command "$command_name"
done
printf 'Build script: %s\n' "$script_path"
printf 'Build script SHA-256: %s\n' "$(shasum -a 256 "$script_path" | awk '{ print $1 }')"

[[ "$(uname -s)" == "Darwin" ]] || fail "This build must run on macOS."
[[ "$(uname -m)" == "arm64" ]] || fail "This build supports Apple Silicon ARM64 only."

macos_version="$(sw_vers -productVersion)"
macos_major="${macos_version%%.*}"
(( macos_major >= 15 )) || fail "Build requires a macOS 15 or later runner; found $macos_version."

mkdir -p "$build_dir" "$stage_dir" "$(dirname "$output_dir")" "$(dirname "$archive_path")"
output_dir="$(cd "$(dirname "$output_dir")" && pwd -P)/$(basename "$output_dir")"
archive_path="$(cd "$(dirname "$archive_path")" && pwd -P)/$(basename "$archive_path")"
[[ ! -e "$output_dir" ]] || fail "Output directory already exists; remove it before building: $output_dir"
[[ ! -e "$archive_path" ]] || fail "Output archive already exists; remove it before building: $archive_path"

im_archive="$work_dir/ImageMagick-$IM_VERSION.tar.xz"
jpeg_archive="$work_dir/libjpeg-turbo-$JPEG_TURBO_VERSION.tar.gz"
curl --fail --location --retry 3 \
  "https://download.imagemagick.org/archive/releases/ImageMagick-$IM_VERSION.tar.xz" \
  --output "$im_archive"
curl --fail --location --retry 3 \
  "https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/$JPEG_TURBO_VERSION/libjpeg-turbo-$JPEG_TURBO_VERSION.tar.gz" \
  --output "$jpeg_archive"

actual_im_sha256="$(shasum -a 256 "$im_archive" | awk '{ print $1 }')"
[[ "$actual_im_sha256" == "$IM_SHA256" ]] || fail "ImageMagick source archive SHA-256 did not match the pinned value."
actual_jpeg_sha256="$(shasum -a 256 "$jpeg_archive" | awk '{ print $1 }')"
[[ "$actual_jpeg_sha256" == "$JPEG_TURBO_SHA256" ]] || fail "libjpeg-turbo source archive SHA-256 did not match the pinned value."

im_source="$build_dir/ImageMagick-$IM_VERSION"
jpeg_source="$build_dir/libjpeg-turbo-$JPEG_TURBO_VERSION"
mkdir -p "$im_source" "$jpeg_source"
tar -xJf "$im_archive" --strip-components=1 -C "$im_source"
tar -xzf "$jpeg_archive" --strip-components=1 -C "$jpeg_source"

# Build JPEG support as a static library. With SIMD disabled, the build has no
# NASM dependency; no libjpeg dylib is staged or required at runtime.
jpeg_prefix="$build_dir/jpeg-static"
cmake -S "$jpeg_source" -B "$build_dir/jpeg-build" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$jpeg_prefix" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_MACOS_VERSION" \
  -DENABLE_SHARED=FALSE \
  -DENABLE_STATIC=TRUE \
  -DWITH_SIMD=FALSE \
  -DWITH_TURBOJPEG=FALSE
cmake --build "$build_dir/jpeg-build" --parallel
cmake --install "$build_dir/jpeg-build"
[[ -f "$jpeg_prefix/lib/libjpeg.a" ]] \
  || fail "Static libjpeg archive was not produced: $jpeg_prefix/lib/libjpeg.a"

# Keep the PNG dependencies private. Do not enable ImageMagick's ZIP delegate.
png_prefix="$build_dir/png-static"
curl --fail --location --retry 3 "https://github.com/madler/zlib/releases/download/v$Z_VERSION/zlib-$Z_VERSION.tar.gz" -o "$work_dir/z.tar.gz"
curl --fail --location --retry 3 "https://codeload.github.com/pnggroup/libpng/tar.gz/refs/tags/v$PNG_VERSION" -o "$work_dir/png.tar.gz"
printf '%s  %s\n' "$Z_SHA256" "$work_dir/z.tar.gz" "$PNG_SHA256" "$work_dir/png.tar.gz" | shasum -a 256 -c -
tar -xzf "$work_dir/z.tar.gz" -C "$build_dir"
tar -xzf "$work_dir/png.tar.gz" -C "$build_dir"
for source in "zlib-$Z_VERSION" "libpng-$PNG_VERSION"; do
  if [[ "$source" == zlib-* ]]; then
    options=(-DZLIB_BUILD_SHARED=OFF -DZLIB_BUILD_STATIC=ON -DZLIB_BUILD_TESTING=OFF)
  else
    options=(-DPNG_SHARED=OFF -DPNG_STATIC=ON -DPNG_TESTS=OFF -DPNG_TOOLS=OFF
      "-DZLIB_LIBRARY=$png_prefix/lib/libz.a" "-DZLIB_INCLUDE_DIR=$png_prefix/include")
  fi
  cmake -S "$build_dir/$source" -B "$build_dir/$source-build" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_MACOS_VERSION" \
    -DCMAKE_INSTALL_PREFIX="$png_prefix" "${options[@]}"
  cmake --build "$build_dir/$source-build" --parallel
  cmake --install "$build_dir/$source-build"
done
# Use -L/-l as for JPEG. Absolute .a operands make libtool nest the
# archives inside libMagickCore.a instead of linking them into magick.
# configure resets PNG_LIBS before calling pkg-config. Expose only libpng.
mkdir -p "$png_prefix/private-pc"
cat > "$png_prefix/private-pc/libpng.pc" <<EOF
Name: libpng
Description: Static PNG for the viewer
Version: $PNG_VERSION
Cflags: -I$png_prefix/include
Libs: -L$png_prefix/lib -lpng16 -lz
EOF
[[ -s "$png_prefix/lib/libpng16.a" && -s "$png_prefix/lib/libz.a" ]] || fail "Static PNG dependencies missing"
# The PNG coder also registers MNG and JNG. Keep those formats unavailable.
# Remove the two registration blocks before compilation, without taking a nested lock.
sed -i '' '/entry=AcquireMagickInfo("PNG","MNG",/,/RegisterMagickInfo(entry);/d
/entry=AcquireMagickInfo("PNG","JNG",/,/RegisterMagickInfo(entry);/d' "$im_source/coders/png.c"
sed -i '' 's/" jng"/""/' "$im_source/MagickCore/version.c"
sed -i '' 's/MAGICK_DELEGATES="$MAGICK_DELEGATES jng"/:/' "$im_source/configure"

install_prefix="$build_dir/imagemagick-install"
for configure_path in "$build_dir" "$im_source" "$jpeg_prefix" "$install_prefix"; do
  [[ "$configure_path" != *' '* ]] \
    || fail "ImageMagick configure source/build/install paths cannot contain spaces: $configure_path"
done

export CC=clang
export CXX=clang++
export MACOSX_DEPLOYMENT_TARGET="$MIN_MACOS_VERSION"
export CFLAGS="-O2 -arch arm64 -mmacosx-version-min=$MIN_MACOS_VERSION"
export CXXFLAGS="-O2 -arch arm64 -mmacosx-version-min=$MIN_MACOS_VERSION"
export CPPFLAGS="-I$jpeg_prefix/include -arch arm64 -mmacosx-version-min=$MIN_MACOS_VERSION"
export LDFLAGS="-L$jpeg_prefix/lib -L$png_prefix/lib -arch arm64 -mmacosx-version-min=$MIN_MACOS_VERSION"
export PKG_CONFIG_PATH="$png_prefix/private-pc:$jpeg_prefix/lib/pkgconfig"
export PKG_CONFIG_LIBDIR="$jpeg_prefix/lib/pkgconfig:/usr/lib/pkgconfig"
configure_log="$diagnostics_dir/configure.log"

(
  cd -- "$im_source"
  ./configure \
    --prefix="$install_prefix" \
    --disable-installed \
    --disable-openmp \
    --disable-shared \
    --enable-static \
    --disable-hdri \
    --with-quantum-depth=16 \
    --with-jpeg=yes \
    --without-modules \
    --without-perl \
    --without-magick-plus-plus \
    --without-autotrace \
    --without-bzlib \
    --without-djvu \
    --without-dmr \
    --without-dps \
    --without-fftw \
    --without-flif \
    --without-fontconfig \
    --without-fpx \
    --without-freetype \
    --without-gslib \
    --without-gvc \
    --without-heic \
    --without-jbig \
    --without-jxl \
    --without-lcms \
    --without-lqr \
    --without-lzma \
    --without-openexr \
    --without-openjp2 \
    --without-pango \
    --with-png=yes \
    --without-raqm \
    --without-raw \
    --without-rsvg \
    --without-tiff \
    --without-webp \
    --without-wmf \
    --without-x \
    --without-zip \
    --without-zstd \
    --disable-dependency-tracking 2>&1 | tee "$configure_log"
)

# Validate the configure summary before spending time compiling. These rows
# are emitted by ImageMagick 7.1.2-37's configure script.
validate_configure_row() {
  local row_first="$1"
  local row_second="$2"
  local expected_option="$3"
  local expected_result="$4"

  awk -v row_first="$row_first" -v row_second="$row_second" \
      -v expected_option="$expected_option" \
      -v expected_result="$expected_result" '
    $1 == row_first && (row_second == "" || $2 == row_second) {
      for (i=1; i<=NF; i++) if ($i == expected_option) option_found=1
      if (option_found && $NF == expected_result) found=1
    }
    END { exit !found }
  ' "$configure_log" || fail "ImageMagick configure did not confirm $row_first $row_second: $expected_option ($expected_result)."
}

validate_configure_row "Shared" "libraries" "--enable-shared=no" "no"
validate_configure_row "Static" "libraries" "--enable-static=yes" "yes"
validate_configure_row "Module" "support" "--with-modules=no" "no"
validate_configure_row "Quantum" "depth" "--with-quantum-depth=16" "16"
validate_configure_row "JPEG" "v1" "--with-jpeg=yes" "yes"
validate_configure_row "PNG" "" "--with-png=yes" "yes"
validate_configure_row "OpenMP" "" "--enable-openmp=no" "no"

(
  cd -- "$im_source"
  make --jobs="$(sysctl -n hw.ncpu)"
  make install
)

# Keep only the relocatable runtime tree and required notices/resources.
rm -rf "$stage_dir/distribution"
mkdir -p "$stage_dir/distribution"
distribution="$stage_dir/distribution"
[[ -x "$install_prefix/bin/magick" ]] \
  || fail "ImageMagick executable was not installed: $install_prefix/bin/magick"
[[ -d "$install_prefix/etc/ImageMagick-7" ]] \
  || fail "ImageMagick configuration directory is missing: $install_prefix/etc/ImageMagick-7"
[[ -d "$install_prefix/share/ImageMagick-7" ]] \
  || fail "ImageMagick share directory is missing: $install_prefix/share/ImageMagick-7"
configure_xml_generated="$im_source/config/configure.xml"
configure_xml_install="$install_prefix/lib/ImageMagick-7.1.2/config-Q16/configure.xml"
configure_xml_build_files="$(find "$build_dir" -type f -name configure.xml -print | sort)"
configure_xml_install_files="$(find "$install_prefix" -type f -name configure.xml -print | sort)"
printf 'configure.xml files in build tree (%s):\n' "$build_dir"
printf '%s\n' "${configure_xml_build_files:-<none>}"
printf 'configure.xml files in installation tree (%s):\n' "$install_prefix"
printf '%s\n' "${configure_xml_install_files:-<none>}"

print_stage_file_map() {
  local source_root="$1"
  local destination_root="$2"
  local source_file relative_path
  while IFS= read -r source_file; do
    relative_path="${source_file#"$source_root"/}"
    printf '  %s -> %s/%s\n' "$source_file" "$destination_root" "$relative_path"
  done < <(find "$source_root" -type f -print | sort)
}
printf 'Configuration files to stage (source -> destination):\n'
print_stage_file_map "$install_prefix/etc/ImageMagick-7" "$distribution/etc/ImageMagick-7"
print_stage_file_map "$install_prefix/share/ImageMagick-7" "$distribution/share/ImageMagick-7"
printf '  %s -> %s\n' "$configure_xml_install" "$distribution/share/ImageMagick-7/configure.xml"
printf '  %s -> %s\n' "$im_source/config/sRGB.icm" "$distribution/share/ImageMagick-7/sRGB.icm"

[[ -s "$configure_xml_generated" ]] \
  || fail "Generated configure.xml missing at expected path: $configure_xml_generated"
[[ -s "$configure_xml_install" ]] \
  || fail "Installed configure.xml missing at expected path: $configure_xml_install (found: ${configure_xml_install_files:-<none>})"
[[ -s "$im_source/config/sRGB.icm" ]] \
  || fail "ImageMagick sRGB profile is missing from the source archive: $im_source/config/sRGB.icm"

printf 'Staging executable: %s -> %s\n' \
  "$install_prefix/bin/magick" "$distribution/bin/magick"
mkdir -p "$distribution/bin"
cp -p "$install_prefix/bin/magick" "$distribution/bin/magick"
cp -R "$install_prefix/etc/ImageMagick-7" "$distribution/etc-ImageMagick-7"
cp -R "$install_prefix/share/ImageMagick-7" "$distribution/share-ImageMagick-7"
cp "$im_source/LICENSE.md" "$distribution/LICENSE-ImageMagick"
if [[ -f "$jpeg_source/LICENSE.md" ]]; then
  cp "$jpeg_source/LICENSE.md" "$distribution/LICENSE-libjpeg-turbo.md"
elif [[ -f "$jpeg_source/LICENSE" ]]; then
  cp "$jpeg_source/LICENSE" "$distribution/LICENSE-libjpeg-turbo.md"
else
  fail "Could not find a libjpeg-turbo license file at $jpeg_source/LICENSE.md or $jpeg_source/LICENSE"
fi
[[ -s "$jpeg_source/README.ijg" ]] \
  || fail "libjpeg-turbo IJG notice file is missing: $jpeg_source/README.ijg"
cp "$build_dir/libpng-$PNG_VERSION/LICENSE" "$distribution/LICENSE-libpng"
cp "$build_dir/zlib-$Z_VERSION/LICENSE" "$distribution/LICENSE-zlib"
cp "$jpeg_source/README.ijg" "$distribution/README.ijg"
cat > "$distribution/NOTICE.txt" <<EOF
Focus-Points ImageMagick macOS ARM64 distribution

ImageMagick $IM_VERSION license: LICENSE-ImageMagick
libpng $PNG_VERSION license: LICENSE-libpng
zlib $Z_VERSION license: LICENSE-zlib
libjpeg-turbo $JPEG_TURBO_VERSION license: LICENSE-libjpeg-turbo.md

This software is based in part on the work of the Independent JPEG Group.
EOF
cp "$im_source/config/sRGB.icm" "$distribution/share-ImageMagick-7/sRGB.icm"

# Put configuration/resource folders in the standard relative layout expected
# by an --disable-installed ImageMagick build.
mkdir -p "$distribution/etc" "$distribution/share"
mv "$distribution/etc-ImageMagick-7" "$distribution/etc/ImageMagick-7"
mv "$distribution/share-ImageMagick-7" "$distribution/share/ImageMagick-7"
cp -p "$configure_xml_install" "$distribution/share/ImageMagick-7/configure.xml"

printf 'Staged distribution tree before validation (%s):\n' "$distribution"
find "$distribution" -print | sort
[[ -x "$distribution/bin/magick" ]] \
  || fail "Staged ImageMagick executable is missing or not executable: $distribution/bin/magick"
for config_file in colors.xml delegates.xml log.xml mime.xml policy.xml \
    quantization-table.xml thresholds.xml type.xml type-apple.xml \
    type-dejavu.xml type-ghostscript.xml type-urw-base35.xml \
    type-urw-base35-type1.xml type-windows.xml; do
  [[ -s "$distribution/etc/ImageMagick-7/$config_file" ]] \
    || fail "Staged configuration file missing: $distribution/etc/ImageMagick-7/$config_file"
done
[[ -s "$distribution/share/ImageMagick-7/configure.xml" ]] \
  || fail "Staged configure.xml missing: $distribution/share/ImageMagick-7/configure.xml"
for locale_file in english.xml francais.xml locale.xml; do
  [[ -s "$distribution/share/ImageMagick-7/$locale_file" ]] \
    || fail "Staged locale resource missing: $distribution/share/ImageMagick-7/$locale_file"
done
[[ -s "$distribution/share/ImageMagick-7/sRGB.icm" ]] \
  || fail "Staged sRGB profile missing: $distribution/share/ImageMagick-7/sRGB.icm"
[[ -s "$distribution/LICENSE-ImageMagick" ]] \
  || fail "Staged ImageMagick license missing: $distribution/LICENSE-ImageMagick"
[[ -s "$distribution/LICENSE-libjpeg-turbo.md" ]] \
  || fail "Staged libjpeg-turbo license missing: $distribution/LICENSE-libjpeg-turbo.md"
[[ -s "$distribution/README.ijg" ]] \
  || fail "Staged IJG notice file missing: $distribution/README.ijg"
[[ -s "$distribution/NOTICE.txt" ]] \
  || fail "Staged third-party notice missing: $distribution/NOTICE.txt"

run_smoke_tests() {
  local root="$1"
  local test_dir="$2/test data with spaces"
  local magick="$root/bin/magick"
  local source_image="$test_dir/input photo.jpg"
  local output_image="$test_dir/drawn resized output.jpg"
  local script_file="$test_dir/plugin drawing commands.mgk"

  mkdir -p "$test_dir"
  local version_output
  version_output="$("$magick" -version)"
  printf '%s\n' "$version_output"
  grep -q 'Q16' <<<"$version_output" || fail "ImageMagick is not reporting Q16."
  if grep -qi 'OpenMP' <<<"$version_output"; then
    fail "ImageMagick unexpectedly reports OpenMP support."
  fi

  "$magick" -size 1200x800 xc:white \
    -fill '#245070' -draw 'rectangle 40,40 1160,760' \
    -quality 88 "$source_image"
  [[ -s "$source_image" ]] \
    || fail "Could not create test JPEG at expected path: $source_image"

  cat > "$script_file" <<EOF
-read "$source_image"
-resize 600x600
-fill none
-stroke red -fill red -draw "circle 100,100 103,100" -fill none
-strokewidth 2 -stroke yellow -draw "roundRectangle 160,80 320,220 1,1"
-strokewidth 2 -stroke blue -draw "polyline 450,80 420,85 415,125 445,120 450,80"
-quality 85
-write "$output_image"
EOF
  "$magick" -script "$script_file"
  [[ -s "$output_image" ]] \
    || fail "ImageMagick did not write the drawn JPEG output at expected path: $output_image"
  local source_format
  source_format="$("$magick" identify -format '%m' "$source_image")"
  [[ "$source_format" == "JPEG" ]] \
    || fail "Expected the test input to be JPEG; ImageMagick identified $source_image as $source_format"
  local dimensions
  dimensions="$("$magick" identify -format '%m %wx%h' "$output_image")"
  [[ "$dimensions" == "JPEG 600x400" ]] \
    || fail "Expected JPEG 600x400 output after reading and processing the input; got $dimensions"

  local fixture="$script_dir/../focus-mask-test.png"
  local png="$test_dir/Maske Grün.png" jpg="$test_dir/Größe.jpg"
  [[ "$(shasum -a 256 "$fixture" | awk '{print $1}')" == 725406d5e8af2413e629bc34e6720e74bb986698d4042bd10850b8820dc98009 ]] || fail "Wrong Focus Mask fixture"
  cp "$fixture" "$png"
  sed -e "1c\\
-read \"$png\"
" -e "\$c\\
-write \"$jpg\"
" "$script_file" > "$script_file.png-test"
  "$magick" -script "$script_file.png-test"
  [[ "$("$magick" identify -format '%m %wx%h %Q' "$jpg")" == 'JPEG 600x400 85' ]] || fail "PNG viewer conversion failed"
  echo "Focus Mask PNG viewer script passed"

  local format_output
  if ! format_output="$("$magick" -list format 2>&1)"; then
    printf 'Complete ImageMagick format list (%s):\n%s\n' "$magick" "$format_output"
    fail "ImageMagick -list format failed; see command output above."
  fi
  printf 'Complete ImageMagick format list (%s):\n%s\n' "$magick" "$format_output"
  awk '
    {
      has_jpeg=0
      has_read_write=0
      # Format and module identifiers occupy the first two columns; the mode
      # is column two when no module is listed, otherwise column three.
      for (i=1; i<=2 && i<=NF; i++) {
        token=toupper($i)
        if (token ~ /^JPEG[*]?$/) has_jpeg=1
      }
      for (i=2; i<=3 && i<=NF; i++) {
        token=toupper($i)
        if (token ~ /^RW[-+]?$/) has_read_write=1
      }
      if (has_jpeg && has_read_write) found=1
    }
    END { exit !found }
  ' <<<"$format_output" \
    || fail "JPEG format list lacks a JPEG identifier with read/write capability; inspect the complete format list above."

  if grep -Eq '^[[:space:]]*(MNG|JNG)[* ]' <<<"$format_output"; then fail "Unexpected network graphics format"; fi
  local configure_output
  mkdir -p "$test_dir/isolated home"
  if ! configure_output="$(env -u MAGICK_HOME -u MAGICK_CONFIGURE_PATH \
      -u XDG_CONFIG_HOME "HOME=$test_dir/isolated home" \
      "$magick" -list configure 2>&1)"; then
    printf 'ImageMagick configuration discovery output (%s):\n%s\n' "$magick" "$configure_output"
    fail "ImageMagick -list configure failed; see command output above."
  fi
  printf 'ImageMagick configuration discovery output (%s):\n%s\n' "$magick" "$configure_output"
  grep -Fq "$root/share/ImageMagick-7/configure.xml" <<<"$configure_output" \
    || fail "ImageMagick did not discover the staged configuration file: $root/share/ImageMagick-7/configure.xml"
  printf 'JPEG read/write, vector drawing, path-with-spaces and resize test passed (%s).\n' "$dimensions"
}

# Hide the original install tree before runtime checks. This ensures resource
# discovery can only succeed through the staged distribution, including after
# that distribution is relocated to a path containing spaces.
mv "$install_prefix" "$work_dir/imagemagick-install-hidden"
run_smoke_tests "$distribution" "$stage_dir/original test run"

architecture_info="$(lipo -archs "$distribution/bin/magick")"
printf 'Mach-O architectures:\n%s\n' "$architecture_info"
awk 'NF == 1 && $1 == "arm64" { found=1 } END { exit !found }' <<<"$architecture_info" \
  || fail "Expected an ARM64-only executable; lipo reported: $architecture_info"

deployment_info="$(otool -l "$distribution/bin/magick")"
printf 'Mach-O load commands (otool -l):\n%s\n' "$deployment_info"
deployment_target="$(awk '
  $1 == "cmd" && $2 == "LC_BUILD_VERSION" { build_version=1; legacy_version=0; next }
  $1 == "cmd" && $2 == "LC_VERSION_MIN_MACOSX" { legacy_version=1; build_version=0; next }
  build_version && $1 == "minos" { print $2; exit }
  legacy_version && $1 == "version" { print $2; exit }
' <<<"$deployment_info")"
[[ -n "$deployment_target" ]] \
  || fail "Could not read a macOS deployment target from otool output shown above."
printf 'Mach-O minimum macOS version parsed from otool output: %s\n' "$deployment_target"
[[ "$deployment_target" == "$MIN_MACOS_VERSION" ]] \
  || fail "Expected deployment target $MIN_MACOS_VERSION; got $deployment_target."

linked_libraries="$(otool -L "$distribution/bin/magick")"
printf 'Mach-O linked libraries (otool -L):\n%s\n' "$linked_libraries"
# Also reject SDK libz if the final link bypassed the pinned static archive.
if grep -Eq '/lib(png[0-9]*|z)(\.[0-9]+)*\.dylib[[:space:]]' <<<"$linked_libraries"; then
  fail "PNG and zlib must be linked statically from the private build prefix."
fi
unexpected_libraries="$(awk 'NR > 1 && $1 !~ /^\/System\/Library\// && $1 !~ /^\/System\/Volumes\/Preboot\/Cryptexes\/OS\/System\/Library\// && $1 !~ /^\/usr\/lib\//' <<<"$linked_libraries")"
[[ -z "$unexpected_libraries" ]] \
  || fail "Found non-system runtime library dependencies in the otool output shown above:\n$unexpected_libraries"

# Relocate the staged tree into another path containing spaces and rerun the
# actual processing test to catch hard-coded build/install paths.
relocated="$stage_dir/relocated plugin installation/ImageMagick"
mkdir -p "$(dirname "$relocated")"
cp -R "$distribution" "$relocated"
run_smoke_tests "$relocated" "$stage_dir/relocated test run"

cp -R "$distribution" "$output_dir"
printf 'Production distribution staged at: %s\n' "$output_dir"
du -sh "$output_dir"
du -h "$output_dir/bin/magick"
find "$output_dir" -type f -print | sort

COPYFILE_DISABLE=1 tar -czf "$archive_path" -C "$(dirname "$output_dir")" "$(basename "$output_dir")"
[[ -s "$archive_path" ]] || fail "Distribution archive was not created: $archive_path"
archive_listing="$(tar -tzf "$archive_path")"
printf 'Complete distribution archive listing (%s):\n%s\n' "$archive_path" "$archive_listing"
while IFS= read -r archive_member; do
  case "$archive_member" in
    macos-arm64|macos-arm64/*) ;;
    *) fail "Unexpected path in distribution archive: $archive_member" ;;
  esac
  case "/$archive_member/" in
    */../*|*/./*) fail "Unsafe path in distribution archive: $archive_member" ;;
  esac
done <<<"$archive_listing"
for required_member in \
    macos-arm64/bin/magick \
    macos-arm64/etc/ImageMagick-7/policy.xml \
    macos-arm64/share/ImageMagick-7/configure.xml \
    macos-arm64/LICENSE-ImageMagick \
    macos-arm64/LICENSE-libjpeg-turbo.md \
    macos-arm64/LICENSE-libpng \
    macos-arm64/LICENSE-zlib \
    macos-arm64/README.ijg \
    macos-arm64/NOTICE.txt; do
  grep -Fxq "$required_member" <<<"$archive_listing" \
    || fail "Distribution archive is missing required path: $required_member"
done

archive_extract="$stage_dir/archive extraction"
mkdir -p "$archive_extract"
tar -xzf "$archive_path" -C "$archive_extract"
archive_output="$archive_extract/macos-arm64"
[[ -d "$archive_output" ]] \
  || fail "Extracted archive is missing its macos-arm64 root: $archive_output"
diff -r "$output_dir" "$archive_output" \
  || fail "Extracted archive contents differ from the staged distribution."
[[ -x "$output_dir/bin/magick" ]] \
  || fail "Staged ImageMagick executable is not executable: $output_dir/bin/magick"
[[ -x "$archive_output/bin/magick" ]] \
  || fail "Extracted ImageMagick executable is not executable: $archive_output/bin/magick"
staged_mode="$(stat -f '%Lp' "$output_dir/bin/magick")"
archive_mode="$(stat -f '%Lp' "$archive_output/bin/magick")"
printf 'ImageMagick executable mode: staged=%s archive=%s\n' "$staged_mode" "$archive_mode"
[[ "$staged_mode" == "$archive_mode" ]] \
  || fail "Archive extraction changed the ImageMagick executable mode."
run_smoke_tests "$archive_output" "$stage_dir/archive test run"

printf 'Production ImageMagick archive verified: %s\n' "$archive_path"
du -h "$archive_path"
