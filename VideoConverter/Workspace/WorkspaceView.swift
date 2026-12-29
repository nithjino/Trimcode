import ConversionCore
import ConversionRuntime
import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceView: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hiddenInspectorSourceID: String?

    var body: some View {
        let workspace = model.workspace
        let sourceID = inspectorSourceID
        let inspector = sourceID.map { sourceID in
            Binding(
                get: { hiddenInspectorSourceID != sourceID },
                set: { isPresented in
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
                        hiddenInspectorSourceID = isPresented ? nil : sourceID
                    }
                }
            )
        }
        // M0 finding: `.safeAreaInset` on the split view did not inset the detail column, so the
        // activity bar is stacked below it instead.
        VStack(spacing: 0) {
            NavigationSplitView {
                SidebarView(model: model)
                    .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 300)
            } detail: {
                WorkspaceDetail(model: model, inspectorSourceID: sourceID, showsInspector: inspector?.wrappedValue == true)
            }
            ActivityBar(model: model)
        }
        .toolbar { WorkspaceToolbar(model: model, inspector: inspector) }
        .focusedSceneValue(\.inspectorPresentation, inspector)
        .fileImporter(isPresented: Bindable(workspace).isImporting, allowedContentTypes: [.movie, .item],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { workspace.add(urls) }
        }
        .frame(minWidth: 1000, minHeight: 680)
        .navigationTitle(workspace.selectedSource?.fileName ?? "Trimcode")
        .onAppear {
            model.openWorkspace = { openWindow(id: "workspace") }
            workspace.undoManager = undoManager
        }
        .onChange(of: undoManager) { workspace.undoManager = undoManager }
        .onChange(of: workspace.selection) { hiddenInspectorSourceID = nil }
    }

    private var inspectorSourceID: String? {
        guard !model.toolsUnavailable, let source = model.workspace.selectedSource, source.asset != nil else { return nil }
        return source.id
    }
}

struct WorkspaceToolbar: ToolbarContent {
    let model: AppModel
    let inspector: Binding<Bool>?

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button { model.workspace.isImporting = true } label: {
                Label("Add Videos…", systemImage: "plus")
            }
            .help("Add videos to convert")
            .accessibilityIdentifier("addVideosButton")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { model.convertSelection() } label: {
                Label(model.primaryActionTitle, systemImage: model.startsImmediately ? "arrow.right.circle" : "text.badge.plus")
            }
            .help(model.primaryActionHelp)
            .disabled(!model.canConvert)
            .accessibilityIdentifier("convertButton")

            Button { model.jobs.setPaused(!model.jobs.paused) } label: {
                Label(model.jobs.paused ? "Resume Queue" : "Pause Queue", systemImage: model.jobs.paused ? "play.circle" : "pause.circle")
            }
            .help(model.jobs.paused ? "Start waiting conversions again" : "Finish the current conversion, then wait")
            .accessibilityIdentifier("pauseQueueButton")

            Button { inspector?.wrappedValue.toggle() } label: {
                Label("Inspector", systemImage: "sidebar.trailing")
            }
            .help("Show or hide the inspector")
            .disabled(inspector == nil)
        }
    }
}

// MARK: Sidebar

struct SidebarView: View {
    let model: AppModel

    var body: some View {
        let workspace = model.workspace
        List(selection: Bindable(workspace).selectedItems) {
            Section("Sources") {
                if workspace.sources.isEmpty {
                    Text("No videos").foregroundStyle(.secondary)
                }
                ForEach(workspace.sources) { source in
                    SourceRow(source: source)
                        .tag(WorkspaceStore.Selection.source(source.id))
                        .accessibilityIdentifier("sourceRow")
                }
            }
            QueueSection(model: model)
            if !model.jobs.history.isEmpty {
                Section("History") {
                    ForEach(model.jobs.history) { job in
                        JobRow(job: job, status: nil)
                            .tag(WorkspaceStore.Selection.job(job.id))
                            .accessibilityIdentifier("historyRow")
                    }
                }
            }
        }
        .listStyle(.sidebar)
        // The menu acts on the selected rows when the clicked row is one of them, as in Finder.
        .contextMenu(forSelectionType: WorkspaceStore.Selection.self) { items in menu(for: items) }
        // Delete removes the selected sources and finished jobs from the list; files are never touched.
        // A waiting job is canceled first, and a running one must be canceled explicitly.
        .onDeleteCommand {
            for item in workspace.selectedItems {
                switch item {
                case .source(let id): workspace.remove(id)
                case .job(let id):
                    guard let job = model.jobs.job(id), !job.isRunning else { continue }
                    if job.isQueued { model.jobs.cancel(id) } else { model.jobs.remove(id) }
                case .recovery: break
                }
            }
        }
    }

