import Adwaita
import ConversionCore
import ConversionRuntime
import Foundation

/// Every edit as rows with exact values: the keyboard and screen-reader way to do what the
/// preview also offers by dragging. Each change is one undo step.
@MainActor
struct EditSections {
    let scope: SourceScope
    private var model: AppModel { scope.model }

    func view() -> Widget {
        let scope = scope, model = model
        let edited: @MainActor () -> Bool = { scope.video != nil && scope.settings.video.encoder != .copy }
        let reset = Button.text("Reset All Edits") { model.workspace.resetEdits(scope.sourceID) }.enabled(when: { !scope.edits.isEmpty })
        return PreferencesGroup("Edits", [
            picture().shown(when: edited), segments().shown(when: edited), suggestedCuts().shown(when: edited),
            effects().shown(when: edited), fades().shown(when: edited),
            subtitles(), captions().shown(when: edited), images().shown(when: edited), blurs().shown(when: edited),
            replacementAudio().shown(when: edited),
            Row.issues {
                // Every other section shows its own issues.
                let elsewhere = scope.issues.under(EditIssueFields.shownElsewhere)
                return scope.issues.under(["edits."]).filter { !elsewhere.contains($0) }
            },
            Row.buttons([reset]),
        ]).shown(when: { scope.video != nil })
    }

    private func issues(_ fields: [String]) -> Widget {
        let scope = scope
        return Row.issues { scope.issues.under(fields) }
    }

    // MARK: Picture

    private func picture() -> Widget {
        let scope = scope, model = model
        let reference: @MainActor () -> (width: Int, height: Int) = { scope.video?.displaySize ?? (width: 2, height: 2) }
        let crop: @MainActor () -> CropRect = { scope.edits.crop ?? .full(width: reference().width, height: reference().height) }
        func field(_ title: String, _ path: WritableKeyPath<CropRect, Int>, _ limit: @escaping @MainActor () -> Int) -> Widget {
            Row.number(title, range: { 0...Double(limit()) }, get: { Double(crop()[keyPath: path]) }, set: { value in
                var changed = crop()
                changed[keyPath: path] = Int(value)
                let size = reference()
                let clamped = CropEditing.clamped(changed, pictureWidth: size.width, pictureHeight: size.height)
                model.workspace.setCrop(scope.sourceID, clamped.isFullFrame(width: size.width, height: size.height) ? nil : clamped)
            })
        }
        let rotation = Row.value("Rotation") { scope.edits.rotation == .none ? "None" : "\(scope.edits.rotation.rawValue)° clockwise" }
        func flip(_ icon: String, _ name: String, horizontal: Bool) -> Widget {
            let button = ToggleButton().cssClass(.flat).named(name).valign(.center), echo = Echo()
            gtk_button_set_icon_name(button.castedPointer(), icon)
            button.following { button in
                let on = horizontal ? scope.edits.flipHorizontal : scope.edits.flipVertical
                echo.show { button.active = on }
            }
            button.onToggled { _ in if !echo.isShowing { model.workspace.flip(scope.sourceID, horizontal: horizontal) } }
            return button
        }
        rotation.addSuffix(Button.icon("object-rotate-left-symbolic", "Rotate Left") { model.workspace.rotate(scope.sourceID, clockwise: false) }.valign(.center))
        rotation.addSuffix(Button.icon("object-rotate-right-symbolic", "Rotate Right") { model.workspace.rotate(scope.sourceID, clockwise: true) }.valign(.center))
        rotation.addSuffix(flip("object-flip-horizontal-symbolic", "Flip Horizontally", horizontal: true))
        rotation.addSuffix(flip("object-flip-vertical-symbolic", "Flip Vertically", horizontal: false))
        return Section.make("Crop, Rotation, and Frame Rate", [
            rotation,
            field("Crop X", \.x) { reference().width }, field("Crop Y", \.y) { reference().height },
            field("Crop Width", \.width) { reference().width }, field("Crop Height", \.height) { reference().height },
            Row.note { "Of \(reference().width) × \(reference().height) source pixels, before rotation and resizing." },
            Row.buttons([Button.text("Reset Crop") { model.workspace.setCrop(scope.sourceID, nil) }.enabled(when: { scope.edits.crop != nil })]),
            Row.choice("Frame Rate", help: "Same as Source keeps the original frame timing. A constant rate repeats or drops frames as needed.",
                       options: { [Option(Rational?.none, "Same as Source")] + FrameRateChoice.offered.map { Option($0, FrameRateChoice.label($0)) } },
                       get: { if case .constant(let rate) = scope.edits.frameRate { rate } else { nil } },
                       set: { model.workspace.setFrameRate(scope.sourceID, $0.map(FrameRateChoice.constant) ?? .preserve) }),
        ])
    }

    // MARK: Segments and speed

