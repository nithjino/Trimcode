import Adwaita
import ConversionCore
import ConversionRuntime
import Foundation

/// The one window: the list, the selected video or conversion, its settings, and the activity bar.
@MainActor
final class MainWindow {
    let model: AppModel
    let window: ApplicationWindow
    private let app: Application
    private let split = NavigationSplitView()
    private let inspector = OverlaySplitView()
    /// The workspace only points to it.
    private let undoManager = UndoManager()
    /// The selected video while it can be edited.
    let scope = Observed<SourceScope?>(nil)
    private var logs: GtkWindow?
    private var isQuitting = false

    init(app: Application, model: AppModel) {
        (self.app, self.model) = (app, model)
        window = ApplicationWindow(application: app, title: "Trimcode", width: Int(model.options.windowSize?.width ?? 1320), height: Int(model.options.windowSize?.height ?? 820))
        window.setSizeRequest(width: 360, height: 480)
        window.iconName = AppIdentity.identifier
        model.workspace.undoManager = undoManager
        model.openWorkspace = { [weak self] in self?.present() }
        buildContent()
        addActions()
        followModel()
        addKeys()
        window.onCloseRequest { [weak self] in
            self?.askToQuit()
            return true
        }
        Task {
            await model.jobs.start(maximumRunning: model.preferences.concurrentConversions) // Saved queue and recovery first: local files only.
            await model.checkTools()
            model.workspace.add(model.options.importPaths.map { URL(filePath: $0) })
        }
    }

    func present() { window.present() }

    // MARK: Layout

    private func buildContent() {
        let add = Button(iconName: "list-add-symbolic").named("Add Videos").runs("app.add")
        let listHeader = HeaderBar()
        listHeader.packStart(add)
        let menu = MenuButton()
        menu.iconName = "open-menu-symbolic"
        menu.primary = true
        menu.setMenuModel(primaryMenu())
        menu.named("Main Menu")
        listHeader.packEnd(menu)
        let list = ToolbarView(content: Sidebar(model: model, opensDetail: { [weak split] in
            if split?.collapsed == true { split?.showContent = true }
        }).view(), topBar: listHeader)

        let title = WindowTitle(title: "Trimcode", subtitle: "")
        title.following { [model] in
            let item = model.workspace.selection
            $0.title = model.workspace.selectedSource?.fileName ?? {
                if case .job(let id) = item { model.jobs.job(id)?.plan.outputFileName } else { nil }
            }() ?? "Trimcode"
        }
        let header = HeaderBar()
        header.titleWidget = title
        let convert = Button(label: "").cssClass(.suggestedAction).runs("app.convert")
        convert.following { [model] in
            $0.label = model.primaryActionTitle
            $0.tooltipText = model.primaryActionHelp
        }
        let pause = Button(iconName: "").runs("app.pause")
        pause.following { [model] in
            let paused = model.jobs.paused
            $0.iconName = paused ? "media-playback-start-symbolic" : "media-playback-pause-symbolic"
            $0.named(paused ? "Resume Queue" : "Pause Queue")
        }
        let toggle = ToggleButton().named("Settings Panel").enabled(when: { [scope] in scope.value != nil })
        gtk_button_set_icon_name(toggle.castedPointer(), "sidebar-show-right-symbolic")
        header.packEnd(toggle)
        header.packEnd(convert)
        header.packEnd(pause)

        inspector.sidebarPosition = GTK_PACK_END
        inspector.minSidebarWidth = 300
        inspector.maxSidebarWidth = 420
        inspector.sidebarWidthFraction = 0.34
        toggle.bind(.custom("active"), to: inspector, property: .custom("show-sidebar"), flags: .bidirectional | .syncCreate)
        toggle.active = true
        let detail = ToolbarView(content: inspector, topBar: header)
        detail.addBottomBar(ActivityBar(model: model).view())
        detail.bottomBarStyle = .raised

        split.setSidebar(NavigationPage(child: list, title: "Videos"))
        split.setContent(NavigationPage(child: detail, title: "Trimcode"))
        split.minSidebarWidth = 220
        split.maxSidebarWidth = 300
        let medium = Breakpoint.maxWidth(1000)
        medium.addSetter(inspector, property: .custom("collapsed"), value: true)
        let narrow = Breakpoint.maxWidth(680)
        narrow.addSetter(inspector, property: .custom("collapsed"), value: true)
        narrow.addSetter(split, property: .custom("collapsed"), value: true)
        window.addBreakpoint(medium)
        window.addBreakpoint(narrow)
        window.content = split

        let files = DropTarget.forFiles()
        files.onDropFiles { [model] urls in
            let files = urls.filter(\.isFileURL)
            model.workspace.add(files)
            return !files.isEmpty
        }
        split.addController(files)
    }

