import Adwaita
import ConversionCore
import Foundation

/// The selected video: its picture as it was or as edited, the position, and the trim.
@MainActor
struct PreviewPage {
    let scope: SourceScope
    private var model: AppModel { scope.model }
    private var preview: PreviewModel { scope.preview }

    private static let modeKey = "previewMode"

    func view() -> Widget {
        let scope = scope, model = model, preview = preview
        let stills = StillRequests(scope: scope)
        let box = Box(spacing: 10).margins(12)
        box.append(header())
        box.append(picture(stills))
        box.append(position(stills))
        if let duration = scope.asset.duration, duration.isPositive, scope.video != nil {
            box.append(TimelineStripView(scope: scope, duration: duration, released: stills.now).view())
        }
        box.append(trimBar())
        box.append(Row.caption("").following {
            $0.text = model.convertBlockedReason ?? ""
            $0.visible = model.convertBlockedReason != nil
        })

        box.working(on: { preview.playability == .checking }) { if $0 { await preview.loadPlayer() } }
        box.working(on: { preview.playheadPlayer.map(ObjectIdentifier.init) }) { if $0 != nil { await preview.observePlayback() } }
        box.reacting(to: { model.workspace.draft(for: scope.sourceID)?.revision }) { _, _ in
            preview.draftChanged()
            if let duration = scope.compiled?.duration, preview.editedTime >= duration { preview.editedTime = .zero }
        }
        box.reacting(to: { preview.mode }) { old, new in
            preview.carryPlayhead(from: old, edits: scope.compiled, video: scope.video)
            preview.pause()
            if new == .source { preview.closeSample() }
            AppIdentity.defaults.set(new.rawValue, forKey: Self.modeKey) // Stays as chosen for the next video.
        }
        box.reacting(to: { preview.editedTime }) { _, _ in preview.layerMessage = nil }
        // A change to the picture is only visible in Edited, so the preview goes there (D31).
        box.reacting(to: { PreviewModel.pictureEdits(scope.edits) }) { _, _ in
            if preview.mode == .source, !preview.cropEditing { preview.mode = .edited }
        }
        box.onDestroy { stills.cancel() }
        box.onUnmap { preview.disappear() } // Another video, or the window closed: nothing keeps playing.
        if AppIdentity.defaults.string(forKey: Self.modeKey) == PreviewModel.Mode.edited.rawValue { preview.showEdited(at: .zero) }
        let scroll = ScrolledWindow(child: box) // Only for a very low window; the picture gives way first.
        scroll.setPolicy(horizontal: GTK_POLICY_NEVER, vertical: GTK_POLICY_AUTOMATIC)
        return scroll
    }

    /// I and O set the trim at the playhead; with Shift, when the selected layer is shown.
    func handle(_ key: String, _ held: HeldKeys) -> Bool {
        let isBoundary = key == "i" || key == "o"
        if let layer = preview.selectedLayer, isBoundary && held == HeldKeys(shift: true) || key == "k" && held == HeldKeys(control: true, shift: true) {
            let timing = LayerTiming(model: model, sourceID: scope.sourceID, layer: layer, preview: preview, compiled: scope.compiled, video: scope.video)
            if key == "k" { timing.split() } else { timing.setBoundary(start: key == "i") }
            return true
        }
        guard held == HeldKeys(), isBoundary, scope.edits.segments.isEmpty, let time = preview.trimPlayhead else { return false }
        if key == "i" { setStart(time) } else { setEnd(time) }
        return true
    }

    // MARK: Header

