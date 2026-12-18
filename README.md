# Trimcode

Convert a video and make simple edits in the same window. Trim it, crop it,
blur a license plate or add a caption, then export the format you need. You
don't have to open a video editor first.

It's a native Mac app written in SwiftUI. It uses the `ffmpeg` and `ffprobe`
you already have, and it never bundles, downloads or installs its own copy.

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
  AAC, Opus, Vorbis, FLAC or PCM audio
- Animated GIFs, and sound-only exports as M4A, MP3 or FLAC
- Quality, average bitrate or target file size, or copy the streams without
  re-encoding
- Presets to start from, a resolution menu and an optional file size estimate

Editing:

- Trim one or several ranges, crop, resize, rotate, change speed or reverse
- Blur regions, captions, image overlays and burned-in subtitles. Drag blurs
  and images into place on the preview.
- Replace the audio, even out loudness, fade in and out, denoise and
  deinterlace
- Join several videos into one, or save the current frame as a PNG

Queue:

- Run one conversion or several at once, with progress and cancel
- The queue comes back after a crash or quit
- Exports keep the source's recording date

## Requirements

- macOS 26 or later on Apple silicon
- FFmpeg 9 with `ffprobe`, for example from [Homebrew](https://brew.sh):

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

## Project layout

| Path | Contents |
|---|---|
| `VideoConverter/` | The SwiftUI app |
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
