/// Which FFmpeg versions have passed this project's fixtures (specification section 8.1).
///
/// Labels only: an untested version may still run after capability checks, and is marked
/// "untested" in diagnostics. Capabilities are never inferred from version numbers.
public enum ToolVersionSupport: Sendable, Hashable, Codable {
    case tested(major: Int)
    case untested(reason: String)

    /// Major versions whose fixtures passed on a recorded host. Update together with
    /// docs/TOOLCHAIN.md and the evidence in IMPLEMENTATION_STATUS.md.
    public static let testedMajors: Set<Int> = [9]

    public static func classify(_ versionText: String) -> ToolVersionSupport {
        guard let major = majorVersion(versionText) else {
            return .untested(reason: "Version \"\(versionText)\" is a development snapshot or unrecognized.")
        }
        return testedMajors.contains(major)
            ? .tested(major: major)
            : .untested(reason: "FFmpeg \(major) has not been tested with VideoConverter.")
    }

    /// `9.0.2` → 9, `n7.1-12-gabc` → 7, `7.1.1-tessus` → 7; `N-117000-g…` (git master) → nil.
    public static func majorVersion(_ versionText: String) -> Int? {
        var text = Substring(versionText)
        if text.first == "n" { text = text.dropFirst() }
        let digits = text.prefix(while: \.isNumber)
        guard !digits.isEmpty, text.dropFirst(digits.count).first.map({ $0 == "." || $0 == "-" }) ?? true else {
            return nil
        }
        return Int(digits)
    }
}