    private func segments() -> Widget {
        let scope = scope, model = model
        let hasOwnSound: @MainActor () -> Bool = { scope.settings.audio != .none && scope.edits.replacementAudio == nil }
        let list = Box(spacing: 12).rebuilding({ scope.edits.segments.count }) { count in (0..<count).map { segment($0, of: count) } }
        let joined = Box(spacing: 6).rebuilding({ scope.edits.joinedClips.map(\.source.fileName) }) { names in
            names.enumerated().map { index, name in
                let row = Row.value("Then \(name)") { scope.edits.joinedClips.indices.contains(index) ? Timecode.format(scope.edits.joinedClips[index].duration) : "" }
                row.addSuffix(Button.icon("user-trash-symbolic", "Remove joined video \(name)") {
                    scope.edit("Remove Joined Video") { if $0.joinedClips.indices.contains(index) { $0.joinedClips.remove(at: index) } }
                }.valign(.center))
                return Row.list([row])
            }
        }
        return Section.make("Timeline", [
            Row.note { scope.edits.segments.isEmpty ? "The whole video\(scope.edits.trim == nil ? "" : " from the trim range") is one segment." : nil },
            Row.custom(list).shown(when: { !scope.edits.segments.isEmpty }),
            Row.buttons([Button.text("Add Segment") {
                if let duration = scope.asset.duration { model.workspace.addSegment(scope.sourceID, duration: duration) }
            }.enabled(when: { scope.asset.duration != nil && scope.edits.segments.count < EditCompiler.maximumSegments })]),
            Row.custom(joined).shown(when: { !scope.edits.joinedClips.isEmpty }),
            Row.choice("Speed", options: { PlaybackSpeed.offered.map { Option($0, $0 == .normal ? "Normal" : $0.label) } },
                       get: { scope.edits.speed }, set: { value in scope.edit("Speed") { $0.speed = value } }),
            Row.choice("Audio at This Speed", options: { [Option(SpeedAudio.preservePitch, "Keep Pitch"), Option(.mute, "Leave Out")] },
                       get: { scope.edits.speedAudio }, set: { value in scope.edit("Speed Audio") { $0.speedAudio = value } })
                .shown(when: { scope.edits.speed != .normal && hasOwnSound() }),
            Row.toggle("Reverse", get: { scope.edits.reverse }, set: { value in scope.edit("Reverse") { $0.reverse = value } }),
            Row.toggle("Reverse the Audio Too", help: "Otherwise the reversed video has no audio.",
                       get: { scope.edits.reverseAudio }, set: { value in scope.edit("Reverse Audio") { $0.reverseAudio = value } })
                .shown(when: { scope.edits.reverse && hasOwnSound() }),
            Row.value("Output Length") { scope.compiled?.duration.map { Timecode.format($0) } ?? "—" },
            issues(EditIssueFields.timeline),
        ])
    }

    private func segment(_ index: Int, of count: Int) -> Widget {
        let scope = scope, model = model
        var last = scope.edits.segments[index]
        let range: @MainActor () -> TimeRange = {
            if scope.edits.segments.indices.contains(index) { last = scope.edits.segments[index] }
            return last
        }
        let update: @MainActor (MediaTime, MediaTime) -> Void = { start, end in
            if let changed = TimeRange(start: start, end: end) { model.workspace.updateSegment(scope.sourceID, at: index, changed) } else { AppFeedback.beep() }
        }
        let header = Row.value("Segment \(index + 1)") { Timecode.format(range().duration) }
        header.addSuffix(Button.icon("go-up-symbolic", "Move segment \(index + 1) up") { model.workspace.moveSegment(scope.sourceID, at: index, by: -1) }
            .sensitive(index > 0).valign(.center))
        header.addSuffix(Button.icon("go-down-symbolic", "Move segment \(index + 1) down") { model.workspace.moveSegment(scope.sourceID, at: index, by: 1) }
            .sensitive(index < count - 1).valign(.center))
        header.addSuffix(Button.icon("user-trash-symbolic", "Remove segment \(index + 1)") {
            model.workspace.removeSegment(scope.sourceID, at: index, duration: scope.asset.duration)
        }.valign(.center))
        return Row.list([
            header,
            Row.time("Start", step: { scope.frameStep }, get: { range().start }, set: { update($0, range().end) }),
            Row.time("End", step: { scope.frameStep }, get: { range().end }, set: { update(range().start, $0) }),
        ])
    }

    // MARK: Suggested cuts

    private static let shownParts = 60

