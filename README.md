# Trimcode

Convert a video and make simple edits in the same window. Trim it, crop it,
blur a license plate or add a caption, then export the format you need. You
don't have to open a video editor first.

It's a native Mac app written in SwiftUI, and a native [Linux app](#linux)
written with GTK. Both use the `ffmpeg` and `ffprobe` you already have, and
never bundle, download or install their own copy.

![Trimcode with a trimmed source in the preview and the output settings in the inspector](images/1.png)

## Screenshots

| | |
|---|---|
| ![A blur box over a bird on the Edited preview, with its size and strength in the inspector](images/2.png) | ![An image overlay in the corner of the Edited preview, shown for part of the video](images/3.png) |
| Blur part of the picture, and drag the box into place. | Add an image for the whole video or part of it. |
| ![An HDR source previewed with tone mapping to SDR turned on](images/4.png) | ![File Info for an HDR source while another conversion encodes in the queue](images/5.png) |
| Keep HDR or convert it to SDR, with a clear note when a format can't be kept. | Inspect a file while another one converts. |
| ![A completed conversion in History with Open, Reveal in Finder, Copy File and Share buttons](images/6.png) | |
| Open, reveal, copy or share the finished file. | |

Big Buck Bunny © Blender Foundation, [peach.blender.org](https://peach.blender.org), CC BY 3.0.

## Why use it

- Small edits don't need a second app. Edit and convert in one place.
- It behaves like a Mac app, with drag and drop, menus, keyboard shortcuts,
  VoiceOver labels, and light and dark mode.
- You control FFmpeg. The app runs the build you installed, so updating
  Homebrew updates the app's encoders.
- It catches settings that won't work before you start. A format, codec or
  option only shows up when your FFmpeg build supports it.
- The preview matches the export, because both come from the same edit plan.
- Your files are safe. The app never overwrites a source or an existing file,
  and a failed or canceled conversion never leaves a file that looks finished.

## What it does

Converting:

- MP4, MOV, WebM and MKV, with H.264, HEVC, AV1, VP8, VP9 or ProRes video and
  AAC, Opus, Vorbis, FLAC or PCM audio. AV1 works in MP4, WebM and MKV, and
  is encoded on the CPU, so it needs no special hardware.
- Animated GIFs, and sound-only exports as M4A, MP3 or FLAC
- Quality, average bitrate or target file size, or copy the streams without
  re-encoding
- HDR10 and HLG kept as 10-bit HDR, or converted to SDR
- Several videos at once, with settings you can copy between them
- Find the smallest file that still looks the same, measured with VMAF
- Presets to start from, a resolution menu and an optional file size estimate

Editing:

- A timeline with pictures and sound, and suggested cuts at silence, black
  parts and scene changes
- Subtitles from speech, made offline on your Mac. This is off until you turn
  it on in Settings and agree to a one-time 575 MB model download.
- Trim one or several ranges, crop, resize, rotate, change speed or reverse
- Blur regions, captions, image overlays and burned-in subtitles. Drag blurs
  and images into place on the preview, and add position keys so they
  follow something that moves.
- Replace the audio, even out loudness, fade in and out, denoise and
  deinterlace
- Join several videos into one, or save the current frame as a PNG

Queue:

- Run one conversion or several at once, with progress and cancel
- The queue comes back after a crash or quit
- Exports keep the source's recording date

## Requirements

- macOS 26 or later on Apple silicon
- FFmpeg 8 or 9 with `ffprobe`, for example from [Homebrew](https://brew.sh):

  ```bash
  brew install ffmpeg
  ```

The app looks in `/opt/homebrew/bin`, `/usr/local/bin`, `/opt/local/bin` and
your `PATH`, or you can pick the executables in **Settings › Tools**. Other
FFmpeg versions may work, and the app labels them as untested.

## Install

1. Download `Trimcode-<version>-macOS-arm64.zip` from
   [Releases](../../releases), unzip it, and move the app to `/Applications`.
2. The build isn't notarized, so macOS blocks the first launch. Open it once,
   then click **Open Anyway** in **System Settings › Privacy & Security**. Or
   run:

   ```bash
   xattr -dr com.apple.quarantine /Applications/Trimcode.app
   ```

## Build from source

You need Xcode 27 with Swift 6.4. The project still uses the old working name.
Open `VideoConverter.xcodeproj` and run the **VideoConverter** scheme, or build
from the command line:

```bash
./scripts/build.sh Release
```

The app ends up in `DerivedData/Build/Products/Release/`. To use an Xcode
other than `/Applications/Xcode.app`, set `VC_DEVELOPER_DIR` to its
`Contents/Developer` folder.

Run the unit tests with:

```bash
./scripts/test-unit.sh
```

They don't need FFmpeg. Tests that run a real FFmpeg are skipped unless you
set `VC_FFMPEG` and `VC_FFPROBE` to absolute paths.

## Linux

The Linux app is built for Fedora 44 and GNOME, and shares its engine with the
Mac app. You build it yourself:

```bash
sudo dnf install swift-lang gtk4-devel libadwaita-devel gtksourceview5-devel pango-devel cairo-devel fontconfig-devel
./scripts/install-linux.sh
```

The script builds the app and installs it for your user, without `sudo`. It
needs FFmpeg 8 or 9 from [RPM Fusion](https://rpmfusion.org), because Fedora's
own `ffmpeg-free` has no x264 or x265. H.264 and HEVC can also be encoded on an
AMD graphics card.

Subtitles from speech need an FFmpeg with the `whisper` filter, which RPM
Fusion's doesn't have. With Docker or Podman, `./scripts/build-ffmpeg-linux.sh`
builds one in your home folder, next to the system's FFmpeg. Pick it in
**Settings › Tools**.

## Project layout

| Path | Contents |
|---|---|
| `VideoConverter/` | The SwiftUI app. Both apps compile `Shared/` |
| `Linux/` | The GTK app, its tests, launcher file and icon |
| `Packages/ConversionKit/Sources/ConversionCore` | Media models, presets, edit timelines and FFmpeg arguments, with no UI or processes |
| `Packages/ConversionKit/Sources/ConversionRuntime` | Running FFmpeg, finding tools, previews, jobs and the queue |
| `Packages/ConversionKit/Tests` | Swift Testing suites and recorded FFmpeg output |
| `VideoConverterUITests/` | UI tests |

The app runs `ffmpeg` and `ffprobe` by absolute path with an argument list,
never through a shell, and keeps that work off the main thread.

## Releases

The [release workflow](.github/workflows/release.yml) builds the app on every
push and pull request. Pushing a tag such as `v1.0.0` also creates a GitHub
release with the zipped app and its SHA-256 checksum.

## License

MIT. See [LICENSE](LICENSE). FFmpeg is not included. It is a separate program
under its own license.
