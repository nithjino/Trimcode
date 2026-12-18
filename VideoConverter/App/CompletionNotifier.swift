import AppKit
import UserNotifications

/// Posts a notification when a conversion ends while VideoConverter is in the background
/// (decision D29). Clicking a finished conversion's notification reveals the file.
@MainActor
enum CompletionNotifier {
    nonisolated static let pathKey = "outputPath"

    static func post(title: String, body: String, revealing path: String?) {
        guard !NSApp.isActive else { return }
        let center = UNUserNotificationCenter.current()
        Task {
            // Asks once; later calls return the person's earlier answer.
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            if let path { content.userInfo = [pathKey: path] }
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}