    private func suggestedCuts() -> Widget {
        struct Choice: Equatable {
            var kind = SuggestedCuts.Kind.silence
            var minimum = MediaTime.seconds(1)
            /// Parts whose suggestion the person changed.
            var changed: Set<Int> = []
        }
        let scope = scope, model = model, choice = Observed(Choice())
        let hasFindings: @MainActor () -> Bool = { model.cutFindings[scope.sourceID] != nil && scope.asset.duration != nil }
        let parts: @MainActor () -> [SuggestedCuts.Part] = {
            guard let findings = model.cutFindings[scope.sourceID], let duration = scope.asset.duration else { return [] }
            return SuggestedCuts.parts(findings, kind: choice.value.kind, minimum: choice.value.minimum, duration: duration)
        }
        let keeps: @MainActor (Int, [SuggestedCuts.Part]) -> Bool = { $1.indices.contains($0) && $1[$0].isFound == choice.value.changed.contains($0) }
        let kept: @MainActor () -> [TimeRange] = {
            let parts = parts()
            return SuggestedCuts.kept(parts) { keeps($0, parts) }
        }
        let list = Box().rebuilding(parts) { parts in
            guard parts.count > 1 else { return [] }
            let kind = choice.value.kind
            return [Row.list(parts.prefix(Self.shownParts).enumerated().map { index, part in
                let times = "\(Timecode.format(part.range.start))–\(Timecode.format(part.range.end))"
                let name = part.isFound ? (kind == .silence ? "Silent" : "Black") : kind == .scenes ? "Scene \(index + 1)" : "Part"
                let row = ActionRow(title: times, subtitle: name), check = CheckButton().valign(.center), echo = Echo()
                check.setAccessibleLabel("Keep \(name.lowercased()) from \(times)")
                check.following { check in
                    let on = keeps(index, parts)
                    echo.show { check.active = on }
                }
                check.onToggled { _ in if !echo.isShowing { choice.value.changed.formSymmetricDifference([index]) } }
                row.addPrefix(check)
                row.activatableWidget = check
                row.addSuffix(Button.icon("find-location-symbolic", "Show \(times)") {
                    scope.preview.seek(toSource: part.range.start, edits: scope.compiled)
                }.valign(.center))
                return row
            })]
        }
        let apply = Button.text("") {
            if let duration = scope.asset.duration { model.workspace.keepParts(scope.sourceID, kept(), duration: duration) }
        }
        apply.following { button in
            let count = kept().count
            button.label = count == 1 ? "Keep 1 Part" : "Keep \(count) Parts"
            button.sensitive = count > 0 && count <= EditCompiler.maximumSegments
        }
        return Section.make("Suggested Cuts", [
            Row.note { hasFindings() ? nil : "Finds silent parts, black parts, and scene changes, so you can leave parts out without searching for them. Nothing changes until you apply it." },
            Row.choice("Split At", options: { [Option(SuggestedCuts.Kind.silence, "Silence"), Option(.black, "Black Parts"), Option(.scenes, "Scene Changes")] },
                       get: { choice.value.kind }, set: { choice.value = Choice(kind: $0, minimum: choice.value.minimum) }).shown(when: hasFindings),
            Row.time("Ignore Shorter Than", step: { MediaTime.tenthStep }, get: { choice.value.minimum },
                     set: { choice.value = Choice(kind: choice.value.kind, minimum: max($0, .tenthOfASecond)) }).shown(when: hasFindings),
            Row.custom(list).shown(when: { parts().count > 1 }),
            Row.note {
                guard hasFindings() else { return nil }
                let count = parts().count
                if count < 2 { return choice.value.kind == .silence && scope.asset.audioStreams.isEmpty ? "This video has no audio." : "None found. Try a shorter length." }
                if kept().count > EditCompiler.maximumSegments {
                    return "A video can have at most \(EditCompiler.maximumSegments) segments. Raise “Ignore Shorter Than” or keep more parts next to each other."
                }
                return [count > Self.shownParts ? "Showing the first \(Self.shownParts) of \(count) parts. Raise “Ignore Shorter Than” to get fewer." : nil,
                        scope.edits.trim != nil || !scope.edits.segments.isEmpty ? "Replaces the current trim and segments." : nil]
                    .compactMap { $0 }.joined(separator: "\n")
            },
            Row.buttons([apply]).shown(when: { parts().count > 1 }),
        ] + HelperRow.make(scope, kind: .cuts, title: { model.cutFindings[scope.sourceID] == nil ? "Find Cuts" : "Find Again" },
                           blocked: { scope.asset.duration == nil ? "The video's length is unknown." : nil }, start: { model.findCuts(scope.sourceID) }))
    }

    // MARK: Effects and fades

