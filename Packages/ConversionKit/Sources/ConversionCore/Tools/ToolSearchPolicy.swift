/// Pure ordering rules for automatic tool discovery (specification section 8.1).
///
/// Order: known installation locations, then absolute entries of the inherited `PATH`.
/// An explicit user selection is handled before this policy and never falls back to it.
/// Empty, relative, and current-directory entries are ignored; no shell is consulted.
public struct ToolSearchPolicy: Sendable, Hashable {
    public static let knownInstallationDirectories: [String] = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/opt/local/bin",
        "/usr/bin", // Linux distributions; macOS has no FFmpeg there.
    ]

    public var knownDirectories: [String]

    public init(knownDirectories: [String] = ToolSearchPolicy.knownInstallationDirectories) {
        self.knownDirectories = knownDirectories
    }

    /// A policy that searches nothing. Used to exercise the missing-tools state deliberately.
    public static let none = ToolSearchPolicy(knownDirectories: [])

    /// Candidate directories in search order, deduplicated after lexical normalization.
    /// - Parameter environmentPATH: the process's inherited `PATH`, or `nil` to skip it.
    public func candidateDirectories(environmentPATH: String?) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        let pathEntries = environmentPATH.map { $0.split(separator: ":", omittingEmptySubsequences: true).map(String.init) } ?? []
        for entry in knownDirectories + pathEntries {
            guard let normalized = Self.normalizedAbsoluteDirectory(entry) else { continue }
            if seen.insert(normalized).inserted {
                result.append(normalized)
            }
        }
        return result
    }

    /// Returns a lexically normalized absolute directory, or `nil` for relative or empty entries.
    /// Symlinks are not resolved here; identity resolution belongs to the runtime.
    static func normalizedAbsoluteDirectory(_ entry: String) -> String? {
        guard entry.hasPrefix("/") else { return nil }
        var components: [Substring] = []
        for component in entry.split(separator: "/", omittingEmptySubsequences: true) {
            switch component {
            case ".": continue
            case "..": if !components.isEmpty { components.removeLast() }
            default: components.append(component)
            }
        }
        return "/" + components.joined(separator: "/")
    }
}
