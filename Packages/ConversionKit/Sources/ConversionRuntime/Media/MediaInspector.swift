import ConversionCore
import Darwin
import Foundation

public enum InspectionError: Error, Sendable, Hashable {
    case notAbsolute(path: String)
    case notFound(path: String)
    case notAFile(path: String)
    case unreadable(path: String)
    case launchFailed(String)
    /// The caller canceled the inspection.
    case canceled
    case timedOut
    case outputTooLarge
    /// FFprobe ran but could not read the file (corrupt, unsupported, or not media).
    case unreadableMedia(diagnosticExcerpt: String)
    case invalidProbeOutput(String)
    case notMedia
    case noStreams
    /// The file changed while it was being inspected; nothing about it can be trusted.
    case changedDuringInspection

    /// Plain-language explanation (specification section 4.3, "Unsupported/corrupt input").
    public var summary: String {
        switch self {
        case .notAbsolute, .notFound: "The file could not be found."
        case .notAFile: "Only files can be converted, not folders or packages."
        case .unreadable: "Trimcode does not have permission to read this file."
        case .launchFailed: "FFprobe could not be started."
        case .canceled: "Inspecting the file was canceled."
        case .timedOut: "Inspecting the file took too long."
        case .outputTooLarge: "The file describes more streams or metadata than Trimcode can inspect."
        case .unreadableMedia: "FFprobe could not read this file. It may be damaged or in a format FFmpeg does not support."
        case .invalidProbeOutput: "FFprobe returned information Trimcode could not understand."
        case .notMedia, .noStreams: "This file does not contain audio or video."
        case .changedDuringInspection: "The file changed while it was being inspected."
        }
    }
}

/// Inspects local media with FFprobe (specification section 6.1): bounded, cancellable, local only.
public struct MediaInspector: Sendable {
    public var runner: ProcessRunner
    public var timeout: Duration
    public var outputLimit: Int

    public init(runner: ProcessRunner, timeout: Duration = .seconds(30), outputLimit: Int = 16 << 20) {
        self.runner = runner
        self.timeout = timeout
        self.outputLimit = outputLimit
    }

    /// Inspects `path` with the given FFprobe. Cancelling the calling task stops FFprobe. When
    /// `run` is given, FFprobe is launched through it: an owner such as a conversion attempt then
    /// registers, journals, and cancels the probe like its other children (code review R03).
    /// `run` returning `nil` means the owner canceled.
    public func inspect(path: String, ffprobePath: String, assetID: String,
                        run: ChildRun? = nil) async throws(InspectionError) -> MediaAsset {
        let before = try Self.identity(of: path)
        guard access(path, R_OK) == 0 else { throw .unreadable(path: path) }

        let request = ProcessRequest(
            executable: URL(filePath: ffprobePath),
            arguments: FFmpegArguments.probe(path: path),
            timeout: timeout,
            standardOutputRetention: .head(outputLimit),
            standardErrorRetention: .tail(16 << 10)
        )
        let result = try await launch(request, run: run)
        if result.stopReason == .timedOut { throw .timedOut }
        if result.stopReason == .canceled { throw .canceled }
        if result.standardOutputTruncated { throw .outputTooLarge }
        guard result.termination == .exited(0) else {
            throw .unreadableMedia(diagnosticExcerpt: String(result.standardErrorText.suffix(2000)))
        }

        let document: ProbeDocument
        do {
            document = try JSONDecoder().decode(ProbeDocument.self, from: result.standardOutput)
        } catch {
            throw .invalidProbeOutput(String(describing: error))
        }
        guard let after = try? Self.identity(of: path), after.sameFile(as: before) else { throw .changedDuringInspection }
        var asset: MediaAsset
        do {
            asset = try ProbeNormalizer.normalize(document, id: assetID, source: before)
        } catch .notMedia {
            throw .notMedia
        } catch {
            throw .noStreams
        }
        try await addFrameMetadata(to: &asset, path: path, ffprobePath: ffprobePath, run: run)
        // Without a recorded time (screen recordings, some dashcams), the file's creation date is
        // the best recording date there is (D32).
        if asset.container.creationTime == nil,
           let created = (try? FileManager.default.attributesOfItem(atPath: before.resolvedPath))?[.creationDate] as? Date {
            asset.container.creationTime = created.ISO8601Format()
        }
        return asset
    }

    private func launch(_ request: ProcessRequest, run: ChildRun?) async throws(InspectionError) -> ProcessResult {
        if let run {
            switch await run(request) {
            case nil: throw .canceled
            case .failure(let error)?: throw .launchFailed(error.description)
            case .success(let finished)?: return finished
            }
        }
        do {
            return try await runner.run(request)
        } catch let error as ProcessLaunchError {
            throw .launchFailed(error.description)
        } catch is CancellationError {
            throw .canceled
        } catch {
            throw .launchFailed(String(describing: error))
        }
    }

    /// HDR10+ and Dolby Vision without a container record are only visible in a decoded frame
    /// (decision D51). A frame that can't be read leaves them unknown; the file stays usable.
    private func addFrameMetadata(to asset: inout MediaAsset, path: String, ffprobePath: String, run: ChildRun?) async throws(InspectionError) {
        for index in asset.streams.indices {
            guard let video = asset.streams[index].video, !asset.streams[index].isAttachedPicture, video.mayCarryFrameMetadata else { continue }
            let request = ProcessRequest(
                executable: URL(filePath: ffprobePath),
                arguments: FFmpegArguments.firstFrameSideData(path: path, streamIndex: asset.streams[index].index),
                timeout: timeout, standardOutputRetention: .head(256 << 10), standardErrorRetention: .tail(4 << 10)
            )
            let result: ProcessResult
            do {
                result = try await launch(request, run: run)
            } catch .canceled {
                throw .canceled
            } catch {
                continue
            }
            if result.stopReason == .canceled { throw .canceled }
            guard result.succeeded else { continue }
            asset.streams[index].video?.addFrameMetadata(String(decoding: result.standardOutput, as: UTF8.self))
        }
        asset.notes = ProbeNormalizer.notes(for: asset)
    }

    /// Identity of the regular file at `path` (symlinks resolved), or why it cannot be used.
    public static func identity(of path: String) throws(InspectionError) -> SourceIdentity {
        guard path.hasPrefix("/") else { throw .notAbsolute(path: path) }
        let resolved = URL(filePath: path).resolvingSymlinksInPath().path(percentEncoded: false)
        guard let status = FileStatus(path: resolved) else { throw .notFound(path: path) }
        guard status.isRegularFile else { throw .notAFile(path: path) }
        return SourceIdentity(path: path, resolvedPath: resolved, device: status.device, inode: status.inode, size: status.size,
                              modificationTimeNanoseconds: status.modificationTimeNanoseconds)
    }

    /// Pre-export check (specification section 6.1): the file must still be the inspected one.
    public static func isUnchanged(_ identity: SourceIdentity) -> Bool {
        (try? Self.identity(of: identity.path)).map { $0.sameFile(as: identity) } ?? false
    }
}