    private func effects() -> Widget {
        let scope = scope
        let order = scope.video?.fieldOrder
        let range = switch scope.video?.colorRange {
        case "pc": "full range"
        case "tv": "limited range"
        default: "not tagged"
        }
        return Section.make("Effects", [
            Row.toggle("Deinterlace", help: order.map { $0 == "progressive" ? "This video is progressive; deinterlacing isn't needed." : "This video is interlaced (\($0))." }
                           ?? "Removes interlacing combs from video recorded in fields.",
                       get: { scope.edits.deinterlace }, set: { value in scope.edit("Deinterlace") { $0.deinterlace = value } }),
            Row.choice("Denoise", options: { [Option(Denoise.off, "Off"), Option(.light, "Light"), Option(.medium, "Medium"), Option(.strong, "Strong")] },
                       get: { scope.edits.denoise }, set: { value in scope.edit("Denoise") { $0.denoise = value } }),
            Row.choice("Color Range", help: "Converts the picture's levels and its range tag together. Source: \(range).",
                       options: { [Option(RangeConversion.keep, "Keep"), Option(.fullToLimited, "Full to Limited"), Option(.limitedToFull, "Limited to Full")] },
                       get: { scope.edits.rangeConversion }, set: { value in scope.edit("Color Range") { $0.rangeConversion = value } }),
            issues(EditIssueFields.effects),
        ])
    }

    private func fades() -> Widget {
        let scope = scope
        func row(_ title: String, _ path: WritableKeyPath<EditRecipe, MediaTime?>) -> Widget {
            let row = Row.time("\(title) (0 = Off)", step: { MediaTime.tenthStep }, get: { scope.edits[keyPath: path] ?? .zero }, set: { time in
                scope.edit(title) { $0[keyPath: path] = time.isPositive ? time : nil }
            })
            row.addSuffix(Button.icon("edit-clear-symbolic", "Turn off \(title.lowercased())") { scope.edit(title) { $0[keyPath: path] = nil } }
                .valign(.center).shown(when: { scope.edits[keyPath: path] != nil }))
            return row
        }
        return Section.make("Fades", [
            row("Fade In", \.fadeIn), row("Fade Out", \.fadeOut),
            Row.toggle("Fade the Audio Too", get: { scope.edits.fadeAudio }, set: { value in scope.edit("Fade Audio") { $0.fadeAudio = value } })
                .shown(when: { scope.edits.fadeIn != nil || scope.edits.fadeOut != nil }),
            issues(EditIssueFields.fades),
        ])
    }

    // MARK: Replacement audio

    private func replacementAudio() -> Widget {
        let scope = scope, model = model, message = Observed<String?>(nil)
        let isSet: @MainActor () -> Bool = { scope.edits.replacementAudio != nil }
        let choose = Button.text("") {}
        choose.following { $0.label = isSet() ? "Choose Another File…" : "Replace Audio…" }
        choose.onClicked { [weak choose] in
            Task {
                let filter = FileFilter(name: "Audio and Video", mimeTypes: ["audio/*", "video/*"])
                guard let url = await FilePicker.file(title: "Replace Audio", filters: [filter], parent: choose) else { return }
                message.value = await model.chooseReplacementAudio(scope.sourceID, url: url)
            }
        }
        return Section.make("Replacement Audio", [
            Row.note { isSet() ? nil : "Use the audio from another file instead of this video's audio." },
            Row.value("File") { scope.edits.replacementAudio?.source.fileName ?? "" }.shown(when: isSet),
            Row.value("Length") { scope.edits.replacementAudio.map { Timecode.format($0.duration) } ?? "" }.shown(when: isSet),
            Row.choice("Length Policy", options: {
                [Option(AudioDurationPolicy.fitToVideo, "Fit to Video"), Option(.loopVideo, "Loop Video to Audio"), Option(.keepAudioLength, "Keep Audio Length")]
            }, get: { scope.edits.replacementAudio?.policy ?? .fitToVideo }, set: { policy in
                scope.edit("Audio Length Policy") { $0.replacementAudio?.policy = policy }
            }).shown(when: isSet),
            Row.note {
                switch scope.edits.replacementAudio?.policy {
                case nil: nil
                case .fitToVideo: "The video's length: longer audio is cut, shorter audio ends in silence."
                case .loopVideo: "The audio's length: the edited video repeats until the audio ends."
                case .keepAudioLength: "The audio's length: the last frame is held if the audio is longer, the video is cut if it is shorter."
                }
            },
            Row.note { message.value },
            Row.buttons([choose, Button.text("Remove") { scope.edit("Remove Replacement Audio") { $0.replacementAudio = nil } }.shown(when: isSet)]),
            issues(EditIssueFields.replacementAudio),
        ])
    }

    // MARK: Subtitles

