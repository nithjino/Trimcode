#!/usr/bin/env bash
# Release checks for a built app.
# Usage: scripts/verify-release.sh /absolute/path/to/Trimcode.app [--allow-unsigned-dev|--bundle-only]
#
# Hard failures (exit 1): broken signature, missing hardened runtime, debug entitlements,
# non-arm64 executable, or any bundled FFmpeg/FFprobe/libav* payload or linkage.
# Distribution checks (Developer ID, Gatekeeper, notarization ticket) report BLOCKED when
# credentials are unavailable and exit 2, unless --allow-unsigned-dev records them as
# unverified for development builds. BLOCKED is never reported as PASS.
set -euo pipefail

app="${1:-}"
mode="${2:-}"
if [[ "$app" != /* || ! -d "$app" || $# -gt 2 ]] ||
   [[ -n "$mode" && "$mode" != "--allow-unsigned-dev" && "$mode" != "--bundle-only" ]]; then
    echo "usage: $0 /absolute/path/to/Trimcode.app [--allow-unsigned-dev|--bundle-only]" >&2
    exit 64
fi

failures=0
blocked=0
pass() { echo "PASS     $*"; }
fail() { echo "FAIL     $*"; failures=$((failures + 1)); }
block() { echo "BLOCKED  $*"; blocked=$((blocked + 1)); }

plist="$app/Contents/Info.plist"
if ! name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist")" ||
   [[ -z "$name" || "$name" == */* || ! -f "$app/Contents/MacOS/$name" ]]; then
    echo "FAIL     CFBundleExecutable does not name a file inside the bundle" >&2
    exit 1
fi
executable="$app/Contents/MacOS/$name"

if codesign --verify --deep --strict "$app" 2>/dev/null; then pass "code signature verifies (deep, strict)"; else fail "code signature does not verify"; fi

details="$(codesign -dv --verbose=4 "$app" 2>&1 || true)"
if grep -q 'flags=.*runtime' <<<"$details"; then pass "hardened runtime enabled"; else fail "hardened runtime flag missing"; fi

entitlements="$(codesign -d --entitlements - --xml "$app" 2>/dev/null || true)"
if grep -q 'get-task-allow' <<<"$entitlements"; then fail "get-task-allow entitlement present (debug build?)"; else pass "no get-task-allow entitlement"; fi
if grep -q 'com.apple.security.app-sandbox' <<<"$entitlements"; then fail "App Sandbox enabled; D03 requires it off for v1"; else pass "App Sandbox off (decision D03)"; fi

archs="$(lipo -archs "$executable" 2>/dev/null || true)"
if [[ "$archs" == "arm64" ]]; then pass "executable architecture: arm64"; else fail "executable architectures: '${archs:-unknown}' (expected arm64)"; fi

payload="$(find "$app" \( -iname 'ffmpeg*' -o -iname 'ffprobe*' -o -iname 'ffplay*' -o -iname 'libavcodec*' -o -iname 'libavformat*' -o -iname 'libavutil*' -o -iname 'libavfilter*' -o -iname 'libavdevice*' -o -iname 'libswscale*' -o -iname 'libswresample*' -o -iname 'libpostproc*' \) -print)"
if [[ -z "$payload" ]]; then pass "no FFmpeg/FFprobe/libav files in bundle"; else fail "bundled FFmpeg payload: $payload"; fi

linkage=""
while IFS= read -r -d '' file; do
    if grep -q 'Mach-O' <<<"$(file "$file")"; then
        linkage+="$(otool -L "$file" | grep -Ei 'libav(codec|format|util|filter|device)|libsw(scale|resample)|libpostproc|ffmpeg' || true)"
    fi
done < <(find "$app" -type f -print0)
if [[ -z "$linkage" ]]; then pass "no Mach-O links against FFmpeg libraries"; else fail "FFmpeg library linkage: $linkage"; fi

if [[ "$mode" == "--bundle-only" ]]; then
    echo "summary: $failures failed (bundle checks)"
    [[ $failures -eq 0 ]]
    exit
fi

if grep -q 'Authority=Developer ID Application' <<<"$details"; then
    pass "Developer ID Application signature"
else
    block "Developer ID signature: $(grep -m1 -E '^Signature|^Authority' <<<"$details" || true) (no Developer ID identity available)"
fi
if spctl --assess --type execute "$app" 2>/dev/null; then pass "Gatekeeper assessment"; else block "Gatekeeper assessment (requires Developer ID + notarization)"; fi
if xcrun stapler validate "$app" >/dev/null 2>&1; then pass "notarization ticket stapled"; else block "notarization ticket (requires notarization credentials)"; fi

echo "summary: $failures failed, $blocked blocked"
if [[ $failures -gt 0 ]]; then exit 1; fi
if [[ $blocked -gt 0 && "$mode" != "--allow-unsigned-dev" ]]; then exit 2; fi
if [[ $blocked -gt 0 ]]; then echo "development build: distribution checks remain UNVERIFIED (M10 dependency)"; fi
