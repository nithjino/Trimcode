"""Generate and check synthetic fixtures from Tests/Fixtures/fixtures.json.

Runs FFmpeg/FFprobe by absolute path with argument lists (no shell). Test tooling only;
the app never uses this script. Invoke through scripts/make-fixtures.sh.
"""
import json
import os
import subprocess
import sys


def run(argv, timeout=120):
    return subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout)


def output_path(out_dir, fixture):
    name = fixture.get("fileName") or f"{fixture['name']}.{fixture['extension']}"
    return os.path.join(out_dir, name)


def generate(ffmpeg, fixture, out_dir, by_name):
    argv = [ffmpeg, "-hide_banner", "-nostdin", "-v", "error", "-y"]
    for group in fixture["inputs"]:
        for token in group:
            if token.startswith("@"):
                token = "file:" + output_path(out_dir, by_name[token[1:]])
            argv.append(token)
    argv += fixture["output"]
    argv.append("file:" + output_path(out_dir, fixture))
    result = run(argv)
    if result.returncode != 0:
        raise RuntimeError(result.stderr.decode(errors="replace")[-2000:])


def lookup(stream, dotted):
    value = stream
    for part in dotted.split("."):
        if not isinstance(value, dict) or part not in value:
            return None
        value = value[part]
    return value


def rotation_of(stream):
    for side in stream.get("side_data_list", []) or []:
        if "rotation" in side:
            return side["rotation"]
    return None


def check(probe, fixture, packet_times=()):
    problems = []
    expect = fixture.get("expect", {})
    streams = probe.get("streams", [])
    if "streams" in expect:
        if len(streams) != len(expect["streams"]):
            problems.append(f"expected {len(expect['streams'])} streams, found {len(streams)}")
        for index, (want, have) in enumerate(zip(expect["streams"], streams)):
            for key, value in want.items():
                if key == "rotationAbs":
                    rotation = rotation_of(have)
                    if rotation is None or abs(int(rotation)) != value:
                        problems.append(f"stream {index}: rotation {rotation!r}, expected ±{value}")
                elif key == "pixFmtContains":
                    if value not in (have.get("pix_fmt") or ""):
                        problems.append(f"stream {index}: pix_fmt {have.get('pix_fmt')!r} lacks {value!r}")
                else:
                    actual = lookup(have, key)
                    if actual != value:
                        problems.append(f"stream {index}: {key}={actual!r}, expected {value!r}")
    fmt = probe.get("format", {})
    if "durationSeconds" in expect:
        low, high = expect["durationSeconds"]
        duration = float(fmt.get("duration", "nan"))
        if not (low <= duration <= high):
            problems.append(f"duration {duration} outside [{low}, {high}]")
    if expect.get("formatDurationAbsent") and "duration" in fmt:
        problems.append(f"format duration present ({fmt['duration']}); expected unknown")
    if "formatStartTimeAtLeast" in expect:
        start = float(fmt.get("start_time", "nan"))
        if not (start >= expect["formatStartTimeAtLeast"]):
            problems.append(f"start_time {start} < {expect['formatStartTimeAtLeast']}")
    if expect.get("irregularVideoFrameIntervals"):
        times = sorted(packet_times)
        deltas = [b - a for a, b in zip(times, times[1:]) if b > a]
        if len(deltas) < 2 or max(deltas) < 1.5 * min(deltas):
            problems.append(f"video packet intervals look constant ({min(deltas or [0]):.4f}..{max(deltas or [0]):.4f} s); not VFR")
    return problems


def main():
    ffmpeg, ffprobe, manifest_path, out_dir = sys.argv[1:5]
    manifest = json.load(open(manifest_path))
    os.makedirs(out_dir, exist_ok=True)
    probes_dir = os.path.join(out_dir, "probes")
    os.makedirs(probes_dir, exist_ok=True)
    by_name = {f["name"]: f for f in manifest["fixtures"]}
    failures = 0
    for fixture in manifest["fixtures"]:
        name = fixture["name"]
        try:
            generate(ffmpeg, fixture, out_dir, by_name)
        except Exception as error:  # noqa: BLE001 - report every fixture
            failures += 1
            print(f"FAIL  {name}: generation failed: {error}")
            continue
        result = run([ffprobe, "-v", "error", "-show_format", "-show_streams", "-of", "json",
                      "file:" + output_path(out_dir, fixture)], timeout=30)
        if result.returncode != 0:
            failures += 1
            print(f"FAIL  {name}: ffprobe exit {result.returncode}")
            continue
        with open(os.path.join(probes_dir, f"{name}.json"), "wb") as handle:
            handle.write(result.stdout)
        packet_times = []
        if fixture.get("expect", {}).get("irregularVideoFrameIntervals"):
            packets = run([ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time",
                           "-of", "json", "file:" + output_path(out_dir, fixture)], timeout=30)
            packet_times = [float(p["pts_time"]) for p in json.loads(packets.stdout).get("packets", []) if "pts_time" in p]
        problems = check(json.loads(result.stdout), fixture, packet_times)
        if problems:
            failures += 1
            print(f"FAIL  {name}: " + "; ".join(problems))
        else:
            print(f"ok    {name}")
    print(f"{len(manifest['fixtures']) - failures}/{len(manifest['fixtures'])} fixtures generated and matched expectations")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
