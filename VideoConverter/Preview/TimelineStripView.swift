import ConversionCore
import SwiftUI

/// The whole source as a filmstrip with its waveform (D53). Click or drag to move the playhead;
/// drag the yellow handles to trim. Numeric trim fields below do the same precisely.
struct TimelineStripView: View {
    let model: AppModel
    let sourceID: String
    let asset: MediaAsset
    let duration: MediaTime
    let edits: EditRecipe
    let compiled: CompiledEdits?
    let video: VideoProperties?
    let preview: PreviewModel

    private static let handleWidth: CGFloat = 10
    private static let space = "timelineStrip"

    private var strip: TimelineStrip? { model.strips[sourceID] }
    private var trimEditable: Bool { preview.canEditTrim && edits.segments.isEmpty }
    private var start: MediaTime { edits.trim?.start ?? .zero }
    private var end: MediaTime { edits.trim?.end ?? duration }
    private var kept: [TimeRange] {
        edits.segments.isEmpty ? [TimeRange(start: start, end: end)].compactMap { $0 } : edits.segments
    }

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width - 2 * Self.handleWidth, 1)
            ZStack(alignment: .topLeading) {
                pictures(width: width)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space)).onChanged { seek(to: time(at: $0.location.x, width: width)) })
                    .offset(x: Self.handleWidth)
                if edits.segments.isEmpty {
                    handle("Trim start", systemImage: "chevron.compact.left", time: start, identifier: "trimStartHandle") { setTrim(start: $0) }
                        .offset(x: x(start, width))
                        .gesture(drag(width) { setTrim(start: $0) })
                    handle("Trim end", systemImage: "chevron.compact.right", time: end, identifier: "trimEndHandle") { setTrim(end: $0) }
                        .offset(x: x(end, width) + Self.handleWidth)
                        .gesture(drag(width) { setTrim(end: $0) })
                }
                if let playhead = preview.stripPlayhead(edits: compiled) {
                    Rectangle().fill(.white).frame(width: 2).shadow(color: .black, radius: 1)
                        .offset(x: x(min(playhead, duration), width) + Self.handleWidth - 1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .coordinateSpace(.named(Self.space))
        }
        .frame(height: 52)
        .task(id: model.stripKey(sourceID)) {
            if let key = model.stripKey(sourceID) { await model.loadStrip(key, sourceID: sourceID) }
        }
    }

    private func pictures(width: CGFloat) -> some View {
        ZStack(alignment: .bottom) {
            HStack(spacing: 0) {
                ForEach(0..<TimelineStrip.frameCount, id: \.self) { index in
                    ZStack {
                        Color(white: 0.15)
                        if let image = strip?.frames[index] {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                        }
                    }
                    .frame(width: width / CGFloat(TimelineStrip.frameCount), height: 52)
                    .clipped()
                }
            }
            if let waveform = strip?.waveform {
                Image(nsImage: waveform).resizable().foregroundStyle(.white.opacity(0.85))
                    .frame(width: width, height: 24)
                    .background(.black.opacity(0.45))
            }
            // What the edits leave out is dimmed.
            Canvas { context, size in
                var dimmed = Path(CGRect(origin: .zero, size: size))
                for range in kept {
                    let rect = CGRect(x: x(range.start, size.width), y: 0, width: x(range.end, size.width) - x(range.start, size.width), height: size.height)
                    dimmed = dimmed.subtracting(Path(rect))
                }
                context.fill(dimmed, with: .color(.black.opacity(0.65)))
                if edits.segments.count > 1 {
                    for range in kept {
                        let rect = CGRect(x: x(range.start, size.width), y: 1, width: max(x(range.end, size.width) - x(range.start, size.width), 2), height: size.height - 2)
                        context.stroke(Path(rect), with: .color(.yellow), lineWidth: 2)
                    }
                }
            }
        }
        .frame(width: width, height: 52)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .help("Click to move the playhead.")
        .accessibilityElement()
        .accessibilityLabel("Timeline position")
        .accessibilityValue(preview.stripPlayhead(edits: compiled).map(Timecode.format) ?? "Outside this video")
        .accessibilityAdjustableAction { direction in
            let step = MediaTime.seconds(1), now = preview.stripPlayhead(edits: compiled) ?? .zero
            seek(to: (direction == .increment ? now.adding(step) : now.subtracting(step)) ?? now)
        }
        .accessibilityIdentifier("timelineStrip")
    }

    private func handle(_ label: String, systemImage: String, time: MediaTime, identifier: String, set: @escaping (MediaTime) -> Void) -> some View {
        RoundedRectangle(cornerRadius: 3)
            .fill(trimEditable ? Color.yellow : .gray)
            .overlay { Image(systemName: systemImage).foregroundStyle(.black).accessibilityHidden(true) }
            .frame(width: Self.handleWidth, height: 52)
            .contentShape(Rectangle().inset(by: -4))
            .help(trimEditable ? "\(label): drag to change it" : "Switch to Source to edit the trim.")
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue(Timecode.format(time))
            .accessibilityAdjustableAction { direction in
                let step = MediaTime.stepFor(video).step
                if let moved = direction == .increment ? time.adding(step) : time.subtracting(step) { set(moved) }
            }
            .accessibilityIdentifier(identifier)
    }

    private func drag(_ width: CGFloat, _ set: @escaping (MediaTime) -> Void) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.space)).onChanged { set(time(at: $0.location.x, width: width)) }
    }

    private func x(_ time: MediaTime, _ width: CGFloat) -> CGFloat { CGFloat(time.seconds / duration.seconds) * width }

    /// The time under `x`, on a frame boundary; the far right is the end itself.
    private func time(at x: CGFloat, width: CGFloat) -> MediaTime {
        let fraction = min(max((x - Self.handleWidth) / width, 0), 1)
        if fraction == 1 { return duration }
        let time = MediaTime(value: Int64(fraction * duration.seconds * 1000), timescale: 1000) ?? .zero
        return time.roundedDown(to: MediaTime.stepFor(video).step) ?? time
    }

    private func seek(to time: MediaTime) {
        let last = duration.subtracting(MediaTime.stepFor(video).step) ?? .zero
        preview.seek(toSource: min(max(time, .zero), max(last, .zero)), edits: compiled)
    }

    /// Moves one edge, stopping a frame before the other, and shows the frame there.
    private func setTrim(start newStart: MediaTime? = nil, end newEnd: MediaTime? = nil) {
        guard trimEditable else { return }
        let step = MediaTime.stepFor(video).step
        let from = newStart.map { min(max($0, .zero), end.subtracting(step) ?? .zero) } ?? start
        let to = newEnd.map { max(min($0, duration), start.adding(step) ?? duration) } ?? end
        guard let range = TimeRange(start: from, end: to) else { return }
        TrimBar.store(range, model: model, sourceID: sourceID, asset: asset, coalescing: true)
        seek(to: newStart != nil ? from : to.subtracting(step) ?? to)
    }
}
