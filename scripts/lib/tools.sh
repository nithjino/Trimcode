# shellcheck shell=bash
# Parses the explicit tool pair required by integration scripts. Never searches or installs.
parse_tool_arguments() {
    VC_FFMPEG="${VC_FFMPEG:-}"
    VC_FFPROBE="${VC_FFPROBE:-}"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --ffmpeg) VC_FFMPEG="$2"; shift 2 ;;
            --ffprobe) VC_FFPROBE="$2"; shift 2 ;;
            *) echo "error: unknown argument: $1" >&2; exit 64 ;;
        esac
    done
    for tool in "$VC_FFMPEG" "$VC_FFPROBE"; do
        if [[ "$tool" != /* || ! -x "$tool" ]]; then
            echo "error: pass absolute executable paths: --ffmpeg /abs/ffmpeg --ffprobe /abs/ffprobe" >&2
            echo "       (integration checks are BLOCKED without them, not passed)" >&2
            exit 64
        fi
    done
    export VC_FFMPEG VC_FFPROBE
}
