#!/bin/sh
set -eu

# AppKit reads Credits.rtf from the signed bundle for the standard About panel.
revision=Unavailable
local_changes=
if [ -e "$SRCROOT/.git" ] &&
    commit=$(/usr/bin/git -C "$SRCROOT" rev-parse --verify 'HEAD^{commit}' 2>/dev/null); then
    revision=$commit
    if [ -n "$(/usr/bin/git --no-optional-locks -C "$SRCROOT" status --porcelain --untracked-files=normal)" ]; then
        local_changes='\f0\fs20 Built with local changes\par'
    fi
fi

/bin/mkdir -p "$(dirname "$SCRIPT_OUTPUT_FILE_0")"
printf '{\\rtf1\\ansi\\deff0{\\fonttbl{\\f0\\fswiss Helvetica;}{\\f1\\fmodern Menlo;}}\\qc\\fs22 Git commit\\par\\f1\\fs20 %s\\par%s}\n' \
    "$revision" "$local_changes" > "$SCRIPT_OUTPUT_FILE_0"
