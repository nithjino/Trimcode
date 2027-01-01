#!/usr/bin/env bash
# Fast unit tests: ConversionCore and ConversionRuntime (Swift Testing) with no external tools.
# External-FFmpeg suites are skipped here (VC_FFMPEG/VC_FFPROBE are cleared), never faked.
# shellcheck source=lib/env.sh disable=SC1091
source "$(dirname "$0")/lib/env.sh"

out="$ARTIFACTS_DIR/unit"
mkdir -p "$out"
log="$out/test-unit.log"
app_log="$out/test-app-unit.log"
status=0

# The Linux app's tests, at the same time as the package's.
if [[ "$(uname)" == Linux ]]; then
    vc_summary "swift test (the app, log: $app_log)"
    { swift build --build-tests --package-path "$REPO_ROOT" &&
        vc_private_desktop env -u VC_FFMPEG -u VC_FFPROBE swift test --skip-build --package-path "$REPO_ROOT"; } >"$app_log" 2>&1 &
    app_tests=$!
fi

vc_summary "swift test --package-path Packages/ConversionKit (log: $log)"
env -u VC_FFMPEG -u VC_FFPROBE swift test --package-path "$PACKAGE_PATH" >"$log" 2>&1 || status=$?
grep -E "^(✔|✘|↳ Target)|Test run with|error:|warning:|skipped" "$log" | grep -vE "^✔ Test [a-zA-Z]+\(\) passed" | tail -30 || true
if [[ $status -ne 0 ]]; then
    vc_summary "UNIT TESTS FAILED (exit $status)" >&2
    exit $status
fi

if [[ "$(uname)" == Linux ]]; then
    wait "$app_tests" || status=$?
    grep -E "^✘|Test run with|error:" "$app_log" | tail -20 || true
    if [[ $status -ne 0 ]]; then
        vc_summary "APP UNIT TESTS FAILED (exit $status)" >&2
        exit $status
    fi
    if ! grep -q 'Suite "Widgets and the model" passed' "$app_log"; then
        vc_summary "widget tests BLOCKED: install xorg-x11-server-Xvfb and dbus-daemon" >&2
    fi
    vc_summary "UNIT TESTS PASSED"
    exit 0
fi

# App unit tests: a hostless bundle that compiles the app's sources (no window is launched).
vc_summary "xcodebuild test -only-testing:VideoConverterTests (log: $app_log)"
vc_xcodebuild -configuration Debug -only-testing:VideoConverterTests test >"$app_log" 2>&1 || status=$?
grep -E "^(✘|✔ Suite)|Test run with|error:" "$app_log" | grep -vE "DVTPlugIn|CoreSimulator|CoreDevice" | tail -20 || true
if [[ $status -ne 0 ]]; then
    vc_summary "APP UNIT TESTS FAILED (exit $status)" >&2
    exit $status
fi
vc_summary "UNIT TESTS PASSED"
