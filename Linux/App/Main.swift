import Adwaita
import Dispatch
import Foundation

@main
@MainActor
enum TrimcodeApp {
    static func main() {
        // /tmp is kept in memory on Fedora, and samples and the speech model can take gigabytes.
        setenv("TMPDIR", "/var/tmp", 0)
        let arguments = CommandLine.arguments
        let options = LaunchOptions.parse(arguments)
        // Verification launches use their own folders, so they may run beside the person's app.
        let app = Application(id: AppIdentity.identifier, flags: options.supportDirectory == nil ? .handlesOpen : [.handlesOpen, .nonUnique])
        var window: MainWindow?
        let open: @MainActor () -> MainWindow = {
            if let window { return window }
            let opened = MainWindow(app: app, model: AppModel(options: options))
            window = opened
            return opened
        }
        app.onStartup { CSSProvider.loadGlobal(styles) }
        app.onActivate { open().present() }
        // Open With in Files, and videos named on the command line.
        app.onOpen { urls, _ in
            let window = open()
            window.model.workspace.add(urls)
            window.present()
        }
        app.onShutdown { window = nil }
        // Logging out and Ctrl+C end the app this way: stop FFmpeg first.
        let signals = [SIGTERM, SIGINT].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { if let window { window.quit() } else { app.quit() } } }
            source.resume()
            return source
        }
        let status = app.run(arguments: withoutLaunchOptions(arguments))
        signals.forEach { $0.cancel() }
        exit(Int32(status))
    }

    /// Pictures are judged on black in light and dark style alike.
    static let styles = """
        .preview-area { background: black; border-radius: 8px; }
        .timeline-strip { background: #262626; border-radius: 4px; }
        .timeline-waveform { background: alpha(black, 0.45); }
        .osd { padding: 6px 10px; border-radius: 6px; }
        """

    /// GTK refuses options it doesn't know.
    private static func withoutLaunchOptions(_ arguments: [String]) -> [String] {
        var kept: [String] = [], index = 0
        while index < arguments.count {
            if arguments[index].hasPrefix("-VC") { index += 2 } else {
                kept.append(arguments[index])
                index += 1
            }
        }
        return kept
    }
}