    private func header() -> Widget {
        let model = model, preview = preview
        let modes = ToggleGroup()!, echo = Echo() // Since libadwaita 1.7; the app needs 1.9.
        for mode in PreviewModel.Mode.allCases {
            let toggle = Toggle()!
            (toggle.name, toggle.label) = (mode.rawValue, mode.rawValue)
            toggle.tooltip = mode == .source ? "The original video" : "The result of your edits, as it will be converted"
            modes.add(toggle)
        }
        modes.setAccessibleLabel("Preview")
        modes.following { modes in
            let mode = preview.mode
            echo.show { modes.activeName = mode.rawValue }
        }
        modes.onNotify(.custom("active-name")) { [weak modes] in
            if !echo.isShowing, let mode = modes?.activeName.flatMap(PreviewModel.Mode.init) { preview.mode = mode }
        }
        modes.enabled(when: { !preview.cropEditing })

        let crop = ToggleButton(label: "Edit Crop"), cropEcho = Echo()
        crop.tooltipText = "Drag the crop rectangle on the original picture. The Crop fields in the settings set it precisely."
        crop.following { crop in
            let on = preview.cropEditing
            cropEcho.show { crop.active = on }
        }
        crop.onToggled { on in if !cropEcho.isShowing { preview.cropEditing = on } }

        let save = Button(iconName: "camera-photo-symbolic").named("Save Frame").runs("app.save-frame")
        save.following {
            $0.tooltipText = preview.saveFrameBlockedReason(model: model) ?? "Save the frame under the playhead as a full-size PNG in the destination folder"
        }
        let saved = Button(label: "")
        saved.cssClass(.flat).following { saved in
            switch preview.savedFrame {
            case nil: saved.visible = false
            case .saving?: (saved.visible, saved.sensitive, saved.label) = (true, false, "Saving…")
            case .saved(let path)?:
                (saved.visible, saved.sensitive, saved.label) = (true, true, "Saved · Show")
                saved.tooltipText = "Show “\((path as NSString).lastPathComponent)” in Files"
            case .failed(let message)?:
                (saved.visible, saved.sensitive, saved.label) = (true, false, "Not saved")
                saved.tooltipText = message
            }
        }
        saved.onClicked { [weak saved] in if case .saved(let path)? = preview.savedFrame { FileActions.reveal(path, from: saved) } }

        let isEdited: @MainActor () -> Bool = { preview.mode == .edited && !preview.cropEditing }
        let isPreparing: @MainActor () -> Bool = { preview.sampleState == .preparing }
        let play = Button(label: "Play \(PreviewArguments.defaultSampleSeconds)-Second Sample") { preview.playSample(model: model) }
        play.shown(when: { isEdited() && preview.sample == nil && !isPreparing() }).following { play in
            let reason = preview.sampleBlockedReason(model: model) ?? preview.editedUnavailableReason(model: model)
            play.sensitive = reason == nil
            play.tooltipText = reason ?? "Encode a short sample of the edited video from this position and play it"
        }
        let close = Button(label: "") { preview.closeSample() }.shown(when: { isEdited() && (preview.sample != nil || isPreparing()) })
        close.following { $0.label = preview.sample == nil ? "Cancel Sample" : "Close Sample" }
        let bar = WrapBox()! // Since libadwaita 1.7; the app needs 1.9.
        bar.childSpacing = 8
        bar.lineSpacing = 8
        for child in [modes, crop, save, saved, play, close] as [Widget] { bar.append(child) }
        return bar
    }

    // MARK: Picture

    private func picture(_ stills: StillRequests) -> Widget {
        let model = model, preview = preview
        let still = Picture()
        still.canShrink = true
        still.contentFit = GTK_CONTENT_FIT_CONTAIN
        still.following { still in
            // While a layer is dragged, the picture without it lies under the drawing.
            still.setPaintable(preview.layerDrag?.base ?? preview.still(for: preview.currentStillKey(model: model)))
            let time = preview.mode == .source ? preview.sourceTime : preview.editedTime
            still.alternativeText = "\(preview.mode.rawValue) frame at \(Timecode.format(time))"
            still.visible = preview.sample == nil || preview.mode == .source
        }
        let sample = Picture()
        sample.canShrink = true
        sample.contentFit = GTK_CONTENT_FIT_CONTAIN
        sample.following { sample in
            let playing = preview.mode == .edited && !preview.cropEditing ? preview.sample : nil
            gtk_picture_set_paintable(sample.opaquePointer, playing?.player.stream.opaquePointer)
            sample.visible = playing != nil
            sample.alternativeText = playing.map { "Edited sample from \(Timecode.format($0.window.start)) to \(Timecode.format($0.window.end))" }
        }
        let area = Overlay().cssClass("preview-area").vexpand().hexpand()
        area.child = still
        area.addOverlay(sample)
        area.addOverlay(PictureCanvas(scope: scope, released: stills.now).view())
        if let spinner = Spinner() {
            spinner.setSizeRequest(width: 24, height: 24)
            spinner.setAccessibleLabel("Preparing preview")
            area.addOverlay(spinner.halign(.end).valign(.start).margins(10).shown(when: {
                preview.sampleState == .preparing || preview.playability == .checking
                    || preview.stillStatus(for: preview.currentStillKey(model: model)) == .preparing
            }))
        }
        func banner(_ align: GtkAlign, _ text: @escaping @MainActor () -> String?) -> Widget {
            let label = Label("").cssClass(.osd).halign(.center).valign(align).margins(10)
            label.wrap = true
            return label.following {
                $0.text = text() ?? ""
                $0.visible = text() != nil
            }
        }
        area.addOverlay(banner(.end) {
            if case .failed(let message) = preview.stillStatus(for: preview.currentStillKey(model: model)) { return message }
            return preview.mode == .edited ? preview.layerMessage : nil
        })
        area.addOverlay(banner(.start) {
            if case .failed(let message) = preview.sampleState, preview.mode == .edited { message } else { nil }
        })
        area.setSizeRequest(width: -1, height: 180)
        return area
    }