    private func subtitles() -> Widget {
        let scope = scope, model = model
        let message = Observed<String?>(nil), language = Observed(SpeechLanguage.automatic)
        let bitmaps = scope.asset.subtitleStreams.filter { $0.subtitle?.isBitmap == true }.count
        // The external ASS file, whose fonts may be missing here.
        let assFile: @MainActor () -> SourceIdentity? = {
            guard case .external(let source, _, let codec)? = scope.edits.subtitles?.source, SubtitleChoice.isASS(codec) else { return nil }
            return source
        }
        let choose = Button.text("Choose File…") {}
        choose.onClicked { [weak choose] in
            Task {
                let filter = FileFilter(name: "Subtitles", patterns: ["*.srt", "*.ass", "*.ssa", "*.vtt"])
                guard let url = await FilePicker.file(title: "Choose Subtitles", filters: [filter], parent: choose) else { return }
                message.value = await model.chooseSubtitleFile(scope.sourceID, url: url)
            }
        }
        let settings = Button(label: "Open Settings…").runs("app.preferences")
        let usesSpeech: @MainActor () -> Bool = { model.preferences.automaticSubtitles }
        let fonts = Row.note {
            guard scope.edits.subtitles?.mode == .burnIn, let file = assFile(), let missing = model.missingSubtitleFonts[file], !missing.isEmpty else { return nil }
            return "These fonts aren't installed and will be replaced: \(missing.joined(separator: ", "))."
        }
        return Section.make("Subtitles", [
            Row.choice("Subtitles", options: {
                var options = [Option(SubtitleChoice.Source?.none, "None")]
                for stream in scope.asset.subtitleStreams where stream.subtitle?.isBitmap != true {
                    options.append(Option(.embedded(streamIndex: stream.index, codecName: stream.codecName ?? "subrip"),
                                          "Track \(stream.index) · \(stream.language.map(Format.language) ?? "Unknown language") · \(stream.codecName?.uppercased() ?? "")"))
                }
                if case .external(let source, _, _)? = scope.edits.subtitles?.source { options.append(Option(scope.edits.subtitles?.source, source.fileName)) }
                return options
            }, get: { scope.edits.subtitles?.source }, set: { source in
                let mode = scope.edits.subtitles?.mode ?? SubtitleChoice.defaultMode(for: scope.settings.container)
                scope.edit("Subtitles") { $0.subtitles = source.map { SubtitleChoice(source: $0, mode: mode) } }
            }),
            Row.choice("Show As", options: {
                (SubtitleChoice.defaultMode(for: scope.settings.container) == .softTrack ? [Option(SubtitleChoice.Mode.softTrack, "Subtitle Track")] : [])
                    + [Option(.burnIn, "Burn In")]
            }, get: { scope.edits.subtitles?.mode ?? .softTrack }, set: { mode in scope.edit("Subtitle Mode") { $0.subtitles?.mode = mode } })
                .shown(when: { scope.edits.subtitles != nil }),
            Row.note {
                scope.edits.subtitles.map {
                    $0.mode == .burnIn ? "Drawn into the picture at the source's times, so they follow trims, segments, and speed."
                        : "A track viewers can turn on or off. Needs the video's timing unchanged."
                }
            },
            Row.note { bitmaps == 0 ? nil : "\(bitmaps == 1 ? "One picture-based subtitle track" : "\(bitmaps) picture-based subtitle tracks") can't be converted or burned in by this version." },
            fonts.working(on: assFile) { if let file = $0 { await model.inspectSubtitleFonts(file) } },
            Row.note { message.value },
            Row.buttons([choose]),
            Row.choice("Spoken Language", help: "Choosing the language is more reliable than detecting it, above all for short sentences.", options: {
                [Option(SpeechLanguage.automatic, "Detect")]
                    + SpeechLanguage.offered.map { Option($0, Format.language($0.code)) }.sorted { $0.label < $1.label }
            }, get: { language.value }, set: { language.value = $0 }).shown(when: usesSpeech),
        ] + HelperRow.make(scope, kind: .speech, title: { "Create Subtitles from Speech" }, blocked: { model.transcribeBlockedReason(scope.sourceID) },
                           start: { model.transcribe(scope.sourceID, language: language.value) }).map { $0.shown(when: usesSpeech) } + [
            Row.note {
                usesSpeech() ? "Runs offline on this computer. Saves a new .srt file in the destination folder."
                    : "Subtitles can also be created from speech, offline on this computer. Turn it on in Settings › Subtitles."
            },
            Row.buttons([settings]).shown(when: { !usesSpeech() }),
            issues(EditIssueFields.subtitles),
        ])
    }

    // MARK: Captions, images, and blurs

    /// A section with one list of rows per layer, made again only when a layer is added or removed.
    private func layers<Value>(_ title: String, _ path: WritableKeyPath<EditRecipe, [Value]>, add: Button, message: @escaping @MainActor () -> String? = { nil },
                               fields: [String], showsPixels: Bool, _ rows: @escaping @MainActor (Int) -> [Widget]) -> Widget {
        let scope = scope
        let list = Box(spacing: 12).rebuilding({ scope.edits[keyPath: path].count }) { count in (0..<count).map { Row.list(rows($0)) } }
        return Section.make(title, [
            Row.custom(list).shown(when: { !scope.edits[keyPath: path].isEmpty }),
            Row.note(message),
            Row.buttons([add]),
            issues(fields),
            Row.note {
                guard showsPixels, !scope.edits[keyPath: path].isEmpty, let compiled = scope.compiled else { return nil }
                return "Pixels from the top-left of the \(compiled.width) × \(compiled.height) output. In the Edited view, drag a box to move it or a corner to resize it."
            },
        ])
    }

