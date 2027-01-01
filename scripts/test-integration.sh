#!/usr/bin/env bash
# Integration checks against an explicit, user-installed FFmpeg/FFprobe pair.
# Usage: scripts/test-integration.sh --ffmpeg /abs/ffmpeg --ffprobe /abs/ffprobe
# shellcheck disable=SC1091
source "$(dirname "$0")/lib/env.sh"
source "$(dirname "$0")/lib/tools.sh"
parse_tool_arguments "$@"

out="$ARTIFACTS_DIR/integration"
mkdir -p "$out"
vc_summary "Tools: $VC_FFMPEG / $VC_FFPROBE"
"$VC_FFMPEG" -hide_banner -version >"$out/ffmpeg-version.txt" 2>&1
"$VC_FFPROBE" -hide_banner -version >"$out/ffprobe-version.txt" 2>&1
for listing in encoders muxers demuxers filters; do
    "$VC_FFMPEG" -hide_banner "-$listing" >"$out/ffmpeg-$listing.txt" 2>&1 || true
done
vc_summary "$(head -1 "$out/ffmpeg-version.txt") · capability listings in $out"

status=0
vc_summary "Fixture generation and probe expectations"
"$REPO_ROOT/scripts/make-fixtures.sh" --ffmpeg "$VC_FFMPEG" --ffprobe "$VC_FFPROBE" | tee "$out/fixtures.log" || status=1

vc_summary "Runtime integration tests (external tools, planning, conversion jobs, formats, editing and preview, queue and recovery, advanced encoding, effects, subtitles and overlays, long-job resources)"
log="$out/swift-integration.log"
# One list: "<type name>:<suite display name>". The type names filter the run; the display
# names are what must be reported as passed (a skipped suite is BLOCKED, never passing).
suites=(
    "ExternalToolIntegrationTests:External FFmpeg integration"
    "PlanningIntegrationTests:Planning integration"
    "ConversionJobIntegrationTests:Conversion job integration"
    "FormatIntegrationTests:Format integration"
    "EditingIntegrationTests:Editing integration"
    "QueueIntegrationTests:Queue integration"
    "AdvancedEncodingIntegrationTests:Advanced encoding integration"
    "EffectsIntegrationTests:Effects integration"
    "SubtitlesIntegrationTests:Subtitles integration"
    "ResourceIntegrationTests:Resource integration"
    "AnalysisIntegrationTests:HDR and analysis integration"
)
filter=""
for entry in "${suites[@]}"; do filter="${filter:+$filter|}${entry%%:*}"; done
if [[ "$(uname)" == Linux ]]; then
    window_log="$out/windows.log"
    vc_summary "The Linux app's window tests, at the same time (log: $window_log)"
    { swift build --build-tests --package-path "$REPO_ROOT" &&
        vc_private_desktop swift test --skip-build --package-path "$REPO_ROOT" --filter ScreenTests; } >"$window_log" 2>&1 &
    window_tests=$!
fi
if VC_FIXTURES="$ARTIFACTS_DIR/fixtures" swift test --package-path "$PACKAGE_PATH" --filter "$filter" >"$log" 2>&1; then
    grep -E "^(✔|✘) (Suite|Test run)|Test run with|^MEASURED" "$log" | tail -8
else
    status=1
    grep -E "✘|error:" "$log" | head -20 >&2
fi
if [[ "$(uname)" == Linux ]]; then
    wait "$window_tests" || status=1
    grep -E "^✘|Test run with|error:" "$window_log" | tail -8 || true
    if ! grep -q 'Suite "Screens" passed' "$window_log"; then
        vc_summary "the window tests did not pass: treat as BLOCKED/FAILED (they need xvfb-run and dbus-run-session)" >&2
        status=1
    fi
    vc_summary "Disk-full test on a 24 MB disk in a private namespace"
    disk="$(mktemp -d)"
    # shellcheck disable=SC2016
    if ! VC_FIXTURES="$ARTIFACTS_DIR/fixtures" unshare --map-root-user --mount bash -c '
        mount -t tmpfs -o size=24m tmpfs "$1" && VC_SMALL_DISK="$1" swift test --skip-build --package-path "$2" --filter diskFullDuringEncodingNeverPublishes
        ' _ "$disk" "$PACKAGE_PATH" >"$out/disk-full.log" 2>&1 || ! grep -q 'Test diskFullDuringEncodingNeverPublishes() passed' "$out/disk-full.log"; then
        vc_summary "the disk-full test did not pass (see $out/disk-full.log): treat as BLOCKED/FAILED" >&2
        status=1
    fi
    rmdir "$disk"
fi
for entry in "${suites[@]}"; do
    suite="${entry#*:}"
    if ! grep -q "Suite \"$suite\" passed" "$log"; then
        vc_summary "suite \"$suite\" did not pass (skipped or failed): treat as BLOCKED/FAILED" >&2
        status=1
    fi
done

if [[ $status -ne 0 ]]; then vc_summary "INTEGRATION FAILED" >&2; exit 1; fi
vc_summary "INTEGRATION PASSED"
