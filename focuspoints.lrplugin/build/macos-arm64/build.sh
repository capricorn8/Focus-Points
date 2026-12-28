#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
LOCK_FILE="$SCRIPT_DIR/requirements.lock"
PYTHON_BIN="${1:-python3}"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "This build script requires macOS." >&2
  exit 1
fi
if [[ "$(uname -m)" != "arm64" ]]; then
  echo "This build requires an Apple Silicon (arm64) runner; found $(uname -m)." >&2
  exit 1
fi

"$PYTHON_BIN" -c 'import platform, sys; details = "{}.{}.{}|{}|{}".format(*sys.version_info[:3], platform.python_implementation(), platform.machine()); print("Build Python: " + details); assert sys.version_info[:3] == (3, 12, 10), "Expected CPython 3.12.10"; assert platform.python_implementation() == "CPython", "Expected CPython"; assert platform.machine() == "arm64", "Expected arm64 Python"'

TEMP_PARENT="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
BUILD_ROOT="$(mktemp -d "$TEMP_PARENT/focusmask-macos-arm64.XXXXXX")"
trap 'rm -rf -- "$BUILD_ROOT"' EXIT
VENV_PATH="$BUILD_ROOT/venv"
VENV_PYTHON="$VENV_PATH/bin/python"
STAGE_ROOT="$BUILD_ROOT/stage"
DIST_ROOT="$STAGE_ROOT/dist"
WORK_ROOT="$STAGE_ROOT/work"
STAGED_APP="$DIST_ROOT/FocusMaskProcessor"

inputs="$("$PYTHON_BIN" "$SCRIPT_DIR/inputs.py")"
read -r OPENSSL_VERSION SOURCE DIGEST WHEEL <<< "$inputs"
export OPENSSL_VERSION
NATIVE="$BUILD_ROOT/openssl"
mkdir "$NATIVE"
(
  cd "$NATIVE"
  curl --proto '=https' --proto-redir '=https' -fsSL --retry 2 "$SOURCE" -o source.tar.gz
  echo "$DIGEST  source.tar.gz" | shasum -a 256 -c -
  tar -xzf source.tar.gz --strip-components=1
  ./Configure darwin64-arm64-cc shared --prefix="$NATIVE/install"
  make -j 3 build_libs > "$BUILD_ROOT/openssl-build.log" || { tail -100 "$BUILD_ROOT/openssl-build.log"; exit 1; }
  for lib in libcrypto.3.dylib libssl.3.dylib; do
    [[ "$(lipo -archs "$lib")" == arm64 ]]
  done
)

"$PYTHON_BIN" -m venv "$VENV_PATH"
"$VENV_PYTHON" -m pip install --disable-pip-version-check --no-cache-dir --upgrade "pip==26.0.1"
grep -v '^opencv-python-headless==' "$LOCK_FILE" > "$BUILD_ROOT/packages.txt"
"$VENV_PYTHON" -m pip install --disable-pip-version-check --no-cache-dir --only-binary=:all: --no-deps --constraint "$LOCK_FILE" --requirement "$BUILD_ROOT/packages.txt" "$SCRIPT_DIR/$WHEEL"
"$VENV_PYTHON" -m pip check
"$VENV_PYTHON" -m pip list --format=freeze

TEST_ASSETS=(
  "assets/imgs/corner/red/normal_fat_0.png|assets/imgs/corner/red"
  "assets/imgs/corner/blue/normal_90.png|assets/imgs/corner/blue"
  "assets/imgs/center/green/normal.png|assets/imgs/center/green"
  "assets/imgs/corner/yellow/normal_270.png|assets/imgs/corner/yellow"
  "assets/imgs/corner/grey/normal_0.png|assets/imgs/corner/grey"
)
PYINSTALLER_ARGS=(
  -m PyInstaller
  --clean
  --noconfirm
  --onedir
  --console
  --target-architecture arm64
  --runtime-hook "$SCRIPT_DIR/check_runtime.py"
  --add-binary "$NATIVE/libcrypto.3.dylib:."
  --add-binary "$NATIVE/libssl.3.dylib:."
  --name FocusMaskProcessor
  --distpath "$DIST_ROOT"
  --workpath "$WORK_ROOT"
  --specpath "$BUILD_ROOT"
)
for asset_entry in "${TEST_ASSETS[@]}"; do
  asset_source="${asset_entry%%|*}"
  asset_target="${asset_entry#*|}"
  asset_path="$PLUGIN_ROOT/$asset_source"
  if [[ ! -f "$asset_path" ]]; then
    echo "Required marker test asset not found: $asset_path" >&2
    exit 1
  fi
  PYINSTALLER_ARGS+=(--add-data "$asset_path:$asset_target")
