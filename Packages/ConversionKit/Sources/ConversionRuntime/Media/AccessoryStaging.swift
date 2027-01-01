import ConversionCore
#if canImport(CoreText)
import CoreText
#else
import CLinux
#endif
import Foundation

/// Prepares a timeline's accessory files in a private directory (an attempt's staging folder,
/// or a preview folder): rendered captions, and for burn-in the subtitles under a generated
/// name plus the source's attached fonts (specification section 6.4). Every file it creates is
/// returned so its owner removes exactly those; fonts are never installed anywhere.
///
/// Failure or cancellation at any stage removes the files this preparation created (code review
/// R08), and `willCreate` reports each path before it is created, so an attempt's journal knows
/// it even if the app stops mid-way. Files that were already there (a preview folder's earlier
/// captions) are left in place.
public enum AccessoryStaging {
    /// Attached fonts beyond this total are not used (substitution is reported instead).
    public static let fontBudgetBytes: Int64 = 50 << 20

    public struct Prepared: Sendable {
        public var assets: AuxiliaryAssets
        public var files: [String]
        public var notes: [String]
    }

    public enum Failure: Error, Sendable, Equatable {
        case changed(String)
        case failed(String)
        /// The owner canceled a helper (or stopped it before launch).
        case canceled

        static func subtitleFileChanged(_ file: SourceIdentity) -> Failure {
            .changed("The subtitle file “\(file.fileName)” changed or moved after it was chosen.")
        }
    }

    /// Told each path before it is created; `false` stops preparation (the owner could not record it).
    public typealias WillCreate = @Sendable (String) -> Bool

    /// `directory` must exist and belong to the caller.
    public static func prepare(_ plan: ConversionPlan, into directory: String, ffmpegPath: String, runner: ProcessRunner,
                               run: ChildRun? = nil, willCreate: WillCreate? = nil) async -> Result<Prepared, Failure> {
        guard let timeline = plan.timeline else {
            if case .external(let source, _, _)? = plan.subtitle?.source, !MediaInspector.isUnchanged(source) {
                return .failure(.subtitleFileChanged(source))
            }
            return .success(Prepared(assets: .none, files: [], notes: []))
        }
        return await prepare(timeline, captions: plan.edits.captions, sourcePath: plan.source.path, subtitle: plan.subtitle,
                             into: directory, ffmpegPath: ffmpegPath, runner: runner, run: run, willCreate: willCreate)
    }

    public static func prepare(_ timeline: TimelinePlan, captions: [Caption], sourcePath: String, subtitle: PlannedSubtitle?,
                               into directory: String, ffmpegPath: String, runner: ProcessRunner,
                               run: ChildRun? = nil, willCreate: WillCreate? = nil) async -> Result<Prepared, Failure> {
        var created: [String] = []
        let result = await stage(timeline, captions: captions, sourcePath: sourcePath, subtitle: subtitle, into: directory,
                                 ffmpegPath: ffmpegPath, runner: runner, run: run, willCreate: willCreate, created: &created)
        if case .failure = result {
            for path in created { unlink(path) }
        }
        return result
    }

    /// Why the chosen overlay images or subtitle files can no longer be used, or `nil`.
    public static func changedInput(_ timeline: TimelinePlan, subtitle: PlannedSubtitle?) -> Failure? {
        for layer in timeline.overlays {
            if case .image(let source) = layer.content, !MediaInspector.isUnchanged(source) {
                return .changed("The overlay image “\(source.fileName)” changed or moved after it was chosen.")
            }
        }
        for source in [subtitle?.source, timeline.burnIn?.source].compactMap(\.self) {
            if case .external(let file, _, _) = source, !MediaInspector.isUnchanged(file) {
                return .subtitleFileChanged(file)
            }
        }
        return nil
    }

