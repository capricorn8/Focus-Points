#!/bin/bash
# Validation only. No signing, source compilation, or PyInstaller execution.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
[[ "$(uname -m)" == arm64 && "$(sw_vers -productVersion)" == 15.* ]]
python3 -c 'import sys; assert sys.version_info[:3]==(3,12,10) and __debug__'
BUILD_ROOT="$(mktemp -d)"
VENV_PATH="$BUILD_ROOT/venv"
VENV_PYTHON="$VENV_PATH/bin/python"
LOCK_FILE="$SCRIPT_DIR/requirements.lock"
inputs="$(python3 "$SCRIPT_DIR/inputs.py")"
read -r OPENSSL_VERSION SOURCE DIGEST WHEEL <<< "$inputs"
python3 -m venv "$VENV_PATH"
"$VENV_PYTHON" -m pip install --disable-pip-version-check pip==26.0.1
grep -v '^opencv-python-headless==' "$LOCK_FILE" > "$BUILD_ROOT/packages.txt"
"$VENV_PYTHON" -m pip install --only-binary=:all: --no-deps --constraint "$LOCK_FILE" --requirement "$BUILD_ROOT/packages.txt" "$SCRIPT_DIR/$WHEEL"
"$VENV_PYTHON" -m pip check
"$VENV_PYTHON" -m pip list --format=freeze
# Reuse only the two existing verification functions, never source the build.
sed -n '/^check_signatures() {$/,/^}$/p; /^assert_png() {$/,/^}$/p' "$SCRIPT_DIR/build.sh" > "$BUILD_ROOT/checks.sh"
source "$BUILD_ROOT/checks.sh"
dir="$BUILD_ROOT/archive extraction"
mkdir "$dir"
tar -xzf "$1" -C "$dir"
base="$dir/macos-arm64"
exe="$base/FocusMaskProcessor"
[[ -x "$exe" ]]
cd "$BUILD_ROOT"
check_signatures "$base" extracted
for lib in libcrypto.3.dylib libssl.3.dylib; do
  dwarfdump --uuid "$base/_internal/$lib"
done
# The frozen hook is immutable. Use the actual extension files in a clean,
# version-matched interpreter, then exercise the untouched executable.
FOCUSMASK_CHECK_OPENSSL="$OPENSSL_VERSION" "$VENV_PYTHON" -I -S -B "$SCRIPT_DIR/check_runtime.py" "$base/_internal"
markers="$BUILD_ROOT/marker test"
"$exe" test-markers "$markers"
assert_png "$markers/markers-corner-icons-400x300.png" 400 300 3
assert_png "$markers/markers-corner-icons-400x300-overlay.png" 400 300 4
"$VENV_PYTHON" "$SCRIPT_DIR/validate_native.py" "$exe" "$markers/marker-test-source-400x300.png" "$BUILD_ROOT"
"$VENV_PYTHON" "$SCRIPT_DIR/compare_m2.py" "$exe" "$BUILD_ROOT"
echo "Archive validation passed"
