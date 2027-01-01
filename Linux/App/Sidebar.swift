import Adwaita
import ConversionCore
import ConversionRuntime

/// Videos, waiting and running conversions, and finished ones.
@MainActor
struct Sidebar {
    let model: AppModel
    /// In a narrow window the list and the details are separate pages.
    let opensDetail: @MainActor () -> Void

    private enum Section: Int { case sources, queue, history }

    private enum Entry: Hashable {
        case item(WorkspaceStore.Selection, Section)
        case empty(Section)

        var section: Section { switch self { case .item(_, let section), .empty(let section): section } }
        var selection: WorkspaceStore.Selection? { if case .item(let item, _) = self { item } else { nil } }
    }

    private var entries: [Entry] {
        let workspace = model.workspace, jobs = model.jobs
        func section(_ section: Section, _ items: [WorkspaceStore.Selection]) -> [Entry] {
            items.isEmpty ? [.empty(section)] : items.map { .item($0, section) }
        }
        let waiting = jobs.unfinished.filter(\.isRunning) + jobs.queued + jobs.unfinished.filter(\.isInterrupted)
        return section(.sources, workspace.sources.map { .source($0.id) })
            + (jobs.recoveryNotes.isEmpty ? [] : [.item(.recovery, .queue)])
            + (waiting.isEmpty && !jobs.recoveryNotes.isEmpty ? [] : section(.queue, waiting.map { .job($0.id) }))
            + jobs.history.map { .item(.job($0.id), .history) }
    }

    func view() -> Widget {
        let model = model, workspace = model.workspace, opensDetail = opensDetail
        let list = ListBox().cssClass(.navigationSidebar), echo = Echo()
        list.selectionMode = GTK_SELECTION_MULTIPLE
        list.activateOnSingleClick = false // Ctrl and Shift then choose several rows.
        list.setAccessibleLabel("Videos and conversions")
        var shown: [Entry] = []
        list.setHeaderFunc { row, before in
            guard shown.indices.contains(row.index) else { return }
            let section = shown[row.index].section
            let isFirst = before.map { !shown.indices.contains($0.index) || shown[$0.index].section != section } ?? true
            if isFirst, row.header == nil { row.header = header(section) } else if !isFirst { row.header = nil }
        }
        list.following { list in
            let entries = entries, selected = workspace.selectedItems
            echo.show {
                if entries != shown {
                    // Only the rows that changed, so the focused one stays focused.
                    let changes = entries.difference(from: shown)
                    shown = entries
                    for change in changes {
                        switch change {
                        case .remove(let index, _, _): list.rowAt(index).map(list.remove)
                        case .insert(let index, let entry, _): list.insert(row(entry), position: index)
                        }
                    }
                    list.invalidateHeaders()
                }
                for (index, entry) in entries.enumerated() {
                    guard let item = entry.selection, let row = list.rowAt(index), row.isSelected != selected.contains(item) else { continue }
                    if selected.contains(item) { gtk_list_box_select_row(list.opaquePointer, row.castedPointer()) }
                    else { gtk_list_box_unselect_row(list.opaquePointer, row.castedPointer()) }
                }
            }
        }
        let selection: @MainActor (ListBox) -> Set<WorkspaceStore.Selection> = { list in
            Set(shown.enumerated().compactMap { index, entry in list.rowAt(index)?.isSelected == true ? entry.selection : nil })
        }
        SignalHelper.connect(list, signal: .custom("selected-rows-changed")) { [weak list] in
            guard !echo.isShowing, let list else { return }
            let items = selection(list)
            if items != workspace.selectedItems { workspace.selectedItems = items }
        }
        list.onRowActivated { _ in opensDetail() }

        let click = GestureClick()
        click.onReleased { _, _, _ in opensDetail() }
        list.addController(click)

        // The menu acts on all selected rows when the clicked row is one of them.
        let menu: @MainActor (ListBox, Int, Int, Int) -> Void = { list, index, x, y in
            guard shown.indices.contains(index), let item = shown[index].selection else { return }
            let items = workspace.selectedItems.contains(item) ? workspace.selectedItems : [item]
            list.showMenu(sections(items), x: x, y: y)
        }
        let secondary = GestureClick()
        secondary.button = 3
        secondary.onPressed { [weak list] _, x, y in
            guard let list, let row = gtk_list_box_get_row_at_y(list.opaquePointer, Int32(y)) else { return }
            menu(list, Int(gtk_list_box_row_get_index(row)), Int(x), Int(y))
        }
        list.addController(secondary)

        let keys = EventControllerKey()
        keys.onKeyPressed { [weak list] event in
            guard let list else { return false }
            if event.isKey(.delete) || event.keyval == UInt32(GDK_KEY_KP_Delete) {
                removeSelected()
                return true
            }
            let isMenu = event.keyval == UInt32(GDK_KEY_Menu) || (event.keyval == UInt32(GDK_KEY_F10) && event.held.shift)
            guard isMenu, let index = shown.indices.first(where: { list.rowAt($0)?.hasFocus == true }), let row = list.rowAt(index) else { return false }
            var bounds = graphene_rect_t()
            guard gtk_widget_compute_bounds(row.widgetPointer, list.widgetPointer, &bounds) != 0 else { return false }
            menu(list, index, 24, Int(bounds.origin.y + bounds.size.height / 2))
            return true
        }
        list.addController(keys)

        let scroll = ScrolledWindow(child: list)
        scroll.setPolicy(horizontal: GTK_POLICY_NEVER, vertical: GTK_POLICY_AUTOMATIC)
        return scroll
    }

    // MARK: Rows