    /// `created` collects every file this call writes (removed again by the caller on failure).
    private static func stage(_ timeline: TimelinePlan, captions: [Caption], sourcePath: String, subtitle: PlannedSubtitle?,
                              into directory: String, ffmpegPath: String, runner: ProcessRunner, run: ChildRun?,
                              willCreate: WillCreate?, created: inout [String]) async -> Result<Prepared, Failure> {
        var recordFailed = false
        func claim(_ path: String) -> Bool {
            guard willCreate?(path) ?? true else {
                recordFailed = true
                return false
            }
            created.append(path)
            return true
        }
        let notRecorded = Failure.failed("Trimcode couldn't record a file it was about to create.")
        // Without an owner's runner, cancelling the calling task stops the running helper.
        let run = run ?? runner.childRun
        // Accessory files must be exactly what was chosen.
        if let changed = changedInput(timeline, subtitle: subtitle) { return .failure(changed) }
        // The renderer removes its own files if it fails part-way.
        let report: ((String) -> Bool)? = willCreate.map { willCreate in
            { path in
                if willCreate(path) { return true }
                recordFailed = true
                return false
            }
        }
        guard let rendered = CaptionRenderer.render(timeline, captions: captions, into: directory, willCreate: report) else {
            return .failure(recordFailed ? notRecorded : .failed("A caption could not be drawn."))
        }
        created += rendered.created
        var prepared = Prepared(assets: AuxiliaryAssets(captions: rendered.assets), files: rendered.files, notes: [])

        guard let burnIn = timeline.burnIn else { return .success(prepared) }
        prepared.assets.workingDirectory = directory
        let staged = directory + "/" + burnIn.stagedName
        switch burnIn.source {
        case .external(let source, _, _):
            guard MediaInspector.isUnchanged(source) else {
                return .failure(.subtitleFileChanged(source))
            }
            guard claim(staged) else { return .failure(notRecorded) }
            do {
                if FileManager.default.fileExists(atPath: staged) { try FileManager.default.removeItem(atPath: staged) }
                try FileManager.default.copyItem(atPath: source.path, toPath: staged)
            } catch {
                return .failure(.failed("The subtitle file could not be prepared: \(error.localizedDescription)"))
            }
        case .embedded(let index, _):
            let codec = burnIn.format.ffmpegName
            let request = ProcessRequest(executable: URL(filePath: ffmpegPath), arguments: FFmpegArguments.quietHeader + ["-y"]
                + FFmpegArguments.fileInput(sourcePath) + ["-map", "0:\(index)", "-c:s", codec, "-f", codec, "file:" + staged],
                timeout: .seconds(60), standardOutputRetention: .discard, standardErrorRetention: .tail(16 << 10))
            guard claim(staged) else { return .failure(notRecorded) }
            switch await run(request) {
            case .success(let result)? where result.succeeded: break
            case .success(let result)?:
                return .failure(.failed("The subtitles could not be extracted: \(result.standardErrorText.suffix(300))"))
            case .failure(let error)?:
                return .failure(.failed("The subtitles could not be extracted: \(error)"))
            case nil:
                return .failure(.canceled)
            }
        }
        prepared.files.append(staged)

        // Attached fonts, under generated names and within a size budget.
        var total: Int64 = 0
        for (number, attachment) in burnIn.fontAttachments.enumerated() {
            let font = directory + "/font-\(number).ttf"
            let request = ProcessRequest(executable: URL(filePath: ffmpegPath), arguments: FFmpegArguments.quietHeader
                + ["-y", "-dump_attachment:\(attachment)", font] + FFmpegArguments.fileInput(sourcePath) + ["-t", "0", "-f", "null", "-"],
                timeout: .seconds(30), standardOutputRetention: .discard, standardErrorRetention: .tail(8 << 10))
            guard claim(font) else { return .failure(notRecorded) }
            // A missing attachment is substituted (reported by the size check below), but a
            // canceled preparation stops here.
            guard await run(request) != nil else { return .failure(.canceled) }
            guard let size = AttemptJournal.FileIdentity.of(font)?.size else { continue }
            prepared.files.append(font)
            total += size
            // Enforced as fonts arrive (code review R07): no further font is extracted over budget.
            if total > fontBudgetBytes { break }
        }
        if total > fontBudgetBytes {
            for file in prepared.files where file.hasPrefix(directory + "/font-") { unlink(file) }
            prepared.files.removeAll { $0.hasPrefix(directory + "/font-") }
            prepared.notes.append("The attached fonts are larger than \(fontBudgetBytes >> 20) MB, so installed fonts are used instead.")
        }
        return .success(prepared)
    }
}