    private func captions() -> Widget {
        let scope = scope
        let add = Button.text("Add Caption") {
            scope.edit("Add Caption") { $0.captions.append(Caption(text: "Caption")) }
            scope.preview.selectedLayer = .caption(scope.edits.captions.count - 1)
        }
        return layers("Captions", \.captions, add: add, fields: EditIssueFields.captions, showsPixels: false) { index in
            let item = LayerItem(scope, \.captions, index, .caption(index), "Caption")
            return [
                item.header(title: { "Caption \(index + 1)" }),
                captionText(item),
                Row.choice("Position", options: { [Option(CaptionPosition.top, "Top"), Option(.middle, "Middle"), Option(.bottom, "Bottom")] },
                           get: { item.value.position }, set: { value in item.change { $0.position = value } }),
                Row.choice("Color", options: { [Option(CaptionColor.white, "White"), Option(.yellow, "Yellow"), Option(.black, "Black")] },
                           get: { item.value.color }, set: { value in item.change { $0.color = value } }),
                Row.number("Size (% of the Height)", range: { Caption.sizeRange.lowerBound * 100...Caption.sizeRange.upperBound * 100 },
                           get: { (item.value.size * 100).rounded() }, set: { value in
                               item.change(coalescing: "size") { $0.size = min(max(value / 100, Caption.sizeRange.lowerBound), Caption.sizeRange.upperBound) }
                           }),
                Row.toggle("Outline", get: { item.value.outline }, set: { value in item.change { $0.outline = value } }),
            ] + item.interval(\.interval)
        }
    }

    /// Several lines of text, one undo step per caption while typing.
    private func captionText(_ item: LayerItem<Caption>) -> Widget {
        let view = TextView(), echo = Echo()
        view.wrapMode = .wordChar
        view.acceptsTab = false
        view.setAccessibleLabel("Caption \(item.index + 1) text")
        view.margins(8)
        view.following { view in
            let text = item.value.text
            if view.text != text { echo.show { view.text = text } }
        }
        view.buffer.onChanged { [weak view] in
            guard !echo.isShowing, let text = view?.text, text != item.value.text else { return }
            item.change(coalescing: "text") { $0.text = text }
        }
        let frame = Frame()
        frame.child = view
        let box = Box(spacing: 6)
        box.append(Row.caption("Text"))
        box.append(frame)
        return Row.custom(box)
    }

    private func images() -> Widget {
        let scope = scope, model = model, message = Observed<String?>(nil)
        let add = Button.text("Add Image…") {}
        add.onClicked { [weak add] in
            Task {
                let filter = FileFilter(name: "Images", mimeTypes: ["image/*"])
                guard let url = await FilePicker.file(title: "Add Image", filters: [filter], parent: add) else { return }
                message.value = await model.addOverlayImage(scope.sourceID, url: url, outputWidth: scope.compiled?.width ?? 1920)
                if message.value == nil, !scope.edits.overlays.isEmpty { scope.preview.selectedLayer = .image(scope.edits.overlays.count - 1) }
            }
        }
        return layers("Image Overlays", \.overlays, add: add, message: { message.value }, fields: EditIssueFields.overlays, showsPixels: true) { index in
            let item = LayerItem(scope, \.overlays, index, .image(index), "Image Overlay")
            return [item.header(title: { "Image \(index + 1) · \(item.value.source.fileName)" })]
                + item.position(x: \.x, y: \.y, size: { ($0.width, $0.height) }, keys: \.keyframes, interval: \.interval)
                + [
                    Row.number("Width", caption: { "Height \(item.value.height), keeping the image's shape" }, range: { 1...16384 },
                               get: { Double(item.value.width) }, set: { value in item.change(coalescing: "width") { $0.width = Int(value) } }),
                    Row.slider("Opacity", range: 0...1, step: 0.05, describe: { "\(Int(($0 * 100).rounded()))%" },
                               get: { item.value.opacity }, set: { value in item.change(coalescing: "opacity") { $0.opacity = (value * 100).rounded() / 100 } }),
                ] + item.interval(\.interval)
        }
    }