done
PYINSTALLER_ARGS+=("$PLUGIN_ROOT/FocusMaskResize.py")

(
  cd "$PLUGIN_ROOT"
  "$VENV_PYTHON" "${PYINSTALLER_ARGS[@]}"
)

STAGED_EXECUTABLE="$STAGED_APP/FocusMaskProcessor"
if [[ ! -x "$STAGED_EXECUTABLE" ]]; then
  echo "PyInstaller did not create an executable FocusMaskProcessor." >&2
  exit 1
fi
STAGED_ARCHS="$(lipo -archs "$STAGED_EXECUTABLE")"
if [[ "$STAGED_ARCHS" != "arm64" ]]; then
  echo "Expected an arm64-only executable; found architectures: $STAGED_ARCHS" >&2
  exit 1
fi
file "$STAGED_EXECUTABLE"

OUTPUT_PARENT="$PLUGIN_ROOT/bin/FocusMaskProcessor"
OUTPUT_ROOT="$OUTPUT_PARENT/macos-arm64"
PACKAGE_ARCHIVE="$OUTPUT_PARENT/FocusMaskProcessor-macos-arm64.tar.gz"
mkdir -p "$OUTPUT_PARENT"
rm -rf -- "$OUTPUT_ROOT"
rm -f -- "$PACKAGE_ARCHIVE"
mkdir -p "$OUTPUT_ROOT"
cp -R "$STAGED_APP/." "$OUTPUT_ROOT/"

PROCESSOR="$OUTPUT_ROOT/FocusMaskProcessor"
if [[ ! -x "$PROCESSOR" ]]; then
  echo "The staged processor executable is missing after copy." >&2
  exit 1
fi

# PyInstaller signs individual Mach-O files before assembling the framework.
# Seal the final bundle once. Never repair signatures in the extraction test.
check_signatures() {
  "$VENV_PYTHON" - "$1" "$2" <<'PY'
from pathlib import Path
import subprocess
import sys

root = Path(sys.argv[1])
stage = sys.argv[2]
framework = root / "_internal/Python.framework"
versions = framework / "Versions"
version = versions / f"{sys.version_info.major}.{sys.version_info.minor}"
binary = version / "Python"
processor = root / "FocusMaskProcessor"


def codesign(action, path, *options):
    result = subprocess.run(["/usr/bin/codesign", *options, path])
    if result.returncode:
        raise SystemExit(f"{stage}: {action} failed for {path} (exit {result.returncode})")


for directory in (framework, versions, version, version / "Resources"):
    if directory.is_symlink() or not directory.is_dir():
        raise SystemExit(f"{stage}: expected framework directory at {directory}")
for path in (binary, version / "Resources/Info.plist"):
    if path.is_symlink() or not path.is_file():
        raise SystemExit(f"{stage}: missing framework file at {path}")
for link, target in (
    (versions / "Current", version),
    (framework / "Python", binary),
    (framework / "Resources", version / "Resources"),
    (root / "_internal/Python", binary),
):
    if not link.is_symlink() or link.resolve() != target.resolve():
        raise SystemExit(f"{stage}: expected {link} to resolve to {target}")

if stage == "staged":
    print(f"Ad-hoc signing {version}", flush=True)
    codesign("framework signing", version, "--force", "--sign", "-", "--timestamp=none")

seal = version / "_CodeSignature/CodeResources"
if not seal.is_file() or not seal.stat().st_size:
    raise SystemExit(f"{stage}: missing or empty framework resource seal at {seal}")


def verify(path):
    codesign("signature verification", path, "--verify", "--deep", "--strict", "--verbose=4")


# Keep Python in its framework context. Check real files once, skipping aliases.
for path in (processor, framework, version, binary):
    verify(path)

# Thin and universal Mach-O headers, both widths and byte orders.
magic = {"cffaedfe", "cefaedfe", "feedface", "feedfacf",
         "cafebabe", "cafebabf", "bebafeca", "bfbafeca"}
count = 0
for path in sorted(root.rglob("*")):
    if path.is_symlink() or not path.is_file() or path in (processor, binary):
        continue
    with path.open("rb") as stream:
        header = stream.read(4).hex()
    if header in magic or path.suffix in (".so", ".dylib"):
        verify(path)
        count += 1
print(f"{stage}: verified processor, Python framework, version, binary and {count} other native files")
PY
}