extension AccessoryStaging {
    /// Only inputs that change files staged here affect the folder name.
    public static func previewDirectory(base: URL, timeline: TimelinePlan, captions: [Caption], source: SourceIdentity) -> URL? {
        struct Content: Encodable {
            var captions: [String]
            var subtitle: SubtitleChoice.Source?
            var subtitleName: String?
            var attachments: [Int]
            var video: SourceIdentity?
        }
        var names: [String] = []
        for layer in timeline.overlays {
            guard case .caption(let index) = layer.content else { continue }
            guard captions.indices.contains(index),
                  let name = CaptionRenderer.fileName(captions[index], index: index, width: layer.width, height: layer.height) else { return nil }
            names.append(name)
        }
        let burnIn = timeline.burnIn
        let video: SourceIdentity? = if case .embedded? = burnIn?.source { source } else { burnIn?.usesAttachedFonts == true ? source : nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let inputs = Content(captions: names, subtitle: burnIn?.source, subtitleName: burnIn?.stagedName,
                             attachments: burnIn?.fontAttachments ?? [], video: video)
        guard let data = try? encoder.encode(inputs) else { return nil }
        let directory = base.appending(path: StableHash.hex(data), directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) {
            guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil else { return nil }
        }
        return directory
    }
}

/// Fonts an ASS subtitle file asks for that neither this Mac nor the attachments provide; they
/// are substituted when the subtitles are drawn (section 6.4: show the substitution).
public enum SubtitleFonts {
    /// Bytes read from an ASS file to find its styles. They precede the events in the format
    /// ([Script Info], [V4+ Styles], then [Events]), so a large subtitle file is never read whole.
    public static let inspectionLimit = 1 << 20

    /// Missing fonts of the ASS file at `path`, read off the calling actor and bounded
    /// (code review R06). `nil` when the file can't be read or is no longer `source`.
    public static func missing(inASSFile source: SourceIdentity, limit: Int = inspectionLimit) async -> [String]? {
        guard let handle = FileHandle(forReadingAtPath: source.path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit) else { return nil }
        // Read the identity again: a file replaced meanwhile must not be described.
        guard MediaInspector.isUnchanged(source) else { return nil }
        return missing(inASS: String(decoding: data, as: UTF8.self))
    }

    public static func requested(inASS text: String) -> [String] {
        var fontField: Int?
        var names: [String] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            // Styles come before the events; nothing after this line names a style font.
            if line.lowercased().hasPrefix("[events]") { break }
            if line.lowercased().hasPrefix("format:"), fontField == nil || line.contains("Fontname") {
                let fields = line.dropFirst(7).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if let index = fields.firstIndex(where: { $0.caseInsensitiveCompare("Fontname") == .orderedSame }) { fontField = index }
            } else if line.lowercased().hasPrefix("style:"), let fontField {
                let fields = line.dropFirst(6).split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                if fields.indices.contains(fontField), !fields[fontField].isEmpty, !names.contains(fields[fontField]) { names.append(fields[fontField]) }
            }
        }
        return names
    }

    /// Requested fonts this Mac does not have (Core Text substitutes another family for them).
    public static func missing(inASS text: String) -> [String] {
        requested(inASS: text).filter { !isInstalled($0) }
    }

    static func isInstalled(_ name: String) -> Bool {
        #if os(Linux)
        // Lists fonts whose family or full name is `name` (ignoring case). Asking for the best match
        // would always find some substitute.
        return [FC_FAMILY, FC_FULLNAME].contains { property in
            let pattern = FcPatternCreate()
            defer { FcPatternDestroy(pattern) }
            FcPatternAddString(pattern, property, Array(name.utf8) + [0])
            let objects = FcObjectSetCreate()
            defer { FcObjectSetDestroy(objects) }
            FcObjectSetAdd(objects, property)
            guard let fonts = FcFontList(nil, pattern, objects) else { return false }
            defer { FcFontSetDestroy(fonts) }
            return fonts.pointee.nfont > 0
        }
        #else
        let font = CTFontCreateWithName(name as CFString, 12, nil)
        let family = CTFontCopyFamilyName(font) as String
        let full = CTFontCopyFullName(font) as String
        return family.caseInsensitiveCompare(name) == .orderedSame || full.caseInsensitiveCompare(name) == .orderedSame
        #endif
    }
}
