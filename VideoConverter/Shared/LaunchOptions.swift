import Foundation

/// Launch options used by verification scripts and UI tests. Normal launches pass none of them,
/// and none of them change how a conversion is planned or executed.
///
/// Every option is a `-Key value` pair, matching AppKit's argument-domain convention (M0
/// finding: an unpaired token was treated as a document to open, so no window appeared).
struct LaunchOptions: Sendable {
    /// `-VCImport </abs/file>`: add this file at launch (UI tests avoid driving the open panel).
    var importPaths: [String] = []
    /// `-VCOutputDirectory </abs/dir>`: default destination for new drafts.
    var outputDirectory: String?
    /// `-VCWindowSize <W>x<H>`: resize the workspace content after launch (screenshot tests).
    var windowSize: CGSize?
    /// `-VCFeasibilityReport </abs/path.json>`: write the feasibility report, then quit.
    var feasibilityReportPath: String?
    /// `-VCSimulateMissingTools YES`: search no locations, exercising the missing-tools state.
    var simulateMissingTools = false
    /// `-VCExplicitFFmpeg </abs> -VCExplicitFFprobe </abs>`: use this pair in memory only.
    var explicitTools: (ffmpeg: String, ffprobe: String)?
    /// `-VCPreviewCache </abs/dir>`: keep preview stills and samples here instead of the user's Caches folder.
    var previewCacheDirectory: String?
    /// `-VCSupportDirectory </abs/dir>`: keep the queue, attempt journals, and custom presets here
    /// instead of Application Support, and General preferences in memory only.
    var supportDirectory: String?
    /// Debug builds only — `-VCTestTerminateAt <preparing|encoding|verifying|publishing|published>`:
    /// force-quit (SIGKILL) when the first attempt reaches that point, for crash-recovery tests.
    var terminateAt: String?

    static func parse(_ arguments: [String]) -> LaunchOptions {
        var values: [String: [String]] = [:]
        var index = arguments.index(after: arguments.startIndex)
        while index < arguments.endIndex {
            let key = arguments[index]
            let next = arguments.index(after: index)
            if key.hasPrefix("-VC"), next < arguments.endIndex {
                values[String(key.dropFirst()), default: []].append(arguments[next])
                index = arguments.index(after: next)
            } else {
                index = next // AppKit/XCTest arguments such as -ApplePersistenceIgnoreState YES.
            }
        }

        var options = LaunchOptions()
        options.importPaths = (values["VCImport"] ?? []).filter { $0.hasPrefix("/") }
        options.outputDirectory = values["VCOutputDirectory"]?.last.flatMap { $0.hasPrefix("/") ? $0 : nil }
        if let size = values["VCWindowSize"]?.last {
            let parts = size.split(separator: "x").compactMap { Double($0) }
            if parts.count == 2 { options.windowSize = CGSize(width: parts[0], height: parts[1]) }
        }
        options.feasibilityReportPath = values["VCFeasibilityReport"]?.last.flatMap { $0.hasPrefix("/") ? $0 : nil }
        options.simulateMissingTools = ["YES", "1", "true"].contains(values["VCSimulateMissingTools"]?.last ?? "")
        options.previewCacheDirectory = values["VCPreviewCache"]?.last.flatMap { $0.hasPrefix("/") ? $0 : nil }
        options.supportDirectory = values["VCSupportDirectory"]?.last.flatMap { $0.hasPrefix("/") ? $0 : nil }
        #if DEBUG
        options.terminateAt = values["VCTestTerminateAt"]?.last
        #endif
        if let ffmpeg = values["VCExplicitFFmpeg"]?.last, let ffprobe = values["VCExplicitFFprobe"]?.last {
            options.explicitTools = (ffmpeg, ffprobe)
        }
        return options
    }
}
