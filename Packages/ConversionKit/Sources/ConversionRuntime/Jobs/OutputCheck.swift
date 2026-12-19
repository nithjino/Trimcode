import ConversionCore
import Foundation

/// Crash windows inside one attempt, each reached after the journal describes it. Only
/// verification launches use them (to stop the app at that point); normal runs pass none.
public enum JobCheckpoint: String, Sendable, Hashable, CaseIterable {
    /// Staging exists; no child yet.
    case preparing
    /// FFmpeg is encoding and has reported progress.
    case encoding
    /// Pass 1 of a two-pass encode finished; pass 2 has not started.
    case betweenPasses
    /// The staged file is complete and being checked.
    case verifying
    /// About to rename the checked file into place.
    case publishing
    /// Renamed into place; the queue has not yet recorded success.
    case published
}

/// The final check of a finished file (specification section 9.1 step 5): a probe compared
/// with the plan's expectations, then a bounded decode. Exit 0 and a nonempty file are not
/// enough (section 13.3). Shared by attempts and by adopting a file found after a crash.
public enum OutputCheck {
    /// Problems found, or `nil` when the file matches; throws when the check was canceled.
    /// Every helper, the probe included, runs through `run` when given, so its owner can
    /// register, journal, and cancel it. Without one, cancelling the calling task stops the
    /// running helper.
    public static func problems(path: String, expected: ExpectedOutput, assetID: String, ffmpegPath: String, ffprobePath: String,
                                runner: ProcessRunner, run: ChildRun? = nil) async throws(CancellationError) -> [String]? {
        let owned = run
        let run = run ?? runner.childRun
        var output: MediaAsset
        let inspector = MediaInspector(runner: runner)
        do {
            output = try await inspector.inspect(path: path, ffprobePath: ffprobePath, assetID: assetID, run: owned)
        } catch .canceled {
            throw CancellationError()
        } catch {
            return ["probe: \(error.summary)"]
        }
        // The caller owns `runner`; keep it alive across the probe explicitly (the -O build's
        // weak-reference diagnostic cannot see that through the inlined launch path).
        withExtendedLifetime(runner) {}
        var mismatches = OutputVerifier.mismatches(expected, actual: output)
        // A variable-frame-rate source (a screen recording holds a frame until the screen changes)
        // has no frame at the end of a trimmed range, and an MP4 with B-frames cannot carry how long
        // its last frame is held: the output can end up to one frame gap short (owner report
        // 2026-12-19: 9.35 s planned, 8.79 s header, last frame starts at 8.99 s). Section 5 asks VFR
        // checks to derive the tolerance from actual timestamps: measure where the pictures end and
        // allow the file's own longest frame gap. A cut-off file still fails unless its source
        // really has gaps that long.
        if expected.video != nil, mismatches.contains(where: { if case .duration = $0 { true } else { false } }) {
            // shortcut: the tail holds ~200k packets (about an hour at 60 fps); longer files measure gaps near the end only.
            let request = ProcessRequest(
                executable: URL(filePath: ffprobePath), arguments: FFmpegArguments.videoPackets(path: path),
                standardOutputRetention: .tail(4 << 20), standardErrorRetention: .tail(4 << 10)
            )
            switch await run(request) {
            case nil:
                throw CancellationError()
            case .success(let result)? where result.succeeded:
                if let timing = OutputVerifier.packetTiming(String(decoding: result.standardOutput, as: UTF8.self)) {
                    var widened = expected
                    widened.durationTolerance = expected.durationTolerance.adding(timing.longestInterval) ?? expected.durationTolerance
                    output.container.duration = max(output.duration ?? .zero, timing.end)
                    mismatches = OutputVerifier.mismatches(widened, actual: output)
                }
            default:
                break // Keep the header's duration and its mismatch.
            }
        }
        if !mismatches.isEmpty { return mismatches.map(\.description) }

        // Decode the beginning and, for longer outputs, the end. Pictures and sound go to the null
        // muxer; a subtitle track (M9) is decoded and re-encoded as ASS, which the null muxer accepts.
        // The null muxer's own encoder uses the decoded time base too: on the default
        // 1/(guessed rate) grid, a correct variable-frame-rate file (D27) collides with itself
        // and logs "non monotonically increasing dts", which would fail the check.
        // An audio-only output (D36) decodes its sound alone.
        var outputs = expected.video == nil ? ["-map", "0:a"] : ["-map", "0:v", "-map", "0:a?", "-enc_time_base:v", "filter"]
        if output.streams.contains(where: { $0.kind == .subtitle }) { outputs += ["-map", "0:s", "-c:s", "ass"] }
        var windows: [[String]] = [["-t", "30", "-i", "file:" + path]]
        if let duration = output.duration, duration > .seconds(60) {
            windows.append(["-sseof", "-30", "-i", "file:" + path])
        }
        for window in windows {
            let request = ProcessRequest(
                executable: URL(filePath: ffmpegPath),
                arguments: FFmpegArguments.quietHeader + ["-xerror"] + window + outputs + ["-f", "null", "-"],
                standardOutputRetention: .discard, standardErrorRetention: .tail(16 << 10)
            )
            switch await run(request) {
            case nil:
                throw CancellationError()
            case .failure(let error)?:
                return ["decode check could not start: \(error)"]
            case .success(let result)?:
                let errors = result.standardErrorText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !result.succeeded || !errors.isEmpty {
                    return ["decode check failed (\(result.termination)): \(errors.suffix(500))"]
                }
            }
        }
        return nil
    }
}
