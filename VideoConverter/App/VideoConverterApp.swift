import AppKit
import ConversionRuntime
import SwiftUI
import UserNotifications
import VideoToolbox

@main
struct VideoConverterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        let model = appDelegate.model
        Window("Trimcode", id: "workspace") {
            WorkspaceView(model: model)
                .task {
                    await model.jobs.start(maximumRunning: model.preferences.concurrentConversions) // Saved queue and recovery first: local files only.
                    guard model.toolState.snapshot == nil else { return } // The window was reopened: launch work is done.
                    await model.checkTools()
                    model.workspace.add(model.options.importPaths.map { URL(filePath: $0) })
                    await EvidenceWriter.writeRequestedEvidence(model: model)
                }
        }
        .defaultSize(width: 1320, height: 780)
        .windowResizability(.contentMinSize)
        // D12: the single workspace window always appears at launch; scene restoration is off
        // because a persisted zero-window state stranded the app without a window (M0).
        .defaultLaunchBehavior(.presented)
        .restorationBehavior(.disabled)
        .commands {
            AppCommands(model: model)
            LogCommands()
            SidebarCommands()
            WorkspaceInspectorCommands()
            SaveFrameCommand(model: model)
        }

        // Window › Show Logs opens it; it never opens by itself at launch.
        Window("Logs", id: LogsView.windowID) {
            LogsView(log: model.log)
        }
        .defaultSize(width: 920, height: 600)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved() // Listed once, as Show Logs.

        Settings {
            SettingsView(model: model)
        }
    }
}

/// Owns the composition root and app-lifetime behavior (specification section 4.3):
/// closing the window never kills a conversion, quitting asks first, and the Dock reopens
/// the workspace.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let model = AppModel(options: LaunchOptions.parse(CommandLine.arguments))

    func applicationWillFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        // macOS's VP9 decoder is opt-in; with it AVPlayer plays VP9 MP4s in Source (decision D40).
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
    }

    /// Clicking a finished conversion's notification reveals its file; any other opens the workspace.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let path = response.notification.request.content.userInfo[CompletionNotifier.pathKey] as? String
        await MainActor.run {
            if let path { FinderActions.reveal(path) } else { model.openWorkspace?() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { model.openWorkspace?() }
        return true
    }

    /// Open With in Finder, and files dropped on the Dock icon (D60).
    func application(_ application: NSApplication, open urls: [URL]) {
        model.workspace.add(urls)
        // After this event: when the app is launched by the file, its commands and window come later.
        Task { model.openWorkspace?() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Verification launches quit without this question.
        let edited = model.options.supportDirectory == nil ? model.workspace.unconvertedCount : 0
        let editsNote = "\(edited == 1 ? "One video has" : "\(edited) videos have") edits you haven't converted. Quitting discards them."
        if let active = model.jobs.active {
            let alert = NSAlert()
            let others = model.jobs.running.count - 1
            alert.messageText = others > 0 ? "“\(active.plan.outputFileName)” and \(others) more \(others == 1 ? "conversion are" : "conversions are") still running."
                                            : "“\(active.plan.outputFileName)” is still converting."
            alert.informativeText = "If you quit now, conversions in progress stop and their unfinished files are removed. Your original videos are not affected."
                + (model.jobs.queued.isEmpty ? "" : " Waiting conversions are kept for next time.")
                + (edited == 0 ? "" : " " + editsNote)
            alert.addButton(withTitle: "Keep Converting")
            alert.addButton(withTitle: others > 0 ? "Cancel Conversions and Quit" : "Cancel Conversion and Quit")
            alert.alertStyle = .warning
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        } else if edited > 0 {
            let alert = NSAlert()
            alert.messageText = "Quit without converting your edits?"
            alert.informativeText = editsNote
            alert.addButton(withTitle: "Keep Editing")
            alert.addButton(withTitle: "Quit")
            alert.alertStyle = .warning
            guard alert.runModal() == .alertSecondButtonReturn else {
                model.openWorkspace?()
                return .terminateCancel
            }
        }
        // Both paths drain every owned child (an attempt that started after the check above,
        // previews, probes) so none outlives the app or loses its stop escalation.
        Task { @MainActor in
            await model.shutdown()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct AppCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    /// The confirmation shows in the workspace, which may be closed while conversions run.
    private func requestCancellation(_ jobs: [QueueJob]) {
        model.jobs.requestCancellation(jobs)
        if model.jobs.pendingCancellation != nil { model.openWorkspace?() }
    }

    private func editSelection(_ edit: (String) -> Void) {
        if let source = model.workspace.selectedSource, source.asset != nil { edit(source.id) }
    }

    var body: some Commands {
        // Set here too, so a launch that starts without a window can still open it.
        let _ = model.openWorkspace = { openWindow(id: "workspace") }
        // The workspace can be closed while conversions continue; this brings it back without the
        // Dock (keyboard and VoiceOver users; section 4.3).
        CommandGroup(before: .windowList) {
            Button("Trimcode") { model.openWorkspace?() }
                .keyboardShortcut("0")
            Divider()
        }
        CommandGroup(replacing: .newItem) {
            Button("Add Videos…") {
                model.openWorkspace?() // The open panel belongs to the workspace, which may be closed.
                model.workspace.isImporting = true
            }
                .keyboardShortcut("o")
            Button("Join Selected Videos") { model.workspace.joinSelected() }
                .keyboardShortcut("j")
                .disabled(model.workspace.selectedJoin == nil)
        }
        CommandMenu("Video") {
            Button(model.primaryActionTitle) { model.convertSelection() }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!model.canConvert)
            let running = model.jobs.running
            if running.count > 1 {
                Button("Cancel All Conversions") { requestCancellation(running) }
            } else if let active = running.first {
                Button("Cancel Conversion") { requestCancellation([active]) }
            }
            // Pause stops starting the next conversion; it never suspends the running one.
            Button(model.jobs.paused ? "Resume Queue" : "Pause Queue") { model.jobs.setPaused(!model.jobs.paused) }
            Button("Clear History") { model.jobs.clearHistory() }
                .disabled(!model.jobs.jobs.contains(where: \.isClearable))
            Divider()
            Button("Copy Settings") { editSelection { model.workspace.copySettings($0) } }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(model.workspace.selectedSource?.asset == nil)
            Button("Paste Settings") { model.workspace.pasteSettings(onto: model.workspace.selectedSources.map(\.id)) }
                .keyboardShortcut("v", modifiers: [.command, .option])
                .disabled(model.workspace.copiedSettings == nil || model.workspace.selectedSources.isEmpty)
            Divider()
            // Edits for the selected source (also in the inspector); ⌘Z undoes each.
            let editable = model.workspace.selectedSource?.asset != nil
            Button("Rotate Left") { editSelection { model.workspace.rotate($0, clockwise: false) } }
                .keyboardShortcut("l", modifiers: [.command, .option])
                .disabled(!editable)
            Button("Rotate Right") { editSelection { model.workspace.rotate($0, clockwise: true) } }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(!editable)
            Button("Flip Horizontal") { editSelection { model.workspace.flip($0, horizontal: true) } }
                .disabled(!editable)
            Button("Flip Vertical") { editSelection { model.workspace.flip($0, horizontal: false) } }
                .disabled(!editable)
            Button("Reset All Edits") { editSelection { model.workspace.resetEdits($0) } }
                .disabled(!editable || model.workspace.selectedSource.flatMap { model.workspace.draft(for: $0.id) }?.settings.edits.isEmpty != false)
            Divider()
            Button("Check for FFmpeg Again") { Task { await model.checkTools() } }
        }
    }
}
