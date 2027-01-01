#!/usr/bin/env bash
# Builds the Linux app and installs it for the current user. Needs no administrator rights and
# installs no packages. Running it again updates the app.
# shellcheck source=lib/env.sh disable=SC1091
source "$(dirname "$0")/lib/env.sh"
[[ "$(uname)" == Linux ]] || { echo "error: this script is for Linux; on a Mac, use scripts/build.sh" >&2; exit 64; }

id=local.videoconverter.VideoConverter
bin="$HOME/.local/bin/trimcode"
data="${XDG_DATA_HOME:-$HOME/.local/share}"

vc_summary "swift build -c release"
swift build -c release --product Trimcode --package-path "$REPO_ROOT"
install -Dm755 "$(swift build -c release --show-bin-path --package-path "$REPO_ROOT")/Trimcode" "$bin"
install -Dm644 "$REPO_ROOT/Linux/data/$id.svg" "$data/icons/hicolor/scalable/apps/$id.svg"
# The full path, because the desktop doesn't always have ~/.local/bin in its PATH.
install -Dm644 /dev/stdin "$data/applications/$id.desktop" < <(
    while IFS= read -r line; do
        [[ "$line" == Exec=* ]] && line="Exec=\"$bin\" %F"
        printf '%s\n' "$line"
    done <"$REPO_ROOT/Linux/data/$id.desktop")
if command -v update-desktop-database >/dev/null; then update-desktop-database -q "$data/applications"; fi

vc_summary "Installed. To remove the app, delete these files:"
printf '    %s\n' "$bin" "$data/applications/$id.desktop" "$data/icons/hicolor/scalable/apps/$id.svg"