for lib in libcrypto.3.dylib libssl.3.dylib; do
  cmp <(dwarfdump --uuid "$NATIVE/$lib" | cut -d' ' -f2) <(dwarfdump --uuid "$OUTPUT_ROOT/_internal/$lib" | cut -d' ' -f2)
  [[ -n "$(dwarfdump --uuid "$NATIVE/$lib")" ]]
done
check_signatures "$OUTPUT_ROOT" staged
# Actions' ZIP artifact transport resets executable permissions. Preserve the
# onedir mode bits inside a tarball, then upload that archive as the artifact.
COPYFILE_DISABLE=1 tar -czf "$PACKAGE_ARCHIVE" -C "$OUTPUT_PARENT" macos-arm64
if [[ ! -s "$PACKAGE_ARCHIVE" ]]; then
  echo "The downloadable processor archive was not created." >&2
  exit 1
fi


SMOKE_ROOT="$BUILD_ROOT/smoke output"
MARKER_TEST_ROOT="$SMOKE_ROOT/marker test"
WORKING_DIR="$BUILD_ROOT/working directory outside plugin root"
mkdir -p "$WORKING_DIR"
cd "$WORKING_DIR"
(
  "$PROCESSOR" test-markers "$MARKER_TEST_ROOT"
)

assert_png() {
  local image_path="$1"
  local expected_width="$2"
  local expected_height="$3"
  local expected_channels="$4"
  "$VENV_PYTHON" - "$image_path" "$expected_width" "$expected_height" "$expected_channels" <<'PY'
import sys
import cv2
import numpy as np

path, expected_width, expected_height, expected_channels = sys.argv[1:]
expected_width = int(expected_width)
expected_height = int(expected_height)
expected_channels = int(expected_channels)
with open(path, "rb") as image_file:
    if image_file.read(8) != b"\x89PNG\r\n\x1a\n":
        raise SystemExit("Not a PNG file: " + path)
encoded = np.fromfile(path, dtype=np.uint8)
image = cv2.imdecode(encoded, cv2.IMREAD_UNCHANGED)
if image is None:
    raise SystemExit("OpenCV could not decode: " + path)
height, width = image.shape[:2]
channels = 1 if image.ndim == 2 else image.shape[2]
if (width, height, channels) != (expected_width, expected_height, expected_channels):
    raise SystemExit("Unexpected image shape for {}: {}x{}, {} channels".format(path, width, height, channels))
print("Verified PNG: {} ({}x{}, {} channels)".format(path, width, height, channels))
PY
}

SOURCE_IMAGE="$MARKER_TEST_ROOT/marker-test-source-400x300.png"
RESIZED_IMAGE="$SMOKE_ROOT/resized-200x150.png"
RESPONSE_MAP="$SMOKE_ROOT/response.npy"
MASK_ALPHA="$SMOKE_ROOT/mask-alpha.png"
"$PROCESSOR" resize "$SOURCE_IMAGE" "$RESIZED_IMAGE" 200 150
assert_png "$RESIZED_IMAGE" 200 150 3

"$PROCESSOR" analyze "$SOURCE_IMAGE" "$RESPONSE_MAP" Max Laplacian 1.0 0.0
"$VENV_PYTHON" - "$RESPONSE_MAP" <<'PY'
import sys
import numpy as np

response = np.load(sys.argv[1], allow_pickle=False)
if response.shape != (300, 400) or response.ndim != 2 or not np.isfinite(response).all():
    raise SystemExit("Invalid analyzed response map: {}".format(response.shape))
print("Verified response map: {}".format(response.shape))
PY

for method in Tenengrad Combined "Multi-scale Tenengrad"; do
  method_response="$SMOKE_ROOT/response-$method.npy"
  "$PROCESSOR" analyze "$SOURCE_IMAGE" "$method_response" Max "$method" 0.5 0.5
  "$VENV_PYTHON" - "$method_response" <<'PY'
import sys
import numpy as np

