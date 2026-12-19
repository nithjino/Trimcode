#!/usr/bin/env bash
# M0 feasibility: launch the built app through LaunchServices (`open`, the path Finder uses),
# let it discover FFmpeg/FFprobe and run a bounded probe, and record its JSON report.
# `open` forwards the caller's environment to the app, so it runs under `env -i` with
# launchd's default GUI PATH; otherwise this shell's Homebrew PATH would hide failures.
# Usage: scripts/check-feasibility.sh [Debug|Release]   (default Release: hardened runtime)
# shellcheck source=lib/env.sh source-path=SCRIPTDIR disable=SC1091
source "$(dirname "$0")/lib/env.sh"

configuration="${1:-Release}"
app="$(vc_app_path "$configuration")"
[[ -d "$app" ]] || "$REPO_ROOT/scripts/build.sh" "$configuration"
out="$ARTIFACTS_DIR/feasibility"
SPARSE_PATH="/usr/bin:/bin:/usr/sbin:/sbin"
mkdir -p "$out"

run_case() {
    local name="$1"; shift
    local report="$out/$name.json"
    local state
    state="$(mktemp -d "$out/$name.XXXXXX")"
    rm -f "$report"
    # A fresh instance opens its workspace without restoring saved window state.
    /usr/bin/env -i HOME="$HOME" USER="${USER:-}" PATH="$SPARSE_PATH" \
        /usr/bin/open -g -n -W "$app" --args -ApplePersistenceIgnoreState YES -VCFeasibilityReport "$report" \
        -VCSupportDirectory "$state/support" -VCPreviewCache "$state/previews" "$@"
    rm -rf "$state" # `open -W` returned, so the app has quit; the report lives outside it.
    if [[ ! -s "$report" ]]; then
        vc_summary "$name: NO REPORT (app did not write $report)" >&2
        return 1
    fi
    /usr/bin/python3 -I - "$report" "$name" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
d = r["discovery"]
def status(s):
    if "ready" in s:
        t = s["ready"]["_0"]
        support = "tested" if "tested" in t["versionSupport"] else "UNTESTED"
        return f"{t['path']} -> {t['fingerprint']['resolvedPath']} ({t['version']['versionText']}, {support})"
    return "problem: " + json.dumps(s["problem"])
probe = r.get("probe") or {}
print(f"==> {sys.argv[2]}: inheritedPATH={r.get('inheritedPATH')!r} parentPID={r['parentProcessID']}")
print(f"    pairing={d['pairing']} searched={d['searchedDirectories']}")
print(f"    ffmpeg:  {status(d['ffmpeg'])}")
print(f"    ffprobe: {status(d['ffprobe'])}")
print(f"    probe: exit={probe.get('exitStatus')} codecs={probe.get('streamCodecs')} problem={probe.get('problem')} {probe.get('elapsedMilliseconds')} ms")
caps = r.get("capabilities")
if caps:
    if caps["available"]:
        print(f"    capabilities: {caps['encoderCount']} encoders, {caps['muxerCount']} muxers, {caps['filterCount']} filters; curated missing: {caps['curatedEncodersMissing']}")
    else:
        print(f"    capabilities: UNAVAILABLE ({caps['unavailableReason']})")
if r.get("inheritedPATH") != "/usr/bin:/bin:/usr/sbin:/sbin":
    sys.exit("BLOCKED: the launch did not receive the sparse Finder-like PATH")
if sys.argv[2] == "launchservices-missing-tools":
    if not all("problem" in d[tool] for tool in ("ffmpeg", "ffprobe")) or r.get("probe") is not None:
        sys.exit("FAIL: simulated missing tools must both be unavailable, with no probe")
else:
    if not all("ready" in d[tool] for tool in ("ffmpeg", "ffprobe")):
        sys.exit("BLOCKED: FFmpeg and FFprobe were not both found")
    if probe.get("exitStatus") != 0 or probe.get("problem") or not probe.get("streamCodecs"):
        sys.exit("FAIL: FFprobe did not return a successful test inspection")
print("    PASS: expected launch result")
PY
}

codesign -dv "$app" 2>&1 | grep -E '^CodeDirectory' | sed 's/^/    signature: /'
run_case launchservices-discovery
run_case launchservices-missing-tools -VCSimulateMissingTools YES
vc_summary "reports: $out"
