# shellcheck shell=bash
# Shared environment for VideoConverter scripts. Source it; do not execute it.
# Pins the recorded Xcode (Xcode 27, Swift 6.4) and fails clearly when it is unavailable.
# On Linux it only checks for Swift 6.3 or later.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
export REPO_ROOT

if [[ "$(uname)" == Linux ]]; then
    swift_version_line="$(grep -m1 'Swift version' <<<"$(swift --version 2>/dev/null)" || true)"
    if [[ ! "$swift_version_line" =~ Swift\ version\ ([0-9]+)\.([0-9]+) ]] ||
        ((BASH_REMATCH[1] * 100 + BASH_REMATCH[2] < 603)); then
        echo "error: expected Swift 6.3 or later, found: ${swift_version_line:-none}" >&2
        exit 69
    fi
else
# Recorded toolchain. Override VC_DEVELOPER_DIR deliberately, never implicitly.
VC_DEVELOPER_DIR="${VC_DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
VC_EXPECTED_SWIFT_MAJOR_MINOR="${VC_EXPECTED_SWIFT_MAJOR_MINOR:-6.4}"

if [[ ! -d "$VC_DEVELOPER_DIR" ]]; then
    echo "error: Xcode developer directory not found: $VC_DEVELOPER_DIR" >&2
    echo "       Install Xcode 27 (Swift 6.4) or set VC_DEVELOPER_DIR." >&2
    exit 69
fi
export DEVELOPER_DIR="$VC_DEVELOPER_DIR"

# xcrun's default SDK lookup on the recorded machine resolves to Command Line Tools;
# pin the macOS SDK from the selected Xcode explicitly.
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export SDKROOT
case "$SDKROOT" in
    "$DEVELOPER_DIR"/*) ;;
    *) echo "error: macOS SDK resolved outside the selected Xcode: $SDKROOT" >&2; exit 69 ;;
esac

swift_version_line="$(grep -m1 'Swift version' <<<"$(xcrun swift --version 2>/dev/null)" || true)"
if [[ "$swift_version_line" != *"Swift version ${VC_EXPECTED_SWIFT_MAJOR_MINOR}"* ]]; then
    echo "error: expected Swift ${VC_EXPECTED_SWIFT_MAJOR_MINOR}, found: ${swift_version_line:-none}" >&2
    exit 69
fi
fi # Linux or macOS

ARTIFACTS_DIR="${VC_ARTIFACTS_DIR:-$REPO_ROOT/artifacts}"
DERIVED_DATA_DIR="${VC_DERIVED_DATA_DIR:-$REPO_ROOT/DerivedData}"
PACKAGE_PATH="$REPO_ROOT/Packages/ConversionKit"
export ARTIFACTS_DIR DERIVED_DATA_DIR PACKAGE_PATH

vc_xcodebuild() {
    xcodebuild \
        -project "$REPO_ROOT/VideoConverter.xcodeproj" \
        -scheme VideoConverter \
        -destination 'platform=macOS,arch=arm64' \
        -derivedDataPath "$DERIVED_DATA_DIR" \
        "$@"
}

vc_app_path() {
    local configuration="${1:-Debug}"
    echo "$DERIVED_DATA_DIR/Build/Products/$configuration/Trimcode.app"
}

vc_summary() {
    echo "==> $*"
}

# Linux: runs the app's tests on a private display, message bus, and folders, so they never open
# on the owner's desktop or change their settings. Without xvfb-run and dbus-run-session the window
# tests are skipped; the caller must report that as BLOCKED.
vc_private_desktop() {
    local folder command=("$@") status=0
    folder="$(mktemp -d)"
    mkdir -m 700 "$folder/run"
    if command -v xvfb-run >/dev/null && command -v dbus-run-session >/dev/null; then
        command=(xvfb-run -a -s "-screen 0 1400x6500x24" dbus-run-session -- "$@")
    fi
    env -u WAYLAND_DISPLAY -u DISPLAY XDG_RUNTIME_DIR="$folder/run" XDG_CONFIG_HOME="$folder/config" XDG_DATA_HOME="$folder/data" \
        XDG_CACHE_HOME="$folder/cache" GDK_BACKEND=x11 GDK_DEBUG=no-portals GDK_DISABLE=dmabuf GSK_RENDERER=cairo GTK_A11Y=none "${command[@]}" || status=$?
    rm -rf "${folder:?}"
    return $status
}
