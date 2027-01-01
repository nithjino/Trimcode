import ConversionCore

/// Issue fields each part of the editing UI shows, by prefix. The Edits section shows every
/// other `edits.` issue, derived from this table, so a new section can't show its issues twice.
enum EditIssueFields {
    static let trim = ["edits.trim"] // Under the preview's trim bar.
    static let timeline = ["edits.segments", "edits.joinedClips", "edits.speed", "edits.reverse"]
    static let effects = ["edits.rangeConversion"]
    static let fades = ["edits.fade"]
    static let replacementAudio = ["edits.replacementAudio"]
    static let subtitles = ["edits.subtitles"]
    static let captions = ["edits.captions"]
    static let overlays = ["edits.overlays"]
    static let blurs = ["edits.blurs"]

    static let shownElsewhere = trim + timeline + effects + fades + replacementAudio + subtitles + captions + overlays + blurs
}

extension [ValidationIssue] {
    /// Issues whose field starts with any of `prefixes`.
    func under(_ prefixes: [String]) -> [ValidationIssue] {
        filter { issue in prefixes.contains { issue.field.hasPrefix($0) } }
    }
}