    private func blurs() -> Widget {
        let scope = scope
        let add = Button.text("Add Blur") {
            guard let compiled = scope.compiled else { return }
            scope.edit("Add Blur") { $0.blurs.append(.centered(width: compiled.width, height: compiled.height)) }
            scope.preview.selectedLayer = .blur(scope.edits.blurs.count - 1)
        }.enabled(when: { scope.compiled != nil })
        add.tooltipText = "Blur a rectangle, such as a license plate or a face"
        return layers("Blur", \.blurs, add: add, fields: EditIssueFields.blurs, showsPixels: true) { index in
            let item = LayerItem(scope, \.blurs, index, .blur(index), "Blur")
            return [item.header(title: { "Blur \(index + 1)" })]
                + item.position(x: \.x, y: \.y, size: { ($0.width, $0.height) }, keys: \.keyframes, interval: \.interval)
                + [
                    Row.number("Width", range: { 1...16384 }, get: { Double(item.value.width) }, set: { value in item.change(coalescing: "width") { $0.width = Int(value) } }),
                    Row.number("Height", range: { 1...16384 }, get: { Double(item.value.height) }, set: { value in item.change(coalescing: "height") { $0.height = Int(value) } }),
                    Row.choice("Strength", options: { [Option(1, "Light"), Option(2, "Medium"), Option(3, "Strong")] },
                               get: { item.value.strength }, set: { value in item.change { $0.strength = value } }),
                ] + item.interval(\.interval)
        }
    }
}

/// One caption, image, or blur in the draft, with the rows all three share.
@MainActor
final class LayerItem<Value> {
    let index: Int
    private let scope: SourceScope
    private let list: WritableKeyPath<EditRecipe, [Value]>
    private let layer: EditRecipe.Layer
    private let name: String
    /// The last value seen. Widgets can read once more after the layer was removed.
    private var last: Value

    init(_ scope: SourceScope, _ list: WritableKeyPath<EditRecipe, [Value]>, _ index: Int, _ layer: EditRecipe.Layer, _ name: String) {
        (self.scope, self.list, self.index, self.layer, self.name) = (scope, list, index, layer, name)
        last = scope.edits[keyPath: list][index]
    }

    var value: Value {
        let values = scope.edits[keyPath: list]
        if values.indices.contains(index) { last = values[index] }
        return last
    }

    private var timing: LayerTiming {
        LayerTiming(model: scope.model, sourceID: scope.sourceID, layer: layer, preview: scope.preview, compiled: scope.compiled, video: scope.video)
    }

    /// `coalescing` joins the steps of one control, such as a held button or typing, into one undo step.
    func change(coalescing: String? = nil, _ change: (inout Value) -> Void) {
        scope.preview.selectedLayer = layer
        scope.edit(name, coalescing: coalescing.map { "\(name)\(index)\($0)" }) {
            if $0[keyPath: list].indices.contains(index) { change(&$0[keyPath: list][index]) }
        }
    }

    func header(title: @escaping @MainActor () -> String) -> Widget {
        let row = ActionRow(title: ""), item = self
        row.useMarkup = false
        row.titleLines = 1
        row.cssClass(.heading)
        row.following { $0.title = title() }
        row.addSuffix(Button.icon("edit-cut-symbolic", "Split \(name.lowercased()) \(index + 1) at the playhead") { item.timing.split() }
            .valign(.center).enabled(when: { item.timing.canSplit }))
        row.addSuffix(Button.icon("user-trash-symbolic", "Remove \(name.lowercased()) \(index + 1)") {
            item.scope.preview.selectedLayer = nil
            item.scope.edit("Remove \(item.timing.name)") { if $0[keyPath: item.list].indices.contains(item.index) { $0[keyPath: item.list].remove(at: item.index) } }
        }.valign(.center))
        return row
    }

    /// When the layer is shown, in output time.
    func interval(_ path: WritableKeyPath<Value, TimeRange?>) -> [Widget] {
        let item = self
        let isPart: @MainActor () -> Bool = { item.value[keyPath: path] != nil }
        let update: @MainActor (MediaTime?, MediaTime?) -> Void = { start, end in
            guard let old = item.value[keyPath: path], let range = TimeRange(start: start ?? old.start, end: end ?? old.end) else { return AppFeedback.beep() }
            item.change { $0[keyPath: path] = range }
        }
        func boundary(_ title: String, start: Bool) -> Button {
            Button.text(title) { item.timing.setBoundary(start: start) }
                .enabled(when: { item.timing.playhead != nil && item.timing.duration != nil })
        }
        return [
            Row.toggle("Show for the Whole Video", get: { !isPart() }, set: { whole in
                if whole { item.change { $0[keyPath: path] = nil } }
                else if let duration = item.timing.duration { item.change { $0[keyPath: path] = TimeRange(start: .zero, end: duration) } }
            }).enabled(when: { isPart() || item.timing.duration != nil }),
            Row.time("Shown Start", step: { MediaTime.tenthStep }, get: { item.value[keyPath: path]?.start }, set: { update($0, nil) }).shown(when: isPart),
            Row.time("Shown End", step: { MediaTime.tenthStep }, get: { item.value[keyPath: path]?.end }, set: { update(nil, $0) }).shown(when: isPart),
            Row.buttons([boundary("Start at Playhead", start: true), boundary("End at Playhead", start: false)]),
        ]
    }

