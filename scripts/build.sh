#!/usr/bin/env bash
# Builds the app (and its local package) with the recorded Xcode.
# Usage: scripts/build.sh [Debug|Release]
# shellcheck source=lib/env.sh disable=SC1091
source "$(dirname "$0")/lib/env.sh"

configuration="${1:-Debug}"
log_dir="$ARTIFACTS_DIR/build"
mkdir -p "$log_dir"
log="$log_dir/build-$configuration.log"

vc_summary "Building VideoConverter ($configuration) with $(xcodebuild -version | tr '\n' ' ')"
if vc_xcodebuild -configuration "$configuration" build >"$log" 2>&1; then
    warnings="$(grep -c ': warning:' "$log" || true)"
    vc_summary "BUILD SUCCEEDED · warnings: $warnings · app: $(vc_app_path "$configuration")"
    vc_summary "log: $log"
else
    grep -E ': error:|error:' "$log" | head -40 >&2 || true
    vc_summary "BUILD FAILED · log: $log" >&2
    exit 1
fi
