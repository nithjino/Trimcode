# shellcheck shell=bash
# Shared environment for VideoConverter scripts. Source it; do not execute it.
# Pins the recorded Xcode (Xcode 27, Swift 6.4) and fails clearly when it is unavailable.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
export REPO_ROOT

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
    echo "$DERIVED_DATA_DIR/Build/Products/$configuration/VideoConverter.app"
}

vc_summary() {
    echo "==> $*"
}