    // MARK: Position

    private func position(_ stills: StillRequests) -> Widget {
        let scope = scope, model = model, preview = preview
        let isSource: @MainActor () -> Bool = { preview.cropEditing || preview.mode == .source }
        let duration: @MainActor () -> MediaTime? = { isSource() ? scope.asset.duration : scope.compiled?.duration }
        let time: @MainActor () -> MediaTime = { isSource() ? preview.sourceTime : preview.editedTime }
        let move: @MainActor (MediaTime) -> Void = { new in
            let last = duration().flatMap { $0.subtracting(MediaTime(value: 1, timescale: 1000)!) }
            let time = max(last.map { min(new, $0) } ?? new, .zero)
            if isSource() { preview.sourceTime = time } else { preview.editedTime = time }
        }
        let step: @MainActor (Bool) -> Void = { forward in
            let frame = isSource() ? scope.frameStep.step : PreviewModel.editedFrameStep(edits: scope.compiled, video: scope.video)
            if let next = forward ? time().adding(frame) : time().subtracting(frame) { move(next) }
        }

        let scale = Scale(min: 0, max: 1, step: 0.1).hexpand(), echo = Echo()
        scale.drawValue = false
        scale.setAccessibleLabel("Preview position")
        scale.following { scale in
            let seconds = time().seconds, last = max((duration()?.seconds ?? 0) - 0.001, 0.001)
            echo.show {
                scale.setRange(min: 0, max: last)
                scale.value = seconds
            }
            scale.setAccessibleDescription(Timecode.format(time()))
            scale.sensitive = duration() != nil
        }
        scale.onValueChanged { [weak scale] in
            guard !echo.isShowing, let scale else { return }
            move(MediaTime(value: Int64((scale.value * 1000).rounded(.down)), timescale: 1000)!)
        }
        // The slider steps by seconds; the arrow keys go frame by frame, exactly.
        let keys = EventControllerKey()
        keys.propagationPhase = .capture
        keys.onKeyPressed { event in
            guard event.isKey(.left) || event.isKey(.right) else { return false }
            step(event.isKey(.right))
            return true
        }
        scale.addController(keys)
        stills.releasing(scale)

        let row = Box(orientation: GTK_ORIENTATION_HORIZONTAL, spacing: 6)
        row.append(Button.icon("go-previous-symbolic", "Previous Frame") { step(false) })
        row.append(Button.icon("go-next-symbolic", "Next Frame") { step(true) })
        row.append(scale)
        row.append(Row.timeField("Position", step: { scope.frameStep }, get: time, set: move).valign(.center))
        row.append(Label("").cssClass(.dimLabel).cssClass(.numeric).following { $0.text = duration().map { "of \(Timecode.format($0))" } ?? "" })
        let showsSample: @MainActor () -> Bool = { preview.sample != nil && !isSource() }
        let unavailable: @MainActor () -> String? = { isSource() ? nil : preview.editedUnavailableReason(model: model) }
        row.shown(when: { !showsSample() && unavailable() == nil })

        let controls = Box().rebuilding({ preview.sample.map { ObjectIdentifier($0.player) } }) { _ in
            preview.sample.map { [MediaControls(stream: $0.player.stream).hexpand()] } ?? []
        }.shown(when: showsSample)
        let box = Box()
        box.append(row)
        box.append(controls)
        box.append(Row.caption("").following {
            $0.text = unavailable() ?? ""
            $0.visible = unavailable() != nil
        })
        return box
    }

    // MARK: Trim

