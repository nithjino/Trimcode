import Adwaita
import ConversionCore
import ConversionRuntime
import Foundation

/// The selected video's settings, and what FFprobe reported about the file. Every change goes
/// through the draft; the planner blocks anything invalid.
@MainActor
struct Inspector {
    let scope: SourceScope
    private var model: AppModel { scope.model }

    func view() -> Widget {
        let stack = Stack()
        stack.addNamed(page(settingsGroups()), name: "settings")
        stack.addNamed(page(fileInfoGroups()), name: "file")
        stack.vexpand = true
        let switcher = ToggleGroup()! // Since libadwaita 1.7; the app needs 1.9.
        for (name, label) in [("settings", "Settings"), ("file", "File Info")] {
            let toggle = Toggle()!
            (toggle.name, toggle.label) = (name, label)
            switcher.add(toggle)
        }
        switcher.homogeneous = true
        switcher.margins(8)
        switcher.onNotify(.custom("active-name")) { [weak switcher, weak stack] in stack?.visibleChildName = switcher?.activeName }
        let box = Box()
        box.append(switcher)
        box.append(stack)
        return box
    }

    private func page(_ groups: [Widget]) -> Widget {
        let box = Box(spacing: 18)
        for group in groups { box.append(group) }
        let scroll = ScrolledWindow(child: box.margins(12))
        scroll.setPolicy(horizontal: GTK_POLICY_NEVER, vertical: GTK_POLICY_AUTOMATIC)
        return scroll
    }

    private func settingsGroups() -> [Widget] {
        [output(), video(), EditSections(scope: scope).view(), audio(), beforeConverting(), advanced()]
    }

    // MARK: Output

    private func output() -> Widget {
        let scope = scope, model = model
        let problem = Observed<String?>(nil)
        let destination = Row.value("Destination") { scope.settings.outputDirectory.tildePath }
        destination.subtitleLines = 2
        destination.addSuffix(Button.icon("folder-open-symbolic", "Choose Destination") { [weak destination] in
            Task {
                guard let folder = await FilePicker.folder(title: "Choose Destination", startingAt: scope.settings.outputDirectory, parent: destination) else { return }
                scope.change("Destination") { $0.outputDirectory = folder }
            }
        }.valign(GTK_ALIGN_CENTER))
        destination.working(on: { scope.settings.outputDirectory }) { folder in
            problem.value = nil
            let found = await model.outputArea.volumeProblem(folder)
            if !Task.isCancelled { problem.value = found }
        }
        let save = Button.text("Save as Preset…") {}
        save.onClicked { [weak save] in savePreset(parent: save) }
        return PreferencesGroup("Output", [
            Row.choice("Preset", options: {
                let current = model.matchingPreset(scope.settings)
                let usable = Self.builtInPresets.filter { model.unavailableReason($0) == nil || $0.id == current?.id } + model.customPresets
                return usable.map { Option($0.id, model.menuTitle($0)) } + (current == nil ? [Option(PresetID?.none, "Custom")] : [])
            }, get: { model.matchingPreset(scope.settings)?.id }, set: { id in
                if let preset = id.flatMap(model.preset) { model.workspace.applyPreset(scope.sourceID, preset) }
            }),
            Row.note {
                let settings = scope.settings
                if let current = model.matchingPreset(settings) { return current.summary }
                return settings.presetID.flatMap(model.preset).map { "Changed from \($0.name). Save as a preset to reuse these settings." }
                    ?? "Custom settings. Save as a preset to reuse them."
            },
            Row.note {
                Self.builtInPresets.compactMap { preset in model.unavailableReason(preset).map { "\(preset.name) is unavailable: \($0)" } }
                    .joined(separator: "\n")
            },
            Row.buttons([save]),
            Row.choice("Format", options: { ProfileRegistry.orderedContainers.map { Option($0.id, $0.displayName) } },
                       get: { scope.settings.container },
                       set: { model.workspace.changeContainer(scope.sourceID, to: $0, capabilities: model.capabilities) }),
            Row.text("File Name", get: { scope.settings.outputFileName }, set: { text in scope.change(nil) { $0.outputFileName = text } }),
            Row.text("Title (Optional)", get: { scope.settings.title ?? "" }, set: { text in
                scope.change(nil) { $0.title = text.isEmpty ? nil : text }
            }),
            destination,
            Row.note { problem.value.map { "\($0) Choose a folder on this computer, then copy the file." } },
        ])
    }

