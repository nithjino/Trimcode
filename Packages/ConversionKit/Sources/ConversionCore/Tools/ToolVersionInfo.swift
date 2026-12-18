/// Identification parsed from `<tool> -version` output.
///
/// The version text is diagnostic information only. Capabilities are never inferred from it
/// (specification section 8.1); M1 adds capability inventory.
public struct ToolVersionInfo: Sendable, Hashable, Codable {
    public var tool: ToolKind
    /// Token after "version", e.g. `9.0.2`, `n7.1-12-gabc`, or `N-117000-g1234`.
    public var versionText: String
    /// The first output line, bounded, retained for diagnostics.
    public var firstLine: String
    /// The `configuration:` line when present.
    public var configuration: String?

    public init(tool: ToolKind, versionText: String, firstLine: String, configuration: String?) {
        self.tool = tool
        self.versionText = versionText
        self.firstLine = firstLine
        self.configuration = configuration
    }

    static let maximumLineLength = 4096

    /// Parses `-version` output. Returns `nil` when the output does not identify the expected tool,
    /// which callers report as "not FFmpeg output" rather than as a valid installation.
    public static func parse(versionOutput: String, expected tool: ToolKind) -> ToolVersionInfo? {
        let lines = versionOutput
            .split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map { String($0.prefix(maximumLineLength)) }
        guard let first = lines.first else { return nil }
        let words = first.split(separator: " ", omittingEmptySubsequences: true)
        guard words.count >= 3,
              words[0] == Substring(tool.executableName),
              words[1] == "version" else { return nil }
        let version = String(words[2])
        guard !version.isEmpty else { return nil }
        let configuration = lines.first(where: { $0.hasPrefix("configuration:") })
            .map { String($0.dropFirst("configuration:".count)).trimmingSpaces() }
        return ToolVersionInfo(tool: tool, versionText: version, firstLine: first, configuration: configuration)
    }
}

extension String {
    func trimmingSpaces() -> String {
        var view = Substring(self)
        while let first = view.first, first == " " || first == "\t" { view = view.dropFirst() }
        while let last = view.last, last == " " || last == "\t" { view = view.dropLast() }
        return String(view)
    }
}
