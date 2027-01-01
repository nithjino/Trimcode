import Foundation

/// The name the app's saved settings and folders use.
enum AppIdentity {
    #if os(Linux)
    /// A plain Linux program has no bundle identifier. Also the GTK application ID.
    static let identifier = "local.videoconverter.VideoConverter"
    static let defaultsSuite: String? = identifier
    #else
    static let identifier = Bundle.main.bundleIdentifier ?? "VideoConverter"
    static let defaultsSuite: String? = nil
    #endif

    static var defaults: UserDefaults { defaultsSuite.flatMap(UserDefaults.init(suiteName:)) ?? .standard }
}
