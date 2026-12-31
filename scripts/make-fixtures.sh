#!/usr/bin/env bash
# Generates synthetic fixtures with an explicit absolute FFmpeg/FFprobe pair and checks them.
# Usage: scripts/make-fixtures.sh --ffmpeg /abs/ffmpeg --ffprobe /abs/ffprobe [--out DIR]
# shellcheck disable=SC1091
source "$(dirname "$0")/lib/env.sh"
source "$(dirname "$0")/lib/tools.sh"
parse_tool_arguments "$@"

out="${VC_FIXTURE_OUT:-$ARTIFACTS_DIR/fixtures}"
rm -rf "$out"
vc_summary "Generating fixtures into $out"
/usr/bin/python3 -I "$REPO_ROOT/scripts/fixtures.py" "$VC_FFMPEG" "$VC_FFPROBE" "$REPO_ROOT/Tests/Fixtures/fixtures.json" "$out"