    @ViewBuilder
    private func menu(for items: Set<WorkspaceStore.Selection>) -> some View {
        if items.count == 1, let item = items.first {
            switch item {
            case .source(let id):
                Button("Copy Settings") { model.workspace.copySettings(id) }
                    .disabled(model.workspace.source(id)?.asset == nil)
                Button("Paste Settings") { model.workspace.pasteSettings(onto: [id]) }
                    .disabled(model.workspace.copiedSettings == nil || model.workspace.source(id)?.asset == nil)
                Divider()
                Button("Remove from List") { model.workspace.remove(id) }
            case .job(let id):
                if let job = model.jobs.job(id) {
                    JobContextMenu(model: model, job: job)
                    if job.isFinished {
                        Divider()
                        Button("Clear History") { model.jobs.clearHistory() }
                            .disabled(!model.jobs.jobs.contains(where: \.isClearable))
                    }
                }
            case .recovery:
                EmptyView()
            }
        } else {
            // Sources, and jobs that are neither waiting nor running (the single-row menu's rule).
            let removable = items.filter { item in
                switch item {
                case .source: true
                case .job(let id): model.jobs.job(id).map { !$0.isRunning && !$0.isQueued } ?? false
                case .recovery: false
                }
            }
            if items == model.workspace.selectedItems {
                if model.canConvert {
                    Button(model.primaryActionTitle) { model.convertSelection() }
                }
                if model.workspace.copiedSettings != nil {
                    Button("Paste Settings") { model.workspace.pasteSettings(onto: model.workspace.selectedSources.map(\.id)) }
                }
                if model.workspace.selectedJoin != nil {
                    Button("Join \(items.count) Videos") { model.workspace.joinSelected() }
                }
                Divider()
            }
            if !removable.isEmpty {
                Button(removable.count == 1 ? "Remove from List" : "Remove \(removable.count) Items from List") {
                    for item in removable {
                        switch item {
                        case .source(let id): model.workspace.remove(id)
                        case .job(let id): model.jobs.remove(id)
                        case .recovery: break
                        }
                    }
                }
            }
        }
    }
}

struct SourceRow: View {
    let source: WorkspaceStore.Source

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(source.fileName).lineLimit(2).truncationMode(.middle)
                Group {
                    switch source.state {
                    case .inspecting: Text("Inspecting…")
                    case .ready(let asset): Text(asset.duration.map(Format.duration) ?? "Length unknown")
                    case .failed: Text("Can't be used")
                    }
                }
                .secondaryNote()
            }
        } icon: {
            switch source.state {
            case .inspecting: ProgressView().controlSize(.small)
            case .ready: Image(systemName: "film")
            case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
        .help(source.fileName)
        .accessibilityElement(children: .combine)
    }
}

/// Waiting, running, and interrupted jobs in queue order. Waiting jobs can be dragged into a new
/// order (or moved with the context menu's Move Up / Move Down).
struct QueueSection: View {
    let model: AppModel

    var body: some View {
        let jobs = model.jobs
        Section {
            if !jobs.recoveryNotes.isEmpty {
                Label("After Restart", systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                    .foregroundStyle(.orange)
                    .tag(WorkspaceStore.Selection.recovery)
                    .accessibilityIdentifier("recoveryRow")
            }
            if jobs.unfinished.isEmpty {
                Text("No conversions waiting").foregroundStyle(.secondary)
            }
            ForEach(jobs.unfinished.filter(\.isRunning)) { row($0) }
            ForEach(jobs.queued) { row($0) }
                .onMove { jobs.moveQueued(from: $0, to: $1) }
            ForEach(jobs.unfinished.filter(\.isInterrupted)) { row($0) }
        } header: {
            // Pause/Resume is a toolbar button and a Video menu command: a button inside a sidebar
            // section header is merged into the header text and can't be pressed with VoiceOver.
            Text(jobs.unfinished.isEmpty ? "Queue" : "Queue · \(jobs.unfinished.count)\(jobs.paused ? " · paused" : "")")
        }
    }

    private func row(_ job: QueueJob) -> some View {
        JobRow(job: job, status: model.jobs.progress[job.id])
            .tag(WorkspaceStore.Selection.job(job.id))
            .accessibilityIdentifier("queueRow")
    }
}

// MARK: Detail

struct DetailView: View {
    let model: AppModel
    @State private var isTargeted = false