    /// What the middle shows. A new value builds it again.
    private enum Page: Equatable {
        case tools, checking, empty, batch, several(Int), job(String), recovery
        case inspecting(String), failed(id: String, name: String, message: String), source(String, MediaAsset)
    }

    private var page: Page {
        let workspace = model.workspace
        if model.toolsUnavailable { return .tools }
        if workspace.selectedSources.count > 1 { return .batch }
        if workspace.selectedItems.count > 1 { return .several(workspace.selectedItems.count) }
        if case .job(let id)? = workspace.selection, model.jobs.job(id) != nil { return .job(id) }
        if workspace.selection == .recovery, !model.jobs.recoveryNotes.isEmpty { return .recovery }
        if let source = workspace.selectedSource {
            switch source.state {
            case .inspecting: return .inspecting(source.fileName)
            case .failed(let message): return .failed(id: source.id, name: source.fileName, message: message)
            case .ready(let asset): return .source(source.id, asset)
            }
        }
        if case .checking = model.toolState, workspace.sources.isEmpty { return .checking }
        return .empty
    }

    private func build(_ page: Page) -> Widget {
        switch page {
        case .tools: return ToolSetup(model: model).view()
        case .batch: return Batch(model: model).view()
        case .job(let id): return JobPage(model: model, id: id)?.view() ?? Box()
        case .recovery: return RecoveryPage(model: model).view()
        case .checking: return Self.waiting("Checking for FFmpeg and FFprobe…")
        case .inspecting(let name): return Self.waiting("Inspecting “\(name)”…")
        case .several(let count):
            return Self.status("\(count) Items Selected", "Press Delete or right-click to remove them from the list. Files on disk are not changed.", icon: "view-list-symbolic")
        case .failed(let id, let name, let message):
            return Self.status("“\(name)” Can't Be Converted", message, icon: "dialog-warning-symbolic", [
                Button(label: "Choose Another File…").runs("app.add"),
                Button(label: "Remove from List") { [model] in model.workspace.remove(id) },
            ])
        case .empty:
            return Self.status("Add a Video", "Drop videos here, or choose them. Trimcode inspects each one before you choose a format.", icon: "video-x-generic-symbolic",
                               [Button(label: "Add Videos…").cssClass(.suggestedAction).runs("app.add")])
        case .source:
            return scope.value.map { PreviewPage(scope: $0).view() } ?? Box()
        }
    }

    static func status(_ title: String, _ description: String, icon: String, _ buttons: [Button] = []) -> StatusPage {
        let page = StatusPage(title: PangoMarkup.escape(title), description: PangoMarkup.escape(description), iconName: icon)
        if !buttons.isEmpty {
            let box = Box(spacing: 12).halign(.center)
            for button in buttons { box.append(button.cssClass(.pill)) }
            page.child = box
        }
        return page
    }

    private static func waiting(_ text: String) -> Widget {
        let box = Box(spacing: 12).halign(.center).valign(.center)
        if let spinner = Spinner() {
            spinner.setSizeRequest(width: 32, height: 32)
            box.append(spinner)
        }
        let label = Label(text)
        label.ellipsize = PANGO_ELLIPSIZE_MIDDLE
        box.append(label)
        return box
    }

