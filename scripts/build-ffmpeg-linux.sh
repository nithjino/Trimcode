#!/usr/bin/env bash
# Builds FFmpeg with its `whisper` filter, which "Create Subtitles from Speech" needs and RPM Fusion's
# FFmpeg lacks. The build runs in a throwaway Fedora container (Docker or Podman), so it installs no
# packages here and leaves the system's FFmpeg alone. Run it again after a Fedora upgrade: the result
# uses this system's libraries.
# Usage: scripts/build-ffmpeg-linux.sh [/abs/folder]   (default: ~/.local/opt/ffmpeg-whisper)
set -euo pipefail

target="${1:-$HOME/.local/opt/ffmpeg-whisper}"
[[ "$(uname)" == Linux && "$target" == /* ]] || { echo "error: run on Linux, with an absolute folder" >&2; exit 64; }
engine="$(command -v docker || command -v podman)" || { echo "error: needs Docker or Podman" >&2; exit 69; }
# shellcheck source=/dev/null
fedora="$(. /etc/os-release && [[ "$ID" == fedora ]] && echo "$VERSION_ID")" || { echo "error: made for Fedora" >&2; exit 69; }

work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT
cat >"$work/build.sh" <<'BUILD'
set -euo pipefail
ffmpeg=8.1.4
# From ffmpeg.org, checked against its release signing key (FCF986EA15E6E293A5644F10B4322F04D67658D8).
ffmpeg_sha256=8155bdaf6640bfcec206d543a152832d1737a225eb64edf7d9e4f912f0f04bac
whisper=96ec4d9823e9d0211944172da35f9f29134af990 # v1.9.6

dnf -qy install "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-$(rpm -E %fedora).noarch.rpm"
dnf -qy install gcc gcc-c++ make cmake ninja-build nasm git xz diffutils pkgconf-pkg-config \
    glslc vulkan-headers vulkan-loader-devel spirv-headers-devel \
    x264-devel x265-devel libvpx-devel svt-av1-devel libaom-devel libdav1d-devel \
    opus-devel lame-devel libvorbis-devel libass-devel fontconfig-devel freetype-devel \
    harfbuzz-devel fribidi-devel zimg-devel libvmaf-devel libva-devel libdrm-devel zlib-devel bzip2-devel xz-devel

mkdir /src && cd /src
git init -q whisper && cd whisper
git fetch -q --depth 1 https://github.com/ggml-org/whisper.cpp.git "$whisper" && git checkout -q FETCH_HEAD
cmake -GNinja -B build -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/src/out -DCMAKE_INSTALL_LIBDIR=lib -DBUILD_SHARED_LIBS=OFF \
    -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_EXAMPLES=OFF -DWHISPER_BUILD_SERVER=OFF -DGGML_VULKAN=ON >/dev/null
cmake --build build >/dev/null
cmake --install build >/dev/null

cd /src
curl -sSfO "https://ffmpeg.org/releases/ffmpeg-$ffmpeg.tar.xz"
echo "$ffmpeg_sha256  ffmpeg-$ffmpeg.tar.xz" | sha256sum -c --quiet
tar xf "ffmpeg-$ffmpeg.tar.xz" && cd "ffmpeg-$ffmpeg"
PKG_CONFIG_PATH=/src/out/lib/pkgconfig ./configure --prefix=/src/out --disable-doc --disable-debug --disable-ffplay \
    --enable-gpl --enable-version3 --enable-whisper --enable-libx264 --enable-libx265 --enable-libvpx --enable-libsvtav1 --enable-libaom \
    --enable-libdav1d --enable-libopus --enable-libmp3lame --enable-libvorbis --enable-libass --enable-libfontconfig --enable-libfreetype \
    --enable-libharfbuzz --enable-libfribidi --enable-libzimg --enable-libvmaf --enable-vaapi \
    --extra-libs="-L/src/out/lib -lwhisper -lggml -lggml-vulkan -lggml-cpu -lggml-base -lvulkan -lstdc++ -lgomp -lm" >/dev/null ||
    { tail -30 ffbuild/config.log >&2; exit 1; }
make -j"$(nproc)" ffmpeg ffprobe >/src/make.log 2>&1 || { tail -40 /src/make.log >&2; exit 1; }
install -m755 -o "$OWNER" -g "$GROUP" ffmpeg ffprobe /result/
BUILD

mkdir "$work/result"
echo "==> Building FFmpeg with whisper in a Fedora $fedora container. This takes several minutes."
"$engine" run --rm -e OWNER="$(id -u)" -e GROUP="$(id -g)" -v "$work/build.sh:/build.sh:ro,Z" -v "$work/result:/result:Z" \
    "registry.fedoraproject.org/fedora:$fedora" bash /build.sh

# It must run here, with this system's libraries, before it replaces an earlier build.
"$work/result/ffprobe" -hide_banner -version >/dev/null
[[ "$("$work/result/ffmpeg" -hide_banner -filters 2>/dev/null)" == *" whisper "* ]] || { echo "error: the whisper filter is missing" >&2; exit 1; }
install -Dm755 -t "$target/bin" "$work/result/ffmpeg" "$work/result/ffprobe"
echo "==> Done. In Trimcode, choose Settings › Tools › Locate… and pick $target/bin/ffmpeg"