    var body: some View {
        let workspace = model.workspace
        Group {
            if model.toolsUnavailable {
                ToolSetupView(model: model)
            } else if workspace.selectedSources.count > 1 {
                BatchView(model: model)
            } else if workspace.selectedItems.count > 1 {
                ContentUnavailableView("\(workspace.selectedItems.count) Items Selected", systemImage: "square.stack",
                                       description: Text("Press Delete or Control-click to remove them from the list. Files on disk are not changed."))
            } else if case .job(let id)? = workspace.selection, let job = model.jobs.job(id) {
                JobDetailView(model: model, job: job)
            } else if workspace.selection == .recovery, !model.jobs.recoveryNotes.isEmpty {
                RecoveryNotesView(model: model)
            } else if let source = workspace.selectedSource {
                switch source.state {
                case .inspecting:
                    ProgressView("Inspecting “\(source.fileName)”…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .failed(let message):
                    ContentUnavailableView {
                        Label("“\(source.fileName)” can't be converted.", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("Choose Another File…") { workspace.isImporting = true }
                        Button("Remove from List") { workspace.remove(source.id) }
                    }
                case .ready(let asset):
                    SourceDetailView(model: model, sourceID: source.id, asset: asset, url: source.url)
                        .id(source.id)
                }
            } else if case .checking = model.toolState, workspace.sources.isEmpty {
                ProgressView("Checking for FFmpeg and FFprobe…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("Drop videos here or choose Add Videos.", systemImage: "film.stack")
                } description: {
                    Text("Trimcode inspects each video before you choose a format.")
                } actions: {
                    Button("Add Videos…") { workspace.isImporting = true }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(isTargeted ? Color.accentColor : .clear, style: StrokeStyle(lineWidth: 2, dash: [6]))
                .padding(12)
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            workspace.add(files)
            return !files.isEmpty
        } isTargeted: { isTargeted = $0 }
    }
}

extension View {
    /// Small secondary text under a control; `wraps` lets it grow to several lines in a form.
    @ViewBuilder
    func secondaryNote(wraps: Bool = false) -> some View {
        if wraps {
            font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            font(.caption).foregroundStyle(.secondary)
        }
    }

    /// A message drawn over the black preview area.
    func previewBanner(_ alignment: Alignment, padding: CGFloat = 8) -> some View {
        foregroundStyle(.white).padding(padding)
            .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment).padding(10)
    }
}

enum Format {
    /// A language code as the person's locale names it (the code itself when it has no name).
    static func language(_ code: String) -> String {
        Locale.current.localizedString(forLanguageCode: code) ?? code
    }

    static func duration(_ time: MediaTime) -> String {
        let total = Int(time.seconds.rounded(.down))
        let (hours, minutes, seconds) = (total / 3600, total / 60 % 60, total % 60)
        let fraction = Int(((time.seconds - Double(total)) * 10).rounded(.down))
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
                         : String(format: "%d:%02d.%d", minutes, seconds, fraction)
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    /// FFprobe lists every name a demuxer handles ("mov,mp4,m4a,…"); prefer the one matching
    /// the file's extension so an .mp4 is not described as MOV.
    static func container(_ asset: MediaAsset) -> String {
        let names = asset.container.formatNames
        let ext = (asset.source.fileName as NSString).pathExtension.lowercased()
        let name = names.first(where: { $0 == ext }) ?? (ext == "mkv" && names.contains("matroska") ? "matroska" : names.first)
        switch name {
        case "matroska": return "Matroska (MKV)"
        case "mov": return "QuickTime (MOV)"
        case let name?: return name.uppercased()
        case nil: return "Unknown"
        }
    }

    /// A source codec's name: `CodecID.displayName`, plus source-only codecs, and plain "PCM"
    /// for every PCM variant (the File Info pane lists the bit depth separately).
    static func codec(_ name: String?) -> String {
        let sourceOnly = ["mpeg4": "MPEG-4", "mpeg2video": "MPEG-2", "mp3": "MP3", "ac3": "AC-3", "eac3": "E-AC-3", "ffv1": "FFV1"]
        guard let name else { return "Unknown codec" }
        if name.hasPrefix("pcm_") { return "PCM" }
        return sourceOnly[name] ?? CodecID(rawValue: name).displayName
    }

    static func channels(_ count: Int?) -> String {
        switch count {
        case 1?: "Mono"
        case 2?: "Stereo"
        case let count?: "\(count) channels"
        case nil: "Unknown channels"
        }
    }
}
