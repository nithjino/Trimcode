#!/usr/bin/env bash
# Runs the XCUITest target through the shared scheme and exports screenshot attachments.
# Requires macOS UI-automation permission for the test runner (granted interactively once).
# Usage: scripts/test-ui.sh [-only-testing:VideoConverterUITests/Class/test ...]
# shellcheck disable=SC1091
source "$(dirname "$0")/lib/env.sh"

out="$ARTIFACTS_DIR/ui"
result="$out/VideoConverterUITests.xcresult"
rm -rf "$result" "$out/attachments"
mkdir -p "$out"
log="$out/test-ui.log"

fixtures="$ARTIFACTS_DIR/fixtures"
if [[ ! -f "$fixtures/av-basic.mp4" || ! -f "$fixtures/long-av.mp4" ]]; then
    vc_summary "fixtures missing in $fixtures: conversion UI tests will SKIP (run scripts/make-fixtures.sh first)" >&2
fi
# Stage fixtures in the runner's container (M5 finding). If the repository is in a privacy-protected
# folder (~/Documents, ~/Desktop, ~/Downloads, iCloud Drive), a freshly built, ad-hoc signed app
# launched by XCUITest blocks in open() on a pending folder-access consent prompt, and the consent
# never sticks because the app's identity is its cdhash, which changes on every build. The repo now
# lives in ~/Projects (2026-11-09); staging stays so a checkout anywhere still works. The runner's own
# temp folder is readable by the sandboxed runner and the app.
# The sandboxed runner's temp folder (fixtures in, kept output back out).
runner_tmp="$HOME/Library/Containers/local.videoconverter.VideoConverterUITests.xctrunner/Data/tmp"
staged="$runner_tmp/VCFixtures"
if [[ -d "$fixtures" ]]; then
    mkdir -p "$staged"
    rsync -a --delete "$fixtures/" "$staged/"
    vc_summary "fixtures staged for the UI runner: $staged"
fi
vc_summary "Running UI tests (log: $log)"
status=0
# TEST_RUNNER_-prefixed variables reach the UI test runner without the prefix.
# UI tests only by default; app unit tests run in test-unit.sh.
selection=("$@")
[[ ${#selection[@]} -eq 0 ]] && selection=(-only-testing:VideoConverterUITests)
TEST_RUNNER_VC_FIXTURES="$staged" TEST_RUNNER_VC_KEEP_OUTPUT=YES vc_xcodebuild -configuration Debug -resultBundlePath "$result" "${selection[@]}" test >"$log" 2>&1 || status=$?

grep -E "Test Case .*(passed|failed|skipped)|error:|Executed [0-9]+ test" "$log" | tail -40 || true

if [[ -d "$result" ]]; then
    mkdir -p "$out/attachments"
    if xcrun xcresulttool export attachments --path "$result" --output-path "$out/attachments" >/dev/null 2>&1; then
        # Copy attachments to readable names: "<state>-<size>.png" / ".txt".
        rm -rf "$out/screenshots"
        mkdir -p "$out/screenshots"
        /usr/bin/python3 -I - "$out/attachments" "$out/screenshots" <<'PY'
import json, os, re, shutil, sys
src, dst = sys.argv[1], sys.argv[2]
for test in json.load(open(os.path.join(src, "manifest.json"))):
    for a in test.get("attachments", []):
        name = re.sub(r"_\d+_[0-9A-F-]{36}(\.\w+)$", r"\1", a["suggestedHumanReadableName"])
        shutil.copyfile(os.path.join(src, a["exportedFileName"]), os.path.join(dst, name))
PY
        vc_summary "screenshots: $out/screenshots ($(find "$out/screenshots" -name '*.png' | wc -l | tr -d ' ') PNG files)"
    else
        vc_summary "attachment export failed; inspect $result"
    fi
fi

# The runner is sandboxed; its temp folder lives in its container.
evidence_source="$runner_tmp/VCEvidence"
rm -rf "$out/app-output"
if [[ -d "$evidence_source" ]]; then
    cp -R "$evidence_source" "$out/app-output"
    vc_summary "app output kept: $out/app-output"
fi

if [[ $status -ne 0 ]]; then
    vc_summary "UI TESTS FAILED (exit $status)" >&2
    exit $status
fi
vc_summary "UI TESTS PASSED · result bundle: $result"
