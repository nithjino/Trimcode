import AppKit
import ConversionCore
import SwiftUI

/// Inspector › Timeline, Effects, Fades, and Replacement Audio (specification section 6.3,
/// M8). Every control is a standard, keyboard-reachable form control with numeric time fields;
/// every change is one undoable edit. The resulting output length is always shown.
struct TimelineSections: View, EditRecipeSection {
    let model: AppModel
    let sourceID: String
    let asset: MediaAsset
    let settings: ConversionDraft.Settings
    let compiled: CompiledEdits?
    /// Findings from the inspector's single planning pass (code review R14).
    let allIssues: [ValidationIssue]

    @State private var replacementMessage: String?

    private var video: VideoProperties? { settings.selectedVideo(in: asset)?.video }
    private var copies: Bool { settings.video.encoder == .copy }

    var body: some View {
        if video != nil, !copies {
            timeline
            SuggestedCutsSection(model: model, sourceID: sourceID, asset: asset, edits: edits)
            effects
            fades
            replacement
        }
    }

    // MARK: Timeline

    @ViewBuilder
    private var timeline: some View {
        let step = MediaTime.stepFor(video)
        CollapsibleSection("Timeline") {
            if edits.segments.isEmpty {
                Text("The whole video\(edits.trim == nil ? "" : " from the trim range") is one segment.")
                    .secondaryNote()
            }
            ForEach(Array(edits.segments.enumerated()), id: \.offset) { index, segment in
                SegmentRow(index: index, count: edits.segments.count, segment: segment, step: step,
                           update: { model.workspace.updateSegment(sourceID, at: index, $0) },
                           move: { model.workspace.moveSegment(sourceID, at: index, by: $0) },
                           remove: { model.workspace.removeSegment(sourceID, at: index, duration: asset.duration) })
            }
            Button("Add Segment") {
                if let duration = asset.duration { model.workspace.addSegment(sourceID, duration: duration) }
            }
            .disabled(asset.duration == nil || edits.segments.count >= EditCompiler.maximumSegments)
            .help("Segments play in the listed order; the same part may appear more than once.")
            .accessibilityIdentifier("addSegmentButton")
            // Videos joined after this one (D34); added with Join Selected Videos in the sidebar.
            ForEach(Array(edits.joinedClips.enumerated()), id: \.offset) { index, clip in
                HStack {
                    Label("Then \(clip.source.fileName)", systemImage: "film")
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(Timecode.format(clip.duration)).monospacedDigit().foregroundStyle(.secondary)
                    Button("Remove", systemImage: "minus.circle") {
                        model.workspace.setEdits(sourceID, undoName: "Remove Joined Video") { edits in
                            if edits.joinedClips.indices.contains(index) { edits.joinedClips.remove(at: index) }
                        }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Remove “\(clip.source.fileName)” from the joined video")
                    .accessibilityLabel("Remove joined video \(clip.source.fileName)")
                }
                .accessibilityElement(children: .contain)
            }

            Picker("Speed", selection: editBinding(\.speed, undoName: "Speed")) {
                ForEach(PlaybackSpeed.offered, id: \.self) { Text($0 == .normal ? "Normal" : $0.label).tag($0) }
            }
            .accessibilityIdentifier("speedPicker")
            if edits.speed != .normal, settings.audio != .none, edits.replacementAudio == nil {
                Picker("Audio at this speed", selection: editBinding(\.speedAudio, undoName: "Speed Audio")) {
                    Text("Keep pitch").tag(SpeedAudio.preservePitch)
                    Text("Leave out").tag(SpeedAudio.mute)
                }
            }
            Toggle("Reverse", isOn: editBinding(\.reverse, undoName: "Reverse"))
                .accessibilityIdentifier("reverseToggle")
            if edits.reverse, settings.audio != .none, edits.replacementAudio == nil {
                Toggle("Reverse the audio too", isOn: editBinding(\.reverseAudio, undoName: "Reverse Audio"))
                    .help("Otherwise the reversed video has no audio.")
            }
            if let duration = compiled?.duration {
                LabeledContent("Output length", value: Timecode.format(duration))
                    .accessibilityIdentifier("outputLengthLabel")
            }
            ForEach(allIssues.under(EditIssueFields.timeline)) { IssueRow(issue: $0) }
        }
    }

    // MARK: Effects

    @ViewBuilder
    private var effects: some View {
        CollapsibleSection("Effects") {
            Toggle("Deinterlace", isOn: editBinding(\.deinterlace, undoName: "Deinterlace"))
                .help(video?.fieldOrder.map { $0 == "progressive" ? "This video is progressive; deinterlacing isn't needed." : "This video is interlaced (\($0))." }
                      ?? "Removes interlacing combs from video recorded in fields.")
            Picker("Denoise", selection: editBinding(\.denoise, undoName: "Denoise")) {
                Text("Off").tag(Denoise.off)
                Text("Light").tag(Denoise.light)
                Text("Medium").tag(Denoise.medium)
                Text("Strong").tag(Denoise.strong)
            }
            Picker("Color range", selection: editBinding(\.rangeConversion, undoName: "Color Range")) {
                Text("Keep").tag(RangeConversion.keep)
                Text("Full to Limited").tag(RangeConversion.fullToLimited)
                Text("Limited to Full").tag(RangeConversion.limitedToFull)
            }
            .help("Converts the picture's levels and its range tag together. Source: \(rangeName(video?.colorRange)).")
            ForEach(allIssues.under(EditIssueFields.effects)) { IssueRow(issue: $0) }
        }
    }

    private func rangeName(_ range: String?) -> String {
        switch range {
        case "pc": "full range"
        case "tv": "limited range"
        default: "not tagged"
        }
    }

    // MARK: Fades

    @ViewBuilder
    private var fades: some View {
        let step = MediaTime.tenthStep
        CollapsibleSection("Fades") {
            fadeRow("Fade in", identifier: "fadeInField", value: edits.fadeIn, step: step) { value in set("Fade In") { $0.fadeIn = value } }
            fadeRow("Fade out", identifier: "fadeOutField", value: edits.fadeOut, step: step) { value in set("Fade Out") { $0.fadeOut = value } }
            if edits.fadeIn != nil || edits.fadeOut != nil {
                Toggle("Fade the audio too", isOn: editBinding(\.fadeAudio, undoName: "Fade Audio"))
            }
            ForEach(allIssues.under(EditIssueFields.fades)) { IssueRow(issue: $0) }
        }
    }

    private func fadeRow(_ label: String, identifier: String, value: MediaTime?, step: TimeStep,
                         commit: @escaping (MediaTime?) -> Void) -> some View {
        LabeledContent(label) {
            HStack(spacing: 6) {
                TimeField(label: label, identifier: identifier, time: value, placeholder: "Off", step: step) {
                    commit($0.isPositive ? $0 : nil)
                }
                Button("Off") { commit(nil) }
                    .controlSize(.small)
                    .disabled(value == nil)
                    .accessibilityLabel("Turn off \(label.lowercased())")
            }
        }
    }

    // MARK: Replacement audio

    @ViewBuilder
    private var replacement: some View {
        CollapsibleSection("Replacement Audio") {
            if let replacement = edits.replacementAudio {
                LabeledContent("File", value: replacement.source.fileName)
                LabeledContent("Length", value: Timecode.format(replacement.duration))
                Picker("Length policy", selection: Binding(get: { replacement.policy }, set: { policy in
                    set("Audio Length Policy") { $0.replacementAudio?.policy = policy }
                })) {
                    Text("Fit to Video").tag(AudioDurationPolicy.fitToVideo)
                    Text("Loop Video to Audio").tag(AudioDurationPolicy.loopVideo)
                    Text("Keep Audio Length").tag(AudioDurationPolicy.keepAudioLength)
                }
                .accessibilityIdentifier("audioPolicyPicker")
                Text(policyDescription(replacement.policy)).secondaryNote(wraps: true)
                Button("Remove Replacement Audio") { set("Remove Replacement Audio") { $0.replacementAudio = nil } }
            } else {
                Text("Use the audio from another file instead of this video's audio.").secondaryNote()
            }
            Button(edits.replacementAudio == nil ? "Replace Audio…" : "Choose Another File…") { chooseFile() }
                .accessibilityIdentifier("replaceAudioButton")
            if let replacementMessage {
                Label(replacementMessage, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true)
            }
            ForEach(allIssues.under(EditIssueFields.replacementAudio)) { IssueRow(issue: $0) }
        }
    }

    private func policyDescription(_ policy: AudioDurationPolicy) -> String {
        switch policy {
        case .fitToVideo: "The video's length: longer audio is cut, shorter audio ends in silence."
        case .loopVideo: "The audio's length: the edited video repeats until the audio ends."
        case .keepAudioLength: "The audio's length: the last frame is held if the audio is longer, the video is cut if it is shorter."
        }
    }

    private func chooseFile() {
        guard let url = FilePanel.choose(title: "Replace Audio", contentTypes: [.audio, .movie]) else { return }
        Task { replacementMessage = await model.chooseReplacementAudio(sourceID, url: url) }
    }
}

/// One segment: exact start/end fields with steppers, Move Up/Down, Remove.
struct SegmentRow: View {
    let index: Int
    let count: Int
    let segment: TimeRange
    let step: TimeStep
    let update: (TimeRange) -> Void
    let move: (Int) -> Void
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary)
                TimeRangeFields(label: "Segment \(index + 1)", identifier: "segment\(index)", range: segment, step: step, change: update)
            }
            HStack(spacing: 6) {
                Text(Timecode.format(segment.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button("Move Up", systemImage: "chevron.up") { move(-1) }.labelStyle(.iconOnly).disabled(index == 0)
                    .accessibilityLabel("Move segment \(index + 1) up")
                Button("Move Down", systemImage: "chevron.down") { move(1) }.labelStyle(.iconOnly).disabled(index == count - 1)
                    .accessibilityLabel("Move segment \(index + 1) down")
                Button("Remove", systemImage: "minus.circle") { remove() }.labelStyle(.iconOnly)
                    .accessibilityLabel("Remove segment \(index + 1)")
            }
            .controlSize(.small)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Segment \(index + 1)")
    }
}
