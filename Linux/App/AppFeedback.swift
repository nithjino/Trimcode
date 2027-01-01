import Adwaita
import Foundation

/// Sounds, spoken announcements, and notifications. The Mac app has its own version.
@MainActor
enum AppFeedback {
    private static var window: GtkWindow? {
        Application.current.flatMap { gtk_application_get_active_window($0.gtkApplicationPointer) }.map { GtkWindow(borrowing: $0) }
    }

    /// Orca reads it out.
    static func announce(_ message: String) {
        guard let window else { return }
        gtk_accessible_announce(OpaquePointer(window.pointer), message, GTK_ACCESSIBLE_ANNOUNCEMENT_PRIORITY_MEDIUM)
    }

    static func beep() {
        if let display = gdk_display_get_default() { gdk_display_beep(display) }
    }

    /// The system's own sound (freedesktop sound theme), if it has one.
    static func playCompletionSound() {
        let path = "/usr/share/sounds/freedesktop/stereo/complete.oga"
        guard FileManager.default.fileExists(atPath: path) else { return }
        let sound = Adwaita.MediaStream(filename: path)
        sound.play()
        Task { // Keeps the sound alive until it has played.
            try? await Task.sleep(for: .seconds(4))
            sound.clear()
        }
    }

    /// Only when the app isn't in front, as on the Mac.
    static func notify(title: String, body: String, revealing path: String?) {
        guard window?.isActive != true else { return }
        guard let app = Application.current, let notification = g_notification_new(title) else { return }
        g_notification_set_body(notification, body)
        // A click shows the finished file; any other notification opens the window.
        if let path { g_notification_set_default_action_and_target_value(notification, "app.reveal", g_variant_new_string(path)) }
        g_application_send_notification(app.castedPointer(), path ?? title, notification)
        g_object_unref(UnsafeMutableRawPointer(notification))
    }
}
