import ConversionCore

/// The trim's rules, shared by its buttons, the I and O keys, and the timeline strip.
@MainActor
enum TrimEditing {
    static func setStart(_ time: MediaTime, preview: PreviewModel, model: AppModel, sourceID: String, asset: MediaAsset) {
        guard preview.canEditTrim else { return }
        guard let end = model.workspace.draft(for: sourceID)?.settings.edits.trim?.end ?? asset.duration else {
            AppFeedback.beep() // Unknown length: choose an end first.
            return
        }
        store(TimeRange(start: time, end: end), model: model, sourceID: sourceID, asset: asset)
    }

    static func setEnd(_ time: MediaTime, preview: PreviewModel, model: AppModel, sourceID: String, asset: MediaAsset) {
        guard preview.canEditTrim else { return }
        let start = model.workspace.draft(for: sourceID)?.settings.edits.trim?.start ?? .zero
        let clamped = asset.duration.map { min(time, $0) } ?? time
        store(TimeRange(start: start, end: clamped), model: model, sourceID: sourceID, asset: asset)
    }

    /// End must follow start; a range covering the whole known video is no trim.
    static func store(_ range: TimeRange?, model: AppModel, sourceID: String, asset: MediaAsset, coalescing: Bool = false) {
        guard let range else {
            AppFeedback.beep()
            return
        }
        let whole = range.start == .zero && asset.duration.map { range.end == $0 } == true
        model.workspace.setTrim(sourceID, whole ? nil : range, coalescing: coalescing)
    }
}

/// What the timeline strip shows and how dragging on it edits the trim (D53).
@MainActor
struct TimelineEditing {
    let model: AppModel
    let sourceID: String
    let asset: MediaAsset
    let duration: MediaTime
    let edits: EditRecipe
    let compiled: CompiledEdits?
    let video: VideoProperties?
    let preview: PreviewModel

    var trimEditable: Bool { preview.canEditTrim && edits.segments.isEmpty }
    var start: MediaTime { edits.trim?.start ?? .zero }
    var end: MediaTime { edits.trim?.end ?? duration }
    /// What the edits keep; the rest is dimmed.
    var kept: [TimeRange] {
        edits.segments.isEmpty ? [TimeRange(start: start, end: end)].compactMap { $0 } : edits.segments
    }

    /// The time at `fraction` of the strip, on a frame boundary; the far right is the end itself.
    func time(atFraction fraction: Double) -> MediaTime {
        let fraction = min(max(fraction, 0), 1)
        if fraction == 1 { return duration }
        let time = MediaTime(value: Int64(fraction * duration.seconds * 1000), timescale: 1000) ?? .zero
        return time.roundedDown(to: MediaTime.stepFor(video).step) ?? time
    }

    func seek(to time: MediaTime) {
        let last = duration.subtracting(MediaTime.stepFor(video).step) ?? .zero
        preview.seek(toSource: min(max(time, .zero), max(last, .zero)), edits: compiled)
    }

    /// Moves one edge, stopping a frame before the other, and shows the frame there.
    func setTrim(start newStart: MediaTime? = nil, end newEnd: MediaTime? = nil) {
        guard trimEditable else { return }
        let step = MediaTime.stepFor(video).step
        let from = newStart.map { min(max($0, .zero), end.subtracting(step) ?? .zero) } ?? start
        let to = newEnd.map { max(min($0, duration), start.adding(step) ?? duration) } ?? end
        guard let range = TimeRange(start: from, end: to) else { return }
        TrimEditing.store(range, model: model, sourceID: sourceID, asset: asset, coalescing: true)
        seek(to: newStart != nil ? from : to.subtracting(step) ?? to)
    }
}
