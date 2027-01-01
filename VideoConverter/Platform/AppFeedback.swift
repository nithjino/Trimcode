import AppKit
import SwiftUI

/// Sounds, spoken announcements, and notifications. The Linux app has its own version.
@MainActor
enum AppFeedback {
    static func announce(_ message: String) { AccessibilityNotification.Announcement(message).post() }
    static func beep() { NSSound.beep() }
    static func playCompletionSound() { NSSound(named: "Glass")?.play() }
    static func notify(title: String, body: String, revealing path: String?) {
        CompletionNotifier.post(title: title, body: body, revealing: path)
    }
}