    private func setStart(_ time: MediaTime) { TrimEditing.setStart(time, preview: preview, model: model, sourceID: scope.sourceID, asset: scope.asset) }
    private func setEnd(_ time: MediaTime) { TrimEditing.setEnd(time, preview: preview, model: model, sourceID: scope.sourceID, asset: scope.asset) }

    private func trimBar() -> Widget {
        let scope = scope, preview = preview, model = model
        let start: @MainActor () -> MediaTime = { scope.edits.trim?.start ?? .zero }
        let end: @MainActor () -> MediaTime? = { scope.edits.trim?.end ?? scope.asset.duration }
        func side(_ title: String, _ icon: String, _ name: String, get: @escaping @MainActor () -> MediaTime?, set: @escaping @MainActor (MediaTime) -> Void) -> Widget {
            let box = Box(orientation: GTK_ORIENTATION_HORIZONTAL, spacing: 6)
            box.append(Label(title).cssClass(.dimLabel))
            box.append(Row.timeField("Trim \(title.lowercased())", step: { scope.frameStep }, get: get, set: set))
            box.append(Button.icon(icon, name) { if let time = preview.trimPlayhead { set(time) } })
            return box
        }
        let bar = WrapBox()! // Since libadwaita 1.7; the app needs 1.9.
        bar.childSpacing = 12
        bar.lineSpacing = 6
        bar.append(side("Start", "go-first-symbolic", "Start the trim at the playhead (I)", get: start, set: setStart))
        bar.append(side("End", "go-last-symbolic", "End the trim before the frame at the playhead (O)", get: end, set: setEnd))
        bar.append(Label("").cssClass(.dimLabel).cssClass(.numeric).following { label in
            label.text = end().flatMap { $0.subtracting(start()) }.map { "Length \(Timecode.format($0))" } ?? ""
        })
        bar.append(Button(label: "Clear Trim") { model.workspace.setTrim(scope.sourceID, nil) }.enabled(when: { scope.edits.trim != nil }))
        bar.enabled(when: { preview.canEditTrim }).following { $0.tooltipText = preview.canEditTrim ? nil : "Switch to Source to edit the trim." }
        let box = Box(spacing: 6)
        box.append(bar.shown(when: { scope.edits.segments.isEmpty }))
        box.append(Row.caption("").following { label in
            let count = scope.edits.segments.count
            label.visible = count > 0
            label.text = "\(count) segments" + (scope.compiled?.duration.map { " · output \(Timecode.format($0))" } ?? "") + ". Edit them under Timeline in the settings."
        })
        let issues = Row.issues { scope.issues.under(EditIssueFields.trim) }
        box.append(Row.list([issues]).shown(when: { !scope.issues.under(EditIssueFields.trim).isEmpty }))
        return box
    }
}

/// Asks for the still that fits the current state: after a short wait while the position moves,
/// at once when a slider or the strip is let go.
@MainActor
final class StillRequests {
    private let scope: SourceScope
    private let owner = GMenuRef() // Any object that lives as long as this one.
    private var task: Task<Void, Never>?
    private var key: PreviewModel.StillKey?

    init(scope: SourceScope) {
        self.scope = scope
        owner.following { [weak self] _ in
            guard let self else { return }
            let key = scope.preview.currentStillKey(model: scope.model)
            if key != self.key { request(key, delay: .milliseconds(200)) }
        }
    }

    func now() { request(scope.preview.currentStillKey(model: scope.model), delay: .zero) }

    func cancel() { task?.cancel() }

    private func request(_ key: PreviewModel.StillKey?, delay: Duration) {
        self.key = key
        task?.cancel()
        task = Task { [scope] in await scope.preview.refreshStill(key, model: scope.model, delay: delay) }
    }

    /// Watches for a slider's release without taking part in its own drag.
    func releasing(_ widget: Widget) {
        guard let controller = gtk_event_controller_legacy_new() else { return }
        gtk_event_controller_set_propagation_phase(controller, GTK_PHASE_CAPTURE)
        let events = GObjectRef(borrowing: UnsafeMutableRawPointer(controller))
        gtk_widget_add_controller(widget.widgetPointer, controller) // Takes over the first reference.
        SignalHelper.connectPointerReturnBool(events, signal: .custom("event")) { [weak self] event in
            let type = gdk_event_get_event_type(event)
            if type == GDK_BUTTON_RELEASE || type == GDK_TOUCH_END {
                Task { self?.now() } // After the slider has taken the last position.
            }
            return false
        }
    }
}