    /// Fast MP4 uses Apple's hardware encoder, so Linux leaves it out.
    static let builtInPresets = PresetRegistry.builtIn.filter { isOffered($0.video.encoder) }

    private static func isOffered(_ encoder: EncoderID) -> Bool { encoder != .h264VideoToolbox && encoder != .hevcVideoToolbox }

    private func savePreset(parent: Widget?) {
        let model = model, scope = scope
        let name = EntryRow(title: "Preset Name")
        name.activatesDefault = true
        let dialog = AlertDialog(heading: "Save as Preset", body: "Saves this video's format, codecs, and quality. Tracks, edits, and the destination are not part of a preset.")
        let note = Row.caption("").visible(false)
        let list = ListBox().cssClass(.boxedList)
        list.selectionMode = GTK_SELECTION_NONE
        list.append(name)
        let box = Box(spacing: 8)
        box.append(list)
        box.append(note)
        dialog.extraChild = box
        dialog.addResponse("cancel", label: "Cancel")
        dialog.addResponse("save", label: "Save", appearance: .suggested)
        dialog.defaultResponse = "save"
        dialog.closeResponse = "cancel"
        dialog.setResponseEnabled("save", enabled: false)
        name.onChanged { [weak name, weak dialog, weak note] in
            let text = (name?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            dialog?.setResponseEnabled("save", enabled: !text.isEmpty)
            let replaces = model.customPresets.contains { $0.name.compare(text, options: .caseInsensitive) == .orderedSame }
            note?.text = "A preset with this name exists and will be replaced."
            note?.visible = replaces
        }
        dialog.choose(parent: parent) { response in
            guard response == "save", let preset = model.saveCustomPreset(named: name.text, from: scope.settings) else { return }
            model.workspace.applyPreset(scope.sourceID, preset)
        }
    }

    // MARK: Video

    private func video() -> Widget {
        let scope = scope, model = model
        let profile: @MainActor () -> VideoEncoderProfile? = { ProfileRegistry.videoEncoders[scope.settings.video.encoder] }
        let container: @MainActor () -> ContainerProfile? = { ProfileRegistry.containers[scope.settings.container] }
        let hasPicture: @MainActor () -> Bool = { container()?.audioOnly != true }
        var rows: [Widget] = [
            Row.note { hasPicture() ? nil : "\(container()?.displayName ?? "") files have no picture." },
        ]
        if scope.asset.videoStreams.count > 1 {
            rows.append(Row.choice("Track", options: { scope.asset.videoStreams.map { Option($0.index, "Track \($0.index) · \(Format.codec($0.codecName))") } },
                                   get: { scope.settings.videoStreamIndex }, set: { model.workspace.selectVideoStream(scope.sourceID, $0) })
                .shown(when: hasPicture))
        }
        rows += hdrRows(hasPicture)
        rows += [
            Row.choice("Codec", options: {
                let current = scope.settings.video.encoder
                var options = (container()?.videoEncoders ?? []).filter(Self.isOffered).compactMap { encoder -> Option<EncoderID>? in
                    let label = model.videoEncoderLabel(encoder)
                    return label.enabled || encoder == current ? Option(encoder, label.text) : nil
                }
                let codec = scope.settings.videoStreamIndex.flatMap { scope.asset.stream(at: $0) }?.codecName
                if StreamCopy.canCopyVideo(codec, into: scope.settings.container) || current == .copy {
                    options.append(Option(.copy, "Keep Original (\(Format.codec(codec)), no re-encoding)"))
                }
                return options
            }, get: { scope.settings.video.encoder }, set: { model.workspace.changeVideoEncoder(scope.sourceID, to: $0) }).shown(when: hasPicture),
            Row.note {
                let missing = (container()?.videoEncoders ?? []).filter(Self.isOffered).map(model.videoEncoderLabel).filter { !$0.enabled }.map(\.text)
                return missing.isEmpty ? nil : "Not available now: " + missing.joined(separator: ", ")
            },
            Row.note {
                hasPicture() && scope.settings.video.encoder == .copy
                    ? "The video is kept exactly as it is: faster and lossless, but trimming, cropping, resizing, rotating, and frame rate changes aren't available."
                    : nil
            },
        ]
        rows += rateRows(profile, hasPicture)
        rows.append(contentsOf: HelperRow.make(scope, kind: .quality, title: { "Find Smallest Size That Looks the Same" }, blocked: {
            model.qualitySearchBlockedReason(scope.plan)
        }, start: { if let plan = scope.plan { model.findQuality(scope.sourceID, plan: plan) } }).map {
            $0.shown(when: { hasPicture() && profile().map { QualitySearch(encoder: $0.encoder) != nil } == true })
        })
        rows.append(Row.choice("Speed", help: "Slower encoding usually gives a smaller file at the same quality.",
                               options: { (profile()?.speeds ?? []).map { Option($0.value, $0.label) } },
                               get: { scope.settings.video.speed }, set: { value in scope.change("Speed") { $0.video.speed = value } })
            .shown(when: { hasPicture() && (profile()?.speeds.count ?? 0) > 1 }))
        rows += sizeRows(hasPicture)
        return PreferencesGroup("Video", rows)
    }

    /// Shown only for HDR and Dolby Vision sources (D51).
    private func hdrRows(_ hasPicture: @escaping @MainActor () -> Bool) -> [Widget] {
        let scope = scope, model = model
        let hdr: @MainActor () -> VideoProperties? = { hasPicture() ? scope.video.flatMap { $0.hdrName == nil ? nil : $0 } : nil }
        let chooses: @MainActor () -> Bool = {
            hdr().map { $0.isHDR && !$0.lacksUsableBaseLayer } == true && scope.settings.video.encoder != .copy
        }
        // The codec that would keep HDR, when the chosen one can't.
        let losesHDR: @MainActor () -> Bool = {
            chooses() && !scope.edits.toneMapHDR && ProfileRegistry.videoEncoders[scope.settings.video.encoder]?.hdrPixelFormat == nil
        }
        let keeper: @MainActor () -> EncoderID? = { HDRPolicy.encoder(keepingHDRIn: scope.settings.container) }
        let use = Button.text("") { if let encoder = keeper() { model.workspace.changeVideoEncoder(scope.sourceID, to: encoder) } }
        use.following { $0.label = "Use \(keeper().flatMap { ProfileRegistry.videoEncoders[$0]?.codec.displayName } ?? "Another Codec") to Keep HDR" }
        return [
            Row.value("Source") { hdr()?.hdrName ?? "SDR" }.shown(when: { hdr() != nil }),
            Row.choice("Dynamic Range", help: "Keep HDR saves 10-bit HDR and needs HEVC, AV1, VP9, or ProRes. Convert to SDR remaps brightness and colors for screens and apps without HDR.",
                       options: { [Option(false, "Keep HDR"), Option(true, "Convert to SDR")] },
                       get: { scope.edits.toneMapHDR }, set: { value in scope.edit("Dynamic Range") { $0.toneMapHDR = value } }).shown(when: chooses),
            Row.note {
                guard let video = hdr() else { return nil }
                guard losesHDR() else { return HDRPolicy.outcome(video, settings: scope.settings) }
                return keeper() == nil ? "This format can't store HDR. Choose MP4, MOV, MKV, or WebM, or Convert to SDR."
                                       : "The chosen codec can't store HDR."
            },
            Row.buttons([use]).shown(when: { losesHDR() && keeper() != nil }),
            Row.note {
                hdr()?.isHDR == true ? "HDR previews are an approximation here. With Convert to SDR, the Edited preview shows exactly how the converted video will look." : nil
            },
        ]
    }

    private func rateRows(_ profile: @escaping @MainActor () -> VideoEncoderProfile?, _ hasPicture: @escaping @MainActor () -> Bool) -> [Widget] {
        let scope = scope
        let mode: @MainActor () -> RateControl.Mode? = { hasPicture() && profile() != nil ? scope.settings.video.rateControl.mode : nil }
        let quality: @MainActor () -> Double = { if case .quality(let value) = scope.settings.video.rateControl { value } else { 0 } }
        let rate = Row.choice("Rate", options: {
            (profile()?.rateModes ?? []).map { mode in
                switch mode {
                case .quality: Option(mode, "Quality")
                case .averageBitrate: Option(mode, "Bitrate")
                case .targetSize: Option(mode, "Target Size")
                }
            }
        }, get: { scope.settings.video.rateControl.mode ?? .quality }, set: { mode in
            guard let profile = profile() else { return }
            scope.change("Rate Mode") {
                switch mode {
                case .quality: $0.video.rateControl = .quality(profile.defaultQuality ?? 0)
                case .averageBitrate: $0.video.rateControl = .averageBitrate(bitsPerSecond: profile.defaultBitrate)
                case .targetSize: $0.video.rateControl = .targetSize(bytes: TargetSizeBudget.bytes(underMegabytes: 25))
                }
            }
        }).shown(when: { hasPicture() && (profile()?.rateModes.count ?? 0) > 1 })

        // Encoders measure quality on different scales, so the slider is made again for each.
        let slider = Box().rebuilding({ mode() == .quality ? profile()?.quality : nil }) { scale in
            guard let scale else { return [] }
            guard scale.valueNames.isEmpty else {
                return [Row.list([Row.choice(scale.name, options: { scale.valueNames.keys.sorted().map { Option($0, scale.valueNames[$0]!) } },
                                        get: quality, set: { value in scope.change(scale.name) { $0.video.rateControl = .quality(value) } })], bordered: false)]
            }
            return [Row.list([Row.slider("Quality", range: scale.range, step: scale.step, describe: {
                "\(scale.describe($0)) · \(scale.lowerIsBetter ? "lower is better" : "higher is better")"
            }, get: quality, set: { value in scope.change("Quality", coalescing: "quality") { $0.video.rateControl = .quality(value) } })], bordered: false)]
        }

        let bitrate = Row.number("Bitrate (kb/s)", step: 100, caption: {
            profile().map { "Allowed: \($0.bitrateRange.lowerBound / 1000)–\($0.bitrateRange.upperBound / 1000)" }
        }, range: {
            let range = profile()?.bitrateRange ?? 1...1
            return Double(range.lowerBound / 1000)...Double(range.upperBound / 1000)
        }, get: {
            if case .averageBitrate(let bits) = scope.settings.video.rateControl { Double(bits / 1000) } else { 0 }
        }, set: { value in
            scope.change("Bitrate", coalescing: "bitrate") { $0.video.rateControl = .averageBitrate(bitsPerSecond: Int(value) * 1000) }
        }).shown(when: { mode() == .averageBitrate })

        let size = Row.number("Target Size (MiB)", caption: {
            scope.plan?.video?.budget.map { "The whole file. Two passes, about \($0.videoBitsPerSecond / 1000) kb/s video" } ?? "The whole file. Two passes"
        }, range: { 1...1_000_000 }, get: {
            if case .targetSize(let bytes) = scope.settings.video.rateControl { Double(max(1, bytes / TargetSizeBudget.bytesPerMiB)) } else { 1 }
        }, set: { value in
            scope.change("Target Size", coalescing: "targetSize") { $0.video.rateControl = .targetSize(bytes: Int64(value) * TargetSizeBudget.bytesPerMiB) }
        }).shown(when: { mode() == .targetSize })
        let limits = Button(iconName: "view-list-symbolic").cssClass(.flat).named("Common Size Limits").valign(GTK_ALIGN_CENTER)
        limits.onClicked { [weak limits] in
            limits?.showMenu([[Int64(10), 25, 50, 100].map { megabytes in
                MenuItem(label: "\(megabytes) MB") {
                    scope.change("Target Size") { $0.video.rateControl = .targetSize(bytes: TargetSizeBudget.bytes(underMegabytes: megabytes)) }
                }
            }], x: 0, y: limits?.height ?? 0)
        }
        size.addSuffix(limits)
        let sliderRow = ListBoxRow()
        sliderRow.child = slider
        sliderRow.activatable = false
        sliderRow.isFocusable = false
        return [rate, sliderRow.shown(when: { mode() == .quality && profile()?.quality != nil }), bitrate, size]
    }

    // MARK: Size

    private func sizeRows(_ hasPicture: @escaping @MainActor () -> Bool) -> [Widget] {
        let scope = scope, model = model
        let hasVideo: @MainActor () -> Bool = { hasPicture() && scope.video != nil }
        // Size after crop and rotation, before encoder alignment: what resizing starts from.
        let base: @MainActor () -> (width: Int, height: Int) = {
            let reference = scope.video?.displaySize ?? (width: 2, height: 2)
            let cropped = scope.edits.crop.map { (width: $0.width, height: $0.height) } ?? reference
            return scope.edits.rotation.swapsDimensions ? (cropped.height, cropped.width) : cropped
        }
        let requested: @MainActor () -> (width: Int, height: Int) = { scope.edits.resize.size(forWidth: base().width, height: base().height) }
        let presets: @MainActor () -> [Int] = { ResizeChoice.smallerPresets(forWidth: base().width, height: base().height) }
        // 0 = same as picture, -1 = custom, otherwise a preset's short side.
        let tag: @MainActor () -> Int = {
            switch scope.edits.resize {
            case .original: 0
            case .shortSide(let side) where presets().contains(side): side
            default: -1
            }
        }
        let resize: @MainActor (ResizeChoice) -> Void = { model.workspace.setResize(scope.sourceID, $0) }
        let isCustom: @MainActor () -> Bool = { hasVideo() && tag() == -1 }
        let key: @MainActor () -> SizeEstimate.Key? = { scope.plan.map(SizeEstimate.Key.init) }
        return [
            Row.choice("Resolution", options: {
                [Option(0, "Same as Picture")] + presets().map { Option($0, "\($0)p") } + [Option(-1, "Custom")]
            }, get: tag, set: { resize($0 == 0 ? .original : $0 > 0 ? .shortSide($0) : .width(requested().width)) }).shown(when: hasVideo),
            Row.number("Width", range: { 2...16384 }, get: { Double(requested().width) }, set: {
                resize(scope.edits.resize.isAspectLocked ? .width(Int($0)) : .exact(width: Int($0), height: requested().height))
            }).shown(when: isCustom),
            Row.number("Height", range: { 2...16384 }, get: { Double(requested().height) }, set: {
                resize(scope.edits.resize.isAspectLocked ? .height(Int($0)) : .exact(width: requested().width, height: Int($0)))
            }).shown(when: isCustom),
            Row.toggle("Keep Aspect Ratio", get: { scope.edits.resize.isAspectLocked }, set: {
                resize($0 ? .width(requested().width) : .exact(width: requested().width, height: requested().height))
            }).shown(when: isCustom),
            Row.value("Dimensions") { scope.plan?.video.map { "\($0.width) × \($0.height)" } ?? "—" }.shown(when: hasVideo),
            Row.value("Output Size") { model.estimateText(key(), sourceID: scope.sourceID) }.shown(when: hasVideo)
                .working(on: { model.jobs.hasActiveJob || !model.preferences.estimatesOutputSize ? nil : key() }) { key in
                    if let key, let plan = scope.plan { await model.estimateSize(plan, key: key, sourceID: scope.sourceID) }
                },
        ]
    }

    // MARK: Audio

    private func audio() -> Widget {
        let scope = scope, model = model
        let container: @MainActor () -> ContainerProfile? = { ProfileRegistry.containers[scope.settings.container] }
        let profile: @MainActor () -> AudioEncoderProfile? = { ProfileRegistry.audioEncoders[scope.settings.audioEncoding.encoder] }
        let allowsSound: @MainActor () -> Bool = { container()?.audioEncoders.isEmpty == false }
        let hasSound: @MainActor () -> Bool = { allowsSound() && scope.settings.audio != .none }
        let copies: @MainActor () -> Bool = { scope.settings.audioEncoding.encoder == .copy }
        return PreferencesGroup("Audio", [
            Row.note { allowsSound() ? nil : "\(container()?.displayName ?? "") files have no sound." },
            Row.choice("Track", options: {
                scope.asset.audioStreams.map { Option(AudioChoice.stream(index: $0.index), Format.audioTrack($0)) } + [Option(AudioChoice.none, "None")]
            }, get: { scope.settings.audio }, set: { value in scope.change("Audio Track") { $0.audio = value } }).shown(when: allowsSound),
            Row.choice("Codec", options: {
                let current = scope.settings.audioEncoding.encoder
                var options = (container()?.audioEncoders ?? []).compactMap { encoder -> Option<EncoderID>? in
                    let name = ProfileRegistry.audioEncoders[encoder]?.displayName ?? encoder.rawValue
                    if model.capabilities?.listsEncoder(encoder.rawValue) ?? true { return Option(encoder, name) }
                    return encoder == current ? Option(encoder, "\(name) (not in this FFmpeg)") : nil
                }
                let codec = scope.settings.selectedAudio(in: scope.asset)?.codecName
                if StreamCopy.canCopyAudio(codec, into: scope.settings.container) || current == .copy {
                    options.append(Option(.copy, "Keep Original (\(Format.codec(codec)))"))
                }
                return options
            }, get: { scope.settings.audioEncoding.encoder }, set: { model.workspace.changeAudioEncoder(scope.sourceID, to: $0) }).shown(when: hasSound),
            Row.choice("Channels", options: {
                let source = scope.settings.selectedAudio(in: scope.asset)?.audio?.channels
                return AudioChannels.allCases.map { Option($0, Format.channelsLabel($0, source: source, maximum: profile()?.maximumChannels ?? 2)) }
            }, get: { scope.settings.audioEncoding.channels }, set: { value in scope.change("Audio Channels") { $0.audioEncoding.channels = value } })
                .shown(when: { hasSound() && profile() != nil }),
            Row.number("Bitrate (kb/s)", step: 16, caption: {
                profile()?.bitrates.map { "Allowed: \($0.lowerBound / 1000)–\($0.upperBound / 1000)" }
            }, range: {
                let range = profile()?.bitrates ?? 1...1
                return Double(range.lowerBound / 1000)...Double(range.upperBound / 1000)
            }, get: {
                Double((scope.settings.audioEncoding.bitrate ?? profile()?.defaultBitrate ?? 0) / 1000)
            }, set: { value in
                scope.change("Audio Bitrate", coalescing: "audioBitrate") { $0.audioEncoding.bitrate = Int(value) * 1000 }
            }).shown(when: { hasSound() && profile()?.bitrates != nil }),
            Row.toggle("Even Out Loudness", help: "Makes quiet and loud recordings play at a similar, standard volume. Needs an audio codec, not Keep Original.",
                       get: { scope.edits.normalizeLoudness }, set: { value in scope.edit("Even Out Loudness") { $0.normalizeLoudness = value } })
                .shown(when: hasSound).enabled(when: { !copies() }),
            Row.value("Output") {
                scope.plan?.audio.map { "\($0.codec.displayName) · \($0.bitrate.map { "\($0 / 1000) kb/s · " } ?? "")\(Format.channels($0.channels))" } ?? "—"
            }.shown(when: hasSound),
        ])
    }

    // MARK: Findings and the command

    private func beforeConverting() -> Widget {
        let scope = scope, model = model
        let notes: @MainActor () -> [String] = { model.workspace.formatChangeNotes[scope.sourceID] ?? [] }
        return PreferencesGroup("Before Converting", [
            Row.note { notes().joined(separator: "\n") },
            Row.issues { scope.issues },
        ]).shown(when: { !notes().isEmpty || !scope.issues.isEmpty })
    }

    private func advanced() -> Widget {
        let scope = scope
        let command = Label("").cssClass(.monospace).cssClass(.caption).halign(GTK_ALIGN_START)
        command.wrap = true
        command.pangoWrapMode = PANGO_WRAP_WORD_CHAR
        command.selectable = true
        command.xalign = 0
        command.following { $0.text = scope.plan.map(Format.command) ?? "" }
        return PreferencesGroup("Advanced", [
            Section.make("FFmpeg Command", subtitle: "For reference. Trimcode runs FFmpeg directly, never through a shell.", [Row.custom(command)]),
        ]).shown(when: { scope.plan != nil })
    }

    // MARK: File info

    private func fileInfoGroups() -> [Widget] {
        var groups: [Widget] = FileInfo.sections(scope.asset).map { section in
            PreferencesGroup(section.title, section.rows.isEmpty ? [Row.note("No audio")] : section.rows.map { Row.value($0.label, $0.value) })
        }
        let notes = scope.asset.notes.filter { $0.severity != .error }
        if !notes.isEmpty { groups.append(PreferencesGroup("Notes", [Row.issues { notes }])) }
        return groups
    }
}

/// A group of settings that opens from one row. It remembers whether it was open.
@MainActor
enum Section {
    static func make(_ title: String, subtitle: String? = nil, _ rows: [Widget]) -> ExpanderRow {
        let row = ExpanderRow(title: title)
        let key = "inspectorSectionExpanded.\(title)"
        row.subtitle = subtitle ?? ""
        for child in rows { row.addRow(child) }
        row.expanded = AppIdentity.defaults.bool(forKey: key)
        row.onNotify(.custom("expanded")) { [weak row] in
            if let row { AppIdentity.defaults.set(row.expanded, forKey: key) }
        }
        return row
    }
}

/// The button that starts a helper, its progress and Cancel while it runs, and what it reported.
@MainActor
enum HelperRow {
    static func make(_ scope: SourceScope, kind: HelperTask.Kind, title: @escaping @MainActor () -> String,
                     blocked: @escaping @MainActor () -> String?, start: @escaping @MainActor () -> Void) -> [ListBoxRow] {
        let model = scope.model, helper = model.helper
        let isRunning: @MainActor () -> Bool = { helper.running == HelperTask.Key(sourceID: scope.sourceID, kind: kind) }
        let reason: @MainActor () -> String? = {
            blocked() ?? model.toolsBlockedReason
                ?? (helper.running != nil ? "Wait for the other task to finish, or cancel it: \(helper.detail)" : nil)
        }
        let button = Button.text("", start).following { $0.label = title() }.shown(when: { !isRunning() }).enabled(when: { reason() == nil })
        let progress = ProgressBar().shown(when: isRunning)
        progress.showText = true
        progress.ellipsize = PANGO_ELLIPSIZE_END
        progress.following {
            $0.text = helper.detail
            $0.fraction = helper.fraction ?? 0
        }
        let cancel = Button.text("Cancel") { helper.cancel() }.shown(when: isRunning)
        let note = Row.caption("").following {
            let text = isRunning() ? nil : reason() ?? helper.message(kind, scope.sourceID)
            $0.text = text ?? ""
            $0.visible = text != nil
        }
        let box = Box(spacing: 8)
        for child in [button, progress, cancel, note] as [Widget] { box.append(child) }
        return [Row.custom(box)]
    }
}
