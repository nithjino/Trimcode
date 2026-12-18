#!/usr/bin/env bash
# Fast unit tests: ConversionCore and ConversionRuntime (Swift Testing) with no external tools.
# External-FFmpeg suites are skipped here (VC_FFMPEG/VC_FFPROBE are cleared), never faked.
# shellcheck source=lib/env.sh disable=SC1091
source "$(dirname "$0")/lib/env.sh"

out="$ARTIFACTS_DIR/unit"
mkdir -p "$out"
log="$out/test-unit.log"
vc_summary "swift test --package-path Packages/ConversionKit (log: $log)"
status=0
env -u VC_FFMPEG -u VC_FFPROBE swift test --package-path "$PACKAGE_PATH" >"$log" 2>&1 || status=$?
grep -E "^(✔|✘|↳ Target)|Test run with|error:|warning:|skipped" "$log" | grep -vE "^✔ Test [a-zA-Z]+\(\) passed" | tail -30 || true
if [[ $status -ne 0 ]]; then
    vc_summary "UNIT TESTS FAILED (exit $status)" >&2
    exit $status
fi

# App unit tests: a hostless bundle that compiles the app's sources (no window is launched).
app_log="$out/test-app-unit.log"
vc_summary "xcodebuild test -only-testing:VideoConverterTests (log: $app_log)"
vc_xcodebuild -configuration Debug -only-testing:VideoConverterTests test >"$app_log" 2>&1 || status=$?
grep -E "^(✘|✔ Suite)|Test run with|error:" "$app_log" | grep -vE "DVTPlugIn|CoreSimulator|CoreDevice" | tail -20 || true
if [[ $status -ne 0 ]]; then
    vc_summary "APP UNIT TESTS FAILED (exit $status)" >&2
    exit $status
fi
vc_summary "UNIT TESTS PASSED"