    private func followModel() {
        var shown: Page?, wantsSettings = true
        window.following { [weak self] _ in
            guard let self else { return }
            let page = page
            guard page != shown else { return }
            shown = page
            if scope.value != nil, !inspector.collapsed { wantsSettings = inspector.showSidebar }
            if case .source(let id, _) = page, let source = model.workspace.source(id) { scope.value = SourceScope(model: model, source: source) } else { scope.value = nil }
            inspector.sidebar = scope.value.map { Inspector(scope: $0).view() }
            inspector.content = build(page)
            inspector.showSidebar = scope.value != nil && wantsSettings && !inspector.collapsed
        }
        window.following { [weak self] _ in
            guard let self, model.workspace.isImporting else { return }
            model.workspace.isImporting = false
            Task { self.model.workspace.add(await FilePicker.videos(parent: self.window)) }
        }
        // The computer stays awake while something converts.
        var inhibitor: UInt32 = 0
        window.following { [app, model] window in
            let active = model.jobs.hasActiveJob
            if active, inhibitor == 0 {
                inhibitor = gtk_application_inhibit(app.gtkApplicationPointer, window.castedPointer(), GTK_APPLICATION_INHIBIT_SUSPEND, "Converting a video")
            } else if !active, inhibitor != 0 {
                gtk_application_uninhibit(app.gtkApplicationPointer, inhibitor)
                inhibitor = 0
            }
        }
        window.following { [model] window in
            guard let targets = model.jobs.pendingCancellation else { return }
            let title = model.jobs.cancelTitle
            Task {
                let confirmed = await window.confirm(title, JobController.cancelMessage, keep: "Keep Converting",
                                                     proceed: targets.count == 1 ? "Cancel Conversion" : "Cancel Conversions")
                model.jobs.pendingCancellation = nil
                if confirmed { model.jobs.cancelAttempts(targets) }
            }
        }
        window.following { [model] window in
            guard let discard = model.jobs.pendingDiscard else { return }
            let title = model.jobs.discardTitle
            Task {
                let confirmed = await window.confirm(title, JobController.discardMessage, keep: "Keep", proceed: discard.retries ? "Delete and Retry" : "Delete")
                model.jobs.pendingDiscard = nil
                if confirmed { model.jobs.discardHeld(discard) }
            }
        }
    }

    // MARK: Actions

    private func primaryMenu() -> GMenuRef {
        let menu = GMenuRef()
        // Ctrl+Z must reach a text field first, so the window handles it (`addKeys`) and the menu only names it.
        let history = GMenuRef()
        for (label, action, key) in [("Undo", "app.undo", "<Control>z"), ("Redo", "app.redo", "<Control><Shift>z")] {
            let item = GMenuItemRef(label: label, action: action)
            item.setAttribute("accel", value: key)
            history.appendItem(item)
        }
        menu.appendSection(nil, section: history)
        for section in [
            [("Join Selected Videos", "join"), ("Copy Settings", "copy-settings"), ("Paste Settings", "paste-settings")],
            [("Rotate Left", "rotate-left"), ("Rotate Right", "rotate-right"), ("Flip Horizontally", "flip-horizontal"),
             ("Flip Vertically", "flip-vertical"), ("Reset All Edits", "reset-edits"), ("Save Frame…", "save-frame")],
            [("Cancel Conversions", "cancel"), ("Clear History", "clear-history"), ("Show Logs", "logs"), ("Check for FFmpeg Again", "check-tools")],
            [("Settings", "preferences"), ("Keyboard Shortcuts", "shortcuts"), ("About Trimcode", "about")],
        ] {
            let part = GMenuRef()
            for (label, action) in section { part.append(label, action: "app.\(action)") }
            menu.appendSection(nil, section: part)
        }
        return menu
    }

    private func action(_ name: String, _ keys: [String] = [], enabled: @escaping @MainActor () -> Bool = { true }, _ run: @escaping @MainActor () -> Void) {
        let action = SimpleAction(name: name, handler: run)
        action.following { $0.enabled = enabled() }
        app.addAction(action)
        if !keys.isEmpty { app.setAccelerators(keys, for: "app.\(name)") }
    }