    private func header(_ section: Section) -> Widget {
        let jobs = model.jobs
        let label = Label("").cssClass(.heading).halign(.start).margins(6)
        label.following {
            $0.text = switch section {
            case .sources: "Sources"
            case .queue: jobs.unfinished.isEmpty ? "Queue" : "Queue · \(jobs.unfinished.count)\(jobs.paused ? " · paused" : "")"
            case .history: "History"
            }
        }
        return label
    }

    private func row(_ entry: Entry) -> ListBoxRow {
        let row = ListBoxRow(), model = model
        switch entry {
        case .empty(let section):
            row.child = Row.caption(section == .sources ? "No videos" : "No conversions waiting").margins(6)
            row.selectable = false
            row.activatable = false
            row.isFocusable = false
        case .item(.recovery, _):
            row.child = line(in: row, icon: { ("dialog-warning-symbolic", .warning) }, title: { "After Restart" }, caption: { "What was found" })
        case .item(.source(let id), _):
            var last = ""
            row.child = line(in: row, icon: {
                switch model.workspace.source(id)?.state {
                case .failed: ("dialog-warning-symbolic", .warning)
                default: ("video-x-generic-symbolic", nil)
                }
            }, title: {
                last = model.workspace.source(id)?.fileName ?? last
                return last
            }, caption: {
                switch model.workspace.source(id)?.state {
                case .inspecting: "Inspecting…"
                case .ready(let asset): asset.duration.map(Format.duration) ?? "Length unknown"
                case .failed: "Can't be used"
                case nil: ""
                }
            })
        case .item(.job(let id), _):
            guard var last = model.jobs.job(id) else { break }
            let job: @MainActor () -> QueueJob = {
                last = model.jobs.job(id) ?? last
                return last
            }
            row.child = line(in: row, icon: { JobSummary.icon(job()) }, title: { job().plan.outputFileName },
                             caption: { JobSummary.short(job(), status: model.jobs.progress[id]) })
        }
        return row
    }

    private func line(in row: ListBoxRow, icon: @escaping @MainActor () -> (String, CSSClass?), title: @escaping @MainActor () -> String,
                      caption: @escaping @MainActor () -> String) -> Widget {
        row.following {
            $0.setAccessibleLabel(title())
            $0.setAccessibleDescription(caption())
        }
        let image = Image(iconName: "")
        image.following { image in
            let (name, style) = icon()
            image.iconName = name
            for old in [CSSClass.success, .warning, .error, .dimLabel] { image.removeCSSClass(old) }
            if let style { image.addCSSClass(style) }
        }
        let name = Label("").halign(.start)
        name.ellipsize = PANGO_ELLIPSIZE_MIDDLE
        name.xalign = 0
        name.following {
            let title = title()
            $0.text = title
            $0.tooltipText = title
        }
        let status = Label("").halign(.start).cssClass(.caption).cssClass(.dimLabel).cssClass(.numeric)
        status.ellipsize = PANGO_ELLIPSIZE_END
        status.following { $0.text = caption() }
        let text = Box(spacing: 2).hexpand()
        text.append(name)
        text.append(status)
        let box = Box(orientation: GTK_ORIENTATION_HORIZONTAL, spacing: 10).margins(4)
        box.append(image)
        box.append(text)
        return box
    }

    // MARK: Commands

    /// Takes sources and finished jobs off the list; files are never touched. A waiting job is
    /// canceled first, and a running one must be canceled explicitly.
    private func removeSelected() {
        let jobs = model.jobs
        for item in model.workspace.selectedItems {
            switch item {
            case .source(let id): model.workspace.remove(id)
            case .job(let id):
                guard let job = jobs.job(id), !job.isRunning else { continue }
                if job.isQueued { jobs.cancel(id) } else { jobs.remove(id) }
            case .recovery: break
            }
        }
    }

    private func sections(_ items: Set<WorkspaceStore.Selection>) -> [[MenuItem]] {
        let model = model, workspace = model.workspace, jobs = model.jobs
        if items.count == 1, let item = items.first {
            switch item {
            case .source(let id):
                let isReady = workspace.source(id)?.asset != nil
                return [[MenuItem(label: "Copy Settings", enabled: isReady) { workspace.copySettings(id) },
                         MenuItem(label: "Paste Settings", enabled: isReady && workspace.copiedSettings != nil) { workspace.pasteSettings(onto: [id]) }],
                        [MenuItem(label: "Remove from List") { workspace.remove(id) }]]
            case .job(let id):
                guard let job = jobs.job(id) else { return [] }
                return JobPage.menu(model, job) + (job.isFinished
                    ? [[MenuItem(label: "Clear History", enabled: jobs.jobs.contains(where: \.isClearable)) { jobs.clearHistory() }]] : [])
            case .recovery: return []
            }
        }
        // Sources, and jobs that are neither waiting nor running.
        let removable = items.filter { item in
            switch item {
            case .source: true
            case .job(let id): jobs.job(id).map { !$0.isRunning && !$0.isQueued } ?? false
            case .recovery: false
            }
        }
        var selection: [MenuItem] = []
        if model.canConvert { selection.append(MenuItem(label: model.primaryActionTitle) { model.convertSelection() }) }
        if workspace.copiedSettings != nil {
            selection.append(MenuItem(label: "Paste Settings") { workspace.pasteSettings(onto: workspace.selectedSources.map(\.id)) })
        }
        if workspace.selectedJoin != nil { selection.append(MenuItem(label: "Join \(items.count) Videos") { workspace.joinSelected() }) }
        return [selection, removable.isEmpty ? [] : [
            MenuItem(label: removable.count == 1 ? "Remove from List" : "Remove \(removable.count) Items from List") {
                for item in removable {
                    switch item {
                    case .source(let id): workspace.remove(id)
                    case .job(let id): jobs.remove(id)
                    case .recovery: break
                    }
                }
            },
        ]]
    }
}
