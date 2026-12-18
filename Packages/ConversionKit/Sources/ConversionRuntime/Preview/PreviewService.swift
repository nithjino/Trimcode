import ConversionCore
import CryptoKit
import Darwin
import Foundation

public enum PreviewError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The request cannot be expressed (for example a time outside the edited timeline).
    case invalidRequest
    /// FFmpeg failed; carries the last line of its message.
    case failed(String)
    case canceled
    /// The file changed or moved since it was inspected.
    case sourceChanged

    public var description: String {
        switch self {
        case .invalidRequest: "The preview could not be prepared for this position."
        case .failed(let message): message.isEmpty ? "FFmpeg could not prepare the preview." : "FFmpeg could not prepare the preview: \(message)"
        case .canceled: "The preview was canceled."
        case .sourceChanged: "The video changed or moved after it was inspected. Add it again to preview it."
        }
    }
}

/// Generates and caches preview stills and motion samples (specification section 10).
///
/// - One owner per request (code review R04): accessory preparation (captions, burned-in
///   subtitles, fonts), generation, and teardown run inside one serialized generation. A new
///   request cancels the one in flight — preparation helpers included — and its children have
///   exited before the next one starts. A request whose caller was already canceled never
///   starts work or cancels newer work.
/// - Requests are keyed by the source identity, the tool fingerprint, and the exact argument
///   tokens, so an edit, a changed file, or other tools never reuse an old result. The caller
///   still rejects stale completions by its own request revision.
/// - The cache is bounded (default 1 GiB) and evicts least recently used files, never the most
///   recent still or sample (they may be on screen). The budget covers prepared accessory
///   folders too (code review R07); the folder in use and the most recent one are kept.
/// - Prepared accessories are reused across scrubs while their files exist: captions are not
///   drawn again and subtitles are not extracted again for the same content.
public actor PreviewService {
    public enum Kind: String, Sendable, Hashable {
        case still = "png"
        case sample = "mp4"
    }

    /// Captions, overlays, and burned-in subtitles a preview needs prepared first (M9).
    public struct Accessories: Sendable {
        public var timeline: TimelinePlan
        public var captions: [Caption]

        public init(timeline: TimelinePlan, captions: [Caption]) {
            self.timeline = timeline
            self.captions = captions
        }
    }

    public struct Request: Sendable {
        public var kind: Kind
        public var ffmpegPath: String
        public var toolchain: ToolchainFingerprint
        public var source: SourceIdentity
        /// Builds the FFmpeg arguments for an output path and the prepared accessory files
        /// (`PreviewArguments`).
        public var arguments: @Sendable (String, AuxiliaryAssets) -> [String]?
        public var accessories: Accessories?

        public init(kind: Kind, ffmpegPath: String, toolchain: ToolchainFingerprint, source: SourceIdentity,
                    accessories: Accessories? = nil, arguments: @escaping @Sendable (String, AuxiliaryAssets) -> [String]?) {
            self.kind = kind
            self.ffmpegPath = ffmpegPath
            self.toolchain = toolchain
            self.source = source
            self.accessories = accessories
            self.arguments = arguments
        }

        /// A request without accessory files.
        public init(kind: Kind, ffmpegPath: String, toolchain: ToolchainFingerprint, source: SourceIdentity,
                    arguments: @escaping @Sendable (String) -> [String]?) {
            self.init(kind: kind, ffmpegPath: ffmpegPath, toolchain: toolchain, source: source, accessories: nil) { output, _ in
                arguments(output)
            }
        }
    }

    public static let defaultLimitBytes: Int64 = 1 << 30

    public nonisolated let directory: URL
    /// Content-named folders of prepared accessory files, beside `directory`.
    public nonisolated let assetsDirectory: URL
    private let runner: ProcessRunner
    private let limitBytes: Int64
    private var active: Task<URL, any Error>?
    /// Most recent result per kind; never evicted or cleared.
    private var pinned: [Kind: URL] = [:]
    /// Export priority (section 10): no motion sample is made while a conversion runs.
    private var samplesAllowed = true
    private var activeKind: Kind?
    /// Prepared accessory folders by name, reused while every file still exists.
    private var preparedFolders: [String: AccessoryStaging.Prepared] = [:]
    /// The asset folder a generation is preparing or reading; never evicted.
    private var assetFolderInUse: String?
    /// The most recently used asset folder (the next scrub likely needs it); never evicted.
    private var recentAssetFolder: String?

    public init(runner: ProcessRunner, directory: URL, limitBytes: Int64 = PreviewService.defaultLimitBytes) {
        self.runner = runner
        self.directory = directory
        assetsDirectory = directory.deletingLastPathComponent().appending(path: "PreviewAssets", directoryHint: .isDirectory)
        self.limitBytes = limitBytes
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        // Unfinished files from an earlier run are never valid results.
        for file in (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        where file.contains(".partial-") && Self.isOwnName(file, digits: 64...64) {
            unlink(directory.appending(path: file).path(percentEncoded: false))
        }
    }

    /// The default location: the user's Caches folder.
    public static func defaultDirectory(bundleIdentifier: String) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appending(path: bundleIdentifier).appending(path: "Previews")
    }

    public static let samplesBlockedMessage = "Samples wait while a conversion is running."

    /// Export priority at the runtime boundary: while `false`, sample requests fail and an
    /// in-flight sample is canceled. Stills stay available.
    public func setSamplesAllowed(_ allowed: Bool) {
        samplesAllowed = allowed
        if !allowed, activeKind == .sample { active?.cancel() }
    }

    /// The cached or newly generated file for `request`. Cancelling the calling task cancels
    /// the generation; a newer request also cancels it.
    public func generate(_ request: Request) async throws(PreviewError) -> URL {
        // A caller canceled before it got here must not retire newer work.
        guard !Task.isCancelled else { throw .canceled }
        if request.kind == .sample, !samplesAllowed { throw .failed(Self.samplesBlockedMessage) }
        guard MediaInspector.isUnchanged(request.source) else { throw .sourceChanged }
        // Without accessories the key is known now: a cached result returns at once, and the
        // newer request still retires the obsolete one in flight.
        if request.accessories == nil {
            guard let keyArguments = request.arguments("<output>", .none) else { throw .invalidRequest }
            let final = finalURL(request, keyArguments: keyArguments, assets: .none)
            if FileManager.default.fileExists(atPath: final.path(percentEncoded: false)) {
                active?.cancel()
                touch(final)
                pinned[request.kind] = final
                return final
            }
        }

        let previous = active
        previous?.cancel()
        let task = Task { () async throws -> URL in
            _ = await previous?.result // Its children have exited: one generation at a time.
            try Task.checkCancellation()
            return try await self.produce(request)
        }
        active = task
        activeKind = request.kind
        do {
            let url = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            pinned[request.kind] = url
            evict()
            return url
        } catch let error as PreviewError {
            throw error
        } catch {
            throw .canceled
        }
    }

    /// One generation: prepare accessories, then reuse a cached result or run FFmpeg.
    private func produce(_ request: Request) async throws -> URL {
        var assets = AuxiliaryAssets.none
        if let accessories = request.accessories {
            guard let folder = assetFolder(for: accessories, source: request.source) else {
                throw PreviewError.failed("The preview's captions could not be prepared.")
            }
            let name = folder.lastPathComponent
            assetFolderInUse = name
            recentAssetFolder = name
            defer { if assetFolderInUse == name { assetFolderInUse = nil } }
            assets = try await prepare(accessories, in: folder, request: request)
            try Task.checkCancellation()
        }
        guard let keyArguments = request.arguments("<output>", assets) else { throw PreviewError.invalidRequest }
        let final = finalURL(request, keyArguments: keyArguments, assets: assets)
        if FileManager.default.fileExists(atPath: final.path(percentEncoded: false)) {
            touch(final)
            return final
        }
        let partial = directory.appending(path: "\(final.deletingPathExtension().lastPathComponent).partial-\(UUID().uuidString).\(request.kind.rawValue)")
        let partialPath = partial.path(percentEncoded: false)
        guard let arguments = request.arguments(partialPath, assets) else { throw PreviewError.invalidRequest }
        let result: ProcessResult
        do {
            result = try await runner.run(ProcessRequest(
                executable: URL(filePath: request.ffmpegPath), arguments: arguments,
                workingDirectory: assets.workingDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) },
                timeout: request.kind == .still ? .seconds(30) : .seconds(180),
                standardOutputRetention: .discard, standardErrorRetention: .tail(16 << 10)
            ))
        } catch {
            unlink(partialPath)
            throw error is CancellationError ? PreviewError.canceled : PreviewError.failed("FFmpeg could not be started.")
        }
        guard result.succeeded, let written = FileStatus(path: partialPath), written.size > 0 else {
            unlink(partialPath)
            if result.stopReason == .canceled || Task.isCancelled { throw PreviewError.canceled }
            throw PreviewError.failed(result.lastErrorLine)
        }
        guard rename(partialPath, final.path(percentEncoded: false)) == 0 else {
            unlink(partialPath)
            throw PreviewError.failed("The preview file could not be saved.")
        }
        return final
    }

    private func finalURL(_ request: Request, keyArguments: [String], assets: AuxiliaryAssets) -> URL {
        directory.appending(path: "\(Self.key(request, keyArguments, workingDirectory: assets.workingDirectory)).\(request.kind.rawValue)")
    }

    /// The folder's prepared accessories: reused when every file is still there and the chosen
    /// files are unchanged, otherwise prepared again (cancellable, like the rest of the generation).
    private func prepare(_ accessories: Accessories, in folder: URL, request: Request) async throws -> AuxiliaryAssets {
        let name = folder.lastPathComponent
        if let cached = preparedFolders[name], cached.files.allSatisfy({ FileManager.default.fileExists(atPath: $0) }) {
            if case .changed(let message)? = AccessoryStaging.changedInput(accessories.timeline, subtitle: nil) {
                preparedFolders[name] = nil
                throw PreviewError.failed(message)
            }
            return cached.assets
        }
        switch await AccessoryStaging.prepare(accessories.timeline, captions: accessories.captions, sourcePath: request.source.path,
                                              subtitle: nil, into: folder.path(percentEncoded: false), ffmpegPath: request.ffmpegPath,
                                              runner: runner, run: runner.childRun) {
        case .success(let prepared):
            if preparedFolders.count >= Self.assetFolderLimit { preparedFolders = preparedFolders.filter { $0.key == recentAssetFolder } }
            preparedFolders[name] = prepared
            return prepared.assets
        case .failure(.changed(let message)), .failure(.failed(let message)):
            try Task.checkCancellation()
            throw PreviewError.failed(message)
        case .failure(.canceled):
            try Task.checkCancellation()
            throw PreviewError.canceled
        }
    }

    /// The content-named asset folder for this request. Called only inside a generation, so no
    /// other preparation or FFmpeg run is using any folder while older ones are evicted.
    private func assetFolder(for accessories: Accessories, source: SourceIdentity) -> URL? {
        AccessoryStaging.previewDirectory(base: assetsDirectory, timeline: accessories.timeline, captions: accessories.captions,
                                          source: source)
    }

    /// Bytes currently used by finished previews and prepared accessory folders.
    public func usage() -> Int64 {
        files().reduce(0) { $0 + $1.size } + assetFolders().reduce(0) { $0 + $1.size }
    }

    /// Removes every cached preview except those that may be on screen, and every accessory
    /// folder except the ones in use. Returns bytes freed.
    @discardableResult
    public func clear() -> Int64 {
        let keep = Set(pinned.values.map { $0.lastPathComponent })
        var freed: Int64 = 0
        for file in files() where !keep.contains(file.name) {
            if unlink(directory.appending(path: file.name).path(percentEncoded: false)) == 0 { freed += file.size }
        }
        for folder in assetFolders() where !keptAssetFolders.contains(folder.name) {
            if removeAssetFolder(folder.name) { freed += folder.size }
        }
        return freed
    }

    // MARK: Cache

    private struct CachedFile {
        var name: String
        var size: Int64
        var modified: Int64
    }

    private func files() -> [CachedFile] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        return names.compactMap { name in
            guard !name.contains(".partial-"), name.hasSuffix(".png") || name.hasSuffix(".mp4"),
                  Self.isOwnName(name, digits: 64...64) else { return nil }
            guard let status = FileStatus(path: directory.appending(path: name).path(percentEncoded: false)) else { return nil }
            return CachedFile(name: name, size: status.size, modified: status.modificationTimeNanoseconds)
        }
    }

    /// Prepared accessory folders (flat: captions, staged subtitles, fonts), with their bytes.
    private func assetFolders() -> [CachedFile] {
        let base = assetsDirectory.path(percentEncoded: false)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []
        return names.compactMap { name in
            guard Self.isOwnName(name, digits: 16...16) else { return nil }
            let folder = base + "/" + name
            guard let status = FileStatus(path: folder, followSymlinks: false), status.isDirectory else { return nil }
            let size = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
                .reduce(Int64(0)) { $0 + (FileStatus(path: folder + "/" + $1, followSymlinks: false)?.size ?? 0) }
            return CachedFile(name: name, size: size, modified: status.modificationTimeNanoseconds)
        }
    }

    /// Hash-named entries only (64-digit SHA-256 previews, 16-digit FNV-1a asset folders): cleanup never touches
    /// anything else, even if the cache folder is pointed at a folder with other files.
    static func isOwnName(_ name: String, digits: ClosedRange<Int>) -> Bool {
        let stem = name.prefix { $0 != "." }
        return digits.contains(stem.count) && stem.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    /// Accessory folders kept at most (section 10: bounded), besides the byte budget.
    static let assetFolderLimit = 20

    private var keptAssetFolders: Set<String> { Set([assetFolderInUse, recentAssetFolder].compactMap(\.self)) }

    private func removeAssetFolder(_ name: String) -> Bool {
        preparedFolders[name] = nil
        return (try? FileManager.default.removeItem(at: assetsDirectory.appending(path: name, directoryHint: .isDirectory))) != nil
    }

    /// Least recently used first — previews and accessory folders under one byte budget, and at
    /// most `assetFolderLimit` folders — skipping what may be on screen or in use.
    private func evict() {
        let keepFolders = keptAssetFolders
        for folder in assetFolders().sorted(by: { $0.modified > $1.modified }).dropFirst(Self.assetFolderLimit)
        where !keepFolders.contains(folder.name) {
            _ = removeAssetFolder(folder.name)
        }
        let previews = files().map { (entry: $0, isFolder: false) }
        let folders = assetFolders().map { (entry: $0, isFolder: true) }
        var total = (previews + folders).reduce(0) { $0 + $1.entry.size }
        guard total > limitBytes else { return }
        let keep = Set(pinned.values.map { $0.lastPathComponent })
        for item in (previews + folders).sorted(by: { $0.entry.modified < $1.entry.modified }) where total > limitBytes {
            if item.isFolder {
                guard !keepFolders.contains(item.entry.name), removeAssetFolder(item.entry.name) else { continue }
            } else {
                guard !keep.contains(item.entry.name),
                      unlink(directory.appending(path: item.entry.name).path(percentEncoded: false)) == 0 else { continue }
            }
            total -= item.entry.size
        }
    }

    private func touch(_ url: URL) {
        utimes(url.path(percentEncoded: false), nil)
    }

    static func key(_ request: Request, _ arguments: [String], workingDirectory: String?) -> String {
        var parts = [request.kind.rawValue, request.ffmpegPath]
        let tool = request.toolchain.ffmpeg
        parts += [tool.resolvedPath, "\(tool.device)", "\(tool.inode)", "\(tool.size)", "\(tool.modificationTimeNanoseconds)", tool.versionText]
        let source = request.source
        parts += [source.resolvedPath, "\(source.device)", "\(source.inode)", "\(source.size)", "\(source.modificationTimeNanoseconds)"]
        parts += arguments
        if let workingDirectory { parts.append("cwd:" + workingDirectory) }
        // Unit separators keep token boundaries unambiguous.
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\u{1F}").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