    private func addActions() {
        let model = model, workspace = model.workspace, jobs = model.jobs, scope = scope
        let isEditable: @MainActor () -> Bool = { workspace.selectedSource?.asset != nil }
        let edit: @MainActor ((String) -> Void) -> Void = { change in
            if let source = workspace.selectedSource, source.asset != nil { change(source.id) }
        }
        action("add", ["<Control>o"]) { workspace.isImporting = true }
        action("convert", ["<Control>Return", "<Control>KP_Enter"], enabled: { model.canConvert }) { model.convertSelection() }
        action("pause") { jobs.setPaused(!jobs.paused) }
        action("cancel", enabled: { jobs.hasActiveJob }) { jobs.requestCancellation(jobs.running) }
        action("clear-history", enabled: { jobs.jobs.contains(where: \.isClearable) }) { jobs.clearHistory() }
        action("join", ["<Control>j"], enabled: { workspace.selectedJoin != nil }) { workspace.joinSelected() }
        action("undo", enabled: { workspace.undoManager?.canUndo == true }) {
            workspace.undoManager?.undo()
            scope.value?.preview.selectedLayer = nil
        }
        action("redo", enabled: { workspace.undoManager?.canRedo == true }) {
            workspace.undoManager?.redo()
            scope.value?.preview.selectedLayer = nil
        }
        action("copy-settings", ["<Control><Alt>c"], enabled: isEditable) { edit(workspace.copySettings) }
        action("paste-settings", ["<Control><Alt>v"], enabled: { workspace.copiedSettings != nil && !workspace.selectedSources.isEmpty }) {
            workspace.pasteSettings(onto: workspace.selectedSources.map(\.id))
        }
        // Not Ctrl+Alt+L, which locks the screen on some desktops.
        action("rotate-left", ["<Control>bracketleft"], enabled: isEditable) { edit { workspace.rotate($0, clockwise: false) } }
        action("rotate-right", ["<Control>bracketright"], enabled: isEditable) { edit { workspace.rotate($0, clockwise: true) } }
        action("flip-horizontal", enabled: isEditable) { edit { workspace.flip($0, horizontal: true) } }
        action("flip-vertical", enabled: isEditable) { edit { workspace.flip($0, horizontal: false) } }
        action("reset-edits", enabled: { workspace.selectedSource.flatMap { workspace.draft(for: $0.id) }?.settings.edits.isEmpty == false }) { edit(workspace.resetEdits) }
        action("save-frame", ["<Control><Shift>s"], enabled: { scope.value.map { $0.preview.saveFrameBlockedReason(model: model) == nil } ?? false }) {
            if let scope = scope.value { Task { await scope.preview.saveFrame(model: model) } }
        }
        action("inspector", ["F9"], enabled: { scope.value != nil }) { [weak inspector] in inspector?.showSidebar.toggle() }
        action("check-tools") { Task { await model.checkTools() } }
        action("logs", ["<Control>l"]) { [weak self] in self?.showLogs() }
        action("preferences", ["<Control>comma"]) { [weak self] in
            if let self { SettingsDialog(model: model).present(from: window) }
        }
        action("shortcuts", ["<Control>question"]) { [weak self] in self.map { Shortcuts.present(from: $0.window) } }
        action("about") { [weak self] in
            guard let self else { return }
            app.showAboutDialog(parent: window, name: "Trimcode", icon: AppIdentity.identifier, license: GTK_LICENSE_MIT_X11,
                                comments: "Trims, edits, and converts videos with the FFmpeg installed on this computer.")
        }
        action("quit", ["<Control>q"]) { [weak self] in self?.askToQuit() }
        app.addAction(SimpleAction(name: "reveal", parameterType: "s") { [weak self] in
            if let self, let path = $0.stringValue { FileActions.reveal(path, from: window) }
        })
    }

    /// Keys that a text field being edited gets first.
    private func addKeys() {
        let keys = EventControllerKey()
        keys.onKeyPressed { [weak self] event in
            guard let self, let key = event.character?.lowercased() else { return false }
            if key == "z", event.held.control, !event.held.alt {
                g_action_group_activate_action(app.opaquePointer, event.held.shift ? "redo" : "undo", nil)
                return true
            }
            return scope.value.map { PreviewPage(scope: $0).handle(key, event.held) } ?? false
        }
        window.addController(keys)
    }

    private func showLogs() {
        if let logs { return logs.present() }
        let opened = LogsWindow(log: model.log).window()
        opened.onCloseRequest { [weak self] in
            self?.logs = nil
            return false
        }
        logs = opened
        opened.present()
    }

    // MARK: Quitting

    private func askToQuit() {
        Task {
            if let question = model.quitQuestion {
                guard await window.confirm(question.title, question.message, keep: question.keep, proceed: question.quit) else { return }
            }
            quit()
        }
    }

    /// Stops conversions and every other program the app started, then closes.
    func quit() {
        guard !isQuitting else { return }
        isQuitting = true
        window.visible = false // At once, which also stops a playing sample.
        Task {
            await model.shutdown()
            logs?.destroy()
            window.destroy()
            app.quit()
        }
    }
}

extension GtkWindow {
    /// Asks before something that can't be undone. Escape keeps things as they are.
    func confirm(_ title: String, _ message: String, keep: String, proceed: String) async -> Bool {
        let dialog = AlertDialog(heading: title, body: message)
        dialog.addResponse("keep", label: keep)
        dialog.addResponse("proceed", label: proceed, appearance: .destructive)
        dialog.defaultResponse = "keep"
        dialog.closeResponse = "keep"
        return await dialog.choose(parent: self) == "proceed"
    }
}
