import ConversionCore
import ConversionRuntime
import SwiftUI

struct SettingsView: View {
    let model: AppModel

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") {
                GeneralSettingsView(model: model)
            }
            Tab("Tools", systemImage: "wrench.and.screwdriver") {
                ToolsSettingsView(model: model)
            }
            Tab("Subtitles", systemImage: "captions.bubble") {
                SubtitleSettingsView(model: model)
            }
            Tab("Storage", systemImage: "internaldrive") {
                StorageSettingsView(model: model)
            }
        }
        .frame(width: 600, height: 560)
    }
}

/// Settings › General (specification section 4.5): default preset, default destination,
/// completion sound (off by default), and the person's own presets.
struct GeneralSettingsView: View {
    @Bindable var model: AppModel
    @State private var confirmingEstimate = false

    var body: some View {
        let preferences = model.preferences
        Form {
            Section {
                Picker("Default preset", selection: Binding(
                    get: { preferences.defaultPresetID },
                    set: { preferences.defaultPresetID = $0; model.applyPreferences() }
                )) {
                    ForEach(model.allPresets) { preset in
                        Text(model.menuTitle(preset)).tag(preset.id).disabled(model.unavailableReason(preset) != nil)
                    }
                }
                .accessibilityIdentifier("defaultPresetPicker")
                Picker("Save converted videos", selection: Binding(
                    get: { preferences.destinationFolder == nil ? 0 : 1 },
                    set: { choice in
                        if choice == 0 {
                            preferences.destination = .besideSource
                        } else if let folder = DestinationPanel.choose(startingAt: preferences.destinationFolder) {
                            preferences.destination = .folder(folder)
                        }
                        model.applyPreferences()
                    }
                )) {
                    Text("Next to the original video").tag(0)
                    Text(preferences.destinationFolder.map { "In “\(($0 as NSString).lastPathComponent)”" } ?? "In a folder you choose…").tag(1)
                }
                if let folder = preferences.destinationFolder {
                    LabeledContent("Folder") {
                        HStack {
                            Text((folder as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                            Button("Choose…") {
                                if let chosen = DestinationPanel.choose(startingAt: folder) {
                                    preferences.destination = .folder(chosen)
                                    model.applyPreferences()
                                }
                            }
                        }
                    }
                }
                Toggle("Play a sound when a conversion finishes", isOn: Bindable(preferences).playsCompletionSound)
                Toggle("Notify when a conversion ends in the background", isOn: Bindable(preferences).notifiesInBackground)
                Toggle("Convert at lower priority", isOn: Bindable(preferences).lowPriorityConversions)
                    .help("Keeps your Mac responsive while converting. Conversions may take a little longer. Applies to conversions that start from now on.")
                Stepper(value: Bindable(preferences).concurrentConversions, in: 1...AppPreferences.maximumConcurrentConversions) {
                    LabeledContent("Conversions at once", value: "\(preferences.concurrentConversions)")
                }
                .disabled(AppPreferences.maximumConcurrentConversions == 1)
                .help("Runs up to this many conversions side by side. Each conversion already uses several cores, so more at once mostly helps short, audio-only, or hardware-encoded conversions. This Mac allows up to \(AppPreferences.maximumConcurrentConversions): half its performance cores and one per 4 GB of memory, at most 4.")
                .accessibilityIdentifier("concurrentConversionsStepper")
                .onChange(of: preferences.concurrentConversions) { model.jobs.setMaximumRunning(preferences.concurrentConversions) }
            } header: {
                Text("New Conversions")
            } footer: {
                Text("Applies to videos you add from now on. Videos already in the list keep their settings.")
            }
            Section {
                LabeledContent("Most inputs per timeline") {
                    HStack(spacing: 4) {
                        IntegerField(label: "Most inputs per timeline", identifier: "timelineInputLimitField",
                                     value: preferences.maximumTimelineInputs, width: 60) { preferences.maximumTimelineInputs = $0 }
                        Stepper("Most inputs per timeline", value: Bindable(preferences).maximumTimelineInputs,
                                in: EditCompiler.timelineInputRange, step: 8)
                            .labelsHidden()
                        Button("Default") { preferences.maximumTimelineInputs = EditCompiler.defaultMaximumTimelineInputs }
                            .disabled(preferences.maximumTimelineInputs == EditCompiler.defaultMaximumTimelineInputs)
                            .accessibilityLabel("Reset most inputs per timeline to \(EditCompiler.defaultMaximumTimelineInputs)")
                    }
                }
            } header: {
                Text("Timeline Limits")
            } footer: {
                Text("Each segment read (after Loop Video to Audio repeats), the replacement audio, and each caption or image is one FFmpeg input; FFmpeg opens them all at once. Higher limits allow longer loops but use more memory. Default \(EditCompiler.defaultMaximumTimelineInputs), allowed \(EditCompiler.timelineInputRange.lowerBound)–\(EditCompiler.timelineInputRange.upperBound). Waiting conversions keep the limit they were planned with.")
            }
            Section {
                Toggle("Estimate output file size", isOn: Binding(
                    get: { preferences.estimatesOutputSize },
                    set: { on in if on { confirmingEstimate = true } else { preferences.estimatesOutputSize = false } }
                ))
                .accessibilityIdentifier("estimateOutputSizeToggle")
            } header: {
                Text("Size Estimate")
            } footer: {
                Text("Shows an estimated file size under Output Size in the inspector, from short test encodes of the video.")
            }
            .alert("Estimate output file size?", isPresented: $confirmingEstimate) {
                Button("Turn On") { preferences.estimatesOutputSize = true }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("To guess the size, the app encodes a few short samples of the video each time you change its settings. This can use a lot of CPU, and the estimate is only a guess: the final file can be noticeably larger or smaller.")
            }
            Section("Your Presets") {
                if model.customPresets.isEmpty {
                    Text("None yet. Choose Save as Preset… in the inspector to save a video's format settings.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.customPresets) { preset in
                    LabeledContent {
                        Button("Delete") { model.deleteCustomPreset(preset.id) }
                            .accessibilityLabel("Delete \(preset.name)")
                    } label: {
                        Text(preset.name)
                        Text(preset.summary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Settings › Storage (specification section 4.5): preview cache usage and Clear Preview Cache.
/// The still and sample that may be on screen are kept.
struct StorageSettingsView: View {
    let model: AppModel
    @State private var usage: Int64?
    @State private var cleared: Int64?

    var body: some View {
        Form {
            Section {
                LabeledContent("Preview cache", value: usage.map { "\(Format.bytes($0)) of \(Format.bytes(PreviewService.defaultLimitBytes))" } ?? "…")
                    .accessibilityIdentifier("previewCacheUsage")
                HStack {
                    Button("Clear Preview Cache") {
                        Task {
                            cleared = await model.previews.clear()
                            usage = await model.previews.usage()
                        }
                    }
                    .disabled(usage == 0)
                    if let cleared {
                        Text("Freed \(Format.bytes(cleared)).").foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("Still frames and short samples made for previews. The oldest are removed automatically when the cache is full. The preview currently shown is kept.")
            }
            Section {
                LabeledContent("Location") {
                    Text((model.previews.directory.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .task { usage = await model.previews.usage() }
    }
}

/// Settings › Tools (specification section 4.5): discovered paths, versions, pairing,
/// capability summary, Locate…, Check Again, and a return to automatic discovery.
struct ToolsSettingsView: View {
    let model: AppModel

    var body: some View {
        Form {
            if let snapshot = model.toolState.snapshot {
                ForEach(ToolKind.allCases, id: \.self) { kind in
                    toolSection(kind, status: snapshot.discovery.status(for: kind))
                }
                installationSection(snapshot)
                capabilitiesSection(snapshot)
            } else {
                ProgressView("Checking for FFmpeg and FFprobe…")
            }

            Section {
                HStack {
                    Button("Locate…") { ToolLocatorPanel.locate(model: model) }
                    Button("Check Again") { Task { await model.checkTools() } }
                    Spacer()
                    Button("Use Automatic Discovery") { Task { await model.select(nil) } }
                        .disabled(model.explicitSelection == nil)
                }
            } footer: {
                Text("Trimcode uses FFmpeg and FFprobe that you install and maintain. It never downloads, installs, or modifies them.")
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func toolSection(_ kind: ToolKind, status: ToolStatus) -> some View {
        Section(kind.displayName) {
            switch status {
            case .ready(let tool):
                LabeledContent("Location", value: tool.path)
                    .textSelection(.enabled)
                if tool.resolvedPath != tool.path {
                    LabeledContent("Resolves to", value: tool.resolvedPath)
                        .textSelection(.enabled)
                }
                LabeledContent("Version") {
                    switch tool.versionSupport {
                    case .tested:
                        Text(tool.version.versionText)
                    case .untested(let reason):
                        Label("\(tool.version.versionText) · untested", systemImage: "exclamationmark.triangle")
                            .help(reason)
                    }
                }
            case .problem(let problem):
                if let path = problem.path {
                    LabeledContent("Location", value: path)
                }
                Label(problem.summary, systemImage: "xmark.circle")
                Text(problem.recovery).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func installationSection(_ snapshot: ToolchainSnapshot) -> some View {
        Section("Installation") {
            LabeledContent("Source", value: snapshot.discovery.usedExplicitSelection ? "Chosen by you" : "Found automatically")
            LabeledContent("Pairing", value: pairingDescription(snapshot.discovery.pairing))
            if let probe = model.feasibility?.probe {
                LabeledContent("Test inspection", value: probe.succeeded ? "Succeeded" : "Failed")
            }
            if let issue = model.configurationIssue {
                Label(issueDescription(issue), systemImage: "exclamationmark.triangle")
            }
        }
    }

    @ViewBuilder
    private func capabilitiesSection(_ snapshot: ToolchainSnapshot) -> some View {
        switch snapshot.capabilities {
        case .available(let set)?:
            Section {
                LabeledContent("Listed components",
                               value: "\(set.encoders.count) encoders · \(set.muxers.count) formats · \(set.filters.count) filters")
                DisclosureGroup("Encoders used by Trimcode presets") {
                    ForEach(CuratedCapabilities.encoders, id: \.self) { name in
                        CapabilityRow(name: name, listed: set.listsEncoder(name))
                    }
                }
                DisclosureGroup("Filters used for editing") {
                    ForEach(CuratedCapabilities.filters, id: \.self) { name in
                        CapabilityRow(name: name, listed: set.listsFilter(name))
                    }
                }
            } header: {
                Text("Capabilities")
            } footer: {
                Text("Listed means this FFmpeg build includes the component. Each preset still checks that its conversion works before it is offered.")
            }
        case .unavailable(let reason)?:
            Section("Capabilities") {
                Label("The list of components could not be read.", systemImage: "exclamationmark.triangle")
                Text("Ordinary conversion stays available. Features that need a specific component will explain what is missing.")
                    .foregroundStyle(.secondary)
                Text(reason).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
        case nil:
            EmptyView()
        }
    }

    private func pairingDescription(_ pairing: ToolPairing) -> String {
        switch pairing {
        case .sibling: "Found together"
        case .split: "Found in different folders"
        case .explicit: "Chosen by you"
        case .incomplete: "Incomplete"
        }
    }

    private func issueDescription(_ issue: ToolConfigurationStore.LoadIssue) -> String {
        switch issue {
        case .unreadable: "Your saved tool choice could not be read, so tools were found automatically."
        case .unsupportedSchema: "Your saved tool choice came from a newer version of Trimcode, so tools were found automatically."
        }
    }
}

struct CapabilityRow: View {
    let name: String
    let listed: Bool

    var body: some View {
        LabeledContent(name) {
            Label(listed ? "Listed" : "Not in this build", systemImage: listed ? "checkmark.circle" : "minus.circle")
                .foregroundStyle(listed ? .primary : .secondary)
        }
        .font(.callout.monospaced())
    }
}