response = np.load(sys.argv[1], allow_pickle=False)
if response.shape != (300, 400) or response.ndim != 2 or not np.isfinite(response).all():
    raise SystemExit("Invalid analyzed response map: {}".format(response.shape))
PY
done

"$PROCESSOR" render "$RESPONSE_MAP" "$MASK_ALPHA" Max Laplacian 5 1.0
assert_png "$MASK_ALPHA" 400 300 1

COMPOSITE_PATHS=(
  "$SMOKE_ROOT/composite-green.png"
  "$SMOKE_ROOT/composite-red.png"
  "$SMOKE_ROOT/composite-yellow.png"
  "$SMOKE_ROOT/composite-cyan.png"
  "$SMOKE_ROOT/composite-magenta.png"
  "$SMOKE_ROOT/composite-white.png"
)
"$PROCESSOR" composite "$SOURCE_IMAGE" "$MASK_ALPHA" Max 0.4 "${COMPOSITE_PATHS[@]}"
for composite_path in "${COMPOSITE_PATHS[@]}"; do
  assert_png "$composite_path" 400 300 3
done

for output_size in 400x300 800x600; do
  for marker_style in corner-icons solid-rectangles; do
    descriptor="$MARKER_TEST_ROOT/markers-$marker_style-$output_size.json"
    cli_descriptor="$MARKER_TEST_ROOT/cli-$marker_style-$output_size.json"
    cli_output="$MARKER_TEST_ROOT/cli-$marker_style-$output_size.png"
    cli_overlay="$MARKER_TEST_ROOT/cli-$marker_style-$output_size-overlay.png"
    "$VENV_PYTHON" - "$descriptor" "$cli_descriptor" "$cli_output" "$cli_overlay" <<'PY'
import json
import sys

source_path, descriptor_path, output_path, overlay_path = sys.argv[1:]
with open(source_path, "r", encoding="utf-8") as source_file:
    descriptor = json.load(source_file)
descriptor["outputImagePath"] = output_path
descriptor["overlayImagePath"] = overlay_path
with open(descriptor_path, "w", encoding="utf-8") as output_file:
    json.dump(descriptor, output_file, indent=2)
PY
    (
      cd "$WORKING_DIR"
      "$PROCESSOR" render-markers "$cli_descriptor"
    )
    if [[ "$output_size" == "400x300" ]]; then
      assert_png "$cli_output" 400 300 3
      assert_png "$cli_overlay" 400 300 4
    else
      assert_png "$cli_output" 800 600 3
      assert_png "$cli_overlay" 800 600 4
    fi
  done
done

ARCHIVE_TEST_ROOT="$BUILD_ROOT/archive extraction"
mkdir -p "$ARCHIVE_TEST_ROOT"
tar -xzf "$PACKAGE_ARCHIVE" -C "$ARCHIVE_TEST_ROOT"
ARCHIVE_EXECUTABLE="$ARCHIVE_TEST_ROOT/macos-arm64/FocusMaskProcessor"
if [[ ! -x "$ARCHIVE_EXECUTABLE" ]]; then
  echo "The downloadable archive did not preserve the executable permission." >&2
  exit 1
fi
check_signatures "$ARCHIVE_TEST_ROOT/macos-arm64" extracted
ARCHIVE_MARKER_TEST_ROOT="$BUILD_ROOT/archive marker test"
(
  cd "$WORKING_DIR"
  FOCUSMASK_CHECK_OPENSSL="$OPENSSL_VERSION" "$ARCHIVE_EXECUTABLE" test-markers "$ARCHIVE_MARKER_TEST_ROOT"
)
assert_png "$ARCHIVE_MARKER_TEST_ROOT/markers-corner-icons-400x300.png" 400 300 3
assert_png "$ARCHIVE_MARKER_TEST_ROOT/markers-corner-icons-400x300-overlay.png" 400 300 4

echo "macOS ARM64 processor created at: $OUTPUT_ROOT"
echo "Downloadable onedir archive created at: $PACKAGE_ARCHIVE"
"$VENV_PYTHON" "$SCRIPT_DIR/validate_native.py" "$ARCHIVE_EXECUTABLE" "$SOURCE_IMAGE" "$BUILD_ROOT"
"$VENV_PYTHON" "$SCRIPT_DIR/compare_m2.py" "$ARCHIVE_EXECUTABLE" "$BUILD_ROOT"
echo "Extracted processor checks passed."