    /// Position and motion keys, for images and blurs.
    func position(x: WritableKeyPath<Value, Int>, y: WritableKeyPath<Value, Int>, size: @escaping @MainActor (Value) -> (width: Int, height: Int),
                  keys: WritableKeyPath<Value, [LayerKey]>, interval: KeyPath<Value, TimeRange?>) -> [Widget] {
        let item = self, scope = scope
        let shown: @MainActor (MediaTime?) -> Bool = { time in time.map { item.value[keyPath: interval]?.contains($0) != false } ?? false }
        let position: @MainActor (MediaTime) -> (x: Int, y: Int) = { time in
            let value = item.value, size = size(value)
            return item.timing.position(at: time, keys: value[keyPath: keys], x: value[keyPath: x], y: value[keyPath: y], width: size.width, height: size.height)
        }
        let current: @MainActor () -> (x: Int, y: Int) = { item.timing.playhead.map(position) ?? (item.value[keyPath: x], item.value[keyPath: y]) }
        let setKey: @MainActor (MediaTime, Int, Int) -> Void = { time, newX, newY in
            guard let updated = item.timing.keys(item.value[keyPath: keys], settingAt: time, x: newX, y: newY) else { return }
            item.change(coalescing: "position") { $0[keyPath: keys] = updated }
        }
        let move: @MainActor (Int?, Int?) -> Void = { newX, newY in
            if item.value[keyPath: keys].isEmpty {
                item.change(coalescing: "position") {
                    if let newX { $0[keyPath: x] = newX }
                    if let newY { $0[keyPath: y] = newY }
                }
            } else if let time = item.timing.livePlayhead, shown(time) {
                let point = position(time)
                setKey(time, newX ?? point.x, newY ?? point.y)
            }
        }
        let keyAtPlayhead: @MainActor (MediaTime?) -> Int? = { time in
            time.flatMap { LayerKey.index(near: $0, in: item.value[keyPath: keys], within: item.timing.frame) }
        }
        let canMove: @MainActor () -> Bool = { item.value[keyPath: keys].isEmpty || shown(item.timing.playhead) }
        let add = Button.text("Add Key at Playhead") {
            guard let time = item.timing.livePlayhead, shown(time) else { return }
            let point = position(time)
            setKey(time, point.x, point.y)
        }.enabled(when: {
            let time = item.timing.playhead
            return shown(time) && keyAtPlayhead(time) == nil && item.value[keyPath: keys].count < LayerKey.limit
        })
        add.tooltipText = "With two or more keys, the layer moves between them"
        let remove = Button.text("Remove Key") {
            guard let index = keyAtPlayhead(item.timing.livePlayhead) else { return }
            scope.preview.layerMessage = nil
            item.change {
                $0[keyPath: keys].remove(at: index)
                guard $0[keyPath: keys].isEmpty, let compiled = scope.compiled else { return }
                // Without keys the fixed position counts again, so it has to be inside the frame.
                let box = size($0), limit = item.layer.maxPosition(width: box.width, height: box.height, frameWidth: compiled.width, frameHeight: compiled.height)
                $0[keyPath: x] = min(max($0[keyPath: x], 0), max(limit.x, 0))
                $0[keyPath: y] = min(max($0[keyPath: y], 0), max(limit.y, 0))
            }
        }.enabled(when: { keyAtPlayhead(item.timing.playhead) != nil }).shown(when: { !item.value[keyPath: keys].isEmpty })
        let times = Box().rebuilding({ item.value[keyPath: keys].map(\.time) }) { times in
            let box = WrapBox()! // Since libadwaita 1.7; the app needs 1.9.
            for time in times {
                let button = Button.text(Timecode.format(time)) {
                    scope.preview.selectedLayer = item.layer
                    scope.preview.showEdited(at: time)
                }.cssClass(.flat).cssClass(.numeric).enabled(when: { scope.compiled.map { PreviewArguments.isWithinOutput(time, edits: $0) } == true })
                button.setAccessibleLabel("Show the key at \(Timecode.format(time))")
                box.append(button)
            }
            return [box]
        }
        return [
            Row.number("X", range: { -16384...16384 }, get: { Double(current().x) }, set: { move(Int($0), nil) }).enabled(when: canMove),
            Row.number("Y", range: { -16384...16384 }, get: { Double(current().y) }, set: { move(nil, Int($0)) }).enabled(when: canMove),
            Row.buttons([add, remove]),
            Row.custom(times).shown(when: { !item.value[keyPath: keys].isEmpty }),
            Row.note { item.value[keyPath: keys].count >= LayerKey.limit ? "Up to \(LayerKey.limit) position keys. Remove a key before adding another." : nil },
        ]
    }
}
